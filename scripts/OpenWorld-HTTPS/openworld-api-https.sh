#!/usr/bin/env bash
# OpenWorld API HTTPS managed v1
# Script interface v7: reversible removal, site takeover and per-run logs.
# Target: BaoTa host Nginx + existing Docker API. Does not update API containers.
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SERVER_IP=''
PUBLIC_HOST=''
DOMAIN=''
MODE=''
ACTION=deploy
RESTORE_ARMED=0
RESTORE_PLAN=''
RESTORE_ARCHIVE=''
BASE_EXISTED=0
WEBROOT_EXISTED=0
CERT_CHECK=-checkip
UPSTREAM=http://127.0.0.1:10054
NGINX=/www/server/nginx/sbin/nginx
NGINX_CONF=/www/server/nginx/conf/nginx.conf
SITE=/www/server/panel/vhost/nginx/00-openworld-api-https.conf
BASE=/www/ashell/https
WEBROOT=/www/wwwroot/openworld-api-acme
CERT_NAME=openworld-api-ip
# Official certbot/certbot:v5.10.0 multi-platform manifest, verified 2026-12-05.
IMAGE=certbot/certbot@sha256:c5698da859429ccee0fcc299a8000368198222d1f9e789ab6e388b491e8ce06d
SERVICE=/etc/systemd/system/openworld-api-cert-renew.service
TIMER=/etc/systemd/system/openworld-api-cert-renew.timer
STAMP=/var/lib/systemd/timers/stamp-openworld-api-cert-renew.timer
RENEW=$BASE/renew.sh
MARKER='OpenWorld API HTTPS managed v1'
ACME_EMAIL=${ACME_EMAIL:-}
ARMED=0
BACKUP=''
DUMP=''
CONFLICT_PLAN=''
LOG_FILE=''
LOG_PID=''
STAGE='初始化'
TIMER_ENABLED=0
TIMER_ACTIVE=0

say() { printf '\n[OpenWorld] %s\n' "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }
# BEGIN RUN LOG HELPERS
start_run_log() {
    local script_dir
    command -v tee >/dev/null || die '缺少 tee，无法保存运行日志。'
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) \
        || die '无法确定脚本所在目录。'
    LOG_FILE=$(mktemp "$script_dir/openworld-api-https-$(date +%Y%m%d-%H%M%S)-XXXXXX.log") \
        || die "脚本目录无法写入日志：$script_dir；请将脚本放到可写目录后重试。"
    chmod 600 "$LOG_FILE"
    exec 7>&1 8>&2
    exec > >(trap '' INT TERM; tee -a "$LOG_FILE") 2>&1
    LOG_PID=$!
    say "本次运行日志：$LOG_FILE"
    printf '[OpenWorld] 开始时间：%s\n' "$(date -Is)"
}
finish_run_log() {
    local status=$1
    if [[ -n $LOG_PID ]]; then
        printf '\n[OpenWorld] 运行结束：%s；阶段：%s；退出码：%s\n日志：%s\n' \
            "$(date -Is)" "$STAGE" "$status" "$LOG_FILE"
        exec 1>&7 2>&8
        wait "$LOG_PID" || printf '[OpenWorld] 日志写入异常，请检查磁盘空间及日志文件。\n' >&2
        exec 7>&- 8>&-
    fi
}
# END RUN LOG HELPERS
# BEGIN TARGET INPUT HELPERS
trim_input() {
    local value=$1
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}
valid_public_ipv4() {
    python3 -c 'import ipaddress,sys
try:
    address=ipaddress.IPv4Address(sys.argv[1])
    sys.exit(0 if address.is_global and not address.is_multicast else 1)
except ValueError:
    sys.exit(1)' "$1"
}
valid_domain_name() {
    python3 -c 'import re,sys
host=sys.argv[1]; labels=host.split(".")
valid=(len(host)<=253 and len(labels)>=2 and
       all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels) and
       re.search("[a-z]",labels[-1]))
