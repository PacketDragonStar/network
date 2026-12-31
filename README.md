# ticket-gateway 一键部署套件

版本：1.1.0  
测试记录：2026-12-31（详见同目录 `TEST-REPORT.md`）

这套脚本把低配云服务器作为**公网入口和加密反向隧道服务端**，离线服务器只主动向云服务器建立一条出站隧道。网站、数据库、工单和附件全部留在离线服务器，云端不保存业务数据。支持两种公网入口：有域名时自动 HTTPS（https://域名）；**没有域名**时 CentOS 7 脚本支持直接 **http://公网IP:9002**（明文 HTTP）。

```text
客户浏览器
  │ HTTPS 443
  ▼
云服务器：Nginx（证书、gzip、流式上传、真实客户端 IP）
  │ 仅本机 127.0.0.1:7100
ticket-frps（frps 0.73.0，TLS + 256 位随机 token）
  ▲
  │ 由离线服务器发起的一条加密反向隧道（TCP 7000）
ticket-frpc（frpc 0.73.0）
  │ 127.0.0.1:8080
离线服务器：现有网站 + 数据库 + 工单附件
```

## 无域名：直接用 IP + 9002（CentOS 7）

适用于 **CentOS/RHEL 7 系**、没有域名、客户用 `http://<云服务器公网IP>:9002` 访问。

1. **云安全组**只放行：TCP `9002`（来源公网）、TCP `7000`（来源**仅**离线服务器出口 IP）、SSH 按原规则。**不需要** 80/443，也不需要 DNS。
2. 在云服务器执行（若 `/root/ticket-gateway-v110` 已存在请先换一个新目录名）：

```bash
git clone --depth 1 --branch v1.1.0 \
  https://github.com/PacketDragonStar/network.git /root/ticket-gateway-v110
cd /root/ticket-gateway-v110
sudo bash install.sh \
  --ip-port 9002 \
  --public-ip <云服务器公网IP> \
  --allow-cidr <离线服务器出口公网IP>/32
```

`--public-ip` 必须填云服务器的**公网 IP**（不是 `ip addr` 里的内网 IP），脚本会拒绝 10.x/192.168.x 等内网地址。`--email`、`--domain` 都不需要。附件上限仍可用 `--max-body-mb` 指定，默认 20 MB。

3. 安装成功的标志是终端显示 `http://<公网IP>:9002`，且 `systemctl is-active ticket-frps ticket-caddy` 输出两行 `active`。云上会生成 `/root/ticket-gateway-bundle/offline-bundle.tar.gz`，离线服务器的安装步骤与下文“第二步”完全相同（离线脚本会自动识别为 `http://IP:9002` 并做公网自检）。
4. 用手机 4G/5G 打开 `http://<公网IP>:9002/`，完成登录、提交带附件工单的验收。

> **安全警告：IP + 9002 模式是明文 HTTP，没有可信 HTTPS 证书。** 客户的登录密码、Cookie、工单内容和附件会以明文经过公网，存在被截获的风险；仅建议用于低敏感数据或可信客户。隧道段（离线服务器 ↔ 云端 frp）仍然是 TLS 加密的，但浏览器 ↔ 云端这一段没有加密。绑定域名后改用 `--domain` 模式即可获得自动 HTTPS。

## 适用条件

**云服务器**

- Debian 或 Ubuntu：使用 `cloud-install.sh`（Nginx + Certbot），需 systemd 正常运行，能使用 `apt-get`。
- CentOS/RHEL 7 系（含 Rocky/AlmaLinux/RHEL 系）：使用 `cloud-install-centos7.sh`（frps + Caddy 静态二进制，证书自动签发）。脚本默认**不执行 yum**，因此不受 CentOS 7 官方源下线影响；只有 curl/tar 等基础命令缺失时才尝试 yum，并给出 vault 修复提示。
- CPU 架构为 `x86_64/amd64` 或 `aarch64/arm64`。
- 能访问 GitHub 下载 frp 0.73.0 和 Caddy 2.11.9（若访问困难，见 `--frp-cache` / `--caddy-cache`）。
- 有 root 权限和云安全组管理权限。
- 有域名时：域名已添加 **A 记录指向云服务器公网 IP**；申请证书前不要套 CDN 代理。没有域名：仅 CentOS 7 脚本支持 `--ip-port 9002 --public-ip <公网IP>` 的明文 HTTP 模式（见上一节）。
- 中国大陆节点的域名通过 80/443 对外提供网站，通常需要先完成 ICP 备案，否则云厂商会拦截。境外节点要自行评估跨境时延和数据合规。

