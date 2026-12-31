#!/usr/bin/env bash
#
# ticket-gateway / cloud-install.sh
#
# 云服务器端一键安装：frps 加密反向隧道入口 + Nginx HTTPS 反向代理。
# 适用：带 systemd 的 Debian / Ubuntu（amd64 或 arm64），root 执行。
#
# 安装后会生成 /root/ticket-gateway-bundle/offline-bundle.tar.gz，
# 把它拷到离线服务器运行里边的 offline-install.sh。
#
# 版本：1.0.0

set -Eeuo pipefail
export LC_ALL=C
umask 077

readonly FRP_VERSION="0.73.0"
readonly FRP_BASE_URL="${FRP_BASE_URL:-https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}}"
readonly SHA256_LINUX_AMD64="9fdf16309634dcee8ef9158de71384a923b7d0ddaa9a20bce86bcbab4d79a32e"
readonly SHA256_LINUX_ARM64="c90ec4f6d315ec016f238b30057bf1040346b3d6105ac1e09e4ac350a9cd2efa"

readonly FRPS_CONFIG="/etc/ticket-gateway/frps.toml"
readonly FRPS_UNIT="/etc/systemd/system/ticket-frps.service"
readonly NGINX_CONFIG="/etc/nginx/conf.d/ticket-gateway.conf"
readonly STATE_DIR="/root/ticket-gateway-bundle"
readonly BUNDLE_NAME="offline-bundle.tar.gz"

DOMAIN=""
EMAIL=""
ALLOW_CIDR=""
MAX_BODY_MB="20"
FRP_CACHE_DIR=""
ARCH=""
WORK_DIR=""

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

log()  { printf '[ticket-gateway] %s\n' "$*"; }
warn() { printf '[ticket-gateway] 提示: %s\n' "$*" >&2; }
die()  { printf '[ticket-gateway] 错误: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf -- "$WORK_DIR"
  fi
}
trap cleanup EXIT
trap 'printf "[ticket-gateway] 第 %s 行执行失败（退出码 %s）: %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR

usage() {
  cat <<'EOF'
用法（在云服务器上以 root 执行）：

  sudo bash cloud-install.sh --domain tickets.example.com --email admin@example.com

必填：
  --domain 域名           已设置 A 记录指向本云服务器的公网 IP（不要套 CDN 代理）
  --email  邮箱           Let's Encrypt 注册/续期通知邮箱

可选：
  --allow-cidr CIDR       离线服务器的公网出口 IP/CIDR，例如 203.0.113.10/32。
                          如果本机启用了 UFW，会用它限制 7000 端口来源。
  --max-body-mb N         工单附件上限，默认 20（允许 1-1024）
  --frp-cache DIR         使用预先下载好的 frp 0.73.0 压缩包目录，不访问 GitHub。
                          目录中需有 linux_amd64 和 linux_arm64 两个 tar.gz。
  -h, --help              显示本帮助

前置条件：
  1. 域名 A 记录已指向此云服务器公网 IP，DNS 已生效。
  2. 云安全组允许公网访问 TCP 80、443；TCP 7000 仅建议对离线服务器出口 IP 开放。
  3. 本机是 Debian/Ubuntu、systemd 正常运行，并且可使用 apt 与 GitHub。

成功后：
  把 /root/ticket-gateway-bundle/offline-bundle.tar.gz 拷到离线服务器。
  该压缩包内含隧道凭据，请按密码同等保管。
EOF
}

need_value() {
  local opt="$1" count="$2"
  [[ "$count" -ge 2 ]] || die "选项 $opt 缺少参数"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)
        need_value "$1" "$#"; DOMAIN="$2"; shift 2 ;;
      --domain=*)
        DOMAIN="${1#*=}"; shift ;;
      --email)
        need_value "$1" "$#"; EMAIL="$2"; shift 2 ;;
      --email=*)
        EMAIL="${1#*=}"; shift ;;
      --allow-cidr)
        need_value "$1" "$#"; ALLOW_CIDR="$2"; shift 2 ;;
      --allow-cidr=*)
        ALLOW_CIDR="${1#*=}"; shift ;;
      --max-body-mb)
        need_value "$1" "$#"; MAX_BODY_MB="$2"; shift 2 ;;
      --max-body-mb=*)
        MAX_BODY_MB="${1#*=}"; shift ;;
      --frp-cache)
        need_value "$1" "$#"; FRP_CACHE_DIR="$2"; shift 2 ;;
      --frp-cache=*)
        FRP_CACHE_DIR="${1#*=}"; shift ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        die "未知参数：$1（使用 --help 查看用法）" ;;
    esac
  done
}

