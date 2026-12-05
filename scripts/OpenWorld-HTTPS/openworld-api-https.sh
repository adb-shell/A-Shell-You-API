#!/usr/bin/env bash
# OpenWorld API HTTPS managed v1
# Script interface v5: disable Certbot's hidden renewal sleep; keep timer jitter.
# Target: BaoTa host Nginx + existing Docker API. Does not update API containers.
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SERVER_IP=''
PUBLIC_HOST=''
DOMAIN=''
MODE=''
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
RENEW=$BASE/renew.sh
MARKER='OpenWorld API HTTPS managed v1'
ACME_EMAIL=${ACME_EMAIL:-}
ARMED=0
BACKUP=''
DUMP=''
STAGE='初始化'
TIMER_ENABLED=0
TIMER_ACTIVE=0

say() { printf '\n[OpenWorld] %s\n' "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }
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
    printf '\n请选择 API HTTPS 配置方式：\n  1. IP配置API\n  2. 域名配置API\n\n'
    while true; do
        read -r -p '请输入 1 或 2：' choice || die '输入已结束，未开始部署。'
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
            *) printf '选择无效，请输入 1 或 2。\n' ;;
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
    local status=$?
    trap - EXIT INT TERM
    if (( ARMED )); then
        set +e
        say "操作未完成（阶段：$STAGE，退出码：$status），正在恢复本次修改前的反代/续签配置。"
        systemctl disable --now openworld-api-cert-renew.timer >/dev/null 2>&1
        for target in "$SITE" "$RENEW" "$SERVICE" "$TIMER"; do
            name=$(basename "$target")
            if [[ -f "$BACKUP/$name" ]]; then
                cp -a -- "$BACKUP/$name" "$target"
            else
                rm -f -- "$target"
            fi
        done
        nginx_reload
        systemctl daemon-reload
        (( TIMER_ENABLED )) && systemctl enable openworld-api-cert-renew.timer
        (( TIMER_ACTIVE )) && systemctl start openworld-api-cert-renew.timer
        printf '备份保留于：%s\n证书与 ACME 账号保留，便于修复后重试。\n' "$BACKUP" >&2
    fi
    [[ -z $DUMP ]] || rm -f -- "$DUMP"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ ${1:-} != --help ]] || {
    printf '交互菜单：sudo bash openworld-api-https.sh\n'
    printf '选1：输入公网IP，留空采用自动识别结果；选2：域名必填，留空继续提示。\n'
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
for command in docker curl openssl python3 flock ss systemctl grep mktemp; do
    command -v "$command" >/dev/null || die "缺少命令：$command（请先安装，再重新运行）"
done
if [[ -z $MODE ]]; then
    [[ -t 0 ]] || die '菜单需要交互终端；非交互执行请使用 --ip 或 --domain。'
    select_target_interactively
fi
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
for target in "$SITE" "$RENEW" "$SERVICE" "$TIMER"; do owned_file "$target"; done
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
"$NGINX" -T -c "$NGINX_CONF" > "$DUMP" 2>&1
python3 - "$DUMP" "$SITE" "$PUBLIC_HOST" <<'PY'
import pathlib, re, sys
dump, managed, host = sys.argv[1:]
text = pathlib.Path(dump).read_text(errors='replace')
sections = re.split(r'^# configuration file (.+):\s*$', text, flags=re.M)
errors = []
for i in range(1, len(sections), 2):
    filename, content = sections[i], sections[i+1]
    if filename == managed:
        continue
    content = re.sub(r'#[^\n]*', '', content)
    for names in re.findall(r'\bserver_name\s+([^;]+);', content):
        if host in [n.strip('\"\x27').lower() for n in names.split()]:
            errors.append(f'该 IP/域名已由其他站点管理：{filename}')
    for address in re.findall(r'\blisten\s+([^;]+);', content):
        token = address.split()[0].strip('\"\x27')
        if token == '443' or token.endswith(':443'):
            errors.append(f'已有其他 443 配置：{filename}')
if errors:
    sys.exit('\n'.join(sorted(set(errors))) + '\n为避免覆盖既有站点，本脚本停止。请保留此提示以便调整方案。')
PY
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

install -d -m 700 "$BASE" "$BASE/certbot" "$BASE/work" "$BASE/logs" "$BASE/backups"
printf '%s\n' "$MARKER" > "$BASE/.owner"
install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
printf '%s\n' "$MARKER" > "$WEBROOT/.owner"
BACKUP=$(mktemp -d "$BASE/backups/$(date +%Y%m%d-%H%M%S)-XXXXXX")
for target in "$SITE" "$RENEW" "$SERVICE" "$TIMER"; do
    [[ ! -f $target ]] || cp -a -- "$target" "$BACKUP/$(basename "$target")"
done
systemctl is-enabled --quiet openworld-api-cert-renew.timer && TIMER_ENABLED=1 || true
systemctl is-active --quiet openworld-api-cert-renew.timer && TIMER_ACTIVE=1 || true
ARMED=1
systemctl stop openworld-api-cert-renew.timer >/dev/null 2>&1 || true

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
ARMED=0
say '配置完成，服务器本机 HTTPS 证书校验与 API 访问已通过。'
printf 'API: https://%s\n后台: https://%s/_admin/\n' "$PUBLIC_HOST" "$PUBLIC_HOST"
printf '配置文件: %s\n证书与续签脚本: %s\n配置备份: %s\n' "$SITE" "$BASE" "$BACKUP"
printf '续签状态: systemctl list-timers openworld-api-cert-renew.timer\n'
printf '续签日志: journalctl -u openworld-api-cert-renew.service -n 80 --no-pager\n'
printf '请从你的电脑打开后台验证公网443可达。此脚本未升级API、修改数据库、关闭10054或更改ID/中继。\n'
