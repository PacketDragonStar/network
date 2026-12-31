# ticket-gateway 测试报告

测试日期：2026-12-31（Asia/Shanghai）  
套件版本：1.1.0（新增无域名 IP+9002 明文 HTTP 入口）  
frp 版本：0.73.0（2026-12-29 发布）

## 结论摘要

| 项目 | 结果 |
|---|---|
| frp 官方下载链接能否下载到真实文件 | **通过**：linux_amd64、linux_arm64 两个安装脚本依赖的包均实际下载，HTTP 200，SHA-256 与官方 `frp_sha256_checksums.txt` 完全一致 |
| Caddy 官方下载链接能否下载到真实文件 | **通过**：linux_amd64、linux_arm64、windows_amd64（仅用于本机测试）均实际下载，HTTP 200；SHA-256 与 GitHub Release API 资产 digest 一致，SHA-512 与官方 `caddy_2.11.9_checksums.txt` 一致 |
| 脚本语法 | **通过**：Bash 5.2.26 `bash -n` |
| ShellCheck | **通过**：ShellCheck 0.10.0，`-x -S style`，四个脚本（含 install.sh）共 0 条告警 |
| 输入校验/配置解析单元测试 | **通过** |
| install.sh 操作系统分发测试 | **通过**：centos7/ubuntu/debian/rocky 分别选中 cloud-install-centos7.sh / cloud-install.sh，未知系统和缺失 /etc/os-release 正确报错 |
| IP+端口模式输入校验 | **通过**：`--ip-port 9002 --public-ip 203.0.113.10` → `http://203.0.113.10:9002`；内网 IP、非法 IPv4、<1024 端口、7000/7100 冲突端口、同时给出域名与 IP、缺失 public-ip 均被拒绝；原域名模式仍通过 |
| IP+端口模式离线配置解析 | **通过**：env 中 IP + http + 9002 → ACCESS_URL 正确；旧域名 env（无新字段）默认 https:443 向后兼容；坏 IPv4 / scheme / port 被拒绝 |
| Caddy `:端口` IP 模式 Caddyfile | **通过**：实际 Caddy 2.11.9 `validate` 输出 `Valid configuration` 且日志显示 `automatic HTTPS is completely disabled for server`；本机回环启动 Caddy :18081 反代后端，GET HTTP 200 返回正确内容 |
| frp 配置字段校验 | **通过**：用实际 frp 0.73.0 的 `frps verify` / `frpc verify` 校验生产模板 |
| Caddyfile 校验 | **通过**：生产模板（HTTPS + 自动证书 + request_body 20MB + 反代 127.0.0.1:7100）经实际 Caddy 2.11.9 `validate` 输出 `Valid configuration` |
| Nginx → frps ← frpc → 模拟工单站点的端到端测试（Debian 路径） | **通过**：GET 200；提交 2,097,525 字节 multipart（含 2 MiB 附件），HTTP 201，接收字节完全一致 |
| Caddy → frps ← frpc → 模拟工单站点的端到端测试（CentOS 7 路径） | **通过**：GET 200；2 MiB multipart HTTP 201 且逐字节一致；Caddy 覆写客户端伪造的 `X-Forwarded-For`/`X-Forwarded-Proto`；22 MiB 超限上传被 `request_body max_size 20MB` 拒绝（Caddy 对流式超限请求体是断开连接而不是返回干净的 413） |
| 在真实公网云服务器 + 真实离线服务器上完整跑 `cloud-install.sh` / `offline-install.sh` | **未执行**：本会话没有你的服务器访问权限；apt、systemd、certbot、DNS/安全组/ICP 及真实业务站点的最终验收需你按 README 执行 |

## 1. 实际下载链接测试

测试方法：在本机用 Git Bash 的 `curl -fL --retry ...` 跟随 GitHub 重定向，实际完整下载到临时目录，再用 `sha256sum` 对比官方发布校验文件。不是只发 HEAD 请求，也不是只查搜索结果。

官方校验文件：

`https://github.com/fatedier/frp/releases/download/v0.73.0/frp_sha256_checksums.txt`

- HTTP 200，大小 1,645 字节
- 文件 SHA-256：`5f78849055a034b634ba6f3272a628faf1eebe507e9bb7c2320944373d31f965`
- 与 GitHub Release API 返回的资产 digest 一致

