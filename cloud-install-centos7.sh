#!/usr/bin/env bash
#
# ticket-gateway / cloud-install-centos7.sh
#
# CentOS/RHEL 7 云服务器端一键安装：frps 加密反向隧道入口 + Caddy HTTPS 反向代理。
#
# 为什么用 Caddy 而不是 Nginx+Certbot：
#   CentOS 7 已停止维护（2024-06），yum 仓库多数已失效；Caddy 是单个静态二进制，
#   自带 Let's Encrypt/ZeroSSL 自动签发与续期，不需要 certbot、不需要 EPEL。
#   本脚本默认不执行 yum；只有基础命令缺失时才尝试 yum，并给出 vault 修复提示。
#
# 安装后会生成 /root/ticket-gateway-bundle/offline-bundle.tar.gz，
# 把它拷到离线服务器运行里边的 offline-install.sh。
#
# 版本：1.0.1（CentOS 7 专用）

set -Eeuo pipefail
export LC_ALL=C
umask 077

readonly FRP_VERSION="0.73.0"
readonly CADDY_VERSION="2.11.9"
readonly FRP_BASE_URL="${FRP_BASE_URL:-https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}}"
readonly CADDY_BASE_URL="${CADDY_BASE_URL:-https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}}"

# SHA-256 与 GitHub Release API 返回的资产 digest 一致（2026-12-31 下载实测）。
readonly SHA256_FRP_AMD64="9fdf16309634dcee8ef9158de71384a923b7d0ddaa9a20bce86bcbab4d79a32e"
readonly SHA256_FRP_ARM64="c90ec4f6d315ec016f238b30057bf1040346b3d6105ac1e09e4ac350a9cd2efa"
readonly SHA256_CADDY_AMD64="5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb"
readonly SHA256_CADDY_ARM64="5e377cff994fc9362a6fcf695c53f226cfca3a3ef85bd3a3687cf252d6310165"
# SHA-512 与官方 caddy_2.11.9_checksums.txt 一致（2026-12-31 下载实测）。
readonly SHA512_CADDY_AMD64="0e85544340290a16ce4bfb76fe7d65e9de1bf3a6e67f5ccfff30b30d27ea4c73e078077b7bf3e58ae60b6b12e44327705287059c775bca5782e8ee85ea7edd75"
readonly SHA512_CADDY_ARM64="9e5e76d7888542924de2c25353ae87c5f77e2a22c5b1198633cae13688922282e05383d142599205c88d8d80eee5e967d291214d7abce4835329a191b20dd6e0"

readonly FRPS_CONFIG="/etc/ticket-gateway/frps.toml"
readonly FRPS_UNIT="/etc/systemd/system/ticket-frps.service"
readonly CADDY_CONFIG="/etc/ticket-gateway/Caddyfile"
readonly CADDY_UNIT="/etc/systemd/system/ticket-caddy.service"
readonly STATE_DIR="/root/ticket-gateway-bundle"
readonly BUNDLE_NAME="offline-bundle.tar.gz"

DOMAIN=""
EMAIL=""
ALLOW_CIDR=""
MAX_BODY_MB="20"
FRP_CACHE_DIR=""
CADDY_CACHE_DIR=""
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
用法（在 CentOS/RHEL 7 云服务器上以 root 执行）：

  sudo bash cloud-install-centos7.sh \
    --domain tickets.example.com --email admin@example.com \
    --allow-cidr 203.0.113.10/32

必填：
  --domain 域名           已设置 A 记录指向本云服务器的公网 IP（不要套 CDN 代理）
  --email  邮箱           证书自动签发的 ACME 账户邮箱

可选：
  --allow-cidr CIDR       离线服务器的公网出口 IP/CIDR；本机 firewalld 启用时
                          会用它限制 7000 端口来源。
  --max-body-mb N         工单附件上限，默认 20（允许 1-1024）
  --frp-cache DIR         预下载的 frp 0.73.0 linux amd64/arm64 tar.gz 所在目录
  --caddy-cache DIR       预下载的 caddy 2.11.9 linux amd64/arm64 tar.gz 所在目录
  -h, --help              显示本帮助