prompt_missing() {
  if [[ -z "$DOMAIN" ]]; then
    [[ -t 0 ]] || die "缺少 --domain；非交互执行请显式传入参数"
    read -r -p "公网域名（例如 tickets.example.com）: " DOMAIN
  fi
  if [[ -z "$EMAIL" ]]; then
    [[ -t 0 ]] || die "缺少 --email；非交互执行请显式传入参数"
    read -r -p "Let's Encrypt 邮箱: " EMAIL
  fi
}

validate_inputs() {
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
  DOMAIN="${DOMAIN%.}"
  [[ ${#DOMAIN} -le 253 ]] || die "域名过长"
  [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] \
    || die "域名格式不正确：$DOMAIN"
  [[ "$EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,63}$ ]] \
    || die "邮箱格式不正确：$EMAIL"
  [[ "$MAX_BODY_MB" =~ ^[1-9][0-9]*$ ]] || die "--max-body-mb 必须是 1-1024 的整数"
  (( MAX_BODY_MB >= 1 && MAX_BODY_MB <= 1024 )) || die "--max-body-mb 必须是 1-1024 的整数"
  if [[ -n "$ALLOW_CIDR" ]]; then
    [[ "$ALLOW_CIDR" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]] \
      || die "--allow-cidr 格式不正确：$ALLOW_CIDR"
  fi
  if [[ -n "$FRP_CACHE_DIR" ]]; then
    [[ -d "$FRP_CACHE_DIR" ]] || die "--frp-cache 目录不存在：$FRP_CACHE_DIR"
    FRP_CACHE_DIR="$(cd -- "$FRP_CACHE_DIR" && pwd)"
  fi
}

check_environment() {
  [[ "$(id -u)" -eq 0 ]] || die "请以 root 执行（sudo bash $0 ...）"
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release，本脚本仅支持 Debian/Ubuntu"
  # shellcheck disable=SC1091
  . /etc/os-release
  case " ${ID:-} ${ID_LIKE:-} " in
    *debian*|*ubuntu*) ;;
    *) die "本脚本仅支持 Debian/Ubuntu；当前系统：${PRETTY_NAME:-未知}" ;;
  esac
  command -v apt-get >/dev/null 2>&1 || die "找不到 apt-get"
  command -v systemctl >/dev/null 2>&1 || die "找不到 systemctl"
  [[ -d /run/systemd/system ]] || die "systemd 未运行，无法配置常驻服务"

  case "$(uname -m)" in
    x86_64|amd64)   ARCH="amd64" ;;
    aarch64|arm64)  ARCH="arm64" ;;
    *) die "仅支持 x86_64/amd64 和 aarch64/arm64，当前：$(uname -m)" ;;
  esac

  [[ ! -e "$FRPS_CONFIG" ]] || die "检测到已有 $FRPS_CONFIG，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$NGINX_CONFIG" ]] || die "检测到已有 $NGINX_CONFIG，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$STATE_DIR" ]] || die "检测到已有 $STATE_DIR，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$FRPS_UNIT" ]] || die "检测到已有 $FRPS_UNIT，为避免覆盖已停止"

  if command -v ss >/dev/null 2>&1; then
    if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -E ':(7000|7100)$' >/dev/null; then
      die "TCP 7000 或 7100 已被占用，请先确认并释放这两个端口"
    fi
  fi
}

install_packages() {
  log "安装系统依赖（apt）..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --no-install-recommends \
    ca-certificates curl openssl tar nginx certbot python3-certbot-nginx
}