**离线服务器**

- 带 systemd 的 Linux，`x86_64/amd64` 或 `aarch64/arm64`，有 root 权限。
- 网站已运行，并且能通过本机 HTTP 访问，例如 `http://127.0.0.1:8080`。
- 允许主动出站访问云服务器公网 IP 的 TCP 7000。**不需要公网 IP，不需要开放任何入站端口。**
- 离线安装包自带 frpc 二进制，离线服务器无需 `apt`，也无需访问 GitHub。唯一需要的外网链路是到云服务器的隧道连接。
- 本文假设离线网站回源协议是 HTTP。如果站点只提供 HTTPS，不要直接运行，需先调整回源方案。

**当前不支持**：openEuler、非 systemd 系统、Windows 离线服务器、32 位 ARM。若你的环境不属于上述范围，应先把 OS/架构信息给我再改脚本。

## 上线前准备（有域名 HTTPS 模式；无域名请跳过 DNS 和 80/443）

1. 添加 DNS：`tickets.example.com` 的 A 记录指向云服务器公网 IP，等待生效。
2. 云安全组入站规则：

| 端口 | 来源 | 用途 |
|---|---|---|
| TCP 80 | 公网 | Let's Encrypt 验证及跳转 HTTPS |
| TCP 443 | 公网 | 客户访问网站 |
| TCP 7000 | **仅离线服务器公网出口 IP** | frps 隧道入口 |
| TCP 22 | 仅管理 IP | SSH，按你原有规则 |

记下离线服务器的公网出口 IP（是其访问互联网时的出口 IP，不是它的内网 IP），后面传给 `--allow-cidr`。如果出口 IP 不固定，应尽量给出口配置固定 NAT IP，否则 7000 无法做严格的来源限制。

3. 在离线服务器确认网站可访问。下面将 `8080` 替换成实际端口：

```bash
ss -ltnp | grep ':8080'
curl -I http://127.0.0.1:8080/
```

能返回 HTTP 状态码即可。若网站只监听某个内网网卡地址，记下该地址，安装时使用 `--local-host`。

4. 在云服务器确认 80/443/7000 没有其他服务占用，并确认域名的 DNS 已指向云服务器。

## 第一步：云服务器安装

**推荐入口是 `install.sh`**：它自动识别系统——Debian/Ubuntu 转到 `cloud-install.sh`（Nginx + Certbot），CentOS/RHEL 7 系转到 `cloud-install-centos7.sh`（frps + Caddy），两个平台的命令完全相同。

> **如果你看到过这个报错：`本脚本仅支持 Debian/Ubuntu；当前系统：CentOS Linux 7 (Core)`**  
> 原因是运行了 Debian 版的 `cloud-install.sh`，或者本地还是旧版本（没有 CentOS 7 脚本）。先更新到 v1.1.0（见下方命令），然后统一使用 `install.sh` 即可。仓库解开后所有文件都在 `/root/ticket-gateway/` 下，**没有** `ticket-gateway-kit` 子目录。

登录云服务器后执行：

```bash
git clone --depth 1 --branch v1.1.0 \
  https://github.com/PacketDragonStar/network.git /root/ticket-gateway
cd /root/ticket-gateway
sudo bash install.sh \
  --domain tickets.example.com \
  --email admin@example.com \
  --allow-cidr 203.0.113.10/32
```

差异说明：

- HTTPS 网关是 Caddy（不是 Nginx），证书由 Caddy 自动向 Let's Encrypt/ZeroSSL 申请并续期，**不需要 certbot**；失败排障用 `journalctl -u ticket-caddy -n 80 --no-pager`。
- 本机防火墙用 firewalld 放行 http/https，并用 rich rule 把 7000 限制到 `--allow-cidr`。
- 预下载缓存参数多了 `--caddy-cache`（目录里放 `caddy_2.11.9_linux_amd64.tar.gz` 和 `caddy_2.11.9_linux_arm64.tar.gz`），与 `--frp-cache` 用法相同。
- systemd 服务是 `ticket-frps` 和 `ticket-caddy` 两个；`systemctl is-active ticket-frps ticket-caddy` 应输出两行 `active`。