前置条件：
  1. 域名 A 记录已指向此云服务器公网 IP，DNS 已生效。
  2. 云安全组允许公网访问 TCP 80、443；TCP 7000 仅对离线服务器出口 IP 开放。
  3. 本机有 curl、tar、openssl、sha256sum、sha512sum、ss、systemctl。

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
      --caddy-cache)
        need_value "$1" "$#"; CADDY_CACHE_DIR="$2"; shift 2 ;;
      --caddy-cache=*)
        CADDY_CACHE_DIR="${1#*=}"; shift ;;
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
    read -r -p "ACME 邮箱: " EMAIL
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
  if [[ -n "$CADDY_CACHE_DIR" ]]; then
    [[ -d "$CADDY_CACHE_DIR" ]] || die "--caddy-cache 目录不存在：$CADDY_CACHE_DIR"
    CADDY_CACHE_DIR="$(cd -- "$CADDY_CACHE_DIR" && pwd)"
  fi
}

check_environment() {
  [[ "$(id -u)" -eq 0 ]] || die "请以 root 执行（sudo bash $0 ...）"
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  case " ${ID:-} ${ID_LIKE:-} " in
    *centos*|*rhel*|*fedora*|*rocky*|*almalinux*|*ol*) ;;
    *) die "本脚本适用于 CentOS/RHEL 7 系；当前系统：${PRETTY_NAME:-未知}。Debian/Ubuntu 请用 cloud-install.sh" ;;
  esac
  command -v systemctl >/dev/null 2>&1 || die "找不到 systemctl"
  [[ -d /run/systemd/system ]] || die "systemd 未运行，无法配置常驻服务"

  case "$(uname -m)" in
    x86_64|amd64)   ARCH="amd64" ;;
    aarch64|arm64)  ARCH="arm64" ;;
    *) die "仅支持 x86_64/amd64 和 aarch64/arm64，当前：$(uname -m)" ;;
  esac

  local missing=()
  local cmd
  for cmd in curl tar openssl sha256sum sha512sum ss getent awk grep; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if (( ${#missing[@]} > 0 )); then
    warn "缺少命令：${missing[*]}，尝试 yum 安装..."
    if ! yum install -y "${missing[@]}"; then
      cat >&2 <<EOF

yum 安装失败。CentOS 7 已停止维护，官方 yum 源已下线。
请把 /etc/yum.repos.d 中的 baseurl 换成腾讯云维护的 vault 源后重试，例如：
  https://mirrors.cloud.tencent.com/centos-vault/7.9.2009/os/x86_64/
或手动安装缺失命令：${missing[*]}
EOF
      exit 1
    fi
  fi

  [[ ! -e "$FRPS_CONFIG" ]] || die "检测到已有 $FRPS_CONFIG，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$CADDY_CONFIG" ]] || die "检测到已有 $CADDY_CONFIG，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$STATE_DIR" ]] || die "检测到已有 $STATE_DIR，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$FRPS_UNIT" && ! -e "$CADDY_UNIT" ]] \
    || die "检测到已有 ticket-gateway 服务单元，为避免覆盖已停止；这是首次安装脚本"

  if ss -ltn 2>/dev/null | tail -n +2 | awk '{print $4}' | grep -E ':(80|443|7000|7100)$' >/dev/null; then
    die "TCP 80/443/7000/7100 中有端口已被占用，请先确认并释放"
  fi
}

# 兼容 CentOS 7 自带的 curl 7.29（不支持 --retry-all-errors），用循环重试。
fetch_file() {
  local url="$1" out="$2"
  local attempt=1
  while (( attempt <= 5 )); do
    if curl -fL --silent --show-error --connect-timeout 20 --max-time 300 \
        -o "$out" "$url"; then
      return 0
    fi
    warn "下载失败（第 $attempt/5 次）：$url"
    rm -f -- "$out"
    attempt=$((attempt + 1))
    sleep 4
  done
  die "下载重试全部失败：$url（可用 --frp-cache / --caddy-cache 提供预下载文件）"
}