fetch_release_arch() {
  local arch="$1"
  local expected="$2"
  local name="frp_${FRP_VERSION}_linux_${arch}"
  local archive="$WORK_DIR/${name}.tar.gz"
  local source=""
  local extract_dir="$WORK_DIR/${arch}"

  mkdir -p "$extract_dir"
  if [[ -n "$FRP_CACHE_DIR" ]]; then
    source="$FRP_CACHE_DIR/${name}.tar.gz"
    [[ -f "$source" ]] || die "缓存目录缺少 ${name}.tar.gz"
    log "使用缓存压缩包：$source"
  else
    source="$archive"
    log "下载 frp ${FRP_VERSION}（${arch}）：$FRP_BASE_URL/${name}.tar.gz"
    curl -fL --silent --show-error \
      --retry 5 --retry-all-errors --retry-delay 4 \
      --connect-timeout 20 --max-time 300 \
      -o "$archive" "${FRP_BASE_URL}/${name}.tar.gz" \
      || die "下载失败：${FRP_BASE_URL}/${name}.tar.gz（可改用 --frp-cache 提供预下载文件）"
  fi

  log "校验 ${name}.tar.gz 的 SHA-256..."
  printf '%s  %s\n' "$expected" "$source" | sha256sum -c - >/dev/null \
    || die "${name}.tar.gz 的 SHA-256 不匹配，拒绝安装"
  tar -xzf "$source" -C "$extract_dir" --strip-components=1
  [[ -x "$extract_dir/frps" && -x "$extract_dir/frpc" ]] \
    || die "压缩包内容不符合预期：$name"
}

prepare_binaries() {
  WORK_DIR="$(mktemp -d)"
  log "准备 frp ${FRP_VERSION}（云服务器用 ${ARCH}，离线包同时内置 amd64/arm64 客户端）..."
  fetch_release_arch amd64 "$SHA256_LINUX_AMD64"
  fetch_release_arch arm64 "$SHA256_LINUX_ARM64"
  install -m 0755 "$WORK_DIR/$ARCH/frps" /usr/local/bin/ticket-frps
  [[ "$(/usr/local/bin/ticket-frps --version 2>/dev/null)" == "$FRP_VERSION" ]] \
    || die "frps 版本校验失败"
}

ensure_service_account() {
  if ! getent group ticketgw >/dev/null 2>&1; then
    groupadd --system ticketgw
  fi
  if ! id -u ticketgw >/dev/null 2>&1; then
    useradd --system --gid ticketgw --home-dir /var/lib/ticket-gateway \
      --no-create-home --shell /usr/sbin/nologin ticketgw
  fi
  TGW_GROUP="$(id -gn ticketgw)"
}

write_frps_config() {
  local token="$1"
  install -d -m 0750 -g "$TGW_GROUP" /etc/ticket-gateway
  cat > "$FRPS_CONFIG" <<EOF
# Managed by ticket-gateway cloud-install.sh (version 1.0.0)
bindPort = 7000
proxyBindAddr = "127.0.0.1"
maxPortsPerClient = 1
allowPorts = [{ single = 7100 }]

auth.method = "token"
auth.token = "$token"

transport.tls.force = true
transport.maxPoolCount = 10
EOF
  chown root:"$TGW_GROUP" "$FRPS_CONFIG"
  chmod 0640 "$FRPS_CONFIG"
  /usr/local/bin/ticket-frps verify -c "$FRPS_CONFIG"
}

write_frps_unit() {
  cat > "$FRPS_UNIT" <<EOF
[Unit]
Description=ticket-gateway frps encrypted tunnel server
Documentation=https://github.com/fatedier/frp
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ticketgw
Group=$TGW_GROUP
ExecStartPre=/usr/local/bin/ticket-frps verify -c $FRPS_CONFIG
ExecStart=/usr/local/bin/ticket-frps -c $FRPS_CONFIG
Restart=always
RestartSec=5
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
CapabilityBoundingSet=
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$FRPS_UNIT"
}

