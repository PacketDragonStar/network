#!/usr/bin/env bash
#
# ticket-gateway / offline-install.sh
#
# 离线（内网）服务器端一键安装：内置 frpc + systemd 常驻服务。
# 不需要 apt，不需要访问 GitHub；只需要能出站访问云服务器的 TCP 7000。
# 适用：带 systemd 的 Linux，amd64 或 arm64，root 执行。
#
# 用法：
#   sudo bash offline-install.sh --site-port 8080
#   sudo bash offline-install.sh --site-port 8080 --config /path/gateway-client.env
#
# 版本：1.1.0（支持域名 HTTPS 和 公网IP+端口 HTTP 两种云端入口）

set -Eeuo pipefail
export LC_ALL=C
umask 077

readonly FRP_VERSION="0.73.0"
readonly FRPC_BIN="/usr/local/bin/ticket-frpc"
readonly FRPC_CONFIG="/etc/ticket-gateway/frpc.toml"
readonly FRPC_UNIT="/etc/systemd/system/ticket-frpc.service"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/gateway-client.env"
SITE_PORT=""
LOCAL_HOST="127.0.0.1"
NO_WAIT=0
ARCH=""

log()  { printf '[ticket-gateway/offline] %s\n' "$*"; }
warn() { printf '[ticket-gateway/offline] 提示: %s\n' "$*" >&2; }
die()  { printf '[ticket-gateway/offline] 错误: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n "${TMP_CONFIG:-}" && -f "$TMP_CONFIG" ]]; then
    rm -f -- "$TMP_CONFIG"
  fi
}
trap cleanup EXIT
trap 'printf "[ticket-gateway/offline] 第 %s 行执行失败（退出码 %s）: %s\n" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR

usage() {
  cat <<'EOF'
用法（在离线服务器上以 root 执行）：

  sudo bash offline-install.sh --site-port 8080 [--config ./gateway-client.env]

必填：
  --site-port N       离线网站实际监听的 HTTP 端口（例如 8080）。
                      如果网站只监听某个内网 IP，请同时设置 --local-host。

可选：
  --config FILE       云端生成的 gateway-client.env 路径，默认在本脚本同目录
  --local-host HOST   本机网站可达的地址，默认 127.0.0.1（仅支持 IPv4/主机名）
  --no-wait           不等待公网自检，安装服务后立即返回
  -h, --help          显示本帮助

前置条件：
  * 本机 systemd 正在运行，使用 root 执行。
  * 网站已经运行，且本机可用 HTTP 访问，例如：
      curl -I http://127.0.0.1:8080/
  * 本机到云服务器的 TCP 7000 出站没有被拦截。

本脚本不修改防火墙，不安装 apt 包，不访问外网；它只使用离线安装包内的 frpc。
EOF
}

need_value() {
  local opt="$1" count="$2"
  [[ "$count" -ge 2 ]] || die "选项 $opt 缺少参数"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --site-port)
        need_value "$1" "$#"; SITE_PORT="$2"; shift 2 ;;
      --site-port=*)
        SITE_PORT="${1#*=}"; shift ;;
      --config)
        need_value "$1" "$#"; CONFIG_FILE="$2"; shift 2 ;;
      --config=*)
        CONFIG_FILE="${1#*=}"; shift ;;
      --local-host)
        need_value "$1" "$#"; LOCAL_HOST="$2"; shift 2 ;;
      --local-host=*)
        LOCAL_HOST="${1#*=}"; shift ;;
      --no-wait)
        NO_WAIT=1; shift ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        die "未知参数：$1（使用 --help 查看用法）" ;;
    esac
  done
}