如果云服务器没有安装 git，也可以直接下载仓库的版本归档（约 50 KB）：

```bash
mkdir -p /root/ticket-gateway
curl -fL \
  https://github.com/PacketDragonStar/network/archive/refs/tags/v1.1.0.tar.gz \
  -o /tmp/ticket-gateway-v1.1.0.tar.gz
tar xzf /tmp/ticket-gateway-v1.1.0.tar.gz \
  --strip-components=1 -C /root/ticket-gateway
cd /root/ticket-gateway
sudo bash install.sh \
  --domain tickets.example.com \
  --email admin@example.com \
  --allow-cidr 203.0.113.10/32
```

如果无法在线获取，可手动上传套件目录后同样执行 `sudo bash install.sh ...`。

### CentOS 7 与 Debian/Ubuntu 的差异

以下差异说明按平台分开；其余流程（参数、离线包、离线安装、验收）完全一致。套件文件校验值在仓库根目录的 `SHA256SUMS.txt` 中。无论哪种平台，云服务器都须能访问 GitHub Releases 下载 frp 0.73.0（或按后文用 `--frp-cache` 提供预下载包）。

**CentOS/RHEL 7 系（cloud-install-centos7.sh）**

- HTTPS 网关是 Caddy（不是 Nginx），证书由 Caddy 自动向 Let's Encrypt/ZeroSSL 申请并续期，**不需要 certbot**；失败排障用 `journalctl -u ticket-caddy -n 80 --no-pager`。
- 本机防火墙用 firewalld 放行 http/https，并用 rich rule 把 7000 限制到 `--allow-cidr`。
- 预下载缓存参数多了 `--caddy-cache`（目录里放 `caddy_2.11.9_linux_amd64.tar.gz` 和 `caddy_2.11.9_linux_arm64.tar.gz`），与 `--frp-cache` 用法相同。
- systemd 服务是 `ticket-frps` 和 `ticket-caddy` 两个；`systemctl is-active ticket-frps ticket-caddy` 应输出两行 `active`。
- 脚本默认不执行 yum，不受 CentOS 7 官方源下线影响；只有 curl/tar 等基础命令缺失时才尝试 yum，失败会给出 vault 源修复提示。

参数说明：

- `--domain`：公网访问域名，必须已完成 A 记录。
- `--email`：Let's Encrypt 注册邮箱，也会用于证书到期提醒。
- `--allow-cidr`：离线服务器的公网出口 IP/网段。若本机启用了 UFW 或 firewalld，脚本会用此限制 7000；未启用时仍必须在云安全组手动限制。
- `--max-body-mb`：工单附件上限，默认 20 MB，可按需改成 1–1024 的整数。客户页面、应用自身的上传限制也要相应调整。

**Debian/Ubuntu（cloud-install.sh）会安装并配置：**

- `ticket-frps.service`：frps 0.73.0，仅接受 TLS 连接和随机 token，最多允许每个客户端绑定一个代理端口，只允许远端端口 7100，代理监听在 `127.0.0.1:7100`。
- `nginx` + `certbot`：Nginx 80 端口反向代理 `127.0.0.1:7100`，随后用 Let's Encrypt 申请证书、配置 443 和 HTTP→HTTPS 跳转。
- `ticket-frps` 使用独立系统账号 `ticketgw` 运行；配置文件权限为 `root:ticketgw 0640`，token 不打印到终端。
- 工单附件以流式方式穿过云端（`proxy_request_buffering off`），不会先把整个附件缓存在低配云磁盘上。
- 生成离线安装包 `/root/ticket-gateway-bundle/offline-bundle.tar.gz`，内含离线脚本、配置、amd64 和 arm64 两个 frpc 二进制。它同时适用于两种架构的离线机。

### 如果云服务器访问 GitHub 困难

脚本内置了 5 次重试，但中国大陆访问 GitHub 仍可能不稳定。可以先在能访问的网络下载下面两个文件，上传到云服务器的 `/root/frp-cache/`：

```text
frp_0.73.0_linux_amd64.tar.gz
frp_0.73.0_linux_arm64.tar.gz
```