| 实际下载的链接（脚本使用前两个） | 结果 | 下载字节数 | 计算的 SHA-256 | 与官方校验文件 |
|---|---|---:|---|---|
| `https://github.com/fatedier/frp/releases/download/v0.73.0/frp_0.73.0_linux_amd64.tar.gz` | HTTP 200 | 14,784,011 | `9fdf16309634dcee8ef9158de71384a923b7d0ddaa9a20bce86bcbab4d79a32e` | 一致 |
| `https://github.com/fatedier/frp/releases/download/v0.73.0/frp_0.73.0_linux_arm64.tar.gz` | HTTP 200 | 13,129,054 | `c90ec4f6d315ec016f238b30057bf1040346b3d6105ac1e09e4ac350a9cd2efa` | 一致 |
| `https://github.com/fatedier/frp/releases/download/v0.73.0/frp_0.73.0_windows_amd64.zip`（仅用于本机端到端测试） | HTTP 200 | 14,692,534 | `446f015639edb81cb8eb9da14b5f12801fa16f3e29b697f0961e269a120444c8` | 一致 |

补充事实：

- 解压后的 `frps`、`frpc` 运行 `--version` 均输出 `0.73.0`。
- 测试中遇到过 GitHub 连接重置/超时；重试后下载成功、哈希正确。因此安装脚本使用 `curl --retry 5 --retry-all-errors --retry-delay 4`，并且支持 `--frp-cache DIR` 使用预下载包。
- 官方下载链接可访问不等于你的云服务器所在网络一定能访问 GitHub。若你的网络受限，按 README“如果云服务器访问 GitHub 困难”操作；脚本仍会校验文件哈希。
- 官方文档 `https://gofrp.org/en/docs/reference/server-configures/`、`client-configures/`、`common/`、`features/common/configure/` 在测试时均返回 HTTP 200，用于核对配置字段。

### 1.1 Caddy 下载链接测试（CentOS 7 脚本使用前两个）

官方校验文件 `https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_checksums.txt`：HTTP 200，6,769 字节，文件 SHA-256 为 `e4e1e43b78299733b19b8aeab8abebcf57aef4f5dae617be125016f9e4e0299f`，与 GitHub Release API 资产 digest 一致。注意：**该官方校验文件使用 SHA-512，不是 SHA-256**。

| 实际下载的链接 | 结果 | 下载字节数 | SHA-256（与 GitHub API digest 一致） | SHA-512（与官方校验文件一致） |
|---|---|---:|---|---|
| `https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_linux_amd64.tar.gz` | HTTP 200 | 18,020,988 | `5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb` | `0e855443…7edd75`（OK） |
| `https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_linux_arm64.tar.gz` | HTTP 200 | 16,342,262 | `5e377cff994fc9362a6fcf695c53f226cfca3a3ef85bd3a3687cf252d6310165` | `9e5e76d7…22282e05383d142599205c88d8d80eee5e967d291214d7abce4835329a191b20dd6e0`（OK） |
| `https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_windows_amd64.zip`（仅用于本机端到端测试） | HTTP 200 | 18,384,117 | `ad93112d335ee687100c4c9f11bced16ca590377976b7fe7883882b9e797e472` | OK |

解压后的 `caddy` 运行 `caddy version` 输出 `v2.11.9`。完整 SHA-512 值已写死在 `cloud-install-centos7.sh` 中，安装时对非缓存下载强制复核。frp/Caddy 压缩包内仅 `caddy`/`frps`/`frpc`/`LICENSE` 等文件，无目录前缀问题。

## 2. 脚本静态检查

环境：Git for Windows Bash 5.2.26；ShellCheck 0.10.0；另在已有 Ubuntu WSL 内复核 Linux Bash 语法。

```
bash -n ticket-gateway-kit/install.sh                 -> OK
bash -n ticket-gateway-kit/cloud-install.sh           -> OK
bash -n ticket-gateway-kit/cloud-install-centos7.sh   -> OK
bash -n ticket-gateway-kit/offline-install.sh         -> OK
shellcheck -x -S style 四个脚本 -> 0 条告警
Ubuntu WSL: bash -n cloud-install.sh && bash -n offline-install.sh -> OK
```

脚本内所有外部下载 URL 只有上表中的 linux_amd64、linux_arm64 两个 frp 压缩包；校验值写死在脚本中。离线端不下载任何外部文件。

## 3. 输入校验、配置解析与系统分发测试

- 合法域名 `Tickets.Example.COM.` 被规范化为 `tickets.example.com` 并通过。
- 带空格的域名、非法邮箱、带 `;rm` 的伪 CIDR 注入串、超出范围的附件大小均被拒绝。
- 离线 `gateway-client.env` 正确解析版本、域名、端口和 64 位十六进制 token。
- 未知配置字段、非法 token 被拒绝。
- IP+端口模式（v1.1.0）的 `MODE=ip`、`ACCESS_URL` 和离线 env 的 `CLIENT_ACCESS_SCHEME/CLIENT_ACCESS_PORT` 解析通过；原域名模式回归通过。

