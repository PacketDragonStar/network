#!/usr/bin/env bash
#
# ticket-gateway / install.sh
#
# 入口分发脚本：自动识别操作系统并选择对应的云服务器安装器。
#   Debian / Ubuntu            -> cloud-install.sh          （Nginx + Certbot）
#   CentOS/RHEL 7 系（含
#   Rocky/AlmaLinux/fedora）   -> cloud-install-centos7.sh  （frps + Caddy）
#
# 所有参数原样转发，例如（有域名）：
#   sudo bash install.sh --domain tickets.example.com \
#     --email admin@example.com --allow-cidr 203.0.113.10/32
# 或（无域名，仅 CentOS 7 安装器支持）：
#   sudo bash install.sh --ip-port 9002 --public-ip 1.2.3.4 \
#     --allow-cidr 203.0.113.10/32
#
# 版本：1.1.0

set -Eeuo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

die() { printf '[ticket-gateway] 错误: %s\n' "$*" >&2; exit 1; }

# 用法: pick_installer <os-release 文件路径>
# 成功时把应执行的安装脚本名输出到 stdout；失败时返回非零。
pick_installer() {
  local file="$1"
  [[ -r "$file" ]] || return 2
  # shellcheck disable=SC1090
  . "$file"
  case " ${ID:-} ${ID_LIKE:-} " in
    *centos*|*rhel*|*fedora*|*rocky*|*almalinux*|*ol*)
      printf '%s' "cloud-install-centos7.sh" ;;
    *debian*|*ubuntu*)
      printf '%s' "cloud-install.sh" ;;
    *)
      return 1 ;;
  esac
}

main() {
  local script="" rc=0
  script="$(pick_installer /etc/os-release)" || rc=$?
  case "$rc" in
    0) ;;
    2) die "无法读取 /etc/os-release，无法识别操作系统" ;;
    *) die "无法识别的操作系统。请手动选择：Debian/Ubuntu 用 cloud-install.sh，CentOS/RHEL 7 系用 cloud-install-centos7.sh" ;;
  esac
  [[ -f "$SCRIPT_DIR/$script" ]] || die "安装包不完整：缺少 $script"
  exec bash "$SCRIPT_DIR/$script" "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
