#!/usr/bin/env bash

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_NAME="trojan-installer"
readonly SCRIPT_VERSION="2026-12-16.4"
readonly VERIFIED_TROJAN_VERSION="1.16.0"
readonly VERIFIED_TROJAN_SHA256="daad1ab6edd3f89066c5e1f42c6618b2f8cb59b7ba375dfb043d0c62c9e254ea"
readonly RELEASE_API="https://api.github.com/repos/trojan-gfw/trojan/releases"
readonly BINARY="/usr/local/bin/trojan"
readonly CONFIG_DIR="/etc/trojan"
readonly CONFIG_FILE="${CONFIG_DIR}/server.json"
readonly CERT_FILE="${CONFIG_DIR}/cert.pem"
readonly KEY_FILE="${CONFIG_DIR}/key.pem"
readonly SERVICE="trojan.service"
readonly FALLBACK_SERVICE="trojan-fallback.service"
readonly FALLBACK_PORT="18080"
readonly HOME_DIR="/var/lib/trojan"
readonly STATIC_DIR="${HOME_DIR}/masquerade"
readonly LEGO_DIR="${HOME_DIR}/lego"
readonly STATE_DIR="/var/lib/trojan-installer"
readonly STATE_FILE="${STATE_DIR}/state"
readonly BACKUP_DIR="/var/backups/trojan-installer"
readonly RENEW_SCRIPT="/usr/local/sbin/trojan-renew-cert"
readonly RENEW_SERVICE="trojan-cert-renew.service"
readonly RENEW_TIMER="trojan-cert-renew.timer"
# Reuse the legacy Trojan renewal lock so older deployments also coordinate
# with the Hysteria installer/renewal job on the same host.
readonly ACME_LOCK="/run/lock/trojan-cert-renew.lock"

ACTION="install"
DOMAIN=""
EMAIL=""
ACME_WEBROOT=""
PASSWORD=""
PASSWORD_FROM_STDIN=0
PASSWORD_FILE=""
ADD_PASS=""
SHORT_FORM=0
PORT_REQUESTED=0
UNATTENDED=0
GENERATED_PASSWORD=""
declare -a PASSWORDS=()
YES=0
KEEP_CREDENTIALS=0
REQUESTED_TROJAN_VERSION="latest"
TROJAN_VERSION=""
TROJAN_TARBALL=""
TROJAN_URL=""
TROJAN_SHA256=""
PORT=443
ENABLE_BBR=1
STATIC_PAGE=1
CERT_CREATED=0
BBR_CREATED=0
BBR_OLD_CC=""
BBR_OLD_QDISC=""
BBR_CHANGED=0
BBR_BEFORE_CC=""
BBR_BEFORE_QDISC=""
LEGO_BIN=""
USER_PREEXISTED=1
BINARY_PREEXISTED=1
BINARY_BACKUP=""
INSTALL_BACKUP_DIR=""
PREV_SERVICE_ACTIVE=0
PREV_FALLBACK_ACTIVE=0
PREV_RENEW_ACTIVE=0
PREV_RENEW_SERVICE_ACTIVE=0
PREV_SERVICE_ENABLED=0
PREV_FALLBACK_ENABLED=0
PREV_RENEW_ENABLED=0
INSTALL_RESTORE=0
NEW_SERVICES_STARTED=0
USER_CREATED=0
FRESH_INSTALL=0

die() { printf '%s: %s\n' "${SCRIPT_NAME}" "$*" >&2; exit 1; }
warn() { printf '%s: warning: %s\n' "${SCRIPT_NAME}" "$*" >&2; }
info() { printf '%s\n' "$*"; }
on_error() { printf '%s: failed at line %s\n' "${SCRIPT_NAME}" "$1" >&2; }
trap 'on_error "$LINENO"' ERR

require_root() { [[ "${EUID}" -eq 0 ]] || die "请使用 root 运行。"; }
require_command() { command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1。"; }

usage() {
  printf 'Installer revision: %s\n\n' "${SCRIPT_VERSION}"
  cat <<'EOF'
Trojan-GFW clean installer

Usage:
  install.sh DOMAIN EMAIL  [--add-pass OLD1,OLD2]
  install.sh [install] [options]
  install.sh add-password [--add-pass LIST | --password-file PATH | --password-stdin]
  install.sh passwords [--domain DOMAIN]    Refresh connection links and QR codes
  install.sh set-port --port PORT [--add-pass LIST]
  install.sh update [--version latest|vX.Y.Z]
  install.sh uninstall [--yes]
  install.sh start | stop | restart | status

Install options:
  --domain DOMAIN       TLS certificate domain (no default; prompt if omitted)
  --email EMAIL         ACME email (no default; prompt if omitted)
  --acme-webroot DIR    Use an existing HTTP website for issuance and renewal
  --port PORT           Trojan TCP port (default: 443; e.g. 8443)
  --no-bbr              Leave existing TCP congestion-control settings unchanged
  --add-pass LIST       Comma-separated passwords (6-128 characters each)
  --non-interactive     Exit instead of waiting for input (automatic in short form)
  --password-stdin      Read one password from stdin (6-128 URL-safe characters)
  --password-file PATH  Import one password per line
                        Install also creates a random 16-character password
  --version VERSION     latest (default), or an official stable version vX.Y.Z
  --no-page             Do not create the local HTTPS fallback page
  --yes                 Do not ask before replacing an existing installation
  --keep-credentials    Keep generated URI/QR files and the current config backup on uninstall
  -h, --help            Show this help

The installer resolves an official stable Trojan-GFW release, a configurable TCP
port, a Let's Encrypt HTTP-01 certificate (TCP 80), and a local Python fallback.
It does not install Nginx, Docker, panels, or third-party scripts. Trojan clients
use a TCP/TLS connection; UDP 443 is not required.
EOF
}

parse_args() {
  local arg
  if (($# >= 2)) && [[ "$1" == *.* && "$1" != -* && "$2" == *@* ]]; then
    DOMAIN="${1,,}"
    EMAIL="$2"
    SHORT_FORM=1
    UNATTENDED=1
    shift 2
  fi
  while (($#)); do
    arg="$1"
    case "${arg}" in
      install) ACTION=install ;;
      update) ACTION=update ;;
      uninstall|remove) ACTION=uninstall ;;
      set-port|add-password|passwords|start|stop|restart|status) ACTION="${arg}" ;;
      --domain) (($# >= 2)) || die "--domain 需要参数。"; DOMAIN="$2"; shift ;;
      --email) (($# >= 2)) || die "--email 需要参数。"; EMAIL="$2"; shift ;;
      --acme-webroot) (($# >= 2)) && [[ -n "$2" ]] || die "--acme-webroot 需要非空目录。"; ACME_WEBROOT="$2"; shift ;;
      --port) PORT_REQUESTED=1; (($# >= 2)) || die "--port 需要参数。"; PORT="$2"; shift ;;
      --no-bbr) ENABLE_BBR=0 ;;
      --non-interactive) UNATTENDED=1 ;;
      --add-pass)
        (($# >= 2)) && [[ -n "$2" && "$2" != ,* && "$2" != *, && "$2" != *,,* &&
          "$2" != *$'\n'* && "$2" != *$'\r'* ]] || die "--add-pass 需要英文逗号分隔的非空密码。"
        ADD_PASS+="${ADD_PASS:+,}$2"
        shift
        ;;
      --password-file)
        (($# >= 2)) && [[ -n "$2" ]] || die "--password-file 需要文件路径。"
        PASSWORD_FILE="$2"
        shift
        ;;
      --password-stdin) PASSWORD_FROM_STDIN=1 ;;
      --version) (($# >= 2)) || die "--version 需要参数。"; REQUESTED_TROJAN_VERSION="$2"; shift ;;
      --no-page|--no-masquerade) STATIC_PAGE=0 ;;
      --yes|-y) YES=1 ;;
      --keep-credentials) KEEP_CREDENTIALS=1 ;;
      -h|--help) usage; exit 0 ;;
      *) die "未知参数：${arg}。使用 --help 查看用法。" ;;
    esac
    shift
  done
}

collect_identity() {
  DOMAIN="${DOMAIN,,}"
  [[ -n "${DOMAIN}" && -n "${EMAIL}" ]] && return 0
  (( ! UNATTENDED )) || die "请同时提供域名和邮箱。"
  local fd=0
  if (( PASSWORD_FROM_STDIN )); then
    if ! { exec {fd}</dev/tty; } 2>/dev/null; then
      die "缺少域名或邮箱且没有交互终端；使用 --password-stdin 时请同时指定 --domain 和 --email。"
    fi
  fi
  if [[ -z "${DOMAIN}" ]] && ! IFS= read -r -u "${fd}" -p "域名: " DOMAIN; then
    die "未读取到域名，请使用 --domain 指定，已取消。"
  fi
  if [[ -z "${EMAIL}" ]] && ! IFS= read -r -u "${fd}" -p "ACME 邮箱: " EMAIL; then
    die "未读取到邮箱，请使用 --email 指定，已取消。"
  fi
  ((fd == 0)) || exec {fd}<&-
  DOMAIN="${DOMAIN,,}"
  [[ -n "${DOMAIN}" ]] || die "域名不能为空。"
  [[ -n "${EMAIL}" ]] || die "邮箱不能为空。"
}