`install.sh` 分发逻辑（`pick_installer`）用构造的 os-release 文件测试：

| 输入 | 结果 |
|---|---|
| `ID=centos`、`VERSION_ID=7` | 输出 `cloud-install-centos7.sh` |
| `ID=rocky` | 输出 `cloud-install-centos7.sh` |
| `ID=ubuntu` | 输出 `cloud-install.sh` |
| `ID=debian` | 输出 `cloud-install.sh` |
| `ID=opensuse-leap` | 报错“无法识别的操作系统”（退出码 1） |
| 文件不存在 | 报错“无法读取 /etc/os-release”（退出码 1） |

两个真实安装器脚本在本地无法直接执行（需要 root 与真实 systemd），因此 `exec bash $SCRIPT_DIR/$script` 这条路径通过 shellcheck 与 bash -n 静态验证，未在本机实际 exec。

## 4. frp 0.73.0 配置校验

用下载并校验过的 frp 0.73.0 二进制执行：

```
frps verify -c frps.toml
frps: the configuration file frps.toml syntax is ok

frpc verify -c frpc.toml
frpc: the configuration file frpc.toml syntax is ok
```

校验的字段包括：`maxPortsPerClient`、`allowPorts = [{ single = 7100 }]`、`auth.method/token`、`transport.tls.force`、`transport.maxPoolCount`、`loginFailExit`、`transport.tls.enable` 和 TCP 代理块。

另外在 Ubuntu WSL 中直接运行了从 linux_amd64 压缩包解出的真实 `frps`/`frpc`：两者 `--version` 均为 `0.73.0`，对同一份生产模板执行 `verify` 均为 `syntax is ok`。`file` 检查确认 arm64 包中的 `frpc` 是静态链接的 ELF 64-bit AArch64 可执行文件。

## 5. 端到端功能测试

测试在 Windows 本机回环地址完成，两个测试端口分别替代生产中的 7000/7100：

### 5.1 直接经过 frps/frpc

链路：HTTP 测试客户端 → `frps.exe` :17000 → 加密隧道 ← `frpc.exe` → 模拟工单网站 :18080。

- TLS 强制开启；frpc 使用与生产模板相同的配置结构，仅替换地址和端口。
- `GET /`：HTTP 200，返回模拟网站首页。
- `POST /ticket`：multipart 表单含标题 `Printer cannot scan` 和 2 MiB 附件，请求体 2,097,525 字节。
- 结果：HTTP 201；模拟网站收到的请求体与发送的**逐字节一致**，能识别标题和附件内容；自定义 `Host`、`X-Real-IP`、`X-Forwarded-Proto` 头被转发到后端。

### 5.2 加上 Nginx 反向代理

链路：HTTP 测试客户端 → Nginx 1.30.9 :18081 → frps ← frpc → 模拟工单网站。

- Nginx 使用与生产模板相同的 gzip、代理头、超时和 `proxy_request_buffering off` 指令；仅把监听端口、上游端口和日志路径改为测试值。
- `GET /`：HTTP 200。
- `POST /ticket`（同一份 2 MiB 附件）：HTTP 201，2,097,525 字节逐字节一致到达后端。
- 测试客户端故意伪造 `X-Real-IP: 198.51.100.24`、`X-Forwarded-For: 203.0.113.99`、`X-Forwarded-Proto: https`；后端实际收到的是 Nginx 重写后的 `X-Real-IP: 127.0.0.1`、`X-Forwarded-For: 127.0.0.1`、`X-Forwarded-Proto: http`，证明客户端不能伪造这些代理头。
- `Host` 保留为测试域名。

测试程序生成的 `frps`/`frpc` 日志确认：`login to server success`、`start proxy success`，随后处理 GET/POST 连接。

### 5.3 Caddy 反向代理（CentOS 7 脚本的 HTTPS 网关）

链路：HTTP 测试客户端 → Caddy 2.11.9 :18081（HTTP-only 测试配置）→ frps ← frpc → 模拟工单网站。