官方下载链接、实际测试状态和 SHA-256 见 `TEST-REPORT.md`。然后执行安装时加上：

```bash
sudo bash install.sh \
  --domain tickets.example.com \
  --email admin@example.com \
  --allow-cidr 203.0.113.10/32 \
  --frp-cache /root/frp-cache
```

脚本仍会逐个做 SHA-256 校验；校验失败会拒绝安装。不要使用来历不明的 frp 二进制。

### 云服务器安装成功的标志

终端会打印：

```text
================ 云服务器端安装完成 ================
公网访问地址（待离线服务器接入后可用）:
  https://tickets.example.com
...
```

并且文件存在：

```bash
ls -lh /root/ticket-gateway-bundle/offline-bundle.tar.gz
sha256sum /root/ticket-gateway-bundle/offline-bundle.tar.gz
systemctl is-active ticket-frps nginx
systemctl list-timers certbot.timer --no-pager
```

`systemctl is-active ticket-frps nginx` 应输出两行 `active`。证书自动续期由 `certbot.timer` 负责。

CentOS 7 上对应为 `systemctl is-active ticket-frps ticket-caddy` 输出两行 `active`，证书续期内置于 `ticket-caddy`，无需 certbot.timer。

若证书申请失败：检查 DNS、80 端口的安全组/防火墙、ICP 备案，然后只需在云服务器重新执行：

```bash
certbot --nginx --non-interactive --agree-tos --redirect \
  --email admin@example.com --domains tickets.example.com
```

`offline-bundle.tar.gz` 内含隧道凭据，请按密码同等保管。

## 第二步：离线服务器安装

把云服务器上的 `/root/ticket-gateway-bundle/offline-bundle.tar.gz` 通过你能控制的运维通道传到离线服务器。例如从能同时访问两端的跳板机：

```bash
scp root@<云服务器公网IP>:/root/ticket-gateway-bundle/offline-bundle.tar.gz .
scp offline-bundle.tar.gz <运维账号>@<离线服务器>:/tmp/
```

如果云服务器禁止 root 直接 SSH，改用你的实际运维账号并加 `sudo`。也可以用 WinSCP/SFTP 等方式传输。

在离线服务器执行：

```bash
cd /tmp
tar xzf offline-bundle.tar.gz
cd ticket-gateway-offline
sudo bash offline-install.sh --site-port 8080
```

将 `8080` 替换成离线网站真实监听的 HTTP 端口。若网站只监听内网某个地址，例如 `192.168.1.20:8080`：

```bash
sudo bash offline-install.sh --site-port 8080 --local-host 192.168.1.20
```

离线脚本会：

1. 检测架构并校验包内 `frpc` 版本为 0.73.0。
2. 先用 HTTP 访问 `/`，确认离线网站可达；返回任何 HTTP 状态码都说明端口可连，但返回 5xx 时会提示先检查网站。
3. 安装 `/usr/local/bin/ticket-frpc`、`/etc/ticket-gateway/frpc.toml`、`ticket-frpc.service`。
4. 使用独立系统账号 `ticketgw` 启动服务，自动重连，绝不会执行 `apt` 或访问 GitHub。
5. 检查 systemd 状态和 frp 登录日志，并从离线机尝试访问公网 HTTPS 地址做自检。

### 离线服务器安装成功的标志

终端会打印 `================ 离线服务器端安装完成 ================`，且：

```bash
systemctl is-active ticket-frpc
journalctl -u ticket-frpc -n 30 --no-pager
```

日志中应能看到 `login to server success`。如果离线机到公网 443 被限制，脚本最后一项公网自检可能显示“无法完成”，但只要云侧安全组和离线出站 7000 正常，仍可以从手机访问；请以手机测试为准。

## 第三步：最终验收（必须做）

不要只看安装脚本 exit code。请用**手机 4G/5G 网络**（不要用服务器本身或公司 WiFi，避免内网 DNS/缓存影响判断）：

1. 打开 `https://tickets.example.com/`，确认浏览器地址栏是有效 HTTPS、无证书警告。
   （无域名 IP+9002 模式则改为打开 `http://<云服务器公网IP>:9002/`，并接受明文 HTTP 的风险。）