check_environment() {
  [[ "$(id -u)" -eq 0 ]] || die "请以 root 执行（sudo bash $0 --site-port 8080）"
  command -v systemctl >/dev/null 2>&1 || die "找不到 systemctl"
  [[ -d /run/systemd/system ]] || die "systemd 未运行，无法配置常驻服务"
  [[ -r "$CONFIG_FILE" ]] || die "找不到配置文件：$CONFIG_FILE（请从云端拷贝完整离线包）"

  case "$(uname -m)" in
    x86_64|amd64)   ARCH="amd64" ;;
    aarch64|arm64)  ARCH="arm64" ;;
    *) die "仅支持 x86_64/amd64 和 aarch64/arm64，当前：$(uname -m)" ;;
  esac

  if [[ -z "$SITE_PORT" ]]; then
    [[ -t 0 ]] || die "缺少 --site-port；非交互执行请显式传入"
    read -r -p "离线网站监听的 HTTP 端口（例如 8080）: " SITE_PORT
  fi
  [[ "$SITE_PORT" =~ ^[1-9][0-9]*$ ]] || die "--site-port 必须是数字"
  (( SITE_PORT >= 1 && SITE_PORT <= 65535 )) || die "--site-port 必须在 1-65535 之间"
  [[ "$LOCAL_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
    || die "--local-host 仅支持 IPv4 或主机名（不支持 IPv6）"

  [[ ! -e "$FRPC_CONFIG" ]] || die "检测到已有 $FRPC_CONFIG，为避免覆盖已停止；这是首次安装脚本"
  [[ ! -e "$FRPC_UNIT" && ! -e "$FRPC_BIN" ]] \
    || die "检测到已有 ticket-frpc 组件，为避免覆盖已停止；这是首次安装脚本"
}

is_ipv4() {
  local ip="$1"
  local o1 o2 o3 o4 octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r o1 o2 o3 o4 <<< "$ip"
  for octet in "$o1" "$o2" "$o3" "$o4"; do
    (( 10#$octet <= 255 )) || return 1
  done
  return 0
}

access_url_from_config() {
  if [[ "$CLIENT_ACCESS_SCHEME" == "https" && "$CLIENT_ACCESS_PORT" == "443" ]]; then
    printf 'https://%s' "$CLIENT_DOMAIN"
  else
    printf '%s://%s:%s' "$CLIENT_ACCESS_SCHEME" "$CLIENT_DOMAIN" "$CLIENT_ACCESS_PORT"
  fi
}

load_config() {
  local key value
  CLIENT_FRP_VERSION=""
  CLIENT_DOMAIN=""
  CLIENT_TUNNEL_PORT=""
  CLIENT_REMOTE_PORT=""
  CLIENT_TOKEN=""
  CLIENT_ACCESS_SCHEME="https"
  CLIENT_ACCESS_PORT="443"

  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    value="${value%$'\r'}"
    case "$key" in
      ''|\#*) continue ;;
      CLIENT_FRP_VERSION)  CLIENT_FRP_VERSION="$value" ;;
      CLIENT_DOMAIN)       CLIENT_DOMAIN="$value" ;;
      CLIENT_TUNNEL_PORT)  CLIENT_TUNNEL_PORT="$value" ;;
      CLIENT_REMOTE_PORT)  CLIENT_REMOTE_PORT="$value" ;;
      CLIENT_TOKEN)        CLIENT_TOKEN="$value" ;;
      CLIENT_ACCESS_SCHEME) CLIENT_ACCESS_SCHEME="$value" ;;
      CLIENT_ACCESS_PORT)   CLIENT_ACCESS_PORT="$value" ;;
      *) die "配置文件包含未知字段：$key" ;;
    esac
  done < "$CONFIG_FILE"

  [[ "$CLIENT_FRP_VERSION" == "$FRP_VERSION" ]] \
    || die "离线包版本 ($CLIENT_FRP_VERSION) 与本脚本 ($FRP_VERSION) 不一致"
  if ! is_ipv4 "$CLIENT_DOMAIN"; then
    CLIENT_DOMAIN="$(printf '%s' "$CLIENT_DOMAIN" | tr '[:upper:]' '[:lower:]')"
    [[ "$CLIENT_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] \
      || die "配置中的 CLIENT_DOMAIN 不合法（应为域名或 IPv4 地址）"
  fi
  [[ "$CLIENT_TUNNEL_PORT" == "7000" ]] || die "配置中的 CLIENT_TUNNEL_PORT 应为 7000"
  [[ "$CLIENT_REMOTE_PORT" == "7100" ]] || die "配置中的 CLIENT_REMOTE_PORT 应为 7100"
  [[ "$CLIENT_TOKEN" =~ ^[0-9a-f]{64}$ ]] || die "配置中的 CLIENT_TOKEN 格式不合法"
  [[ "$CLIENT_ACCESS_SCHEME" == "http" || "$CLIENT_ACCESS_SCHEME" == "https" ]] \
    || die "配置中的 CLIENT_ACCESS_SCHEME 只能是 http 或 https"
  [[ "$CLIENT_ACCESS_PORT" =~ ^[1-9][0-9]*$ ]] \
    || die "配置中的 CLIENT_ACCESS_PORT 不合法"
  (( CLIENT_ACCESS_PORT >= 1 && CLIENT_ACCESS_PORT <= 65535 )) \
    || die "配置中的 CLIENT_ACCESS_PORT 必须在 1-65535 之间"
  ACCESS_URL="$(access_url_from_config)"
}

probe_local_site() {
  local source_bin="$SCRIPT_DIR/frpc-linux-${ARCH}"
  local stderr_file=""
  local http_code=""

  [[ -f "$source_bin" ]] \
    || die "离线包缺少 frpc-linux-${ARCH}；请重新从云端下载完整的 offline-bundle.tar.gz"
  [[ -x "$source_bin" ]] || chmod 0755 "$source_bin"
  [[ "$("$source_bin" --version 2>/dev/null)" == "$FRP_VERSION" ]] \
    || die "内置 frpc 版本校验失败（需要 ${FRP_VERSION}，当前架构 ${ARCH}）"

  log "检查离线网站本机可达性：http://${LOCAL_HOST}:${SITE_PORT}/"
  if command -v curl >/dev/null 2>&1; then
    stderr_file="$(mktemp)"
    http_code="$(curl --silent --show-error --output /dev/null \
      --connect-timeout 5 --max-time 15 --write-out '%{http_code}' \
      "http://${LOCAL_HOST}:${SITE_PORT}/" 2>"$stderr_file" || true)"
    if [[ -z "$http_code" || "$http_code" == "000" ]]; then
      warn "无法通过 HTTP 访问离线网站。curl 错误：$(tr '\n' ' ' < "$stderr_file")"
      rm -f -- "$stderr_file"
      cat >&2 <<EOF

请先确认网站已经启动并监听 ${LOCAL_HOST}:${SITE_PORT}。常见检查：
  ss -ltnp | grep ':${SITE_PORT}'
  curl -v http://${LOCAL_HOST}:${SITE_PORT}/
如果网站只监听内网网卡地址，请用 --local-host 指定该地址。
如果网站只提供 HTTPS，请先在离线服务器本机加一层 HTTP 反向代理，或改为在云端处理 TLS。
EOF
      exit 1
    fi
    rm -f -- "$stderr_file"
    log "网站可达，HTTP 状态码：$http_code"
    if [[ "$http_code" -ge 500 ]]; then
      warn "网站返回 5xx；隧道仍会安装，但请先确认离线网站本身工作正常"
    fi
  elif command -v timeout >/dev/null 2>&1; then
    timeout 5 bash -c "exec 3<>/dev/tcp/${LOCAL_HOST}/${SITE_PORT}" 2>/dev/null \
      || die "无法连接 ${LOCAL_HOST}:${SITE_PORT}，请先启动离线网站"
    warn "本机没有 curl，已用 TCP 探测确认端口可达；HTTP 响应未验证"
  else
    die "本机没有 curl 或 timeout，无法验证离线网站是否可达"
  fi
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

install_frpc() {
  local source_bin="$SCRIPT_DIR/frpc-linux-${ARCH}"
  install -d -m 0750 -g "$TGW_GROUP" /etc/ticket-gateway
  install -m 0755 "$source_bin" "$FRPC_BIN"
  TMP_CONFIG="$(mktemp)"
  cat > "$TMP_CONFIG" <<EOF
# Managed by ticket-gateway offline-install.sh (version 1.0.0)
serverAddr = "$CLIENT_DOMAIN"
serverPort = 7000
loginFailExit = false

auth.method = "token"
auth.token = "$CLIENT_TOKEN"

transport.tls.enable = true

[[proxies]]
name = "ticket-web"
type = "tcp"
localIP = "$LOCAL_HOST"
localPort = $SITE_PORT
remotePort = 7100
EOF
  "$FRPC_BIN" verify -c "$TMP_CONFIG"
  install -m 0640 -g "$TGW_GROUP" "$TMP_CONFIG" "$FRPC_CONFIG"
  rm -f -- "$TMP_CONFIG"
  TMP_CONFIG=""

  cat > "$FRPC_UNIT" <<EOF
[Unit]
Description=ticket-gateway frpc encrypted tunnel client
Documentation=https://github.com/fatedier/frp
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ticketgw
Group=$TGW_GROUP
ExecStartPre=$FRPC_BIN verify -c $FRPC_CONFIG
ExecStart=$FRPC_BIN -c $FRPC_CONFIG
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
  chmod 0644 "$FRPC_UNIT"
}

start_frpc() {
  local checks=10
  log "启用 ticket-frpc 服务..."
  systemctl daemon-reload
  systemctl enable --now ticket-frpc
  sleep 1
  while (( checks > 0 )); do
    if systemctl is-active --quiet ticket-frpc; then
      break
    fi
    checks=$((checks - 1))
    sleep 1
  done
  if ! systemctl is-active --quiet ticket-frpc; then
    journalctl -u ticket-frpc -n 60 --no-pager >&2 || true
    die "ticket-frpc 未能正常运行；请查看上面的日志"
  fi
  log "ticket-frpc 服务状态：active"
}

wait_for_tunnel_login() {
  local checks=15
  while (( checks > 0 )); do
    if journalctl -u ticket-frpc -n 100 --no-pager 2>/dev/null \
        | grep 'login to server success' >/dev/null; then
      log "已确认隧道登录云服务器成功"
      return 0
    fi
    checks=$((checks - 1))
    sleep 1
  done
  warn "暂未在 15 秒内确认隧道登录成功；可能是出站 TCP 7000 被拦截或云安全组未放行"
  journalctl -u ticket-frpc -n 30 --no-pager >&2 || true
  return 0
}

public_self_check() {
  local code=""
  [[ "$NO_WAIT" -eq 1 ]] && return 0
  if ! command -v curl >/dev/null 2>&1; then
    warn "离线服务器没有 curl，跳过公网自检；请用手机浏览器验证 ${ACCESS_URL}/"
    return 0
  fi

  log "等待隧道建立，并从本机尝试访问 ${ACCESS_URL}/ ..."
  sleep 3
  code="$(curl --silent --show-error --output /dev/null \
    --connect-timeout 8 --max-time 25 --write-out '%{http_code}' \
    "${ACCESS_URL}/" 2>/dev/null || true)"
  if [[ -n "$code" && "$code" != "000" ]]; then
    log "公网自检返回 HTTP $code，链路已通。"
  else
    warn "离线服务器本机无法完成公网自检（可能是 DNS 或出站 ${CLIENT_ACCESS_PORT} 限制），这不代表隧道一定失败。"
    warn "请立即用手机 4G/5G 打开 ${ACCESS_URL}/ 验证；也可在云端执行："
    warn "  journalctl -u ticket-frps -n 50 --no-pager"
  fi
}

print_success() {
  cat <<EOF

================ 离线服务器端安装完成 ================

公网访问地址:
  ${ACCESS_URL}

本地隧道:
  ticket-frpc.service  active
  本地目标             http://${LOCAL_HOST}:${SITE_PORT}
  云端入口             ${CLIENT_DOMAIN}:7000（TLS + token）

现在请用手机 4G/5G 网络完成最终验收：
  1. 打开 ${ACCESS_URL}/，确认页面和静态资源正常；
  2. 登录后新建工单、上传附件并提交；
  3. 确认管理后台能看到该工单及附件；
  4. 检查登录、退出、密码重置等跳转是否仍指向内网地址。

排障命令:
  systemctl status ticket-frpc --no-pager
  journalctl -u ticket-frpc -n 80 --no-pager
  # 云服务器上（CentOS 7 是 ticket-caddy，Debian/Ubuntu 是 nginx）：
  systemctl status ticket-frps ticket-caddy --no-pager
  journalctl -u ticket-frps -n 80 --no-pager

离线端回滚命令（只在需要完全卸载本套件时执行）:
  systemctl disable --now ticket-frpc
  rm -f $FRPC_UNIT $FRPC_BIN $FRPC_CONFIG
  systemctl daemon-reload
  rm -rf /etc/ticket-gateway
======================================================
EOF
  if [[ "$CLIENT_ACCESS_SCHEME" == "http" ]]; then
    cat <<EOF

[安全警告] 当前公网入口是明文 HTTP：${ACCESS_URL}
  * 客户登录密码、Cookie、工单内容和附件在公网上未加密传输，存在被截获风险。
  * 仅适用于低敏感数据或可信客户；强烈建议尽快绑定域名后改用 HTTPS。
  * 离线服务器到云端的 frp 隧道本身仍是 TLS 加密的，但浏览器到云端的这一段没有加密。
EOF
  fi
}

main() {
  parse_args "$@"
  check_environment
  load_config
  probe_local_site
  ensure_service_account
  install_frpc
  start_frpc
  wait_for_tunnel_login
  public_self_check
  print_success
  # 安装结束后提示用户销毁仍含密钥的离线安装包。
  warn "安装包目录和 gateway-client.env 仍包含隧道密钥，验收成功后请安全删除它们"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