- Caddy 配置与生产模板同源：`request_body { max_size 20MB }`、`encode zstd gzip`、`reverse_proxy` + `transport http { dial_timeout / response_header_timeout }` + `flush_interval -1`；仅把站点地址改为本地 HTTP、关闭 auto_https、admin 端口改为 20199。
- 生产 HTTPS 模板（域名站点 + ACME 邮箱 + 反代 127.0.0.1:7100）用同一 Caddy 二进制 `validate`，输出 `Valid configuration`。
- `GET /`：HTTP 200。
- `POST /ticket`（2 MiB 附件）：HTTP 201，2,097,525 字节逐字节一致到达后端。
- 客户端伪造 `X-Real-IP`/`X-Forwarded-For`/`X-Forwarded-Proto`；后端实际收到 Caddy 重写后的 `X-Forwarded-For: 127.0.0.1`、`X-Forwarded-Proto: http`，证明客户端不能伪造这些头。
- **22 MiB 超限上传被拒绝**：`request_body max_size 20MB` 生效，但 Caddy 对流式超限请求体的表现是**直接断开连接**（客户端报 ConnectionAbortedError/ConnectionResetError），而不是返回干净的 HTTP 413。浏览器端表现为上传失败/连接被重置，这是预期内的保护行为；如需给用户更友好的 413 页面，需要在应用层提前限制附件大小。
- 本机测试中 Caddy 报的 `AppData\Roaming\Caddy` 存储告警是 Windows 沙箱限制所致；生产环境由 systemd 单元的 `XDG_DATA_HOME=/var/lib/ticket-gateway/.local/share` 接管，不受影响。

### 5.4 IP + 端口模式（v1.1.0 新增）

- 生产 Caddyfile 的 IP 模式模板：全局 `auto_https off`，站点地址为 `:端口`（无主机名、无 TLS），其余 `request_body max_size`、`encode zstd gzip`、`reverse_proxy` 配置与已验证的 HTTPS 模板一致。用真实 Caddy 2.11.9 `validate` 验证通过（测试端口 18081），并实际启动 Caddy 在 `:18081` 以明文 HTTP 反代本机后端，`GET /` 返回 HTTP 200 且内容正确，确认 `:端口` 被解释为 HTTP 而非尝试 ACME/HTTPS。
- 生成离线 env 时新增 `CLIENT_ACCESS_SCHEME=http`、`CLIENT_ACCESS_PORT=9002`；离线脚本 `public_self_check` 与成功提示改为访问 `http://IP:9002/`，frpc 的 `serverAddr` 接受 IPv4 或域名。
- 未在真实云服务器上验证云安全组 9002 放行、firewalld 的 9002 规则以及域名/IP 模式切换；这些属于真实主机环境项。

## 6. 未覆盖或需要你环境确认的部分

以下内容**没有**声称已在本会话中于真实服务器执行：

1. 云服务器上的 `apt-get` 安装、systemd 启动、UFW/firewalld 规则和真实证书签发。Debian 路径的 Certbot 向 Let's Encrypt 申请真实证书、CentOS 7 路径的 Caddy 自动 ACME 签发，都需要真实域名和可公网访问的 80/443 端口。脚本已做语法与逻辑检查，配置通过 frp/Nginx/Caddy 实际二进制验证。
2. 真实离线服务器的 systemd 权限、SELinux/AppArmor 特例、实际网络路径、NAT 出口 IP 和安全组。本机 Bash 测试只验证了语法、输入逻辑和 frp/Nginx 数据面，不等同于在生产主机执行。
3. 真实网站的登录、Cookie、CSRF、密码重置链接、WebSocket 等应用语义。端到端测试的模拟网站验证了 GET 和 multipart 工单上传链路。
4. 50–60 个客户同时在线时的带宽/时延。带宽取决于云服务器公网出带宽、页面资源大小、缓存和同时访问峰值，必须在真实环境验证。
5. openEuler、非 systemd 主机、Windows 离线服务器：当前脚本不声称支持，运行前会检查并拒绝不满足条件的系统。CentOS/RHEL 7 系已由 `cloud-install-centos7.sh` 覆盖，但其 systemd 219 兼容的服务单元仅使用保守加固指令（NoNewPrivileges、PrivateTmp、PrivateDevices、ProtectSystem=full、ProtectHome、CapabilityBoundingSet），未在真实 CentOS 7 主机上验证启动。

## 7. 上线判定

安装脚本 exit 0 只代表“组件已就位”。最终应以以下四项同时满足为完成标准：

- 云上 `ticket-frps`、`nginx`（Debian）或 `ticket-caddy`（CentOS）为 active；域名模式证书有效且自动续期正常；IP+端口模式 `http://公网IP:9002` 可访问。
- 离线 `ticket-frpc` 为 active，日志出现 `login to server success`。
- 手机蜂窝网络访问 `https://域名/` 正常、无证书警告；或 IP 模式访问 `http://公网IP:9002/` 正常（接受明文 HTTP 的风险）。
- 用真实账号提交一张带附件的测试工单，管理员后台能看到并下载该附件。