fetch_release_arch() {
  local kind="$1" arch="$2" sha256="$3"
  local name extract_dir source_url source_file

  case "$kind" in
    frp)
      name="frp_${FRP_VERSION}_linux_${arch}.tar.gz"
      source_url="${FRP_BASE_URL}/${name}"
      extract_dir="$WORK_DIR/frp-${arch}"
      mkdir -p "$extract_dir"
      ;;
    caddy)
      name="caddy_${CADDY_VERSION}_linux_${arch}.tar.gz"
      source_url="${CADDY_BASE_URL}/${name}"
      extract_dir="$WORK_DIR/caddy-${arch}"
      mkdir -p "$extract_dir"
      ;;
    *) die "内部错误：未知 kind $kind" ;;
  esac

  local cache_root=""
  case "$kind" in
    frp)   cache_root="$FRP_CACHE_DIR" ;;
    caddy) cache_root="$CADDY_CACHE_DIR" ;;
  esac

  if [[ -n "$cache_root" ]]; then
    source_file="$cache_root/$name"
    [[ -f "$source_file" ]] || die "缓存目录缺少 $name：$cache_root"
    log "使用缓存压缩包：$source_file"
  else
    source_file="$WORK_DIR/$name"
    log "下载（$arch）：$source_url"
    fetch_file "$source_url" "$source_file"
  fi

  log "校验 $name 的 SHA-256..."
  printf '%s  %s\n' "$sha256" "$source_file" | sha256sum -c - >/dev/null \
    || die "$name 的 SHA-256 不匹配，拒绝安装"

  case "$kind" in
    frp)
      tar -xzf "$source_file" -C "$extract_dir" --strip-components=1
      [[ -x "$extract_dir/frps" && -x "$extract_dir/frpc" ]] \
        || die "压缩包内容不符合预期：$name"
      ;;
    caddy)
      tar -xzf "$source_file" -C "$extract_dir"
      [[ -x "$extract_dir/caddy" ]] || die "压缩包内容不符合预期：$name"
      ;;
  esac
}

verify_caddy_sha512() {
  local arch="$1" expected="$2"
  local file="$WORK_DIR/caddy_${CADDY_VERSION}_linux_${arch}.tar.gz"
  [[ -f "$file" ]] || return 0   # 使用缓存时主流程已做 SHA-256 校验
  printf '%s  %s\n' "$expected" "$file" | sha512sum -c - >/dev/null \
    || die "caddy ${arch} 的 SHA-512 不匹配，拒绝安装"
}

prepare_binaries() {
  WORK_DIR="$(mktemp -d)"
  log "准备 frp ${FRP_VERSION} 和 Caddy ${CADDY_VERSION}（云服务器用 ${ARCH}，离线包同时内置 amd64/arm64 客户端）..."
  fetch_release_arch frp amd64 "$SHA256_FRP_AMD64"
  fetch_release_arch frp arm64 "$SHA256_FRP_ARM64"
  fetch_release_arch caddy amd64 "$SHA256_CADDY_AMD64"
  fetch_release_arch caddy arm64 "$SHA256_CADDY_ARM64"
  # 非缓存路径下追加官方 SHA-512 交叉校验。
  verify_caddy_sha512 amd64 "$SHA512_CADDY_AMD64"
  verify_caddy_sha512 arm64 "$SHA512_CADDY_ARM64"

  install -m 0755 "$WORK_DIR/frp-$ARCH/frps" /usr/local/bin/ticket-frps
  install -m 0755 "$WORK_DIR/caddy-$ARCH/caddy" /usr/local/bin/ticket-caddy
  [[ "$(/usr/local/bin/ticket-frps --version 2>/dev/null)" == "$FRP_VERSION" ]] \
    || die "frps 版本校验失败"
  /usr/local/bin/ticket-caddy version | grep -q "$CADDY_VERSION" \
    || die "caddy 版本校验失败"
}