valid_domain() {
  local name="$1" label labels=()
  [[ "$name" != *$'\n'* && "$name" != *$'\r'* ]] || return 1
  [[ "${name}" != .* && "${name}" != *. && "${name}" != *..* ]] || return 1
  ((${#name} <= 220)) || return 1
  IFS='.' read -r -a labels <<<"${name}"
  ((${#labels[@]} >= 2)) || return 1
  for label in "${labels[@]}"; do
    [[ "${label}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
  done
}

validate_identity() {
  [[ -n "${DOMAIN}" ]] || die "域名不能为空。"
  [[ -n "${EMAIL}" ]] || die "邮箱不能为空。"
  valid_domain "${DOMAIN}" || die "域名格式不正确：${DOMAIN}"
  [[ "${EMAIL}" =~ ^[A-Za-z0-9.!_%+\-]+@[A-Za-z0-9.-]+$ ]] || die "邮箱格式不正确：${EMAIL}"
  local localpart="${EMAIL%@*}" maildomain="${EMAIL#*@}"
  [[ "${localpart}" != .* && "${localpart}" != *. && "${localpart}" != *..* ]] || die "邮箱格式不正确：${EMAIL}"
  valid_domain "${maildomain}" || die "邮箱域名格式不正确：${EMAIL}"
}

validate_inputs() {
  validate_acme_webroot
  validate_identity
  validate_port
  validate_requested_version
  collect_passwords
}

validate_requested_version() {
  [[ "${REQUESTED_TROJAN_VERSION}" == latest ]] && return 0
  [[ "${REQUESTED_TROJAN_VERSION}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version 需要 latest 或稳定版 vX.Y.Z。"
  REQUESTED_TROJAN_VERSION="v${REQUESTED_TROJAN_VERSION#v}"
}

validate_port() {
  [[ "${PORT}" =~ ^[0-9]{1,5}$ ]] || die "端口必须为 1-65535 的十进制整数。"
  PORT=$((10#${PORT}))
  ((PORT >= 1 && PORT <= 65535)) || die "端口必须在 1-65535 之间。"
  ((PORT != 80 && PORT != FALLBACK_PORT)) || die "端口 80 用于 HTTP-01，${FALLBACK_PORT} 用于本地回落；请选择其他端口。"
}

load_installed_port() {
  PORT="$(python3 - "${1:-${CONFIG_FILE}}" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    port = json.load(f)["local_port"]
if type(port) is not int:
    raise SystemExit("local_port must be an integer")
print(port)
PY
)" || die "无法读取已安装配置的监听端口。"
  validate_port
}

validate_dns() {
  # getent ahostsv6 may synthesize IPv4-mapped addresses or hide AAAA results
  # through AI_ADDRCONFIG. Query each family explicitly without those flags.
  python3 - "${DOMAIN}" <<'PY'
import socket, sys
domain = sys.argv[1]
try:
    socket.getaddrinfo(domain, None, socket.AF_INET, socket.SOCK_STREAM, 0, 0)
except socket.gaierror as exc:
    raise SystemExit(f"无法解析 {domain} 的 A 记录，请检查 DNS：{exc}")
try:
    socket.getaddrinfo(domain, None, socket.AF_INET6, socket.SOCK_STREAM, 0, 0)
except socket.gaierror as exc:
    if exc.errno not in (socket.EAI_NONAME, getattr(socket, 'EAI_NODATA', socket.EAI_NONAME)):
        raise SystemExit(f"无法确认 {domain} 的 AAAA 记录，请检查 DNS：{exc}")
else:
    raise SystemExit(f"{domain} 存在 AAAA 记录；此安装器只监听 IPv4，请先移除 AAAA。")
PY
}

check_platform() {
  local os_id
  [[ "$(uname -m)" == x86_64 ]] || die "当前仅支持 x86_64 Linux VM。"
  [[ -r /etc/os-release ]] || die "无法识别操作系统。"
  # os-release defines VERSION and other generic names. Keep them in a subshell.
  os_id="$(. /etc/os-release; printf '%s' "${ID:-}")"
  case "${os_id}" in debian|ubuntu) ;; *) die "当前支持 Debian/Ubuntu；请使用带 systemd 的官方镜像。" ;; esac
  [[ -d /run/systemd/system ]] || die "此系统没有运行 systemd。"
}

install_prerequisites() {
  local packages=()
  command -v curl >/dev/null 2>&1 || packages+=(curl)
  command -v openssl >/dev/null 2>&1 || packages+=(openssl)
  command -v qrencode >/dev/null 2>&1 || packages+=(qrencode)
  command -v ss >/dev/null 2>&1 || packages+=(iproute2)
  command -v lego >/dev/null 2>&1 || packages+=(lego)
  command -v python3 >/dev/null 2>&1 || packages+=(python3)
  command -v sysctl >/dev/null 2>&1 || packages+=(procps)
  if ((ENABLE_BBR)) && ! command -v modprobe >/dev/null 2>&1; then packages+=(kmod); fi
  command -v flock >/dev/null 2>&1 || packages+=(util-linux)
  command -v tar >/dev/null 2>&1 || packages+=(tar)
  command -v xz >/dev/null 2>&1 || packages+=(xz-utils)
  command -v sha256sum >/dev/null 2>&1 || packages+=(coreutils)
  command -v timeout >/dev/null 2>&1 || packages+=(coreutils)
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
  if ((${#packages[@]} == 0)); then
    LEGO_BIN="$(command -v lego || true)"
    return 0
  fi
  command -v apt-get >/dev/null 2>&1 || die "请先安装 apt-get 依赖：${packages[*]}。"
  info "使用 apt-get 安装必要依赖：${packages[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates "${packages[@]}"
  LEGO_BIN="$(command -v lego || true)"
}

configure_bbr() {
  ((ENABLE_BBR)) || { info "已跳过 BBR；保留现有 TCP 设置。"; return 0; }
  command -v sysctl >/dev/null 2>&1 || { warn "未找到 sysctl，跳过 BBR。"; return 0; }
  local conf="${1:-/etc/sysctl.d/99-trojan-installer-bbr.conf}" created=0
  if [[ -e "${conf}" ]] && ! grep -q 'Managed by trojan-installer' "${conf}"; then
    warn "${conf} 已由其他配置管理，跳过覆盖。"
    return 0
  fi
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    if command -v modprobe >/dev/null 2>&1; then modprobe tcp_bbr >/dev/null 2>&1 || true; fi
  fi
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    warn "当前内核无法提供 BBR，保留原有 TCP 拥塞控制；不会安装或更换内核。"
    return 0
  fi
  BBR_BEFORE_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  BBR_BEFORE_QDISC="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"
  [[ -n "${BBR_BEFORE_CC}" && -n "${BBR_BEFORE_QDISC}" ]] || { warn "无法读取现有 TCP 设置，跳过 BBR。"; return 0; }
  if command -v modprobe >/dev/null 2>&1; then modprobe sch_fq >/dev/null 2>&1 || true; fi
  if [[ ! -e "${conf}" ]]; then
    created=1
    cat >"${conf}" <<'EOF'
# Managed by trojan-installer: use BBR when the kernel supports it.
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    chmod 0644 "${conf}"
  fi
  if sysctl -p "${conf}" >/dev/null 2>&1 && [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" == bbr ]]; then
    BBR_CHANGED=1
    if ((created)); then
      BBR_CREATED=1
      BBR_OLD_CC="${BBR_BEFORE_CC}"
      BBR_OLD_QDISC="${BBR_BEFORE_QDISC}"
    fi
    info "已启用内核 TCP BBR；仅影响新建 TCP 连接，不保证固定幅度的提速。"
  else
    sysctl -w "net.ipv4.tcp_congestion_control=${BBR_BEFORE_CC}" >/dev/null 2>&1 || true
    sysctl -w "net.core.default_qdisc=${BBR_BEFORE_QDISC}" >/dev/null 2>&1 || true
    if ((created)); then rm -f "${conf}"; fi
    warn "BBR 切换失败，已尝试恢复原有 TCP 设置；继续安装。"
  fi
}

write_state() {
  install -d -m 0700 "${STATE_DIR}"
  local original_user="$USER_PREEXISTED" original_binary="$BINARY_PREEXISTED" original_backup="$BINARY_BACKUP"
  local previous="${INSTALL_BACKUP_DIR}/managed${STATE_FILE}"
  if [[ -n "$INSTALL_BACKUP_DIR" && -f "$previous" ]] && grep -Eq '^state_version=[12]$' "$previous"; then
    if grep -qx 'user_preexisted=0' "$previous"; then original_user=0; fi
    if grep -qx 'binary_preexisted=0' "$previous"; then original_binary=0; fi
    original_backup="$(sed -n 's/^binary_backup=//p' "$previous" | head -n1)"
  fi
  printf 'state_version=2\ndomain=%s\ncert_created=%s\nbbr_created=%s\nbbr_old_cc=%s\nbbr_old_qdisc=%s\nuser_preexisted=%s\nbinary_preexisted=%s\n' \
    "${DOMAIN}" "${CERT_CREATED}" "${BBR_CREATED}" "${BBR_OLD_CC}" "${BBR_OLD_QDISC}" \
    "$original_user" "$original_binary" >"${STATE_FILE}"
  [[ -z "$original_backup" ]] || printf 'binary_backup=%s\n' "$original_backup" >>"${STATE_FILE}"
  [[ -z "${INSTALL_BACKUP_DIR}" ]] || printf 'backup_dir=%s\n' "${INSTALL_BACKUP_DIR}" >>"${STATE_FILE}"
  chmod 0600 "${STATE_FILE}"
  printf 'port=%s\n' "${PORT}" >>"${STATE_FILE}"
}

backup_existing() {
  local has_existing=0 path
  for path in \
    "${CONFIG_FILE}" "${CERT_FILE}" "${KEY_FILE}" "${BINARY}" \
    "/etc/systemd/system/${SERVICE}" "/etc/systemd/system/${FALLBACK_SERVICE}" \
    "/etc/systemd/system/${RENEW_SERVICE}" "/etc/systemd/system/${RENEW_TIMER}" \
    "${RENEW_SCRIPT}" "/etc/sysctl.d/99-trojan-installer-bbr.conf" \
    "${STATIC_DIR}" "${LEGO_DIR}" "${STATE_DIR}"; do
    if [[ -e "${path}" ]]; then has_existing=1; break; fi
  done
  ((has_existing)) || return 0
  install -d -m 0700 "${BACKUP_DIR}"
  INSTALL_BACKUP_DIR="$(mktemp -d "$BACKUP_DIR/install-$(date +%Y%m%d-%H%M%S).XXXXXXXX")"
  [[ -f "${CONFIG_FILE}" ]] && cp -p "${CONFIG_FILE}" "${INSTALL_BACKUP_DIR}/server.json"
  [[ -f "${CERT_FILE}" ]] && cp -p "${CERT_FILE}" "${INSTALL_BACKUP_DIR}/cert.pem"
  [[ -f "${KEY_FILE}" ]] && cp -p "${KEY_FILE}" "${INSTALL_BACKUP_DIR}/key.pem"
  install -d -m 0700 "${INSTALL_BACKUP_DIR}/managed"
  for path in \
    "/etc/systemd/system/${SERVICE}" "/etc/systemd/system/${FALLBACK_SERVICE}" \
    "/etc/systemd/system/${RENEW_SERVICE}" "/etc/systemd/system/${RENEW_TIMER}" \
    "${RENEW_SCRIPT}" "/etc/sysctl.d/99-trojan-installer-bbr.conf" \
    "${STATIC_DIR}" "${LEGO_DIR}" "${STATE_DIR}"; do
    if [[ -e "${path}" ]]; then
      install -d -m 0700 "${INSTALL_BACKUP_DIR}/managed$(dirname "${path}")"
      cp -a "${path}" "${INSTALL_BACKUP_DIR}/managed${path}"
    fi
  done
  info "已备份现有配置：${INSTALL_BACKUP_DIR}"
}

confirm_existing() {
  [[ -e "${CONFIG_FILE}" || -e "${BINARY}" || -e "/etc/systemd/system/${SERVICE}" ]] || return 0
  ((YES)) && return 0
  (( ! UNATTENDED )) || die "检测到已有 Trojan 文件，请检查是否为未完成的安装，确认备份后可用 --yes 重装。"
  local answer
  read -r -p "检测到已有 Trojan 安装，备份后覆盖？[y/N] " answer </dev/tty || die "已取消。"
  [[ "${answer}" =~ ^[Yy]$ ]] || die "已取消。"
}

parse_release_metadata() {
  python3 - "$1" "${REQUESTED_TROJAN_VERSION}" "${VERIFIED_TROJAN_VERSION}" "${VERIFIED_TROJAN_SHA256}" <<'PY'
import json, re, sys
path, requested, verified_version, verified_sha = sys.argv[1:]
with open(path) as f:
    release = json.load(f)
tag = release.get("tag_name", "")
if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
    raise SystemExit("Release tag is not a stable vX.Y.Z version")
if release.get("draft") is not False or release.get("prerelease") is not False:
    raise SystemExit("Draft and prerelease builds are not accepted")
if requested != "latest" and tag != requested:
    raise SystemExit("Release tag does not match the requested version")
version = tag[1:]
name = f"trojan-{version}-linux-amd64.tar.xz"
assets = [a for a in release.get("assets", []) if a.get("name") == name]
if len(assets) != 1:
    raise SystemExit(f"Expected exactly one official asset: {name}")
asset = assets[0]
url = f"https://github.com/trojan-gfw/trojan/releases/download/{tag}/{name}"
if asset.get("browser_download_url") != url or asset.get("state") != "uploaded":
    raise SystemExit("Unexpected release asset URL or state")
digest = asset.get("digest")
if version == verified_version:
    if digest and digest != f"sha256:{verified_sha}":
        raise SystemExit("Official digest conflicts with the pinned known-release checksum")
    checksum = verified_sha
else:
    match = re.fullmatch(r"sha256:([0-9a-fA-F]{64})", digest or "")
    if not match:
        raise SystemExit("This release has no SHA256 digest; refusing an unchecked download")
    checksum = match[1].lower()
print(version, name, url, checksum, sep="\n")
PY
}

resolve_release() {
  validate_requested_version
  if [[ "${REQUESTED_TROJAN_VERSION}" == "v${VERIFIED_TROJAN_VERSION}" ]]; then
    # The historical release has no GitHub digest, so retain its verified pin.
    TROJAN_VERSION="${VERIFIED_TROJAN_VERSION}"
    TROJAN_TARBALL="trojan-${TROJAN_VERSION}-linux-amd64.tar.xz"
    TROJAN_URL="https://github.com/trojan-gfw/trojan/releases/download/v${TROJAN_VERSION}/${TROJAN_TARBALL}"
    TROJAN_SHA256="${VERIFIED_TROJAN_SHA256}"
  else
    require_command curl; require_command python3
    local metadata resolved endpoint fields=()
    endpoint="${RELEASE_API}/latest"
    [[ "${REQUESTED_TROJAN_VERSION}" == latest ]] || endpoint="${RELEASE_API}/tags/${REQUESTED_TROJAN_VERSION}"
    metadata="$(mktemp)"
    if ! curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 60 \
      -H 'Accept: application/vnd.github+json' -o "${metadata}" "${endpoint}"; then
      rm -f "${metadata}"
      die "无法查询官方版本（网络或 GitHub API 限流）；未替换程序。可重试，或显式指定 --version v${VERIFIED_TROJAN_VERSION}。"
    fi
    if ! resolved="$(parse_release_metadata "${metadata}")"; then
      rm -f "${metadata}"
      die "官方发布信息、Linux amd64 资产或 SHA256 不符合要求；未替换程序。"
    fi
    rm -f "${metadata}"
    mapfile -t fields <<<"${resolved}"
    ((${#fields[@]} == 4)) || die "官方版本元数据不完整。"
    TROJAN_VERSION="${fields[0]}"
    TROJAN_TARBALL="${fields[1]}"
    TROJAN_URL="${fields[2]}"
    TROJAN_SHA256="${fields[3]}"
  fi
  info "已选择官方 Trojan-GFW v${TROJAN_VERSION}（请求：${REQUESTED_TROJAN_VERSION}，SHA256 校验启用）。"
}

download_binary() {
  [[ -n "${TROJAN_VERSION}" && -n "${TROJAN_URL}" && -n "${TROJAN_SHA256}" ]] || die "请先解析官方发布版本。"
  local tmp tarball extracted staged
  tmp="$(mktemp -d)"
  tarball="${tmp}/${TROJAN_TARBALL}"
  extracted="${tmp}/extract"
  staged="${BINARY}.new.$$"
  mkdir "${extracted}"
  info "下载并校验官方 Trojan-GFW v${TROJAN_VERSION}..."
  if ! curl --proto '=https' --tlsv1.2 -fL --retry 2 --connect-timeout 15 --max-time 120 -o "${tarball}" "${TROJAN_URL}"; then
    rm -rf -- "${tmp}"
    die "官方 Trojan 下载失败。"
  fi
  printf '%s  %s\n' "${TROJAN_SHA256}" "${tarball}" | sha256sum -c - >/dev/null || {
    rm -rf -- "${tmp}"
    die "官方 Trojan 文件 SHA256 校验失败。"
  }
  tar --no-same-owner -xJf "${tarball}" -C "${extracted}"
  [[ -x "${extracted}/trojan/trojan" ]] || { rm -rf -- "${tmp}"; die "官方压缩包缺少 Trojan 可执行文件。"; }
  install -Dm755 "${extracted}/trojan/trojan" "${staged}"
  "${staged}" -v >/dev/null 2>&1 || { rm -rf -- "${tmp}"; rm -f "${staged}"; die "Trojan 可执行文件自检失败。"; }
  if [[ -e "${BINARY}" && -z "${BINARY_BACKUP}" ]]; then
    install -d -m 0700 "${BACKUP_DIR}"
    BINARY_BACKUP="${BACKUP_DIR}/trojan-binary-$(date +%Y%m%d-%H%M%S)"
    cp -p "${BINARY}" "${BINARY_BACKUP}"
  fi
  mv -f "${staged}" "${BINARY}"
  rm -rf -- "${tmp}"
}

write_static_page() {
  install -d -o root -g trojan -m 0750 "${HOME_DIR}"
  install -d -o root -g trojan -m 0750 "${STATIC_DIR}"
  if (( ! STATIC_PAGE )); then
    rm -f "${STATIC_DIR}/index.html"
    return 0
  fi
  local tmp="${STATIC_DIR}/index.html.tmp.$$"
  cat >"${tmp}" <<'EOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>asdfq</title></head>
<body>asdfq</body>
</html>
EOF
  chown root:trojan "${tmp}"
  chmod 0640 "${tmp}"
  rm -f "${STATIC_DIR}/index.html"
  mv -f "${tmp}" "${STATIC_DIR}/index.html"
}

write_fallback_service() {
  cat >"/etc/systemd/system/${FALLBACK_SERVICE}" <<EOF
[Unit]
Description=Trojan local static fallback
After=network.target

[Service]
Type=simple
User=trojan
Group=trojan
ExecStart=/usr/bin/python3 -m http.server ${FALLBACK_PORT} --bind 127.0.0.1 --directory ${STATIC_DIR}
Restart=on-failure
RestartSec=2s
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=${STATIC_DIR}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "${FALLBACK_SERVICE}" >/dev/null
  if ! systemctl restart "${FALLBACK_SERVICE}"; then
    journalctl -u "${FALLBACK_SERVICE}" -n 30 --no-pager >&2 || true
    die "本地回落服务无法监听 127.0.0.1:${FALLBACK_PORT}；请检查端口和 Python。"
  fi
}

render_config() {
  # v1.16 logs plaintext passwords at INFO and credential hashes at WARN.
  local passwords
  if ((${#PASSWORDS[@]})); then
    printf -v passwords '"%s", ' "${PASSWORDS[@]}"
    passwords="${passwords%, }"
  else
    passwords="\"$PASSWORD\""
  fi
  cat <<EOF
{
    "run_type": "server",
    "local_addr": "0.0.0.0",
    "local_port": ${PORT},
    "remote_addr": "127.0.0.1",
    "remote_port": ${FALLBACK_PORT},
    "password": [${passwords}],
    "log_level": 3,
    "ssl": {
        "cert": "${CERT_FILE}",
        "key": "${KEY_FILE}",
        "key_password": "",
        "cipher": "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384",
        "cipher_tls13": "TLS_AES_128_GCM_SHA256:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_256_GCM_SHA384",
        "prefer_server_cipher": true,
        "alpn": ["http/1.1"],
        "reuse_session": true,
        "session_ticket": false,
        "session_timeout": 600,
        "plain_http_response": "",
        "curves": "",
        "dhparam": ""
    },
    "tcp": {
        "prefer_ipv4": true,
        "no_delay": true,
        "keep_alive": true,
        "reuse_port": false,
        "fast_open": false,
        "fast_open_qlen": 20
    },
    "mysql": {"enabled": false}
}
EOF
}

write_config() {
  install -d -o root -g trojan -m 0750 "${CONFIG_DIR}"
  local tmp="${CONFIG_FILE}.tmp.$$"
  render_config >"${tmp}"
  chown root:trojan "${tmp}"
  chmod 0640 "${tmp}"
  mv -f "${tmp}" "${CONFIG_FILE}"
}

sync_certificate() {
  local cert="${LEGO_DIR}/certificates/${DOMAIN}.crt" key="${LEGO_DIR}/certificates/${DOMAIN}.key"
  [[ -s "${cert}" && -s "${key}" ]] || die "Let’s Encrypt 证书文件不完整。"
  install -d -o root -g trojan -m 0750 "${CONFIG_DIR}"
  install -o root -g trojan -m 0644 "${cert}" "${CERT_FILE}.new"
  install -o root -g trojan -m 0640 "${key}" "${KEY_FILE}.new"
  mv -f "${CERT_FILE}.new" "${CERT_FILE}"
  mv -f "${KEY_FILE}.new" "${KEY_FILE}"
}

cert_valid() {
  local cert="${LEGO_DIR}/certificates/${DOMAIN}.crt" key="${LEGO_DIR}/certificates/${DOMAIN}.key" cert_pub key_pub
  [[ -s "${cert}" && -s "${key}" ]] || return 1
  openssl x509 -in "${cert}" -noout -checkend 2592000 >/dev/null 2>&1 || return 1
  # Trust system roots only. Treat the served PEM as an untrusted chain, including during renewal.
  openssl verify -purpose sslserver -verify_hostname "${DOMAIN}" -untrusted "${cert}" "${cert}" >/dev/null 2>&1 || return 1
  cert_pub="$(openssl x509 -in "${cert}" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)" || return 1
  key_pub="$(openssl pkey -in "${key}" -pubout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)" || return 1
  [[ -n "${cert_pub}" && "${cert_pub}" == "${key_pub}" ]]
}

validate_acme_webroot() {
  [[ -n "${ACME_WEBROOT}" ]] || return 0
  [[ "${ACME_WEBROOT}" == /* && -d "${ACME_WEBROOT}" && "${ACME_WEBROOT}" != *$'\n'* && "${ACME_WEBROOT}" != *$'\r'* ]] ||
    die "--acme-webroot 必须是已存在的网站根目录绝对路径。"
}

check_http_challenge() {
  if [[ -n "${ACME_WEBROOT}" ]]; then
    validate_acme_webroot
  elif port_in_use 80; then
    warn "请执行 sudo ss -ltnp 'sport = :80' 确认占用进程。"
    die "TCP 80 已被占用；如为现有网站，请配置该域名的 HTTP 验证路径并使用 --acme-webroot DIR。安装器不会停止旧服务；更换代理端口不能解决证书端口冲突。"
  fi
}

preflight_certificate() {
  (
    exec 9>"${ACME_LOCK}"
    flock -w 300 9 || die "等待另一协议的证书操作超时，请稍后重试。"
    if ! cert_valid; then check_http_challenge; fi
  )
}

run_lego() (
  local -a webroot_args=()
  if [[ -n "${ACME_WEBROOT}" ]]; then
    validate_acme_webroot
    # Only public challenge files use 022. The ACME cache parent stays 0700.
    # Do not chmod existing website directories or stop/reload its service.
    umask 022
    mkdir -p -- "${ACME_WEBROOT}/.well-known/acme-challenge" || exit 1
    webroot_args=(--http.webroot "${ACME_WEBROOT}")
  fi
  timeout 180s "${LEGO_BIN}" "${webroot_args[@]}" "$@"
)

obtain_certificate() {
  if ! cert_valid; then CERT_CREATED=1; fi
  (
    exec 9>"${ACME_LOCK}"
    flock -w 300 9 || die "等待另一协议的证书操作超时，请稍后重试。"
    obtain_certificate_locked
  )
}

obtain_certificate_locked() {
  install -d -o root -g root -m 0700 "${LEGO_DIR}"
  if cert_valid; then
    info "复用仍有效的 Let’s Encrypt 证书。"
    sync_certificate
    return 0
  fi
  check_http_challenge
  CERT_CREATED=1
  local attempt=0 log="$(mktemp)" status=0 acme_action=run
  if [[ -s "${LEGO_DIR}/certificates/${DOMAIN}.crt" && -s "${LEGO_DIR}/certificates/${DOMAIN}.key" ]]; then
    acme_action=renew
  fi
  while ((attempt < 3)); do
    ((attempt += 1))
    if [[ "${acme_action}" == renew ]]; then
      info "续期 Let’s Encrypt HTTP-01 证书（第 ${attempt}/3 次，需要 TCP 80）..."
    else
      info "申请 Let’s Encrypt HTTP-01 证书（第 ${attempt}/3 次，需要 TCP 80）..."
    fi
    status=0
    if [[ "${acme_action}" == renew ]]; then
      run_lego --path "${LEGO_DIR}" --email "${EMAIL}" --domains "${DOMAIN}" --http renew --days 30 >"${log}" 2>&1 || status=$?
    else
      run_lego --accept-tos --path "${LEGO_DIR}" --email "${EMAIL}" \
        --domains "${DOMAIN}" --http run >"${log}" 2>&1 || status=$?
    fi
    if ((status == 0)) && cert_valid; then
      cat "${log}"
      rm -f "${log}"
      sync_certificate
      return 0
    fi
    if ((status == 0)); then
      rm -f "${log}"
      die "证书验证失败，请检查完整证书链、系统 CA、域名、有效期和私钥。"
    fi
    cat "${log}" >&2
    if grep -Eiq 'rate.?limit|too many|retry.?after' "${log}"; then
      rm -f "${log}"
      die "证书申请触发 CA 速率限制；请等待后再试，安装已中断。"
    fi
    if grep -Eiq 'Fetching http://.*(Timeout during connect|Connection refused)' "${log}"; then
      rm -f "${log}"
      warn "HTTP-01 验证连接超时或被拒绝；请核对 ${DOMAIN} 的解析与 VM 公网 IP。"
      warn "确认公网入站 TCP 80 已放行，GCP 规则匹配该 VM 的 VPC/网络标记，主机防火墙也允许；--port ${PORT} 不改变证书验证端口。"
      die "请修复 TCP 80 可达性后重新运行安装命令，避免连续申请失败；未生成连接信息。"
    fi
    if [[ -n "${ACME_WEBROOT}" ]] && grep -Eiq 'unauthorized|Invalid response|404|403' "${log}"; then
      rm -f "${log}"
      die "网站未正确提供 http://${DOMAIN}/.well-known/acme-challenge/ 下的验证文件；请检查 --acme-webroot 对应目录、虚拟主机、重定向和访问权限后重试。"
    fi
    if ((attempt >= 3)); then
      rm -f "${log}"
      die "证书申请连续失败 3 次，安装已中断。"
    fi
    local answer
    if ((UNATTENDED)) && grep -Eiq 'badNonce|temporar(il)?y unavailable|serverInternal|connection reset' "$log"; then
      answer=1
    elif (( ! UNATTENDED )) && [[ -t 0 ]]; then
      read -r -p "证书申请失败，请先检查并处理上面的错误。1. 重试  2. 中断: " answer || answer=2
    else
      answer=2
    fi
    [[ "${answer}" == 1 ]] || { rm -f "${log}"; die "已中断，未生成连接信息。"; }
    sleep $((attempt * 5))
  done
}

render_renewal_script() {
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\numask 077\n'
  printf '%s=%q\n' domain "${DOMAIN}" email "${EMAIL}" lego_dir "${LEGO_DIR}" \
    cert_file "${CERT_FILE}" key_file "${KEY_FILE}" lego_bin "${LEGO_BIN}" \
    config_file "${CONFIG_FILE}" trojan_bin "${BINARY}" \
    pending_file "${STATE_DIR}/certificate-reload.pending" \
    lock_file "${ACME_LOCK}" acme_webroot "${ACME_WEBROOT}"
  # Only the header is expanded here. Runtime variables must remain literal.
  cat <<'EOF'
exec 9>"${lock_file}"
flock -w 300 9 || { echo 'HTTP-01 lock timeout; retry later' >&2; exit 1; }
cert="${lego_dir}/certificates/${domain}.crt"
key="${lego_dir}/certificates/${domain}.key"
valid_pair() {
  local seconds="$1" cert_pub key_pub
  [[ -s "${cert}" && -s "${key}" ]] || return 1
  openssl x509 -in "${cert}" -noout -checkend "${seconds}" >/dev/null 2>&1 || return 1
  openssl verify -purpose sslserver -verify_hostname "${domain}" -untrusted "${cert}" "${cert}" >/dev/null 2>&1 || return 1
  cert_pub="$(openssl x509 -in "${cert}" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)" || return 1
  key_pub="$(openssl pkey -in "${key}" -pubout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)" || return 1
  [[ -n "${cert_pub}" && "${cert_pub}" == "${key_pub}" ]]
}
if ! valid_pair 2592000; then
  # HTTP-01 always uses TCP 80, independent of the Trojan listener port.
  # Never stop Trojan (or a coexisting HY2 instance) to renew a certificate.
  http_args=(--http)
  (
    if [[ -n "${acme_webroot}" ]]; then
      [[ -d "${acme_webroot}" ]] || { echo 'ACME webroot missing; keeping deployed certificate' >&2; exit 1; }
      umask 022
      mkdir -p -- "${acme_webroot}/.well-known/acme-challenge"
      http_args+=(--http.webroot "${acme_webroot}")
    fi
    timeout 180s "${lego_bin}" --path "${lego_dir}" --email "${email}" --domains "${domain}" "${http_args[@]}" renew --days 30
  )
fi
valid_pair 0 || { echo 'trojan-cert-renew: invalid certificate chain, hostname or key; keeping deployed files' >&2; exit 1; }
if cmp -s "${cert}" "${cert_file}" && cmp -s "${key}" "${key_file}" && [[ ! -e "${pending_file}" ]]; then
  exit 0
fi
# Also retry deployment when lego already renewed but a previous copy/reload failed.
touch "${pending_file}"
trap 'rm -f "${cert_file}.new" "${key_file}.new"' EXIT
install -o root -g trojan -m 0644 "${cert}" "${cert_file}.new"
install -o root -g trojan -m 0640 "${key}" "${key_file}.new"
mv -f "${cert_file}.new" "${cert_file}"
mv -f "${key_file}.new" "${key_file}"
"${trojan_bin}" -t -c "${config_file}"
if systemctl is-active --quiet trojan.service; then
  # ExecReload sends SIGUSR1: existing sessions retain their SSL context.
  systemctl reload trojan.service
fi
rm -f "${pending_file}"
EOF
}

write_renewal_service() {
  [[ -n "${LEGO_BIN}" && -x "${LEGO_BIN}" ]] || die "未找到 lego，可先执行 apt-get install lego。"
  render_renewal_script >"${RENEW_SCRIPT}"
  bash -n "${RENEW_SCRIPT}"
  chmod 0750 "${RENEW_SCRIPT}"
  cat >"/etc/systemd/system/${RENEW_SERVICE}" <<EOF
[Unit]
Description=Renew Trojan TLS certificate
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=600s
ExecStart=${RENEW_SCRIPT}
EOF
  cat >"/etc/systemd/system/${RENEW_TIMER}" <<EOF
[Unit]
Description=Daily Trojan TLS certificate renewal check

[Timer]
OnCalendar=*-*-* 03:17:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable "${RENEW_TIMER}" >/dev/null
}

write_service() {
  cat >"/etc/systemd/system/${SERVICE}" <<EOF
[Unit]
Description=Trojan-GFW server
Documentation=https://trojan-gfw.github.io/trojan/config.html
After=network-online.target nss-lookup.target ${FALLBACK_SERVICE}
Requires=${FALLBACK_SERVICE}
Wants=network-online.target

[Service]
Type=simple
User=trojan
Group=trojan
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ExecStart=${BINARY} ${CONFIG_FILE}
ExecReload=/bin/kill -USR1 \$MAINPID
Restart=on-failure
RestartSec=2s
LimitNOFILE=51200
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "${SERVICE}" >/dev/null
}

config_test() { "${BINARY}" -t -c "${CONFIG_FILE}" >/dev/null; }

port_ready() {
  local pid
  pid="$(systemctl show --property MainPID --value "${SERVICE}")"
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
  ss -H -ltnp "sport = :${PORT}" 2>/dev/null | awk -v pid="${pid}" '$1=="LISTEN" && $0 ~ ("pid=" pid ",") {ok=1} END{exit !ok}'
}

port_in_use() {
  local listeners
  listeners="$(ss -H -ltn "sport = :$1")" || die "无法检查 TCP $1 监听状态。"
  [[ -n "${listeners}" ]]
}

service_diagnostics() {
  warn "最近的 Trojan 服务日志："
  # A previous configuration may have logged credentials.
  journalctl -u "${SERVICE}" -n 80 --no-pager -o cat |
    awk '!/authenticated as |authenticated by |incorrect password/' >&2 || true
  warn "请确认域名、TCP ${PORT}、防火墙目标和证书权限；ACME 需要 TCP 80。"
}

restore_previous_install() {
  local rc=$? path backup_path
  trap - EXIT
  if ((INSTALL_RESTORE)); then
    if ((BBR_CHANGED)); then
      sysctl -w "net.ipv4.tcp_congestion_control=${BBR_BEFORE_CC}" >/dev/null 2>&1 || true
      sysctl -w "net.core.default_qdisc=${BBR_BEFORE_QDISC}" >/dev/null 2>&1 || true
    fi
    systemctl stop "${SERVICE}" "${FALLBACK_SERVICE}" >/dev/null 2>&1 || true
    if [[ -n "${INSTALL_BACKUP_DIR}" ]]; then
      for path in "${CONFIG_FILE}" "${CERT_FILE}" "${KEY_FILE}"; do rm -f "${path}"; done
      [[ -f "${INSTALL_BACKUP_DIR}/server.json" ]] && cp -p "${INSTALL_BACKUP_DIR}/server.json" "${CONFIG_FILE}"
      [[ -f "${INSTALL_BACKUP_DIR}/cert.pem" ]] && cp -p "${INSTALL_BACKUP_DIR}/cert.pem" "${CERT_FILE}"
      [[ -f "${INSTALL_BACKUP_DIR}/key.pem" ]] && cp -p "${INSTALL_BACKUP_DIR}/key.pem" "${KEY_FILE}"
    fi
    if ((BINARY_PREEXISTED)) && [[ -s "${BINARY_BACKUP}" ]]; then cp -p "${BINARY_BACKUP}" "${BINARY}"; fi
    if ((FRESH_INSTALL)); then
      if ((USER_CREATED)); then
        userdel trojan >/dev/null 2>&1 || true
      fi
      if ((BBR_CREATED)); then
        [[ -z "${BBR_OLD_CC}" ]] || sysctl -w "net.ipv4.tcp_congestion_control=${BBR_OLD_CC}" >/dev/null 2>&1 || true
        [[ -z "${BBR_OLD_QDISC}" ]] || sysctl -w "net.core.default_qdisc=${BBR_OLD_QDISC}" >/dev/null 2>&1 || true
        rm -f /etc/sysctl.d/99-trojan-installer-bbr.conf
      fi
      if (( ! BINARY_PREEXISTED )); then rm -f "${BINARY}"; fi
      rm -f "/etc/systemd/system/${SERVICE}" "/etc/systemd/system/${FALLBACK_SERVICE}" \
        "/etc/systemd/system/${RENEW_SERVICE}" "/etc/systemd/system/${RENEW_TIMER}" "${RENEW_SCRIPT}"
      systemctl daemon-reload >/dev/null 2>&1 || true
      rm -f "${CONFIG_FILE}" "${CERT_FILE}" "${KEY_FILE}"
      rm -rf -- "${STATIC_DIR}" "${LEGO_DIR}"
      [[ -d "${CONFIG_DIR}" ]] && rmdir "${CONFIG_DIR}" 2>/dev/null || true
      rm -rf -- "${STATE_DIR}"
      if ((USER_CREATED)); then rm -rf -- "${HOME_DIR}"; fi
    elif [[ -n "${INSTALL_BACKUP_DIR}" ]]; then
      for path in \
        "/etc/systemd/system/${SERVICE}" "/etc/systemd/system/${FALLBACK_SERVICE}" \
        "/etc/systemd/system/${RENEW_SERVICE}" "/etc/systemd/system/${RENEW_TIMER}" \
        "${RENEW_SCRIPT}" "/etc/sysctl.d/99-trojan-installer-bbr.conf" \
        "${STATIC_DIR}" "${LEGO_DIR}" "${STATE_DIR}"; do
        backup_path="${INSTALL_BACKUP_DIR}/managed${path}"
        rm -rf -- "${path}"
        if [[ -e "${backup_path}" ]]; then
          mkdir -p "$(dirname "${path}")"
          cp -a "${backup_path}" "${path}"
        fi
      done
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if ((PREV_FALLBACK_ACTIVE)); then systemctl start "${FALLBACK_SERVICE}" >/dev/null 2>&1 || true; fi
    if ((PREV_SERVICE_ACTIVE)); then systemctl start "${SERVICE}" >/dev/null 2>&1 || true; fi
    if ((PREV_RENEW_ACTIVE)); then systemctl start "${RENEW_TIMER}" >/dev/null 2>&1 || true; else systemctl stop "${RENEW_TIMER}" >/dev/null 2>&1 || true; fi
    if ((PREV_RENEW_SERVICE_ACTIVE)); then systemctl start "${RENEW_SERVICE}" >/dev/null 2>&1 || true; fi
    if ((PREV_FALLBACK_ENABLED)); then systemctl enable "${FALLBACK_SERVICE}" >/dev/null 2>&1 || true; else systemctl disable "${FALLBACK_SERVICE}" >/dev/null 2>&1 || true; fi
    if ((PREV_SERVICE_ENABLED)); then systemctl enable "${SERVICE}" >/dev/null 2>&1 || true; else systemctl disable "${SERVICE}" >/dev/null 2>&1 || true; fi
    if ((PREV_RENEW_ENABLED)); then systemctl enable "${RENEW_TIMER}" >/dev/null 2>&1 || true; else systemctl disable "${RENEW_TIMER}" >/dev/null 2>&1 || true; fi
  fi
  exit "${rc}"
}

local_selftest() (
  trap - ERR
  local dir client_port client_pid="" code="" i
  dir="$(mktemp -d /tmp/trojan-selftest.XXXXXXXX)"
  cleanup() { [[ -z "${client_pid}" ]] || kill "${client_pid}" 2>/dev/null || true; [[ -z "${client_pid}" ]] || wait "${client_pid}" 2>/dev/null || true; rm -rf -- "${dir}"; }
  trap cleanup EXIT
  if ((STATIC_PAGE)); then
    code="$(curl -q --proto '=https' --tlsv1.2 --noproxy '*' --silent --show-error \
      --connect-timeout 5 --max-time 15 --resolve "${DOMAIN}:${PORT}:127.0.0.1" \
      --output "${dir}/page" --write-out '%{http_code}' "https://${DOMAIN}:${PORT}/" 2>"${dir}/https.log")" || true
    [[ "${code}" == 200 ]] && grep -Fq '<body>asdfq</body>' "${dir}/page" || { warn "本机 HTTPS 静态页自测失败（HTTP ${code}）。"; cat "${dir}/https.log" >&2 || true; return 1; }
  fi
  client_port=$((22000 + RANDOM % 20000))
  cat >"${dir}/client.json" <<EOF
{
  "run_type":"client", "local_addr":"127.0.0.1", "local_port":${client_port},
  "remote_addr":"127.0.0.1", "remote_port":${PORT}, "password":["${PASSWORD}"], "log_level":1,
  "ssl":{"verify":true,"verify_hostname":true,"cert":"/etc/ssl/certs/ca-certificates.crt","sni":"${DOMAIN}","alpn":["http/1.1"],"reuse_session":true,"session_ticket":false},
  "tcp":{"prefer_ipv4":true,"no_delay":true,"keep_alive":true}
}
EOF
  "${BINARY}" -c "${dir}/client.json" >"${dir}/client.log" 2>&1 & client_pid=$!
  for ((i=0; i<15; i++)); do
    ss -H -ltn 2>/dev/null | awk -v p=":${client_port}" '$4 ~ (p "$" ) || $5 ~ (p "$" ) {ok=1} END{exit !ok}' && break
    kill -0 "${client_pid}" 2>/dev/null || break
    sleep 1
  done
  ss -H -ltn 2>/dev/null | awk -v p=":${client_port}" '$4 ~ (p "$" ) || $5 ~ (p "$" ) {ok=1} END{exit !ok}' || { warn "本机 Trojan 客户端未就绪。"; cat "${dir}/client.log" >&2; return 1; }
  code="$(curl -q --proto '=https' --tlsv1.2 --noproxy '' --socks5-hostname "127.0.0.1:${client_port}" \
    --silent --show-error --connect-timeout 5 --max-time 20 --retry 1 --retry-delay 1 --retry-max-time 31 \
    --output /dev/null --write-out '%{http_code}' https://www.google.com/generate_204 2>"${dir}/proxy.log")" || { warn "本机 Trojan 代理出站自测失败。"; cat "${dir}/proxy.log" >&2; cat "${dir}/client.log" >&2; return 1; }
  [[ "${code}" == 204 ]] || { warn "本机代理自测返回 HTTP ${code}，预期 204。"; return 1; }
  info "本机 Trojan TLS、认证、SOCKS 和 Google HTTP 204 自测通过。"
)

installed_passwords() {
  python3 - "$CONFIG_FILE" <<'PYJSON'
import json, re, sys
with open(sys.argv[1]) as stream:
    config = json.load(stream)
values = config.get("password")
if config.get("run_type") != "server" or not isinstance(values, list) or not values:
    raise SystemExit("缺少 Trojan 服务端 password 数组。")
for value in values:
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9._-]{6,128}", value):
        raise SystemExit("原密码格式不受支持。")
    print(value)
PYJSON
}

validate_passwords() {
  local LC_ALL=C value
  local -A seen=()
  PASSWORDS=()
  for value in "$@"; do
    value="${value%$'\r'}"
    [[ -n "$value" ]] || die "指定的密码不能为空，已取消。"
    [[ "$value" =~ ^[A-Za-z0-9._-]{6,128}$ ]] || die "密码须为 6–128 位，只允许字母、数字、点、下划线和短横线。"
    [[ -z "${seen[$value]:-}" ]] || continue
    seen[$value]=1
    PASSWORDS+=("$value")
  done
  ((${#PASSWORDS[@]})) || die "指定的密码不能为空，已取消。"
  PASSWORD="${PASSWORDS[0]}"
}

read_password_file() {
  local path="$1" contents=""
  local -a lines=()
  [[ -f "$path" && -r "$path" ]] || die "无法读取密码文件：$path"
  if IFS= read -r -d '' contents <"$path"; then die "密码文件含有 NUL 字符。"; fi
  mapfile -t lines <<<"${contents%$'\n'}"
  validate_passwords "${lines[@]}"
}

collect_passwords() {
  local value="" saved generate=1
  PASSWORDS=()
  [[ -z "$ADD_PASS" || ( -z "$PASSWORD_FILE" && "$PASSWORD_FROM_STDIN" == 0 ) ]] &&
    [[ -z "$PASSWORD_FILE" || "$PASSWORD_FROM_STDIN" == 0 ]] ||
    die "请只选择一种密码输入方式。"
  if [[ -n "$PASSWORD_FILE" ]]; then
    read_password_file "$PASSWORD_FILE"
  elif ((PASSWORD_FROM_STDIN)); then
    IFS= read -rs value || [[ -n "$value" ]] || die "未从标准输入读取到密码。"
    validate_passwords "$value"
  elif [[ -n "$ADD_PASS" ]]; then
    local -a values
    IFS=, read -ra values <<<"$ADD_PASS"
    validate_passwords "${values[@]}"
  fi
  if [[ "$ACTION" == set-port ]]; then
    generate=0
  elif [[ "$ACTION" == add-password ]]; then
    ((${#PASSWORDS[@]})) || die "请用 --add-pass、--password-file 或 --password-stdin 提供密码。"
    generate=0
  elif ((${#PASSWORDS[@]} == 0)) && [[ -n "$PASSWORD" ]]; then
    validate_passwords "$PASSWORD"
    generate=0
  elif ((${#PASSWORDS[@]} == 0)) && [[ -s "$CONFIG_FILE" && -f "$STATE_FILE" ]]; then
    saved="$(installed_passwords)" || die "无法安全读取原密码，请检查 $CONFIG_FILE 或显式提供密码文件。"
    mapfile -t PASSWORDS <<<"$saved"
    validate_passwords "${PASSWORDS[@]}"
    info "已沿用原配置中的 ${#PASSWORDS[@]} 个密码。"
    generate=0
  fi
  # Keep the imported password first so existing clients and the self-test use it.
  if ((generate)); then
    GENERATED_PASSWORD="$(openssl rand -hex 8)"
    validate_passwords "${PASSWORDS[@]}" "$GENERATED_PASSWORD"
  fi
  for value in "${PASSWORDS[@]}"; do
    if ((${#value} < 12)); then
      warn "已接受短密码，建议仅用于迁移。新密码建议使用随机长密码。"
      break
    fi
  done
}

password_help() {
  info "服务配置：$CONFIG_FILE"
  info "密码位置：password 数组"
  info "配置中的密码数：${#PASSWORDS[@]}"
  local script="${BASH_SOURCE[0]:-}" cached="$STATE_DIR/install.sh"
  if [[ -f "$script" && ! "$script" -ef "$cached" ]]; then
    install -d -m 0700 "$STATE_DIR"
    install -m 0700 -- "$script" "$cached.tmp.$$"
    mv -f -- "$cached.tmp.$$" "$cached"
  fi
  if [[ -f "$cached" && -f "$script" ]]; then
    info "追加密码：sudo bash $cached add-password --add-pass 'newPass1,newPass2'"
    info "刷新所有二维码：sudo bash $cached passwords"
    info "修改端口：sudo bash $cached set-port --port PORT"
  else
    info "追加密码：curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- add-password --add-pass 'newPass1,newPass2'"
    info "刷新二维码时将 add-password 及其参数换成 passwords。"
  fi
}

restart_and_check_listener() {
  systemctl restart "$SERVICE" || return 1
  local attempt
  for ((attempt=0; attempt<10; attempt++)); do
    sleep 1
    if systemctl is-active --quiet "$SERVICE" && port_ready; then return 0; fi
  done
  return 1
}

configure_existing() (
  require_root
  [[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" && ! -L "$CONFIG_DIR" ]] || die "请检查已有服务配置 $CONFIG_FILE。"
  collect_passwords
  local existing active=0 backup work old_port requested="$PORT" passwords_changed=0
  local -a old=()
  load_installed_port
  old_port="$PORT"
  if ((PORT_REQUESTED)); then
    PORT="$requested"
    validate_port
  fi
  existing="$(installed_passwords)" || die "无法识别现有密码配置，已取消。"
  mapfile -t old <<<"$existing"
  validate_passwords "${old[@]}" "${PASSWORDS[@]}"
  if [[ "$(printf '%s\n' "${PASSWORDS[@]}")" != "$existing" ]]; then
    passwords_changed=1
  fi
  if [[ "$PORT" != "$old_port" ]]; then
    if port_in_use "$PORT"; then die "TCP $PORT 已被其他进程占用，已取消修改。"; fi
    info "TCP 端口将从 $old_port 改为 $PORT。请确认防火墙已放行 TCP $PORT。"
  elif (( ! passwords_changed )); then
    info "配置已是目标值，跳过重启。"
    show_passwords
    return 0
  fi
  case "$(systemctl is-active "$SERVICE")" in
    active) active=1 ;;
    inactive) info "服务已停止，新配置在下次启动时生效。" ;;
    *) die "服务状态异常，请先检查 $SERVICE。" ;;
  esac
  work="$(mktemp -d "$CONFIG_DIR/.passwords.XXXXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  install -d -m 0700 "$BACKUP_DIR"
  backup="$(mktemp -d "$BACKUP_DIR/passwords.XXXXXXXX")"
  cp -p -- "$CONFIG_FILE" "$backup/"
  info "已备份原配置到 $backup"
  printf '%s\n' "${PASSWORDS[@]}" | python3 -c '
import json, sys
with open(sys.argv[1]) as stream:
    config = json.load(stream)
config["local_port"] = int(sys.argv[2])
config["password"] = sys.stdin.read().splitlines()
print(json.dumps(config, indent=4, ensure_ascii=False))
' "$CONFIG_FILE" "$PORT" >"$work/server.json"
  chown root:trojan "$work/server.json"
  chmod 0640 "$work/server.json"
  "$BINARY" -t -c "$work/server.json" >/dev/null || die "Trojan 配置检查失败。"
  mv -f -- "$work/server.json" "$CONFIG_FILE"
  if ((active)) && ! restart_and_check_listener; then
    cp -p -- "$backup/server.json" "$work/old"
    mv -f -- "$work/old" "$CONFIG_FILE"
    PORT="$old_port"
    restart_and_check_listener || warn "请检查原服务：$SERVICE"
    die "Trojan 重启失败，已恢复原配置。"
  fi
  if [[ "$old_port" != "$PORT" && -f "$STATE_FILE" ]]; then
    sed -i -e "1iport=$PORT" -e '/^port=/d' "$STATE_FILE"
  fi
  info "配置已更新，TCP $PORT。"
  if [[ "$PORT" != "$old_port" ]]; then info "请用新二维码更新客户端端口。"; fi
  show_passwords
)

connection_uri() {
  local value="${1:-$PASSWORD}" suffix="${2:-}"
  printf 'trojan://%s@%s:%s?peer=%s&allowInsecure=0#trojan%s\n' "$value" "$DOMAIN" "$PORT" "$DOMAIN" "$suffix"
}

export_connections() {
  local base="/root/trojan-$DOMAIN" uri value suffix png index=0
  info "当前配置：$DOMAIN TCP $PORT"
  local out="$base.txt" temp title
  temp="$(mktemp "$out.XXXXXXXX")"
  printf 'Trojan\nDomain: %s\nPort: %s (TCP)\nSNI: %s\n' "$DOMAIN" "$PORT" "$DOMAIN" >"$temp"
  for value in "${PASSWORDS[@]}"; do
    ((index+=1))
    suffix=""
    if ((index > 1)); then suffix="-$index"; fi
    uri="$(connection_uri "$value" "$suffix")"
    png="$base$suffix.png"
    title="密码 $index"
    if [[ "$value" == "$GENERATED_PASSWORD" ]]; then title+="（自动生成）"; fi
    printf '\n%s\nPassword: %s\nURI: %s\n' "$title" "$value" "$uri" >>"$temp"
    if [[ -t 1 ]]; then
      printf '\n%s: %s\n%s\n' "$title" "$value" "$uri"
      printf '%s' "$uri" | qrencode -t UTF8 -m 2 || warn "终端二维码显示失败。"
    fi
    rm -f -- "$png"
    if printf '%s' "$uri" | qrencode -o "$png" -m 4 -s 6; then
      chmod 0600 "$png"
      info "$title 二维码：$png"
    else
      warn "二维码生成失败，可使用 $out 中的 URI。"
    fi
  done
  # Remove obsolete numbered exports after a manual edit reduces the list.
  for png in "$base"-[0-9]*.png; do
    [[ -f "$png" ]] || continue
    suffix="${png#"$base"-}"
    suffix="${suffix%.png}"
    if [[ "$suffix" =~ ^[1-9][0-9]{0,8}$ ]] && ((suffix > index)); then
      rm -f -- "$png"
    fi
  done
  mv -f -- "$temp" "$out"
  info "全部密码和 Shadowrocket 链接：$out（权限 600）"
  password_help
}

show_passwords() {
  require_root
  local saved
  load_installed_port
  saved="$(installed_passwords)" || die "无法读取 $CONFIG_FILE。"
  mapfile -t PASSWORDS <<<"$saved"
  validate_passwords "${PASSWORDS[@]}"
  if [[ -z "$DOMAIN" && -f "$STATE_FILE" ]]; then
    DOMAIN="$(sed -n 's/^domain=//p' "$STATE_FILE" | head -n1)"
  fi
  if [[ -z "$DOMAIN" && -f "$RENEW_SCRIPT" ]]; then
    DOMAIN="$(sed -n 's/^domain=//p' "$RENEW_SCRIPT" | head -n1)"
  fi
  if ! valid_domain "$DOMAIN"; then
    password_help
    warn "无法识别已安装域名，可用 passwords --domain 域名 重新生成链接和二维码。"
    return 0
  fi
  export_connections
}


print_connection() {
  info "Trojan 本机自测通过，$DOMAIN TCP $PORT。"
  ((STATIC_PAGE)) && info "静态页：https://$DOMAIN:$PORT/"
  info "请放行 TCP 80 和 TCP $PORT，并在 Shadowrocket 验证公网连接。"
  export_connections
}

install_trojan() {
  require_root; check_platform
  info "安装器版本：${SCRIPT_VERSION}（请求 Trojan-GFW：${REQUESTED_TROJAN_VERSION}）"
  collect_identity
  validate_identity
  validate_port
  validate_requested_version
  install_prerequisites </dev/null
  require_command curl; require_command openssl; require_command lego; require_command python3; require_command ss; require_command systemctl
  LEGO_BIN="$(command -v lego)"
  validate_inputs
  resolve_release
  validate_dns
  confirm_existing
  preflight_certificate
  info "请在 GCP 和主机防火墙放行 TCP 80（证书验证）及 TCP ${PORT}（Trojan）。"
  if [[ ! -e "${CONFIG_FILE}" && ! -e "${BINARY}" && \
        ! -e "/etc/systemd/system/${SERVICE}" && \
        ! -e "/etc/systemd/system/${FALLBACK_SERVICE}" && \
        ! -e "${STATE_FILE}" && ! -e "${STATIC_DIR}" && ! -e "${LEGO_DIR}" && \
        ! -e "${HOME_DIR}" && ! -e "/etc/sysctl.d/99-trojan-installer-bbr.conf" ]]; then
    FRESH_INSTALL=1
  fi
  backup_existing
  PREV_SERVICE_ACTIVE=0; PREV_FALLBACK_ACTIVE=0; PREV_RENEW_ACTIVE=0; PREV_RENEW_SERVICE_ACTIVE=0
  PREV_SERVICE_ENABLED=0; PREV_FALLBACK_ENABLED=0; PREV_RENEW_ENABLED=0; NEW_SERVICES_STARTED=0
  systemctl is-active --quiet "${SERVICE}" 2>/dev/null && PREV_SERVICE_ACTIVE=1 || true
  systemctl is-active --quiet "${FALLBACK_SERVICE}" 2>/dev/null && PREV_FALLBACK_ACTIVE=1 || true
  systemctl is-active --quiet "${RENEW_TIMER}" 2>/dev/null && PREV_RENEW_ACTIVE=1 || true
  systemctl is-active --quiet "${RENEW_SERVICE}" 2>/dev/null && PREV_RENEW_SERVICE_ACTIVE=1 || true
  systemctl is-enabled --quiet "${SERVICE}" 2>/dev/null && PREV_SERVICE_ENABLED=1 || true
  systemctl is-enabled --quiet "${FALLBACK_SERVICE}" 2>/dev/null && PREV_FALLBACK_ENABLED=1 || true
  systemctl is-enabled --quiet "${RENEW_TIMER}" 2>/dev/null && PREV_RENEW_ENABLED=1 || true
  systemctl stop "${RENEW_TIMER}" >/dev/null 2>&1 || true
  systemctl stop "${RENEW_SERVICE}" >/dev/null 2>&1 || true
  INSTALL_RESTORE=1
  trap restore_previous_install EXIT
  USER_PREEXISTED=1; BINARY_PREEXISTED=1
  if id trojan >/dev/null 2>&1; then
    USER_PREEXISTED=1
  else
    USER_PREEXISTED=0
    USER_CREATED=1
    useradd --system --home-dir "${HOME_DIR}" --create-home --shell /usr/sbin/nologin trojan
  fi
  if systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then systemctl stop "${SERVICE}"; fi
  if systemctl is-active --quiet "${FALLBACK_SERVICE}" 2>/dev/null; then systemctl stop "${FALLBACK_SERVICE}"; fi
  [[ -e "${BINARY}" ]] || BINARY_PREEXISTED=0
  if [[ -r "${STATE_FILE}" ]] && grep -qx 'bbr_created=1' "${STATE_FILE}"; then
    BBR_CREATED=1
    BBR_OLD_CC="$(sed -n 's/^bbr_old_cc=//p' "${STATE_FILE}" | head -n1)"
    BBR_OLD_QDISC="$(sed -n 's/^bbr_old_qdisc=//p' "${STATE_FILE}" | head -n1)"
  fi
  write_state
  if port_in_use "${PORT}"; then
    die "TCP ${PORT} 已被其他进程占用；请检查 ss -ltnp 或使用 --port 8443。"
  fi
  if port_in_use "${FALLBACK_PORT}"; then
    die "本机回落端口 18080 已被其他进程占用；请先检查 ss -ltnp 并释放端口。"
  fi
  download_binary
  configure_bbr
  install -d -m 0700 "${STATE_DIR}"
  write_state
  write_static_page
  write_fallback_service
  NEW_SERVICES_STARTED=1
  obtain_certificate
  sync_certificate
  write_config
  config_test || die "Trojan 配置检查失败；未生成连接信息。"
  write_service
  write_renewal_service
  systemctl start "${FALLBACK_SERVICE}"
  systemctl start "${SERVICE}" || { service_diagnostics; die "Trojan 服务启动失败；未生成连接信息。"; }
  sleep 1
  if ! systemctl is-active --quiet "${SERVICE}" || ! port_ready; then service_diagnostics; systemctl stop "${SERVICE}" || true; die "Trojan 未稳定监听 TCP ${PORT}；未生成连接信息。"; fi
  if ! local_selftest; then die "本机 Trojan 功能自测未通过；将尝试回滚本次安装，未生成连接信息。"; fi
  write_state
  if ! systemctl enable --now "${RENEW_TIMER}" >/dev/null; then
    warn "证书自动续期 timer 启动失败；Trojan 服务已可用，请稍后检查 ${RENEW_TIMER}。"
  fi
  INSTALL_RESTORE=0
  trap - EXIT
  print_connection
}

update_trojan() {
  require_root; check_platform
  [[ -x "${BINARY}" && -s "${CONFIG_FILE}" ]] || die "未找到已安装的 Trojan 程序和配置；请先执行 install。"
  load_installed_port
  resolve_release
  backup_existing
  download_binary
  if ! config_test; then
    [[ -s "${BINARY_BACKUP}" ]] && cp -p "${BINARY_BACKUP}" "${BINARY}"
    die "更新后配置检查失败，服务未重启。"
  fi
  if systemctl is-active --quiet "${SERVICE}"; then
    if ! systemctl restart "${SERVICE}"; then
      [[ -s "${BINARY_BACKUP}" ]] && cp -p "${BINARY_BACKUP}" "${BINARY}"
      systemctl restart "${SERVICE}" || true
      die "更新后 Trojan 无法启动，已尝试恢复旧二进制。"
    fi
    sleep 1
    if ! systemctl is-active --quiet "${SERVICE}" || ! port_ready; then
      [[ -s "${BINARY_BACKUP}" ]] && cp -p "${BINARY_BACKUP}" "${BINARY}"
      systemctl restart "${SERVICE}" || true
      die "更新后 Trojan 未稳定监听 TCP ${PORT}，已尝试恢复旧二进制。"
    fi
    info "更新完成；已保留现有配置和密码，请使用现有客户端验证。"
  else
    info "更新完成；服务原先处于停止状态，未自动启动。"
  fi
}

uninstall_trojan() {
  require_root
  if (( ! YES )); then local answer; read -r -p "这会停止并删除 Trojan 服务，继续？[y/N] " answer || die "已取消。"; [[ "${answer}" =~ ^[Yy]$ ]] || die "已取消。"; fi
  local user_preexisted=1 binary_preexisted=1 bbr_created=0 bbr_old_cc="" bbr_old_qdisc="" binary_backup="" backup_dir="" installed_domain=""
  [[ -r "${STATE_FILE}" ]] && grep -qx 'user_preexisted=0' "${STATE_FILE}" && user_preexisted=0
  [[ -r "${STATE_FILE}" ]] && grep -qx 'binary_preexisted=0' "${STATE_FILE}" && binary_preexisted=0
  [[ -r "${STATE_FILE}" ]] && grep -qx 'bbr_created=1' "${STATE_FILE}" && bbr_created=1
  if [[ -r "${STATE_FILE}" ]]; then
    bbr_old_cc="$(sed -n 's/^bbr_old_cc=//p' "${STATE_FILE}" | head -n1)"
    bbr_old_qdisc="$(sed -n 's/^bbr_old_qdisc=//p' "${STATE_FILE}" | head -n1)"
    binary_backup="$(sed -n 's/^binary_backup=//p' "${STATE_FILE}" | head -n1)"
    backup_dir="$(sed -n 's/^backup_dir=//p' "${STATE_FILE}" | head -n1)"
    installed_domain="$(sed -n 's/^domain=//p' "${STATE_FILE}" | head -n1)"
  fi
  systemctl disable --now "${SERVICE}" >/dev/null 2>&1 || true
  systemctl disable --now "${FALLBACK_SERVICE}" >/dev/null 2>&1 || true
  systemctl disable --now "${RENEW_TIMER}" >/dev/null 2>&1 || true
  systemctl stop "${RENEW_SERVICE}" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${SERVICE}" "/etc/systemd/system/${FALLBACK_SERVICE}" \
    "/etc/systemd/system/${RENEW_SERVICE}" "/etc/systemd/system/${RENEW_TIMER}" "${RENEW_SCRIPT}"
  systemctl daemon-reload
  rm -f "${CONFIG_FILE}" "${CERT_FILE}" "${KEY_FILE}"
  if [[ -r "${STATE_FILE}" ]] && grep -Eq '^state_version=[12]$' "${STATE_FILE}"; then
    rm -rf -- "${STATIC_DIR}" "${LEGO_DIR}"
    if ((user_preexisted == 0)); then
      userdel trojan >/dev/null 2>&1 || true
      rm -rf -- "${HOME_DIR}"
    fi
  fi
  [[ -d "${CONFIG_DIR}" ]] && rmdir "${CONFIG_DIR}" 2>/dev/null || true
  rm -rf -- "${STATE_DIR}"
  if ((binary_preexisted == 0)); then
    rm -f "${BINARY}"
  elif [[ -s "${binary_backup}" ]]; then
    cp -p "${binary_backup}" "${BINARY}"
  fi
  if ((bbr_created)); then
    [[ -z "${bbr_old_cc}" ]] || sysctl -w "net.ipv4.tcp_congestion_control=${bbr_old_cc}" >/dev/null 2>&1 || true
    [[ -z "${bbr_old_qdisc}" ]] || sysctl -w "net.core.default_qdisc=${bbr_old_qdisc}" >/dev/null 2>&1 || true
    rm -f /etc/sysctl.d/99-trojan-installer-bbr.conf
  fi
  if (( ! KEEP_CREDENTIALS )); then
    if valid_domain "$installed_domain"; then
      local base="/root/trojan-$installed_domain" credential_file suffix
      rm -f -- "$base.txt" "$base.png"
      for credential_file in "$base"-[0-9]*.png; do
        suffix="${credential_file#"$base"-}"
        if [[ "$suffix" =~ ^[0-9]+\.png$ ]]; then rm -f -- "$credential_file"; fi
      done
    fi
    rm -rf -- "${BACKUP_DIR}"
    info "Trojan 已卸载；安装器生成的 URI、二维码和配置备份已删除。依赖包、DNS 和 Google Cloud 防火墙规则仍保留。"
  else
    info "Trojan 已卸载；已保留本次生成的 URI、二维码和配置备份。依赖包、DNS 和 Google Cloud 防火墙规则仍保留。"
  fi
}

service_action() { require_root; systemctl "${ACTION}" "${SERVICE}"; }

main() {
  parse_args "$@"
  if [[ "$ACTION" == set-port ]] && (( ! PORT_REQUESTED )); then die "请提供 --port PORT。"; fi
  if [[ -n "$ADD_PASS" && "$ACTION" != install && "$ACTION" != add-password && "$ACTION" != set-port ]]; then
    die "--add-pass 仅可用于安装或追加密码。"
  fi
  if ((EUID == 0)) && [[ "$ACTION" != status ]]; then
    require_command flock
    exec 7>"/run/${SCRIPT_NAME}.lock"
    flock -n 7 || die "此协议已有管理操作正在执行。"
  fi
  if [[ "$ACTION" == install && -f "$CONFIG_FILE" && "$YES" == 0 ]]; then
    if ((PORT_REQUESTED)) && { ((SHORT_FORM)) || [[ -n "$ADD_PASS" || -z "$DOMAIN$EMAIL" ]]; }; then
      ACTION=set-port
      DOMAIN=""
    elif [[ -n "$ADD_PASS" ]]; then
      ACTION=add-password
      DOMAIN=""
    elif ((SHORT_FORM)) && [[ -z "$PASSWORD_FILE" && "$PASSWORD_FROM_STDIN" == 0 ]]; then
      ACTION=passwords
      DOMAIN=""
    fi
  fi
  case "${ACTION}" in
    set-port|add-password) configure_existing ;;
    passwords) show_passwords ;;
    install) install_trojan ;;
    update) update_trojan ;;
    uninstall) uninstall_trojan ;;
    start|stop|restart|status) service_action ;;
    *) die "不支持的操作：${ACTION}" ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
