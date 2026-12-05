# 产品账号设备认证与在线限制

2026-12-05 / T002；实现分别位于 A-Shell-You、A-Shell-You-API、A-Shell-You-API-WEB 的 test 分支。

## 认证合同

Windows 使用 Microsoft Platform Crypto Provider 创建 RSA-2048 持久设备密钥，私钥不导出，不降级为软件密钥。每个 API origin 独立身份。管理员在用户管理输入 PC 登录窗口的 64 位 SHA-256 指纹，生成仅适用于该账号和指纹的 10 分钟一次性激活码。首次升级、解绑后重新绑定均需激活；已有账号、绑定 ID、UUID 和首次登录时间保留。已绑定不同密钥即使 UUID/IP 相同也拒绝登录。

GET /api/session/challenge 返回 60 秒一次性随机挑战。设备登录、OIDC 和全部设备认证 API 请求带 X-OpenWorld-Proof，内容为 base64url(JSON{challenge,public_key,signature})。public_key 为 BCRYPT_RSAPUBLIC_BLOB；签名为 RSA PKCS#1 v1.5 / SHA-256，输入六行：OpenWorld-Device-v1、challenge、HTTP METHOD、含查询串的 request URI、原始 body SHA-256 hex、原始 bearer token SHA-256 hex。无结尾换行；摘要小写十六进制；base64url 无 padding。挑战由数据库原子消费，跨实例不重放。

设备令牌与 UUID、设备 ID、key fingerprint 绑定。每次认证先锁账号，再重读令牌、启用/封禁状态和有效设备绑定；不依赖 JWT 自包含有效期。旧的无密钥设备令牌被拒绝；后台管理令牌独立，不可调用设备 API。管理员账号同样遵守显式设置的设备上限。

## 并发、在线与封禁

登录、解绑、绑定增删和配额变更共用数据库账号锁（SQLite 先取得写锁，MySQL/PostgreSQL 取得行写锁）。同 UUID 或同密钥重登录撤销旧会话；绑定数和存续设备令牌数均不得超过 MaxDevices。减少配额需先解绑超额绑定，并撤销设备会话，避免把合法管理操作误认作滥用。

POST /api/session/heartbeat 每 20 秒一次并携带令牌和设备签名。有效认证请求刷新 LastSeenAt；90 秒内的有效设备会话作为在线数。超过 MaxDevices 时，在同一事务写入封禁记录、封禁账号并删除所有令牌/待激活码；返回失败不得回滚封禁。只统计成功认证的会话，不因错误密码、拒绝的伪造请求或已撤销令牌而封禁受害账号。

Windows 用 native Instant 维护 60 秒认证租约；1 秒看门狗关闭失效的现有远控会话，新增/重连也检查租约。收到 401 撤销本地状态并关闭子窗口。断网不会无限延长租约。服务端撤销即时生效；客户端收到拒绝或本地租约到期后停止，不能声称跨网络瞬时断线。

账号 Email 沿用 OpenWorld YYYYMMDDHHmm[@legacy-uuid] 合同，API 按服务器 TZ 检查到期和旧 UUID 限制；部署时应使 TZ 与管理员设置日期一致。后台账号管理不受该设备授权日期字段限制。

封禁列表保留原因、来源、上限、在线数量、会话 ID 和封禁/解禁时间。用户管理和封禁列表提供封禁/解禁；解禁不恢复旧令牌，不删除历史。普通用户编辑/启用操作不能消除封禁。

## 部署与安全边界

必须先具备受信任证书的 HTTPS API、启用 TPM 的 Windows PC，再协同升级客户端/API/WEB。Windows 设备认证拒绝明文 HTTP；现有源码中的 HTTP 地址尚待用户提供 HTTPS 地址后替换。后台也应通过 HTTPS 管理激活码。不可把当前编译产物视作现有 HTTP 环境可直接投产的版本。

发布前备份数据库及配置，停旧 API 容器后使用原有数据/配置卷启动新镜像。迁移增加字段/表，不清空账号绑定。回滚需恢复一致数据库备份并使用旧镜像 digest；旧代码不理解新增安全状态，不保证继续执行封禁。

TPM 密钥保护不等于远程硬件证明：API 验证管理员批准的公钥，当前不验证 TPM attestation。管理员必须从指定电脑可信取得指纹。被完全控制的 OS、定制客户端、远程签名代理及直接修改 hbbs/peer 客户端不属于此 HTTP API 能单独彻底阻止的攻击。修改后的客户端可以绕过本机 UI；若要强制任何客户端都必须具有产品账号，还需 hbbs/hbbr/被控端执行服务器签发的会话授权，此次未改变该协议。

## 验证

API service 回归包含并发最后名额、同 UUID 会话替换、解绑与登录竞态、事务回滚、克隆 UUID/IP 不同密钥、窃取 bearer、一次性激活和签名重放、1/2 上限超额封禁提交、解禁审计、后台身份边界、到期和密码重置。SQLite 执行通过；MySQL/PostgreSQL 真实并发、两台 TPM PC、代理、睡眠恢复和窗口生命周期仍需实机验证。WEB 生产构建通过；Windows/GitHub Docker 构建回执见任务。

参考：[Microsoft TPM 说明](https://learn.microsoft.com/en-us/windows/security/hardware-security/tpm/how-windows-uses-the-tpm)、[NCryptSignHash](https://learn.microsoft.com/windows/win32/api/ncrypt/nf-ncrypt-ncryptsignhash)。