ensure_service_account() {
  if ! getent group ticketgw >/dev/null 2>&1; then
    groupadd --system ticketgw
  fi
  if ! id -u ticketgw >/dev/null 2>&1; then
    useradd --system --gid ticketgw --home-dir /var/lib/ticket-gateway \
      --no-create-home --shell /sbin/nologin ticketgw
  fi
  TGW_GROUP="$(id -gn ticketgw)"
  install -d -m 0750 -g "$TGW_GROUP" /var/lib/ticket-gateway
  install -d -m 0750 -g "$TGW_GROUP" /var/lib/ticket-gateway/.local/share
  install -d -m 0750 -g "$TGW_GROUP" /var/lib/ticket-gateway/.config
}

write_frps_config() {
  local token="$1"
  install -d -m 0750 -g "$TGW_GROUP" /etc/ticket-gateway
  cat > "$FRPS_CONFIG" <<EOF
# Managed by ticket-gateway cloud-install-centos7.sh (version 1.0.1)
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
  # 指令集合兼容 CentOS 7 的 systemd 219。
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
ProtectSystem=full
ProtectHome=true
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$FRPS_UNIT"
}

write_caddy_config() {
  cat > "$CADDY_CONFIG" <<EOF
# Managed by ticket-gateway cloud-install-centos7.sh (version 1.0.1)
{
    email $EMAIL
}

$DOMAIN {
    request_body {
        max_size ${MAX_BODY_MB}MB
    }

    encode zstd gzip

    reverse_proxy 127.0.0.1:7100 {
        transport http {
            dial_timeout 10s
            response_header_timeout 300s
        }
        flush_interval -1
    }
}
EOF
  chown root:"$TGW_GROUP" "$CADDY_CONFIG"
  chmod 0640 "$CADDY_CONFIG"
  /usr/local/bin/ticket-caddy validate --config "$CADDY_CONFIG" --adapter caddyfile \
    || die "Caddyfile 校验失败，拒绝安装"
}

write_caddy_unit() {
  cat > "$CADDY_UNIT" <<EOF
[Unit]
Description=ticket-gateway Caddy HTTPS gateway
Documentation=https://caddyserver.com/docs/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ticketgw
Group=$TGW_GROUP
Environment=HOME=/var/lib/ticket-gateway
Environment=XDG_DATA_HOME=/var/lib/ticket-gateway/.local/share
Environment=XDG_CONFIG_HOME=/var/lib/ticket-gateway/.config
ExecStartPre=/usr/local/bin/ticket-caddy validate --config $CADDY_CONFIG --adapter caddyfile
ExecStart=/usr/local/bin/ticket-caddy run --config $CADDY_CONFIG --adapter caddyfile
ExecReload=/usr/local/bin/ticket-caddy reload --config $CADDY_CONFIG --adapter caddyfile --force
Restart=always
RestartSec=5
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=full
ProtectHome=true
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$CADDY_UNIT"
}

start_services() {
  log "启用 frps 和 Caddy..."
  systemctl daemon-reload
  systemctl enable --now ticket-frps
  systemctl enable --now ticket-caddy
  sleep 2
  systemctl is-active --quiet ticket-frps || {
    journalctl -u ticket-frps -n 50 --no-pager >&2 || true
    die "ticket-frps 未能正常运行"
  }
  systemctl is-active --quiet ticket-caddy || {
    journalctl -u ticket-caddy -n 60 --no-pager >&2 || true
    die "ticket-caddy 未能正常运行（常见原因：80/443 被占用、DNS 未生效导致 ACME 失败）"
  }
}