sys.exit(0 if valid else 1)' "$1"
}
detect_public_ipv4() {
    local first second
    # Both HTTPS sources must agree; never treat a LAN address or old constant as a default.
    first=$(curl --noproxy '*' -4 --proto '=https' -fsS \
        --connect-timeout 3 --max-time 5 https://api.ipify.org 2>/dev/null) || return 1
    second=$(curl --noproxy '*' -4 --proto '=https' -fsS \
        --connect-timeout 3 --max-time 5 https://checkip.amazonaws.com 2>/dev/null) || return 1
    first=$(trim_input "$first")
    second=$(trim_input "$second")
    [[ $first == "$second" ]] && valid_public_ipv4 "$first" || return 1
    printf '%s' "$first"
}
select_target_interactively() {
    local choice value detected
    printf '\n请选择 API HTTPS 操作：\n  1. IP配置API\n  2. 域名配置API\n  3. 清除并恢复\n\n'
    while true; do
        read -r -p '请输入 1、2 或 3：' choice || die '输入已结束，未开始操作。'
        choice=$(trim_input "$choice")
        case $choice in
            1)
                MODE=ip
                say '正在识别当前服务器公网 IPv4……'
                detected=$(detect_public_ipv4 || true)
                if [[ -n $detected ]]; then
                    printf '检测到公网 IPv4：%s\n' "$detected"
                else
                    printf '无法自动识别公网 IPv4，请手动填写；留空不会开始部署。\n'
                fi
                while true; do
                    if [[ -n $detected ]]; then
                        read -r -p "请输入当前服务器 IP（回车使用 $detected）：" value || die '输入已结束，未开始部署。'
                    else
                        read -r -p '请输入当前服务器公网 IPv4：' value || die '输入已结束，未开始部署。'
                    fi
                    value=$(trim_input "$value")
                    value=${value:-$detected}
                    if valid_public_ipv4 "$value"; then
                        SERVER_IP=$value
                        PUBLIC_HOST=$value
                        return 0
                    fi
                    printf '请输入有效的公网 IPv4；不能使用空值、内网 IP、域名或带端口的地址。\n'
                done
                ;;
            2)
                MODE=domain
                while true; do
                    read -r -p '请输入域名（必填，例如 rd.example.com）：' value || die '输入已结束，未开始部署。'
                    value=$(trim_input "$value")
                    if [[ -z $value ]]; then
                        printf '域名不能为空，请重新输入。\n'
                        continue
                    fi
                    value=${value,,}
                    value=${value%.}
                    if valid_domain_name "$value"; then
                        DOMAIN=$value
                        PUBLIC_HOST=$value
                        return 0
                    fi
                    printf '域名格式无效，请只填域名，不带 https://、端口、路径或通配符。\n'
                done
                ;;
            3) ACTION=restore; select_restore_mode; return 0 ;;
            *) printf '选择无效，请输入 1、2 或 3。\n' ;;
        esac
    done
}
# END TARGET INPUT HELPERS
nginx_test() { "$NGINX" -t -c "$NGINX_CONF"; }
nginx_reload() { nginx_test && "$NGINX" -s reload -c "$NGINX_CONF"; }
# BEGIN READINESS HELPERS
# Reload signals are asynchronous: validate the served response, not only files on disk.
wait_http_ready() {
    local url=$1 connect=$2 expected=$3 label=$4
    local body errors code='000' curl_status=0 attempt
    body=$(mktemp "$BASE/readiness-body.XXXXXX")
    errors=$(mktemp "$BASE/readiness-error.XXXXXX")
    for (( attempt=1; attempt<=10; attempt++ )); do
        if code=$(curl --noproxy '*' -sS --connect-timeout 2 --max-time 4 \
            --output "$body" --write-out '%{http_code}' \
            --connect-to "$connect" "$url" 2>"$errors"); then
            curl_status=0
            if [[ $code == 200 && ( -z $expected || $(<"$body") == "$expected" ) ]]; then
                rm -f -- "$body" "$errors"
                return 0
            fi
        else
            curl_status=$?
        fi
        if (( attempt == 1 )); then
            say "$label 尚未就绪，等待 Nginx 新配置生效（最多10次，不跳过证书校验）。"
        fi
        (( attempt == 10 )) || sleep 1
    done
    {
        printf '阶段：%s\n地址：%s\nHTTP状态：%s\ncurl退出码：%s\n尝试次数：10\n' \
            "$label" "$url" "$code" "$curl_status"
        [[ -z $expected || $code != 200 ]] || printf 'HTTP 200，但验证文件内容不匹配，可能命中了其他站点。\n'
        cat "$errors"
        printf '\n验证目录权限：\n'
        ls -ld -- /www /www/wwwroot "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge" 2>&1 || true
    } > "$BACKUP/readiness-diagnostic.txt"
    [[ ! -f $SITE ]] || cp -a -- "$SITE" "$BACKUP/failed-site.conf"
    cat "$BACKUP/readiness-diagnostic.txt" >&2
    printf '诊断保留于：%s/readiness-diagnostic.txt\n' "$BACKUP" >&2
    rm -f -- "$body" "$errors"
    return 1
}
# END READINESS HELPERS
# BEGIN SITE CONFLICT HELPERS
interactive_input() { [[ -t 0 ]]; }
confirm_site_override() {
    local choice
    printf '\n上述站点正在使用本次 API 入口。选择覆盖后，将先备份，再按清单调整配置。\n'
    printf '网站文件和原证书保留；停用的旧入口将由 OpenWorld API 接管。\n'
    printf '  1. 清理并覆盖既有站点并继续配置\n  2. 停止脚本\n'
    interactive_input || die '站点覆盖需要交互确认；未修改既有站点，请在终端重新执行。'
    while true; do
        read -r -p '请输入 1 或 2（回车停止）：' choice || die '输入已结束，未修改既有站点。'
        choice=$(trim_input "$choice")
        case $choice in
            1) say '已选择 1：备份并覆盖上述冲突配置，然后继续。'; return 0 ;;
            2|'') die '已选择停止，未修改既有站点。' ;;
            *) printf '选择无效：只有输入 1 才会覆盖；输入 2 或回车停止。\n' ;;
        esac
    done
}
site_conflicts() {
    python3 - "$1" "$DUMP" "$SITE" "$PUBLIC_HOST" "$MODE" "$CONFLICT_PLAN" "$BACKUP" <<'SITE_PY'
import hashlib, json, os, pathlib, re, shutil, stat, sys, tempfile

action, dump, managed, host, mode, plan_path, backup = sys.argv[1:]
managed = pathlib.Path(managed).absolute()
root = managed.parent
marker = '# OpenWorld API HTTPS managed v1'

def digest(data):
    return hashlib.sha256(data).hexdigest()

def safe_file(path):
    path = pathlib.Path(path)
    return (root.resolve() == root and path.absolute() == path and
            path.resolve() == path and root in path.parents and
            path.suffix == '.conf' and path.is_file() and
            stat.S_ISREG(path.stat().st_mode) and path.stat().st_nlink == 1)

def tokens(text):
    result, i = [], 0
    while i < len(text):
        if text[i].isspace():
            i += 1
            continue
        if text[i] == '#':
            end = text.find('\n', i)
            i = len(text) if end < 0 else end + 1
            continue
        start = i
        if text[i] in '{};':
            result.append((text[i], i, i + 1, True))
            i += 1
            continue
        value, quote = '', None
        while i < len(text):
            c = text[i]
            if c == '\\' and i + 1 < len(text):
                value += text[i + 1]
                i += 2
            elif quote:
                if c == quote:
                    quote = None
                else:
                    value += c
                i += 1
            elif c in '\"\x27':
                quote = c
                i += 1
            elif text.startswith('${', i):
                end = text.find('}', i + 2)
                if end < 0:
                    raise ValueError('未闭合的 Nginx 变量')
                value += text[i:end + 1]
                i = end + 1
            elif c.isspace() or c in '{};':
                break
            else:
                value += c
                i += 1
        if quote:
            raise ValueError('未闭合的引号')
        result.append((value, start, i, False))
    return result

def parse(text):
    stream, pos = tokens(text), 0
    def group(nested=False):
        nonlocal pos
        nodes, head = [], []
        while pos < len(stream):
            token = stream[pos]
            pos += 1
            value, start, end, special = token
            if special and value == '}':
                if head or not nested:
                    raise ValueError('无法识别的配置块边界')
                return nodes, end
            if special and value in (';', '{'):
                if not head:
                    raise ValueError('无法识别的配置指令')
                children = None
                if value == '{':
                    children, end = group(True)
                nodes.append(dict(head=head, start=head[0][1], end=end, children=children))
                head = []
            else:
                head.append(token)
        if head or nested:
            raise ValueError('配置指令或块未结束')
        return nodes, len(text)
    return group()[0]

def walk(nodes):
    for node in nodes:
        yield node
        if node['children'] is not None:
            yield from walk(node['children'])

def args(node):
    return [t[0] for t in node['head'][1:]]

def is_name(value):
    # Exact names take precedence over regex/wildcard names; preserve those sites.
    return value.lower().rstrip('.') == host.lower().rstrip('.')

def rewrite(text, edits):
    previous = len(text)
    for start, end, replacement in sorted(edits, reverse=True):
        if not (0 <= start <= end <= previous):
            raise ValueError('覆盖范围重叠，拒绝修改')
        text = text[:start] + replacement + text[end:]
        previous = start
    return text

def atomic_write(path, data, metadata):
    fd, name = tempfile.mkstemp(prefix='.openworld-site-', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(name, stat.S_IMODE(metadata['mode']))
        if hasattr(os, 'chown'):
            os.chown(name, metadata['uid'], metadata['gid'])
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)

def inspect():
    sections = re.split(r'^# configuration file (.+):\s*$',
                        pathlib.Path(dump).read_text(errors='surrogateescape'), flags=re.M)
    paths = {pathlib.Path(sections[i]).absolute() for i in range(1, len(sections), 2)}
    if managed.exists():
        paths.add(managed)
    plan = dict(files=[], blocked=[])
    for path in sorted(paths):
        if not path.is_file():
            raise ValueError('配置文件已消失，请重新执行：' + str(path))
        raw = path.read_bytes()
        text = raw.decode('utf-8', errors='surrogateescape')
        if path == managed and marker in text.splitlines():
            continue
        if not re.search(r'\b(server_name|listen)\b', text) and path != managed:
            continue
        try:
            nodes = parse(text)
        except ValueError as error:
            plan['blocked'].append(f'{path}：{error}，需人工检查此配置')
            continue
        edits, reasons, handled = [], [], set()
        for node in walk(nodes):
            if node['head'][0][0] != 'server' or node['children'] is None or len(node['head']) != 1:
                continue
            directives = node['children']
            names = [n for n in directives if n['head'][0][0] == 'server_name']
            all_names = [value for n in names for value in args(n)]
            handled.update(n['start'] for n in names)
            matched = any(is_name(value) for value in all_names)
            remaining = [value for value in all_names if not is_name(value)]
            listens = [n for n in directives if n['head'][0][0] == 'listen']
            ports = [args(n)[0].rsplit(':', 1)[-1] for n in listens if args(n)] or ['80']
            ports = ['80' if re.fullmatch(r'[0-9.]+', p) and '.' in p else p for p in ports]
            if not any(p in ('80', '443') for p in ports):
                continue
            if matched and any(p not in ('80', '443') for p in ports):
                plan['blocked'].append(f'{path}：同名 server 同时监听其他端口，需先拆分配置，避免中断该端口服务')
                continue
            if matched and not remaining:
                edits.append([node['start'], node['end'], '# OpenWorld: original server block backed up before takeover.'])
                reasons.append('停用同名 IP/域名的 server 块：' + ', '.join(all_names))
                continue
            if matched:
                for name in names:
                    kept = [t for t in name['head'][1:] if not is_name(t[0])]
                    if len(kept) != len(name['head']) - 1:
                        replacement = 'server_name ' + ' '.join(text[t[1]:t[2]] for t in kept) + ';' if kept else ''
                        edits.append([name['start'], name['end'], replacement])
                reasons.append('移除同名入口 ' + host + '；保留同块其他名称：' + ', '.join(remaining))
            for listen in listens:
                values = args(listen)
                if not values:
                    continue
                address = values[0]
                if address.startswith('[') or address.startswith('unix:'):
                    continue
                port = address.rsplit(':', 1)[-1]
                if port in ('80', '443') and ':' in address and address.split(':')[0] not in ('*', '0.0.0.0'):
                    plan['blocked'].append(f'{path}：存在指定网卡地址的 listen {address}，需先人工确认入站网卡，不能只靠修改域名保证接管')
                if mode == 'ip' and port == '443':
                    for token in listen['head'][2:]:
                        if token[0] in ('default_server', 'default'):
                            edits.append([token[1], token[2], ''])
                            reasons.append('IP HTTPS 需接管 443 默认入口；仅取消旧 default_server，保留站点：' + ', '.join(all_names or ['未声明 server_name']))
        for node in walk(nodes):
            if node['head'][0][0] == 'server_name' and node['start'] not in handled and any(is_name(v) for v in args(node)):
                plan['blocked'].append(f'{path}：同名 server_name 位于共享 include 片段，无法安全确定所属站点')
        if path == managed:
            names = [v for n in walk(nodes) if n['head'][0][0] == 'server_name' for v in args(n)]
            edits = [[0, len(text), '# OpenWorld: conflicting output file backed up before takeover.\n']]
            reasons = ['脚本目标文件被其他配置占用，将备份并替换整个文件；涉及名称：' + ', '.join(names or ['无 server_name'])]
        if edits:
            if not safe_file(path):
                plan['blocked'].append(f'{path}：仅自动处理宝塔 vhost/nginx 内的普通 .conf 文件，不处理符号链接、硬链接或主配置')
            changed = rewrite(text, edits).encode('utf-8', errors='surrogateescape')
            plan['files'].append(dict(path=str(path), sha256=digest(raw), after_sha256=digest(changed), edits=edits, reasons=reasons))
    pathlib.Path(plan_path).write_text(json.dumps(plan, ensure_ascii=True), encoding='utf-8')
    if plan['files'] or plan['blocked']:
        print('\n[OpenWorld] 检测到以下站点/入口冲突：')
        for item in plan['files']:
            print('配置文件：' + item['path'])
            for reason in item['reasons']:
                print('  - ' + reason)
        for reason in plan['blocked']:
            print('不可自动覆盖：' + reason)
        return 10
    return 0

def validate():
    plan = json.loads(pathlib.Path(plan_path).read_text(encoding='utf-8'))
    if plan['blocked']:
        raise ValueError('存在上述不可自动覆盖的配置，尚未修改既有站点；请先处理后重试')
    for item in plan['files']:
        path = pathlib.Path(item['path'])
        if not safe_file(path) or digest(path.read_bytes()) != item['sha256']:
            raise ValueError('配置已变化，未执行覆盖，请重试：' + str(path))
    return plan

def apply():
    plan = validate()
    if not plan['files']:
        return
    directory = pathlib.Path(backup) / 'conflicts'
    directory.mkdir(mode=0o700)
    # Snapshot every file before the first mutation. The manifest also covers partial failures.
    for index, item in enumerate(plan['files']):
        path = pathlib.Path(item['path'])
        if not safe_file(path) or digest(path.read_bytes()) != item['sha256']:
            raise ValueError('配置已变化，未执行覆盖，请重试：' + str(path))
        item['backup'] = str(directory / f'{index:03d}.conf')
        metadata = path.stat()
        item['metadata'] = dict(mode=metadata.st_mode, uid=metadata.st_uid, gid=metadata.st_gid)
        shutil.copy2(path, item['backup'])
        if digest(pathlib.Path(item['backup']).read_bytes()) != item['sha256']:
            raise ValueError('备份校验失败：' + str(path))
    (directory / 'manifest.json').write_text(json.dumps(plan, ensure_ascii=True, indent=2), encoding='utf-8')
    for item in plan['files']:
        path = pathlib.Path(item['path'])
        if not safe_file(path) or digest(path.read_bytes()) != item['sha256']:
            raise ValueError('确认后配置已变化，正在恢复：' + str(path))
        metadata = item['metadata']
        changed = rewrite(path.read_bytes().decode('utf-8', errors='surrogateescape'), item['edits']).encode('utf-8', errors='surrogateescape')
        if digest(changed) != item['after_sha256']:
            raise ValueError('覆盖计划校验失败：' + str(path))
        atomic_write(path, changed, metadata)
    print('[OpenWorld] 冲突配置已备份并调整，恢复清单：' + str(directory / 'manifest.json'))

def restore():
    manifest = pathlib.Path(backup) / 'conflicts' / 'manifest.json'
    if not manifest.is_file():
        return
    failures = []
    for item in json.loads(manifest.read_text(encoding='utf-8'))['files']:
        path, source = pathlib.Path(item['path']), pathlib.Path(item['backup'])
        try:
            raw = source.read_bytes()
            if digest(raw) != item['sha256'] or not safe_file(path):
                raise ValueError('备份损坏或原路径不安全')
            current = digest(path.read_bytes())
            if current == item['sha256']:
                continue
            if current != item['after_sha256']:
                raise ValueError('配置在运行期间被其他程序改动，保留现场避免覆盖')
            atomic_write(path, raw, item['metadata'])
        except (OSError, ValueError) as error:
            failures.append(f'{path}：{error}；备份：{source}')
    if failures:
        raise ValueError('\n'.join(failures))
    print('[OpenWorld] 本次接管的原站点配置已恢复。')

try:
    if action == 'inspect':
        sys.exit(inspect())
    elif action == 'apply':
        apply()
    elif action == 'validate':
        validate()
    elif action == 'restore':
        restore()
    else:
        raise ValueError('未知站点处理动作')
except (OSError, ValueError, KeyError) as error:
    sys.exit('[ERROR] ' + str(error))
SITE_PY
}
# END SITE CONFLICT HELPERS
# BEGIN RESTORE HELPERS
select_restore_mode() {
    local choice
    printf '\n请选择要清除的当前 HTTPS 入口：\n  1. IP版\n  2. 域名版\n'
    while true; do
        read -r -p '请输入 1 或 2：' choice || die '输入已结束，未清除任何部署。'
        case $(trim_input "$choice") in
            1) MODE=ip; return 0 ;;
            2) MODE=domain; return 0 ;;
            *) printf '请选择 1 或 2；留空无效。\n' ;;
        esac
    done
}
confirm_restore() {
    local choice
    interactive_input || die '清除必须在交互终端查看清单并确认。'
    printf '\n  1. 确认清除并恢复部署前配置\n  2. 停止脚本\n'
    while true; do
        read -r -p '请选择（回车停止）：' choice || die '输入已结束，未开始清除。'
        case $(trim_input "$choice") in
            1) return 0 ;;
            2|'') die '已停止，未开始清除。' ;;
            *) printf '请输入 1 或 2。\n' ;;
        esac
    done
}
# One embedded engine keeps the distributed script self-contained. Never source
# deployment records or execute their contents; all paths and hashes are checked.
restore_state() {
    PYTHONIOENCODING=utf-8 python3 - "$1" "$MODE" "$SITE" "$BASE" "$WEBROOT" "$SERVICE" "$TIMER" \
        "$RESTORE_PLAN" "$RESTORE_ARCHIVE" "$BACKUP" "$PUBLIC_HOST" \
        "$BASE_EXISTED" "$WEBROOT_EXISTED" "$DUMP" "$STAMP" <<'RESTORE_PY'
import base64, hashlib, json, os, pathlib, re, shutil, stat, sys, tempfile, time

action, mode, site_s, base_s, web_s, service_s, timer_s, plan_s, archive_s, backup_s, host, base_existed, web_existed, dump_s, stamp_s = sys.argv[1:]
site, base, web, service, timer = map(pathlib.Path, (site_s, base_s, web_s, service_s, timer_s))
stamp = pathlib.Path(stamp_s)
primary = (site, service, timer, stamp)
marker = 'OpenWorld API HTTPS managed v1'

def fail(message):
    raise ValueError(message)

def within(path, root):
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False

def safe_path(path):
    if not path.is_absolute() or '..' in path.parts:
        fail('不是规范绝对路径：' + str(path))
    for item in (path, *path.parents):
        if item.is_symlink():
            fail('拒绝符号链接路径：' + str(item))
    if path.exists() and path.is_file() and path.stat().st_nlink != 1:
        fail('拒绝硬链接：' + str(path))

def digest(data):
    return hashlib.sha256(data).hexdigest()

def xattrs(path):
    if not hasattr(os, 'listxattr'):
        return {}
    return {key: base64.b64encode(os.getxattr(path, key)).decode() for key in os.listxattr(path)}

def capture(path):
    safe_path(path)
    if not path.exists():
        return None
    if not path.is_file():
        fail('不是普通文件：' + str(path))
    st = path.stat()
    data = path.read_bytes()
    return dict(data=base64.b64encode(data).decode(), sha256=digest(data),
                mode=stat.S_IMODE(st.st_mode), uid=st.st_uid, gid=st.st_gid, xattrs=xattrs(path))

def content(state):
    if state is None:
        return b''
    data = base64.b64decode(state['data'], validate=True)
    if digest(data) != state['sha256']:
        fail('恢复记录内容摘要不匹配')
    return data

def is_owned(state):
    return state is not None and any(marker.encode() in line for line in content(state).splitlines()[:3])

def save_json(path, value):
    write(path, dict(data=base64.b64encode((json.dumps(value, ensure_ascii=False, indent=2)+'\n').encode()).decode(),
                    mode=0o600, uid=os.getuid() if hasattr(os, 'getuid') else 0,
                    gid=os.getgid() if hasattr(os, 'getgid') else 0), check_hash=False)

def write(path, state, check_hash=True):
    safe_path(path)
    if state is None:
        if path.exists():
            path.unlink()
        return
    data = content(state) if check_hash else base64.b64decode(state['data'])
    fd, name = tempfile.mkstemp(prefix=path.name+'.restore-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        if hasattr(os, 'chown'):
            os.chown(name, state['uid'], state['gid'])
        os.chmod(name, state['mode'])
        if hasattr(os, 'setxattr'):
            for key in os.listxattr(name):
                os.removexattr(name, key)
            for key, value in state.get('xattrs', {}).items():
                os.setxattr(name, key, base64.b64decode(value, validate=True))
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)

def tree(root, require_owner=True):
    safe_path(root)
    if not root.exists():
        return None
    if not root.is_dir() or os.path.ismount(root):
        fail('拒绝非目录或独立挂载点：' + str(root))
    if require_owner:
        owner = capture(root / '.owner')
        if owner is None or content(owner).strip() != marker.encode():
            fail('目录缺少本脚本所有权标记：' + str(root))
    result = {}
    for current, dirs, files in os.walk(root, followlinks=False):
        for path in [pathlib.Path(current)] + [pathlib.Path(current)/n for n in dirs+files]:
            key = str(path.relative_to(root))
            if key in result:
                continue
            st = path.lstat()
            info = dict(mode=stat.S_IMODE(st.st_mode), uid=st.st_uid, gid=st.st_gid)
            if path != root and (st.st_dev != root.stat().st_dev or os.path.ismount(path)):
                fail('目录中存在其他挂载点：' + str(path))
            if stat.S_ISLNK(st.st_mode):
                # Certbot live certificates use relative links into archive/.
                target = os.readlink(path)
                if os.path.isabs(target) or not within(path.resolve(), root.resolve()):
                    fail('目录包含外部符号链接：' + str(path))
                info.update(kind='link', target=target)
            elif stat.S_ISDIR(st.st_mode):
                info.update(kind='dir', xattrs=xattrs(path))
            elif stat.S_ISREG(st.st_mode) and st.st_nlink == 1:
                info.update(kind='file', sha256=digest(path.read_bytes()), xattrs=xattrs(path))
            else:
                fail('目录包含硬链接或特殊文件：' + str(path))
            result[key] = info
    return result

def validate_layout():
    for path in (*primary, base, web):
        safe_path(path)
    if within(base, web) or within(web, base):
        fail('工作目录互相包含，拒绝清除')
    allowed = {'.owner', 'certbot', 'work', 'logs', 'backups', 'renew.sh',
               'site.candidate', 'renew.candidate', 'service.candidate', 'timer.candidate'}
    for p in base.iterdir():
        if p.name not in allowed and not p.name.startswith(('readiness-body.', 'readiness-error.')):
            fail('专用目录存在未知文件，先人工核对：' + str(p))
    for folder in ('live', 'archive', 'renewal'):
        root = base/'certbot'/folder
        if root.exists():
            for p in root.iterdir():
                name = p.stem if folder == 'renewal' else p.name
                if p.name != 'README' and not re.fullmatch(r'openworld-api-(?:ip|domain)(?:-[0-9a-f]{16})?', name):
                    fail('发现其他项目证书，拒绝清除：' + str(p))
    for p in web.iterdir() if web.exists() else []:
        if p.name not in ('.owner', '.well-known'):
            fail('验证目录存在未知文件：' + str(p))
    known = web/'.well-known'
    if known.exists() and any(p.name != 'acme-challenge' for p in known.iterdir()):
        fail('验证目录还被其他用途使用，拒绝清除')

def receipt_path():
    path = pathlib.Path(backup_s)
    safe_path(path)
    if path.parent != base/'backups' or not path.is_dir():
        fail('部署备份目录无效')
    return path/'deployment.json'

def record():
    path = receipt_path()
    if path.exists():
        fail('部署记录已存在，拒绝覆盖')
    save_json(path, dict(version=7, status='prepared', started_ns=int(time.time()*1_000_000_000), mode=mode, host=host,
                        base_existed=base_existed=='1', web_existed=web_existed=='1',
                        before={str(p): capture(p) for p in (*primary, base/'renew.sh')}))

def complete():
    path = receipt_path()
    data = json.loads(path.read_text(encoding='utf-8'))
    data.update(status='complete', after={str(p): capture(p) for p in (*primary, base/'renew.sh')})
    save_json(path, data)

def plan():
    current = {str(p): capture(p) for p in primary}
    if not base.exists():
        if any(is_owned(s) for s in current.values()) or web.exists():
            fail('部署目录/备份缺失，无法证明部署前状态；未清除任何文件')
        print('未找到本脚本部署，无需清除。')
        save_json(pathlib.Path(plan_s), dict(empty=True))
        return
    validate_layout()
    trees = {str(p): tree(p) for p in (base, web)}
    for path, state in current.items():
        if state is not None and not is_owned(state):
            # SITE can already be restored after a failed deployment; compare to baseline below.
            if path not in (str(site), str(stamp)):
                fail('专属续签文件已被其他内容替换：' + path)
    root = base/'backups'
    safe_path(root)
    backups = list(root.iterdir()) if root.is_dir() else []
    if not backups or any(not p.is_dir() or not re.fullmatch(r'\d{8}-\d{6}-[A-Za-z0-9]+', p.name) for p in backups):
        fail('缺少完整部署备份或备份目录格式异常，无法自动恢复')
    records = {}
    for folder in backups:
        safe_path(folder)
        rp = folder/'deployment.json'
        if rp.exists():
            safe_path(rp)
            data = json.loads(rp.read_text(encoding='utf-8'))
            if data.get('version') != 7 or data.get('status') not in ('prepared', 'complete', 'failed'):
                fail('无法识别部署记录：' + str(rp))
            records[str(folder)] = data
    backups.sort(key=lambda p: records.get(str(p), {}).get('started_ns', p.stat().st_mtime_ns))
    first = backups[0]
    desired = {str(p): capture(first/p.name) for p in primary}
    first_renew = capture(first/'renew.sh')
    if first_renew is not None or any(desired[str(p)] is not None for p in (service, timer, stamp)) or is_owned(desired[str(site)]):
        fail('最早备份已包含旧的脚本部署；更早备份缺失，不能冒充完整恢复')
    first_record = records.get(str(first))
    if first_record and (first_record['base_existed'] or first_record['web_existed']):
        fail('最早记录显示目录在此前已存在，缺少首次部署备份')
    # Do not trust overwritten/corrupt flat backups from v7.
    for folder in backups:
        rec = records.get(str(folder))
        if rec:
            for p in (*primary, base/'renew.sh'):
                if capture(folder/p.name) != rec['before'][str(p)]:
                    fail('部署前快照与记录不符：' + str(folder/p.name))
    active_site = current[str(site)]
    active_modes = set()
    if is_owned(active_site):
        active_modes.update(re.findall(r'openworld-api-(ip|domain)(?:-[0-9a-f]{16})?/', content(active_site).decode()))
    if not active_modes and records:
        active_modes.add(records[str(backups[-1])]['mode']) if str(backups[-1]) in records else None
    if not active_modes:
        renew = capture(base/'renew.sh')
        if is_owned(renew):
            active_modes.update(re.findall(r'CERT_NAME=openworld-api-(ip|domain)(?:-|\s)', content(renew).decode()))
    if active_modes != {mode}:
        fail('所选类型与当前部署不符或无法识别（当前：' + ', '.join(sorted(active_modes)) + '）；未清除')
    if active_site is not None and not is_owned(active_site) and active_site != desired[str(site)]:
        fail('脚本站点已被外部修改，拒绝覆盖')
    # A v7 successful receipt detects edits to managed files; legacy files only
    # have ownership markers, which is disclosed in the confirmation preview.
    latest = records.get(str(backups[-1]))
    if latest:
        expected_files = latest['after'] if latest['status'] == 'complete' else latest['before']
        for p in (site, service, timer, base/'renew.sh'):
            if capture(p) != expected_files[str(p)]:
                fail('部署后的管理文件已改变或上次部署未完整回滚，先人工核对：' + str(p))
    for folder in reversed(backups):
        manifest = folder/'conflicts'/'manifest.json'
        if not manifest.exists():
            continue
        safe_path(manifest)
        for item in json.loads(manifest.read_text(encoding='utf-8'))['files']:
            p = pathlib.Path(item['path'])
            safe_path(p)
            if not within(p, site.parent) or p.suffix != '.conf':
                fail('冲突恢复路径越界：' + str(p))
            bp = pathlib.Path(item['backup'])
            safe_path(bp)
            if bp.parent != folder/'conflicts' or not re.fullmatch(r'\d+\.conf', bp.name):
                fail('冲突备份路径越界：' + str(bp))
            original = capture(bp)
            if original is None or original['sha256'] != item['sha256']:
                fail('冲突备份损坏：' + str(bp))
            meta = item['metadata']
            original.update(mode=stat.S_IMODE(meta['mode']), uid=meta['uid'], gid=meta['gid'])
            if p == site:
                continue  # Its complete original is in the earliest flat backup.
            if str(p) not in current:
                current[str(p)] = capture(p)
                desired[str(p)] = current[str(p)]
            state = desired[str(p)]
            if state is None or state['sha256'] not in (item['sha256'], item['after_sha256']):
                fail('原站点被再次编辑或恢复链断裂，拒绝覆盖：' + str(p))
            if any(state[k] != original[k] for k in ('mode', 'uid', 'gid')):
                fail('原站点权限已改变，拒绝覆盖：' + str(p))
            desired[str(p)] = original
    result = dict(empty=False, mode=mode, current=current, desired=desired, trees=trees)
    save_json(pathlib.Path(plan_s), result)
    print('将恢复最早备份：' + str(first))
    for name, state in desired.items():
        print(('恢复原文件：' if state else '删除脚本文件：') + name)
    print('将删除专用证书/ACME账号/续签脚本/历史备份目录：' + str(base))
    print('将删除专用证书验证目录：' + str(web))
    print('会停止并移除本脚本的续签 service/timer；API 数据库、ID/中继、语音及其他站点不删除。')
    if len(records) != len(backups):
        print('旧版备份没有完整部署后摘要；已校验所有权及冲突恢复链。请核对以上清单。')

def load_plan():
    p = pathlib.Path(plan_s)
    safe_path(p)
    data = json.loads(p.read_text(encoding='utf-8'))
    # Plans are not an authority to write arbitrary paths.
    for name in data.get('current', {}):
        p = pathlib.Path(name)
        if p not in primary and (not within(p, site.parent) or p.suffix != '.conf'):
            fail('计划写入路径越界')
        safe_path(p)
    if set(data.get('desired', {})) != set(data.get('current', {})) or set(data.get('trees', {})) != {str(base), str(web)}:
        fail('恢复计划结构异常')
    return data

def check_current(data, files='current', check_trees=True):
    for name, expected in data[files].items():
        if capture(pathlib.Path(name)) != expected:
            fail('确认后文件发生变化：' + name)
    if check_trees:
        for name, expected in data['trees'].items():
            if tree(pathlib.Path(name)) != expected:
                fail('确认后目录发生变化：' + name)

def snapshot():
    data = load_plan()
    check_current(data)
    archive = pathlib.Path(archive_s)
    safe_path(archive)
    if not archive.is_dir() or any(archive.iterdir()) or any(within(archive, p) for p in (base, web)):
        fail('恢复保险目录不安全或非空')
    for i, root in enumerate((base, web)):
        if root.exists():
            shutil.copytree(root, archive/str(i), symlinks=True, copy_function=shutil.copy2)
            verify_copy(archive/str(i), data['trees'][str(root)])
    check_current(data)
    save_json(archive/'restore-plan.json', data)
    (archive/'READY').write_text('snapshot complete\n')

def apply():
    data = load_plan()
    if not (pathlib.Path(archive_s)/'READY').is_file():
        fail('现场保险备份未完成')
    check_current(data)
    for name, desired in data['desired'].items():
        path = pathlib.Path(name)
        if capture(path) != data['current'][name]:
            fail('恢复时发现并行编辑：' + name)
        write(path, desired)

def references():
    text = pathlib.Path(dump_s).read_text(encoding='utf-8', errors='replace')
    # Ignore comments, but intentionally fail closed on any remaining reference,
    # including other sites borrowing the managed certificate.
    lines = '\n'.join(line.split('#', 1)[0] for line in text.splitlines())
    if str(base) in lines or str(web) in lines or marker in lines:
        fail('恢复后的 Nginx 配置仍引用脚本证书/验证目录；停止清除并回滚')

def purge():
    data = load_plan()
    check_current(data, files='desired')
    for root in (web, base):
        expected = data['trees'][str(root)]
        if tree(root) != expected:
            fail('删除前目录发生变化：' + str(root))
        if expected is not None:
            shutil.rmtree(root)

def verify():
    data = load_plan()
    check_current(data, files='desired', check_trees=False)
    if base.exists() or web.exists():
        fail('专用目录仍存在，清除未完成')

def verify_copy(root, expected):
    actual = tree(root, require_owner=False)
    # copy2 preserves mode/content/link, but not uid/gid. Reapply original uid/gid
    # on recovery; do not mistake root-owned insurance copies for corrupt data.
    strip = lambda inventory: {k: {a: b for a, b in v.items() if a not in ('uid', 'gid')} for k, v in inventory.items()}
    if actual is None or strip(actual) != strip(expected):
        fail('保险备份不完整或已改变：' + str(root))

def rollback():
    archive = pathlib.Path(archive_s)
    if not (archive/'READY').exists():
        return  # Nothing was changed before a complete snapshot.
    data = load_plan()
    # Validate all targets before restoring any. Never clobber concurrent edits.
    for name, before in data['current'].items():
        if capture(pathlib.Path(name)) not in (before, data['desired'][name]):
            fail('回滚遇到外部编辑，请按保险备份人工恢复：' + name)
    for i, root in enumerate((base, web)):
        expected = data['trees'][str(root)]
        if expected is not None:
            verify_copy(archive/str(i), expected)
        if root.exists():
            actual = tree(root, require_owner=False)
            if expected is None or any(expected.get(k) != v for k, v in actual.items()):
                fail('回滚遇到目录外部编辑，请按保险备份人工恢复：' + str(root))
    for i, root in enumerate((base, web)):
        expected = data['trees'][str(root)]
        if expected is not None:
            for name, info in sorted(expected.items(), key=lambda pair: len(pathlib.Path(pair[0]).parts)):
                p = root/name
                if not p.exists() and not p.is_symlink():
                    if info['kind'] == 'dir':
                        p.mkdir()
                    elif info['kind'] == 'link':
                        p.symlink_to(info['target'])
                    else:
                        shutil.copy2(archive/str(i)/name, p)
                if hasattr(os, 'chown'):
                    os.chown(p, info['uid'], info['gid'], follow_symlinks=False)
                if info['kind'] != 'link':
                    os.chmod(p, info['mode'])
                    if hasattr(os, 'setxattr'):
                        for key in os.listxattr(p):
                            os.removexattr(p, key)
                        for key, value in info.get('xattrs', {}).items():
                            os.setxattr(p, key, base64.b64decode(value, validate=True))
    for name, before in data['current'].items():
        write(pathlib.Path(name), before)
    check_current(data)

try:
    if action == 'record': record()
    elif action == 'complete': complete()
    elif action == 'failed':
        path = receipt_path()
        data = json.loads(path.read_text(encoding='utf-8'))
        data['status'] = 'failed'
        save_json(path, data)
    elif action == 'plan': plan()
    elif action == 'snapshot': snapshot()
    elif action == 'apply': apply()
    elif action == 'references': references()
    elif action == 'purge': purge()
    elif action == 'verify': verify()
    elif action == 'rollback': rollback()
    else: fail('未知恢复操作')
except (ValueError, OSError, KeyError, TypeError) as error:
    sys.exit('[OpenWorld] ' + str(error))
RESTORE_PY
}
restore_deployment() {
    STAGE='检查清除恢复清单'
    [[ -x $NGINX && -f $NGINX_CONF && -d $(dirname "$SITE") ]] || die '未找到宝塔 Nginx。'
    [[ -d /run/systemd/system ]] || die '需要正在运行的 systemd。'
    exec 9>/run/lock/openworld-api-https.lock
    flock -n 9 || die '部署/续签任务正在执行，稍后重试。'
    RESTORE_PLAN=$(mktemp)
    restore_state plan
    if python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("empty") else 1)' "$RESTORE_PLAN"; then
        return
    fi
    local unit path fragment dropins
    for path in "$SERVICE" "$TIMER"; do
        unit=$(basename "$path")
        # Missing units are normal after a failed initial certificate request.
        if [[ ! -f $path ]]; then
            fragment=$(systemctl show "$unit" --property=FragmentPath --value 2>/dev/null || true)
            dropins=$(systemctl show "$unit" --property=DropInPaths --value 2>/dev/null || true)
        else
            fragment=$(systemctl show "$unit" --property=FragmentPath --value)
            dropins=$(systemctl show "$unit" --property=DropInPaths --value)
        fi
        [[ -z $dropins && ( -z $fragment || $fragment == "$path" ) ]] \
            || die "续签单元有其他来源或自定义覆盖：$unit；请先人工核对。"
    done
    say '清除前将把完整现场复制到脚本旁的恢复保险目录（权限700，包含私钥，请妥善保管）。'
    say '脚本、运行日志、恢复保险副本、共享 Docker 镜像和系统日志将保留。'
    confirm_restore
    RESTORE_ARCHIVE=$(mktemp -d "$(dirname "$LOG_FILE")/openworld-api-https-restore-$(date +%Y%m%d-%H%M%S)-XXXXXX")
    chmod 700 "$RESTORE_ARCHIVE"
    restore_state snapshot
    systemctl is-enabled --quiet openworld-api-cert-renew.timer && TIMER_ENABLED=1 || true
    systemctl is-active --quiet openworld-api-cert-renew.timer && TIMER_ACTIVE=1 || true
    RESTORE_ARMED=1
    STAGE='停止续签并恢复原站点'
    # No other service/container is stopped. A pre-existing renewal owns the
    # same flock and would have prevented this transaction from starting.
    if [[ -f $TIMER ]]; then systemctl disable --now openworld-api-cert-renew.timer; fi
    if [[ -f $SERVICE ]]; then systemctl stop openworld-api-cert-renew.service; fi
    restore_state apply
    systemctl daemon-reload
    nginx_test
    DUMP=$(mktemp)
    "$NGINX" -T -c "$NGINX_CONF" > "$DUMP" 2>&1
    restore_state references
    nginx_reload
    STAGE='清除专用证书与验证目录'
    restore_state purge
    restore_state verify
    nginx_test
    ! systemctl is-active --quiet openworld-api-cert-renew.timer || die '续签定时器仍在运行。'
    ! systemctl is-enabled --quiet openworld-api-cert-renew.timer || die '续签定时器仍启用。'
    ! systemctl is-active --quiet openworld-api-cert-renew.service || die '续签服务仍在运行。'
    RESTORE_ARMED=0
    STAGE='清除恢复完成'
    say '已恢复备份中的部署前站点，移除脚本反代、专用证书目录、验证目录及续签任务。'
    printf '清除前完整现场保险备份：%s\n' "$RESTORE_ARCHIVE"
    say '脚本 HTTPS 入口已移除；依赖此 HTTPS 地址的客户端须先配置其他可用 HTTPS 入口。API 数据库、ID/中继未修改。'
}
# END RESTORE HELPERS
owned_file() {
    [[ ! -L $1 ]] || die "拒绝覆盖符号链接：$1"
    if [[ -e $1 ]]; then
        [[ -f $1 ]] && grep -Fq "$MARKER" "$1" || die "文件已存在且不由本脚本管理：$1"
    fi
}
atomic_install() {
    local source=$1 target=$2 mode=$3 tmp
    tmp=$(mktemp "${target}.tmp.XXXXXX")
    cat "$source" > "$tmp"
    chmod "$mode" "$tmp"
    mv -f -- "$tmp" "$target"
}
cleanup() {
    local status=$? restore_failed=0
    trap - EXIT INT TERM
    if (( ${RESTORE_ARMED:-0} )); then
        set +e
        say '清除未完成，正在恢复清除前现场。'
        if restore_state rollback; then
            systemctl daemon-reload || restore_failed=1
            nginx_reload || restore_failed=1
            if (( TIMER_ENABLED )); then systemctl enable openworld-api-cert-renew.timer || restore_failed=1; fi
            if (( TIMER_ACTIVE )); then systemctl start openworld-api-cert-renew.timer || restore_failed=1; fi
        else
            restore_failed=1
        fi
        (( restore_failed == 0 )) || printf '未能完整自动回滚，请使用保险备份人工恢复；未删除保险备份。\n' >&2
        printf '清除前现场保险备份：%s\n' "$RESTORE_ARCHIVE" >&2
    fi
    if (( ARMED )); then
        set +e
        say "操作未完成（阶段：$STAGE，退出码：$status），正在恢复本次修改前的反代/续签配置。"
        systemctl disable --now openworld-api-cert-renew.timer >/dev/null 2>&1
        for target in "$SITE" "$RENEW" "$SERVICE" "$TIMER" "$STAMP"; do
            name=$(basename "$target")
            if [[ -f "$BACKUP/$name" ]]; then
                cp -a -- "$BACKUP/$name" "$target" || restore_failed=1
            else
                rm -f -- "$target" || restore_failed=1
            fi
        done
        site_conflicts restore || restore_failed=1
        if (( restore_failed == 0 )); then
            nginx_reload || printf '配置已恢复，但 Nginx 检查/重载失败，请检查上方错误与备份。\n' >&2
        else
            printf '原站点未能完整恢复，未重载 Nginx；请按备份清单人工恢复。\n' >&2
        fi
        systemctl daemon-reload
        (( TIMER_ENABLED )) && systemctl enable openworld-api-cert-renew.timer
        (( TIMER_ACTIVE )) && systemctl start openworld-api-cert-renew.timer
        if [[ -f $BACKUP/deployment.json ]]; then restore_state failed; fi
        printf '备份保留于：%s\n证书与 ACME 账号保留，便于修复后重试。\n' "$BACKUP" >&2
    fi
    [[ -z $DUMP ]] || rm -f -- "$DUMP"
    [[ -z $CONFLICT_PLAN ]] || rm -f -- "$CONFLICT_PLAN"
    [[ -z ${RESTORE_PLAN:-} ]] || rm -f -- "$RESTORE_PLAN"
    finish_run_log "$status"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ ${1:-} != --help ]] || {
    printf '交互菜单：sudo bash openworld-api-https.sh\n'
    printf '选1：输入公网IP，留空采用自动识别结果；选2：域名必填，留空继续提示。\n'
    printf '选3：清除并恢复 → 选IP版/域名版 → 核对恢复清单 → 明确输入1确认。\n'
    printf '清除需要完整备份；保留脚本、日志及清除前保险副本，不删除API数据、ID/中继。\n'
    printf '直接指定 IP：sudo env ACME_EMAIL=你的邮箱 bash openworld-api-https.sh --ip 你的公网IPv4\n'
    printf '域名模式：sudo env ACME_EMAIL=你的邮箱 bash openworld-api-https.sh --domain api.example.com\n'
    printf '域名 A 记录须指向当前服务器，不配置 AAAA/CDN 代理；接受 Let\047s Encrypt 服务条款。\n'
    exit 0
}
if [[ $# == 2 && $1 == --domain && -n $2 ]]; then
    DOMAIN=${2,,}
    DOMAIN=${DOMAIN%.}
    PUBLIC_HOST=$DOMAIN
    MODE=domain
elif [[ $# == 2 && $1 == --ip && -n $2 ]]; then
    SERVER_IP=$(trim_input "$2")
    PUBLIC_HOST=$SERVER_IP
    MODE=ip
elif [[ $# != 0 ]]; then
    die '不支持的参数；使用 --help 查看说明。'
fi
[[ $EUID == 0 ]] || die '请用 root 或 sudo 运行。'
[[ $(uname -s) == Linux ]] || die '此脚本只在宝塔 Linux 服务器运行。'
start_run_log
for command in python3 flock systemctl grep mktemp; do
    command -v "$command" >/dev/null || die "缺少命令：$command（请先安装，再重新运行）"
done
if [[ -z $MODE ]]; then
    [[ -t 0 ]] || die '菜单需要交互终端；非交互执行请使用 --ip 或 --domain。'
    select_target_interactively
fi
if [[ $ACTION == restore ]]; then
    restore_deployment
    exit 0
fi
for command in docker curl openssl ss; do
    command -v "$command" >/dev/null || die "缺少命令：$command（请先安装，再重新运行）"
done
if [[ $MODE == domain ]]; then
    CERT_CHECK=-checkhost
    valid_domain_name "$PUBLIC_HOST" || die '域名格式无效；只填完整域名。'
    say '正在检查服务器公网 IPv4 和域名解析……'
    SERVER_IP=$(detect_public_ipv4 || true)
    if [[ -z $SERVER_IP ]]; then
        say '无法识别公网出口 IP，将检查 DNS，并由 ACME 公网文件验证确认域名到达本机。'
    fi
else
    valid_public_ipv4 "$PUBLIC_HOST" || die '请输入有效的公网 IPv4。'
fi
say "已选择 $MODE 模式，API 地址：https://$PUBLIC_HOST"
openssl_help=$(openssl x509 -help 2>&1 || true)
[[ $openssl_help == *"$CERT_CHECK"* ]] || die "系统 openssl 需要支持 x509 $CERT_CHECK（通常为 1.1.1 或更新版本）。"
python3 - "$PUBLIC_HOST" "$MODE" "$SERVER_IP" <<'PY'
import ipaddress, re, socket, sys
host, mode, expected = sys.argv[1:]
if mode == 'ip':
    if (ipaddress.ip_address(host).version != 4 or not ipaddress.ip_address(host).is_global or
        ipaddress.ip_address(host).is_multicast):
        sys.exit('需要公网 IPv4 地址。')
else:
    labels = host.split('.')
    if (len(host) > 253 or len(labels) < 2 or
        not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in labels) or
        not re.search('[a-z]', labels[-1])):
        sys.exit('域名格式无效：只填完整域名，不含 https://、端口、路径或通配符。')
    try:
        addresses = socket.getaddrinfo(host, 80, type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        sys.exit('域名解析失败，等待 DNS 生效后重试：' + str(error))
    ipv4 = {item[4][0] for item in addresses if item[0] == socket.AF_INET}
    ipv6 = {item[4][0] for item in addresses if item[0] == socket.AF_INET6}
    if (len(ipv4) != 1 or
        not all(ipaddress.ip_address(a).is_global and not ipaddress.ip_address(a).is_multicast for a in ipv4)):
        sys.exit(f'A 记录必须指向当前服务器的单个公网 IPv4；当前结果：{sorted(ipv4)}。')
    if expected and ipv4 != {expected}:
        sys.exit(f'A 记录与探测到的公网出口 {expected} 不一致，当前结果：{sorted(ipv4)}。请核对 DNS/CDN；特殊 NAT 入口需单独适配。')
    if ipv6:
        sys.exit('此脚本按 IPv4 部署，请先移除该域名的 AAAA 记录，避免证书验证走错误的 IPv6 路由。')
PY
host_hash=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$PUBLIC_HOST")
if [[ $MODE == domain ]]; then
    CERT_NAME=openworld-api-domain-$host_hash
    CERT_ARGS=(--domain "$PUBLIC_HOST")
else
    CERT_NAME=openworld-api-ip-$host_hash
    CERT_ARGS=(--ip-address "$PUBLIC_HOST" --required-profile shortlived)
fi
[[ -x $NGINX && -f $NGINX_CONF && -d $(dirname "$SITE") ]] || die '未找到软件商店安装的宝塔 Nginx。'
[[ -d /run/systemd/system ]] || die '此脚本需要正在运行的 systemd 来可靠执行自动续签。'
exec 9>/run/lock/openworld-api-https.lock
flock -n 9 || die '已有部署/续签任务正在执行，稍后重试。'
docker info >/dev/null
nginx_test
curl --noproxy '*' -fsS --connect-timeout 5 --max-time 15 "$UPSTREAM/api/version" >/dev/null \
    || die '本机 API 10054 不可用；先恢复 API，再配置 HTTPS。'
[[ ! -L $SITE && ( ! -e $SITE || -f $SITE ) ]] || die "站点目标不是普通文件：$SITE"
for target in "$RENEW" "$SERVICE" "$TIMER"; do owned_file "$target"; done
[[ ! -L $BASE && ! -L $WEBROOT ]] || die '工作目录不能是符号链接。'
if [[ -d $BASE ]]; then
    [[ -f $BASE/.owner ]] && grep -Fxq "$MARKER" "$BASE/.owner" \
        || die "$BASE 已存在且不由本脚本管理；未修改该目录。"
fi
if [[ -d $WEBROOT ]]; then
    [[ -f $WEBROOT/.owner ]] && grep -Fxq "$MARKER" "$WEBROOT/.owner" \
        || die "$WEBROOT 已存在且不由本脚本管理；未修改该目录。"
fi

# Inspect the effective config without printing other sites' configuration.
DUMP=$(mktemp)
CONFLICT_PLAN=$(mktemp)
"$NGINX" -T -c "$NGINX_CONF" > "$DUMP" 2>&1
if site_conflicts inspect; then
    :
else
    conflict_status=$?
    [[ $conflict_status == 10 ]] || die '无法完整检查现有站点，未修改配置。'
    confirm_site_override
fi
site_conflicts validate
for port in 80 443; do
    listeners=$(ss -H -ltnp "sport = :$port")
    if [[ -n $listeners ]] && printf '%s\n' "$listeners" | grep -v '"nginx"' >/dev/null; then
        die "端口 $port 被非 Nginx 服务占用；未停止任何服务。"
    fi
done
if [[ -z $ACME_EMAIL ]]; then
    [[ -t 0 ]] || die '请通过 ACME_EMAIL 环境变量指定证书联系邮箱。'
    read -r -p '请输入证书联系邮箱：' ACME_EMAIL
fi
[[ $ACME_EMAIL =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die '邮箱格式不正确。'
say "为 $PUBLIC_HOST 申请 Let’s Encrypt 正式证书；运行本脚本即同意 https://letsencrypt.org/repository/ 的服务条款。"
if [[ -f $SITE ]]; then
    say '将更新本脚本管理的 API HTTPS 入口；若本次更换域名/IP，旧 HTTPS 地址会被替换。ID/中继保持原样。'
fi
say '请确认安全组/防火墙已放行 TCP 80 和 443；脚本不会修改防火墙。'
docker pull "$IMAGE"

[[ ! -d $BASE ]] || BASE_EXISTED=1
[[ ! -d $WEBROOT ]] || WEBROOT_EXISTED=1
install -d -m 700 "$BASE" "$BASE/certbot" "$BASE/work" "$BASE/logs" "$BASE/backups"
printf '%s\n' "$MARKER" > "$BASE/.owner"
install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
printf '%s\n' "$MARKER" > "$WEBROOT/.owner"
BACKUP=$(mktemp -d "$BASE/backups/$(date +%Y%m%d-%H%M%S)-XXXXXX")
for target in "$SITE" "$RENEW" "$SERVICE" "$TIMER" "$STAMP"; do
    [[ ! -f $target ]] || cp -a -- "$target" "$BACKUP/$(basename "$target")"
done
systemctl is-enabled --quiet openworld-api-cert-renew.timer && TIMER_ENABLED=1 || true
systemctl is-active --quiet openworld-api-cert-renew.timer && TIMER_ACTIVE=1 || true
restore_state record
ARMED=1
systemctl stop openworld-api-cert-renew.timer >/dev/null 2>&1 || true
STAGE='备份并调整冲突站点'
site_conflicts apply
nginx_test

certbot() {
    docker run --rm --network host \
        -v "$BASE/certbot:/etc/letsencrypt" \
        -v "$BASE/work:/var/lib/letsencrypt" \
        -v "$BASE/logs:/var/log/letsencrypt" \
        -v "$WEBROOT:/var/www/acme" "$IMAGE" "$@"
}
write_site() {
    local tls=$1 candidate=$BASE/site.candidate
    python3 - "$candidate" "$PUBLIC_HOST" "$UPSTREAM" "$WEBROOT" "$BASE" "$CERT_NAME" "$tls" "$MODE" <<'PY'
import pathlib, sys
out, host, upstream, webroot, base, name, tls, mode = sys.argv[1:]
challenge = '''    location ^~ /.well-known/acme-challenge/ {
        root %s;
        default_type text/plain;
        try_files $uri =404;
    }
''' % webroot
http = '''# OpenWorld API HTTPS managed v1
server {
    listen 80;
    server_name %s;
%s    location / { %s }
}
''' % (host, challenge, ('return 308 https://' + host + '$request_uri;') if tls == '1' else 'return 404;')
https = '''
map $http_upgrade $openworld_api_https_connection {
    default upgrade;
    '' close;
}
server {
    listen 443 ssl%s;
    server_name %s;
    ssl_certificate %s/certbot/live/%s/fullchain.pem;
    ssl_certificate_key %s/certbot/live/%s/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:OpenWorldApiTLS:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
    client_max_body_size 32m;
    location / {
        proxy_pass %s;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Authorization $http_authorization;
        proxy_set_header X-OpenWorld-Proof $http_x_openworld_proof;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $openworld_api_https_connection;
        proxy_cache off;
        proxy_redirect off;
        proxy_connect_timeout 10s;
        proxy_read_timeout 90s;
        proxy_send_timeout 90s;
    }
}
''' % (' default_server' if mode == 'ip' else '', host, base, name, base, name, upstream)
pathlib.Path(out).write_text(http + (https if tls == '1' else ''), encoding='utf-8')
PY
    atomic_install "$candidate" "$SITE" 644
    nginx_reload
    "$NGINX" -T -c "$NGINX_CONF" > "$DUMP" 2>&1
    grep -Fxq "# configuration file $SITE:" "$DUMP" || die '宝塔主配置没有加载脚本站点，已触发回滚。'
}
CERT=$BASE/certbot/live/$CERT_NAME/fullchain.pem
KEY=$BASE/certbot/live/$CERT_NAME/privkey.pem
STAGE='加载证书验证站点'
if [[ -s $CERT && -s $KEY ]]; then write_site 1; else write_site 0; fi
probe=$(openssl rand -hex 16)
probe_file=$WEBROOT/.well-known/acme-challenge/openworld-preflight-$probe
printf '%s' "$probe" > "$probe_file"
chmod 644 "$probe_file"
STAGE='HTTP证书验证文件检查'
if ! wait_http_ready "http://$PUBLIC_HOST/.well-known/acme-challenge/openworld-preflight-$probe" \
    "$PUBLIC_HOST:80:127.0.0.1:80" "$probe" "$STAGE"; then
    rm -f -- "$probe_file"
    die 'HTTP 文件验证路由未就绪；请查看保存的诊断，检查站点匹配、目录权限及 Nginx 错误日志。'
fi
rm -f -- "$probe_file"
STAGE='申请正式证书'
say '申请正式证书（公网 TCP80 必须能访问本机）。'
certbot certonly --non-interactive --agree-tos --email "$ACME_EMAIL" \
    --server https://acme-v02.api.letsencrypt.org/directory \
    --webroot --webroot-path /var/www/acme \
    "${CERT_ARGS[@]}" --cert-name "$CERT_NAME" \
    --key-type rsa --rsa-key-size 2048 --keep-until-expiring
openssl x509 -in "$CERT" -noout "$CERT_CHECK" "$PUBLIC_HOST"
openssl x509 -in "$CERT" -noout -checkend 86400
STAGE='加载HTTPS站点'
write_site 1
STAGE='HTTPS证书与API检查'
wait_http_ready "https://$PUBLIC_HOST/api/version" "$PUBLIC_HOST:443:127.0.0.1:443" '' "$STAGE" \
    || die 'HTTPS API 未就绪；请查看保存的诊断。'
STAGE='自动续签验证'
say '正在验证自动续签链路（ACME 测试环境，不替换正式证书；已关闭 Certbot 随机等待）。'
say "测试期间请勿关闭终端；另开终端可查看：tail -n 40 $BASE/logs/letsencrypt.log"
certbot renew --cert-name "$CERT_NAME" --non-interactive --dry-run \
    --no-random-sleep-on-renew --verbose
say '续签模拟测试通过，正在安装自动续签定时器。'

{
    printf '#!/usr/bin/env bash\n# %s\nset -Eeuo pipefail\numask 077\n' "$MARKER"
    printf 'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
    printf 'BASE=%q\nWEBROOT=%q\nIMAGE=%q\nCERT_NAME=%q\nNGINX=%q\nNGINX_CONF=%q\nPUBLIC_HOST=%q\nCERT_CHECK=%q\n' \
        "$BASE" "$WEBROOT" "$IMAGE" "$CERT_NAME" "$NGINX" "$NGINX_CONF" "$PUBLIC_HOST" "$CERT_CHECK"
    cat <<'RENEW_BODY'
exec 9>/run/lock/openworld-api-https.lock
flock -n 9 || exit 0
docker run --rm --network host \
    -v "$BASE/certbot:/etc/letsencrypt" \
    -v "$BASE/work:/var/lib/letsencrypt" \
    -v "$BASE/logs:/var/log/letsencrypt" \
    -v "$WEBROOT:/var/www/acme" "$IMAGE" \
    renew --non-interactive --cert-name "$CERT_NAME" --quiet --no-random-sleep-on-renew
openssl x509 -in "$BASE/certbot/live/$CERT_NAME/fullchain.pem" -noout "$CERT_CHECK" "$PUBLIC_HOST"
openssl x509 -in "$BASE/certbot/live/$CERT_NAME/fullchain.pem" -noout -checkend 86400
# Reload after every successful check, so a previously failed reload is retried.
"$NGINX" -t -c "$NGINX_CONF"
"$NGINX" -s reload -c "$NGINX_CONF"
curl --noproxy '*' -fsS --connect-timeout 5 --max-time 20 \
    --connect-to "$PUBLIC_HOST:443:127.0.0.1:443" "https://$PUBLIC_HOST/api/version" >/dev/null
RENEW_BODY
} > "$BASE/renew.candidate"
atomic_install "$BASE/renew.candidate" "$RENEW" 700
cat > "$BASE/service.candidate" <<EOF
# $MARKER
[Unit]
Description=OpenWorld API certificate renewal
Wants=network-online.target
After=network-online.target docker.service
[Service]
Type=oneshot
ExecStart=/bin/bash $RENEW
TimeoutStartSec=20min
UMask=0077
EOF
cat > "$BASE/timer.candidate" <<EOF
# $MARKER
[Unit]
Description=Check OpenWorld API certificate twice daily
[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=20min
Persistent=true
Unit=openworld-api-cert-renew.service
[Install]
WantedBy=timers.target
EOF
atomic_install "$BASE/service.candidate" "$SERVICE" 644
atomic_install "$BASE/timer.candidate" "$TIMER" 644
STAGE='启用自动续签定时器'
systemctl daemon-reload
systemctl enable --now openworld-api-cert-renew.timer
systemctl is-active --quiet openworld-api-cert-renew.timer
restore_state complete
ARMED=0
say '配置完成，服务器本机 HTTPS 证书校验与 API 访问已通过。'
printf 'API: https://%s\n后台: https://%s/_admin/\n' "$PUBLIC_HOST" "$PUBLIC_HOST"
printf '配置文件: %s\n证书与续签脚本: %s\n配置备份: %s\n' "$SITE" "$BASE" "$BACKUP"
printf '续签状态: systemctl list-timers openworld-api-cert-renew.timer\n'
printf '续签日志: journalctl -u openworld-api-cert-renew.service -n 80 --no-pager\n'
printf '请从你的电脑打开后台验证公网443可达。此脚本未升级API、修改数据库、关闭10054或更改ID/中继。\n'