2. 登录客户账号，确认登录跳转、退出、找回密码链接仍停留在公网域名。
3. 新建一张工单，填写文字并上传附件，点击提交。
4. 确认页面提示提交成功；用管理员账号在后台看到这张工单和附件，附件能下载打开。
5. 再用另一台公网设备或手机蜂窝网络访问一次，确认不是本机缓存造成的假象。

云服务器上排障：

```bash
systemctl status ticket-frps nginx --no-pager
journalctl -u ticket-frps -n 80 --no-pager
curl -sS -o /dev/null -w 'HTTPS HTTP=%{http_code}\n' https://tickets.example.com/
```

离线服务器上排障：

```bash
systemctl status ticket-frpc --no-pager
journalctl -u ticket-frpc -n 80 --no-pager
curl -v http://127.0.0.1:8080/
```

常见现象：

| 现象 | 优先检查 |
|---|---|
| `502 Bad Gateway` | 离线 `ticket-frpc` 未运行、离线网站未运行、云安全组未放行离线出口到 TCP 7000，或 `--site-port` 填错 |
| 证书申请失败 | 域名 A 记录未生效/被 CDN 代理、云安全组 80 未放行、ICP 备案未完成 |
| 登录后跳到内网 IP | 网站配置里写死了 `APP_URL`、`base_url`、`trusted_hosts`、密码重置域名等，改成公网域名 |
| 上传返回 413 | 调大 `--max-body-mb`（首次安装时指定），并同步检查应用/框架自身的上传上限以及离线 Nginx（若有） |
| 上传大文件超时 | 当前所有代理超时为 300 秒；超大附件需要同时调整云 Nginx、离线 Nginx/应用和 frp 的超时 |
| 所有客户 IP 都相同 | 离线应用未正确信任反向代理头；Nginx 会把 `X-Real-IP` 和 `X-Forwarded-For` 设为真实客户端 IP |
| 安装脚本提示已存在配置 | 这是首次安装脚本，不会覆盖已有配置。先看终端是否已有成功/失败步骤，不要直接删除生产配置 |

## 上线后必须处理的应用配置

隧道只解决网络链路；现有工单网站还需确认以下几点：

1. **对外地址**：把站点 URL、`base_url`、可信 Host、密码重置链接、邮件里的链接改成 `https://tickets.example.com`。否则页面能打开，但登录后或提交后可能跳回内网地址。
2. **反向代理信任**：应用应信任来自本机 `127.0.0.1` 的代理头，读取 `X-Forwarded-Proto=https`，否则可能把 HTTPS 页面里的资源生成成 `http://` 造成混合内容，或登录 Cookie 的 Secure 属性不生效。
3. **会话/Cookie**：使用公网域名，不要只对旧内网域名有效；若站点使用 SameSite/跨域 Cookie，确认新域名下正常。
4. **WebSocket/SSE**：本套 Nginx 配置已转发 Upgrade 和 Connection；若应用还有单独的长连接端口，不在本套件范围内。
5. **工单附件**：配置应用自身的上传大小、允许类型、杀毒/隔离、随机文件名和权限；附件必须在离线服务器持久化并纳入备份。
6. **防滥用**：工单页面现在是公网入口，应启用验证码、账号限流、单 IP 频率限制或 WAF，避免被机器人灌工单和塞满附件。本套件只做基础 HTTPS/隧道，不替代 WAF 和应用鉴权。

## 性能说明

- 主要瓶颈是**云服务器的公网出带宽/流量包**，不是隧道数量。50–60 个客户共用一条隧道。
- 可在云 Nginx 配置中已开启 gzip；静态资源可进一步放 CDN/对象存储（动态页面和登录后的工单数据不要做全站缓存）。
- 附件是流式经过云端，但流量仍计入云出口；按“平均附件大小 × 同时上传数”估算需要多少 Mbps。
- 若云服务器出口只有 1 Mbps，理论下载约 125 KB/s，60 人同时打开大页面一定慢；这种情况应先提升云带宽或把静态资源前置到 CDN，而不是换 frp 软件。

## 安全与保管

- 云上只对公网开放 80/443；TCP 7000 只允许离线服务器出口 IP。不要关闭 SSH 前把自己锁在门外。
- 不要把 7000 改成公网任意来源可访问却不设限制；脚本虽启用了 TLS 和 256 位随机 token，仍应做来源白名单。
- `offline-bundle.tar.gz`、`ticket-frps.toml`、`frpc.toml` 均包含隧道密钥，不能发到公开群或提交到代码仓库。
- 验收成功后，删除本地和云端的安装包副本：