write_nginx_config() {
  cat > "$NGINX_CONFIG" <<EOF
# Managed by ticket-gateway cloud-install.sh (version 1.0.0)
map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    server_name ${DOMAIN};

    server_tokens off;
    client_max_body_size ${MAX_BODY_MB}m;
    client_body_timeout 300s;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_min_length 1024;
    gzip_comp_level 5;
    gzip_types text/plain text/css text/xml application/xml application/json application/javascript application/rss+xml image/svg+xml;

    location / {
        proxy_pass http://127.0.0.1:7100;
        proxy_http_version 1.1;

        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$connection_upgrade;

        proxy_connect_timeout 10s;
        proxy_read_timeout    300s;
        proxy_send_timeout    300s;

        # 让工单附件直接流式传到离线服务器，不在低配云上落盘缓冲。
        proxy_request_buffering off;
    }
}
EOF
  if ! nginx -t; then
    rm -f -- "$NGINX_CONFIG"
    die "Nginx 配置检查失败，已移除新配置"
  fi
}

start_services() {
  log "启用 frps 和 Nginx..."
  systemctl daemon-reload
  systemctl enable --now ticket-frps
  systemctl enable --now nginx
  systemctl reload nginx
  sleep 1
  systemctl is-active --quiet ticket-frps || {
    journalctl -u ticket-frps -n 50 --no-pager >&2 || true
    die "ticket-frps 未能正常运行"
  }
  systemctl is-active --quiet nginx || die "Nginx 未能正常运行"
}

build_offline_bundle() {
  local token="$1"
  local stage="$WORK_DIR/bundle/ticket-gateway-offline"

  [[ -f "$SCRIPT_DIR/offline-install.sh" ]] \
    || die "安装包不完整：cloud-install.sh 同目录缺少 offline-install.sh"
  mkdir -p "$stage"
  install -m 0600 "$SCRIPT_DIR/offline-install.sh" "$stage/offline-install.sh"
  install -m 0755 "$WORK_DIR/amd64/frpc" "$stage/frpc-linux-amd64"
  install -m 0755 "$WORK_DIR/arm64/frpc" "$stage/frpc-linux-arm64"
  if [[ -f "$SCRIPT_DIR/OFFLINE-README.txt" ]]; then
    install -m 0600 "$SCRIPT_DIR/OFFLINE-README.txt" "$stage/README.txt"
  fi
  cat > "$stage/gateway-client.env" <<EOF
CLIENT_FRP_VERSION=$FRP_VERSION
CLIENT_DOMAIN=$DOMAIN
CLIENT_TUNNEL_PORT=7000
CLIENT_REMOTE_PORT=7100
CLIENT_TOKEN=$token
EOF
  chmod 0600 "$stage/gateway-client.env"

  mkdir -p "$WORK_DIR/bundle"
  tar -C "$WORK_DIR/bundle" -czf "$WORK_DIR/$BUNDLE_NAME" ticket-gateway-offline
  install -d -m 0700 "$STATE_DIR"
  install -m 0600 "$WORK_DIR/$BUNDLE_NAME" "$STATE_DIR/$BUNDLE_NAME"

  log "离线安装包已生成：$STATE_DIR/$BUNDLE_NAME"
  log "离线安装包 SHA-256：$(sha256sum "$STATE_DIR/$BUNDLE_NAME" | awk '{print $1}')"
}

configure_host_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
    log "检测到 UFW 已启用，补充放行规则..."
    ufw allow 80/tcp comment 'ticket-gateway http' >/dev/null
    ufw allow 443/tcp comment 'ticket-gateway https' >/dev/null
    if [[ -n "$ALLOW_CIDR" ]]; then
      ufw allow from "$ALLOW_CIDR" to any port 7000 proto tcp comment 'ticket-gateway frps' >/dev/null
      log "UFW 已限制 7000 端口仅允许来源：$ALLOW_CIDR"
    else
      ufw allow 7000/tcp comment 'ticket-gateway frps' >/dev/null
      warn "UFW 已放行 7000，但未指定 --allow-cidr；强烈建议限制为离线服务器出口 IP"
    fi
  else
    warn "未检测到已启用的 UFW；请在云安全组放行 80、443，以及仅对离线出口 IP 放行 7000"
  fi
  if [[ -n "$ALLOW_CIDR" ]]; then
    log "请在云安全组确认：TCP 7000 仅允许来源 $ALLOW_CIDR"
  fi
}