build_offline_bundle() {
  local token="$1"
  local stage="$WORK_DIR/bundle/ticket-gateway-offline"

  [[ -f "$SCRIPT_DIR/offline-install.sh" ]] \
    || die "安装包不完整：cloud-install-centos7.sh 同目录缺少 offline-install.sh"
  mkdir -p "$stage"
  install -m 0600 "$SCRIPT_DIR/offline-install.sh" "$stage/offline-install.sh"
  install -m 0755 "$WORK_DIR/frp-amd64/frpc" "$stage/frpc-linux-amd64"
  install -m 0755 "$WORK_DIR/frp-arm64/frpc" "$stage/frpc-linux-arm64"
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
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    log "检测到 firewalld 正在运行，补充放行规则..."
    firewall-cmd --permanent --add-service=http >/dev/null
    firewall-cmd --permanent --add-service=https >/dev/null
    if [[ -n "$ALLOW_CIDR" ]]; then
      firewall-cmd --permanent --add-rich-rule="rule family=\"ipv4\" source address=\"$ALLOW_CIDR\" port port=\"7000\" protocol=\"tcp\" accept" >/dev/null
      log "firewalld 已限制 7000 端口仅允许来源：$ALLOW_CIDR"
    else
      firewall-cmd --permanent --add-port=7000/tcp >/dev/null
      warn "firewalld 已放行 7000，但未指定 --allow-cidr；强烈建议限制为离线服务器出口 IP"
    fi
    firewall-cmd --reload >/dev/null
  else
    warn "未检测到运行中的 firewalld；请在云安全组放行 80、443，以及仅对离线出口 IP 放行 7000"
  fi
}

wait_for_certificate() {
  local checks=30
  log "等待 Caddy 完成 HTTPS 证书签发（最多 60 秒）..."
  while (( checks > 0 )); do
    if journalctl -u ticket-caddy -n 100 --no-pager 2>/dev/null \
        | grep -E 'certificate obtained successfully|certificate.*obtained' >/dev/null; then
      log "证书签发成功"
      return 0
    fi
    checks=$((checks - 1))
    sleep 2
  done
  warn "暂未在日志中确认证书签发完成；如果手机访问仍失败，请查看："
  warn "  journalctl -u ticket-caddy -n 80 --no-pager"
  warn "常见原因：域名 A 记录未生效、云安全组未放行 80/443、ICP 备案未完成。"
  return 0
}

print_success() {
  cat <<EOF

================ 云服务器端安装完成（CentOS 7 / Caddy）================

公网访问地址（待离线服务器接入后可用）:
  https://$DOMAIN

云端组件:
  ticket-frps.service   active  （监听 TCP 7000，代理出口 127.0.0.1:7100）
  ticket-caddy.service  active  （HTTPS 443 -> 127.0.0.1:7100，证书自动续期）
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
  systemctl disable --now ticket-frps ticket-caddy
  rm -f $FRPS_CONFIG $CADDY_CONFIG $FRPS_UNIT $CADDY_UNIT
  rm -f /usr/local/bin/ticket-frps /usr/local/bin/ticket-caddy
  systemctl daemon-reload
  rm -rf $STATE_DIR
  # 证书数据在 /var/lib/ticket-gateway/.local/share/caddy，随目录一起删除：
  rm -rf /var/lib/ticket-gateway
  # 删除 firewalld 放行规则（如已添加）：
  firewall-cmd --permanent --remove-service=http
  firewall-cmd --permanent --remove-service=https
  firewall-cmd --reload
========================================================
EOF
}

main() {
  parse_args "$@"
  prompt_missing
  validate_inputs
  check_environment
  prepare_binaries
  ensure_service_account
  local token
  token="$(openssl rand -hex 32)"
  [[ "$token" =~ ^[0-9a-f]{64}$ ]] || die "生成随机密钥失败"

  write_frps_config "$token"
  write_frps_unit
  write_caddy_config
  write_caddy_unit
  start_services
  build_offline_bundle "$token"
  configure_host_firewall
  wait_for_certificate
  print_success
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