```bash
sudo shred -u /root/ticket-gateway-bundle/offline-bundle.tar.gz
# 离线服务器上：cd 到上一级目录后
shred -u offline-bundle.tar.gz
```

  删除后若还要重新安装，需要重新下载套件并从云服务器的 `/etc/ticket-gateway/frps.toml` 读取原 token（或重新生成 token 并同步两端），不要丢失两端配置。
- 只安装本套件，**不要**把离线服务器的 SSH、RDP、数据库端口加入隧道。云端 `allowPorts` 只允许 7100。
- frp 配置已设置 TLS 强制、随机 token、专用无登录 shell 账号和 systemd 沙箱；运行 `systemctl status ticket-frps ticket-frpc` 可检查状态。

## 回滚

仅在确实要完全卸载本套件时执行。

**云服务器：**

Debian/Ubuntu（Nginx 路径）：

```bash
sudo systemctl disable --now ticket-frps
sudo rm -f /etc/nginx/conf.d/ticket-gateway.conf
sudo rm -f /etc/ticket-gateway/frps.toml
sudo rm -f /etc/systemd/system/ticket-frps.service
sudo rm -f /usr/local/bin/ticket-frps
sudo systemctl daemon-reload
sudo nginx -t && sudo systemctl reload nginx
sudo rm -rf /root/ticket-gateway-bundle
# 确认没有其他站点使用该证书后，才删除证书：
# sudo certbot delete --cert-name tickets.example.com
# 如果 Nginx 是本套件首次安装且没有别的站点，可再执行：sudo systemctl disable --now nginx
```

CentOS/RHEL 7 系（Caddy 路径）：

```bash
sudo systemctl disable --now ticket-frps ticket-caddy
sudo rm -f /etc/ticket-gateway/frps.toml /etc/ticket-gateway/Caddyfile
sudo rm -f /etc/systemd/system/ticket-frps.service /etc/systemd/system/ticket-caddy.service
sudo rm -f /usr/local/bin/ticket-frps /usr/local/bin/ticket-caddy
sudo systemctl daemon-reload
sudo rm -rf /root/ticket-gateway-bundle /var/lib/ticket-gateway
# 删除 firewalld 放行规则（如已添加）：
sudo firewall-cmd --permanent --remove-service=http
sudo firewall-cmd --permanent --remove-service=https
sudo firewall-cmd --reload
```

**离线服务器：**

```bash
sudo systemctl disable --now ticket-frpc
sudo rm -f /etc/systemd/system/ticket-frpc.service
sudo rm -f /usr/local/bin/ticket-frpc
sudo rm -f /etc/ticket-gateway/frpc.toml
sudo systemctl daemon-reload
sudo rm -rf /etc/ticket-gateway
```

以上回滚不会删除你的网站、数据库、工单或附件。

## 文件说明

| 文件 | 用途 |
|---|---|
| `install.sh` | 云服务器安装入口，自动识别系统并分发到对应安装器 |
| `cloud-install.sh` | 云服务器一键安装，需 root、systemd、apt；生成离线包 |
| `cloud-install-centos7.sh` | CentOS/RHEL 7 系云服务器一键安装（frps + Caddy，默认不用 yum） |
| `offline-install.sh` | 离线服务器一键安装，使用包内 frpc；不需 apt/外网下载 |
| `OFFLINE-README.txt` | 随离线包分发的最简操作说明 |
| `TEST-REPORT.md` | 下载链接、文件哈希、端到端测试和未覆盖项 |

本套件不包含 frp/Caddy 二进制本体；云安装时从 GitHub 官方 Release 下载并校验 SHA-256（Caddy 另做官方 SHA-512 交叉校验），然后把校验过的 frpc 放进离线包。这样离线服务器不需要访问 GitHub。

测试边界、实际执行的命令结果见 `TEST-REPORT.md`。任何“一键脚本”都不能在未拿到你的服务器的情况下替你完成 DNS、安全组、ICP 备案和最终浏览器工单验收；这三步仍需按上面的步骤完成。