obtain_certificate() {
  log "通过 Let's Encrypt 申请/安装 HTTPS 证书：$DOMAIN"
  if ! certbot --nginx --non-interactive --agree-tos --redirect \
      --email "$EMAIL" --domains "$DOMAIN"; then
    cat >&2 <<EOF

[ticket-gateway] 证书申请/安装失败。云上 HTTP 反向代理已经配置好，但尚未启用 HTTPS。
请检查：
  1. 域名 $DOMAIN 的 A 记录是否已指向本云服务器公网 IP；
  2. 云安全组及本机防火墙是否允许公网 TCP 80 入站；
  3. 域名主体是否已完成内地云厂商要求的 ICP 备案。
修复后只需重新执行：
  certbot --nginx --non-interactive --agree-tos --redirect --email $EMAIL --domains $DOMAIN
EOF
    exit 1
  fi
  grep -Eq 'listen[[:space:]]+443[^;]*ssl' "$NGINX_CONFIG" \
    || die "certbot 执行成功，但未在 $NGINX_CONFIG 中发现 HTTPS server 配置"
  nginx -t
  systemctl reload nginx
  if systemctl list-unit-files certbot.timer 2>/dev/null | grep '^certbot.timer' >/dev/null; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 || warn "未能启用 certbot.timer，请检查证书自动续期"
    log "证书自动续期定时器：certbot.timer 已启用"
  else
    warn "未找到 certbot.timer，请确认证书续期机制（例如 cron）正常"
  fi
}

print_success() {
  cat <<EOF

================ 云服务器端安装完成 ================

公网访问地址（待离线服务器接入后可用）:
  https://$DOMAIN

云端组件:
  ticket-frps.service   active  （监听 TCP 7000，代理出口 127.0.0.1:7100）
  nginx.service         active  （HTTPS 443  ->  127.0.0.1:7100）
  工单附件上限          ${MAX_BODY_MB} MB

下一步，把以下文件从云服务器拷到你能够连接离线服务器的电脑：
  root@<云服务器公网 IP>:$STATE_DIR/$BUNDLE_NAME

然后在该离线服务器上执行：
  tar xzf $BUNDLE_NAME
  cd ticket-gateway-offline
  sudo bash offline-install.sh --site-port 8080
  # 把 8080 改成离线网站实际监听的 HTTP 端口

注意：
  * $BUNDLE_NAME 包含隧道密钥，按密码同等保管；安装成功后从云端和本地删除。
  * 云安全组必须允许公网访问 TCP 443/80，并允许离线服务器出口访问 TCP 7000。
  * 首次上线请用手机 4G/5G 网络验证：打开首页 -> 登录 -> 新建工单 ->
    上传附件 -> 提交 -> 管理后台能看到工单。

回滚命令（只在需要完全卸载本套件时执行）：
  systemctl disable --now ticket-frps
  rm -f $NGINX_CONFIG
  rm -f $FRPS_CONFIG $FRPS_UNIT /usr/local/bin/ticket-frps
  systemctl daemon-reload && nginx -t && systemctl reload nginx
  rm -rf $STATE_DIR
  # 证书如需删除：certbot delete --cert-name $DOMAIN
  # Nginx 如为本套件首次安装且没有其他站点，可再执行：systemctl disable --now nginx
====================================================
EOF
}

main() {
  parse_args "$@"
  prompt_missing
  validate_inputs
  check_environment

  install_packages
  prepare_binaries
  ensure_service_account
  local token
  token="$(openssl rand -hex 32)"
  [[ "$token" =~ ^[0-9a-f]{64}$ ]] || die "生成随机密钥失败"

  write_frps_config "$token"
  write_frps_unit
  write_nginx_config
  start_services
  build_offline_bundle "$token"
  configure_host_firewall
  obtain_certificate
  print_success
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
