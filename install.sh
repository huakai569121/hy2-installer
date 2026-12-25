#!/usr/bin/env bash
# ==============================================================================
# Hysteria2 服务端一键安装 / 管理脚本
#
# 官方资源：
#   - 版本 API : https://api.hy2.io/v1/update
#   - 内核主源 : https://download.hysteria.network/app/latest/
#   - 内核备用 : https://github.com/apernet/hysteria/releases
#   - 配置文档 : https://hysteria.network/docs/advanced/Full-Server-Config/
#   - URI 规范 : https://hysteria.network/docs/developers/URI-Scheme/
#
# 用法：
#   bash install.sh          启动交互式菜单
#   bash install.sh --help   显示帮助
#
# 特性：
#   - 官方源下载内核，先校验再替换，更新失败自动回滚
#   - ACME 自动证书（HTTP-01 / Cloudflare DNS-01）或自签名证书二选一
#   - 原生端口跳跃（listen 范围，由内核自动管理防火墙规则）
#   - systemd 托管，唯一启动入口，避免端口冲突
# ==============================================================================

set -euo pipefail

INSTALL_DIR="/root/hy3"
SERVICE_NAME="hysteria.service"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}"
SHORTCUT="/usr/local/bin/hy2"
# 管理脚本自身的更新源；fork 后改这一行即可指向你自己的仓库
REPO_RAW_URL="https://raw.githubusercontent.com/huakai569121/hy2-installer/main/install.sh"
BIN_PATH=""
ARCH=""
LATEST_VERSION=""
OS_ID=""
PKG_MANAGER=""

# ------------------------------------------------------------------------------
# 基础工具
# ------------------------------------------------------------------------------
info()  { printf '\033[32m[INFO]\033[0m  %s\n' "$*"; }
warn()  { printf '\033[33m[WARN]\033[0m  %s\n' "$*"; }
error() { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
die()   { error "$*"; exit 1; }

prompt() {
  local answer=""
  read -r -p "$1" answer || true
  printf '%s' "$answer"
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 用户执行此脚本（sudo -i）。"
}

detect_os() {
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release，不支持该系统。"
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-}"
  case "${OS_ID}" in
    debian|ubuntu|linuxmint|pop|raspbian) PKG_MANAGER="apt" ;;
    centos|rhel|rocky|almalinux|fedora|ol) PKG_MANAGER="yum" ;;
    *) die "不支持的操作系统：${OS_ID}（仅支持 Debian/Ubuntu 与 RHEL 系）。" ;;
  esac
}

detect_arch() {
  local m
  m="$(uname -m)"
  case "${m}" in
    x86_64|amd64)          ARCH="amd64" ;;
    aarch64|armv8)         ARCH="arm64" ;;
    i386|i686)             ARCH="386" ;;
    armv5tel|armv5)        ARCH="armv5" ;;
    armv6l|armv7l|armv7)   ARCH="arm" ;;
    mipsle)                ARCH="mipsle" ;;
    s390x)                 ARCH="s390x" ;;
    loongarch64)           ARCH="loong64" ;;
    riscv64)               ARCH="riscv64" ;;
    *) die "不支持的 CPU 架构：${m}" ;;
  esac
  BIN_PATH="${INSTALL_DIR}/hysteria-linux-${ARCH}"
}

install_deps() {
  local required=(wget openssl jq iptables systemctl)
  local missing=0 cmd
  for cmd in "${required[@]}"; do
    command -v "${cmd}" >/dev/null 2>&1 || missing=1
  done
  command -v ss >/dev/null 2>&1 || command -v netstat >/dev/null 2>&1 || missing=1
  [[ "${missing}" -eq 0 ]] && return 0

  info "检查并安装依赖..."
  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq wget openssl ca-certificates iproute2 procps psmisc jq iptables systemd
  else
    local pm="yum"
    command -v dnf >/dev/null 2>&1 && pm="dnf"
    "${pm}" install -y wget openssl ca-certificates iproute procps-ng psmisc jq iptables systemd
  fi
}

get_installed_version() {
  if [[ -x "${BIN_PATH}" ]]; then
    "${BIN_PATH}" version 2>/dev/null | grep -m1 -oE 'v[0-9]+(\.[0-9]+)*' || echo "未安装"
  else
    echo "未安装"
  fi
}

get_latest_version() {
  local api="https://api.hy2.io/v1/update?cver=installscript&plat=linux&arch=${ARCH}&chan=release&side=server"
  local resp
  resp="$(wget -qO- --tries=2 --timeout=15 "${api}")" || return 1
  if command -v jq >/dev/null 2>&1; then
    LATEST_VERSION="$(printf '%s' "${resp}" | jq -r '.lver // empty')"
  else
    LATEST_VERSION="$(printf '%s' "${resp}" | grep -oP '"lver":\s*"\K[^"]+' | head -1 || true)"
  fi
  [[ "${LATEST_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
}

download_binary() {
  local dest="$1"
  local primary="https://download.hysteria.network/app/latest/hysteria-linux-${ARCH}"
  local fallback="https://github.com/apernet/hysteria/releases/download/app/${LATEST_VERSION}/hysteria-linux-${ARCH}"
  local tmp="${dest}.new.$$"

  info "下载内核 ${LATEST_VERSION} (${ARCH})..."
  if ! wget -O "${tmp}" "${primary}"; then
    warn "官方 CDN 下载失败，尝试 GitHub Releases..."
    if ! wget -O "${tmp}" "${fallback}"; then
      rm -f "${tmp}"
      die "主源与备用源均下载失败，请检查服务器出站网络。"
    fi
  fi

  chmod 755 "${tmp}"
  if [[ ! -s "${tmp}" ]] || ! "${tmp}" version >/dev/null 2>&1; then
    rm -f "${tmp}"
    die "下载的内核校验失败（非有效可执行文件），已保留原文件。"
  fi
  mv -f "${tmp}" "${dest}"
}

service_running() {
  systemctl is-active --quiet "${SERVICE_NAME}" 2>/dev/null
}

service_exists() {
  [[ -f "${SERVICE_FILE}" ]]
}

# 对 ASCII 字符串做 URL 百分号编码
url_encode() {
  local s="$1" out="" i c
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "${c}" in
      [A-Za-z0-9._~-]) out+="${c}" ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "${out}"
}

# YAML 单引号安全转义
yaml_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

# 检测公网出口 IP（仅用于给客户端生成默认节点地址）
detect_public_ip() {
  local family="$1" url ip=""
  if [[ "${family}" == "4" ]]; then
    url="https://api.ipify.org"
  else
    url="https://ipv6.icanhazip.com"
  fi
  ip="$(wget "-${family}" -qO- --tries=2 --timeout=8 "${url}" 2>/dev/null || true)"
  ip="${ip//$'\r'/}"
  ip="${ip//$'\n'/}"
  if [[ "${family}" == "4" ]]; then
    [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  else
    [[ "${ip}" == *:* && "${ip}" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
  fi
  printf '%s' "${ip}"
}

# 校验纯数字及范围
is_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

port_in_use() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -lntu 2>/dev/null | awk '{print $4}' | grep -qE "(:|\.)${p}$"
  else
    netstat -lntu 2>/dev/null | awk '{print $4}' | grep -qE "(:|\.)${p}$"
  fi
}

write_service() {
  cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=Hysteria2 Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_PATH} server -c ${INSTALL_DIR}/config.yaml
Restart=always
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

# 由全局配置变量一次性生成完整 YAML，避免 sed 按行号插入导致结构损坏
# 依赖变量：PORT, HOP_ENABLED, HOP_START, HOP_END, CERT_MODE, DOMAIN, EMAIL,
#           ACME_TYPE, CF_TOKEN, CERT_FILE, KEY_FILE, PASSWORD, MASQUERADE_URL
generate_config() {
  local listen_spec=":${PORT}"
  [[ "${HOP_ENABLED}" == "yes" ]] && listen_spec=":${HOP_START}-${HOP_END}"

  {
    printf 'listen: %s\n\n' "${listen_spec}"

    if [[ "${CERT_MODE}" == "acme" ]]; then
      printf 'acme:\n  domains:\n    - %s\n  email: %s\n' \
        "$(yaml_quote "${DOMAIN}")" "$(yaml_quote "${EMAIL}")"
      if [[ "${ACME_TYPE}" == "dns" ]]; then
        printf '  type: dns\n  dns:\n    name: cloudflare\n    config:\n      cloudflare_api_token: %s\n' \
          "$(yaml_quote "${CF_TOKEN}")"
      fi
      printf '\n'
    else
      printf 'tls:\n  cert: %s\n  key: %s\n\n' \
        "$(yaml_quote "${CERT_FILE}")" "$(yaml_quote "${KEY_FILE}")"
    fi

    printf 'auth:\n  type: password\n  password: %s\n\n' "$(yaml_quote "${PASSWORD}")"
    printf 'masquerade:\n  type: proxy\n  proxy:\n    url: %s\n    rewriteHost: true\n\n' \
      "$(yaml_quote "${MASQUERADE_URL}")"
    printf 'bandwidth:\n  up: 0 gbps\n  down: 0 gbps\n\nudpIdleTimeout: 90s\n'
  } > "${INSTALL_DIR}/config.yaml"
  chmod 600 "${INSTALL_DIR}/config.yaml"
}

# 生成客户端文件
# 依赖变量：CLASH_HOST, URI_HOST, SNI, INSECURE, CONN_PORT, URI_PORT
generate_client_files() {
  local skip_verify="false"
  [[ "${INSECURE}" == "1" ]] && skip_verify="true"

  cat > "${INSTALL_DIR}/clash-mate.yaml" <<EOF
proxies:
  - name: Hysteria2
    type: hysteria2
    server: ${CLASH_HOST}
    port: ${CONN_PORT}
    password: ${PASSWORD}
    sni: ${SNI}
    skip-cert-verify: ${skip_verify}
proxy-groups:
  - name: auto
    type: select
    proxies:
      - Hysteria2
rules:
  - MATCH,auto
EOF

  local uri
  uri="hysteria2://$(url_encode "${PASSWORD}")@${URI_HOST}:${URI_PORT}/?sni=${SNI}&insecure=${INSECURE}#Hysteria2"
  printf '%s\n' "${uri}" > "${INSTALL_DIR}/neko.txt"
  printf '%s\n' "${uri}"
}

# ------------------------------------------------------------------------------
# 交互向导
# ------------------------------------------------------------------------------
read_port() {
  local p=""
  while true; do
    p="$(prompt '请输入监听端口（留空默认 443，输入 0 随机 2000-60000）: ')"
    if [[ -z "${p}" ]]; then
      PORT=443
    elif [[ "${p}" == "0" ]]; then
      PORT=$(( RANDOM % 58001 + 2000 ))
    elif is_port "${p}"; then
      PORT=$(( 10#${p} ))
    else
      warn "端口必须是 1-65535 之间的数字。"
      continue
    fi
    port_in_use "${PORT}" && { warn "端口 ${PORT} 已被占用，请换一个。"; continue; }
    break
  done
  info "监听端口：${PORT}"
}

read_password() {
  local p=""
  while true; do
    p="$(prompt '请输入认证密码（留空生成随机密码，仅支持 ASCII 可打印字符）: ')"
    if [[ -z "${p}" ]]; then
      PASSWORD="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9')"
    elif [[ "${p}" =~ ^[!-~]+$ ]]; then
      PASSWORD="${p}"
    else
      warn "密码不能包含空格或非 ASCII 字符。"
      continue
    fi
    break
  done
  info "认证密码：${PASSWORD}"
}

read_masquerade() {
  MASQUERADE_URL="$(prompt '请输入伪装网址（默认 https://news.ycombinator.com/）: ')"
  [[ -n "${MASQUERADE_URL}" ]] || MASQUERADE_URL="https://news.ycombinator.com/"
}

read_cert() {
  local choice=""
  CERT_MODE="acme"
  ACME_TYPE="http"
  CF_TOKEN=""
  CERT_FILE=""
  KEY_FILE=""
  DOMAIN=""
  EMAIL=""
  CERT_DOMAIN=""

  while true; do
    choice="$(prompt '请选择证书类型 [1=ACME自动证书(默认) / 2=自签名证书]: ')"
    case "${choice}" in
      1|"") CERT_MODE="acme"; break ;;
      2)    CERT_MODE="self"; break ;;
      *)    warn "请输入 1 或 2。" ;;
    esac
  done

  if [[ "${CERT_MODE}" == "acme" ]]; then
    while true; do
      DOMAIN="$(prompt '请输入已解析到本机的域名: ')"
      [[ -n "${DOMAIN}" && "${DOMAIN}" =~ ^[A-Za-z0-9.*_-]+(\.[A-Za-z0-9_-]+)+$ ]] && break
      warn "域名格式不正确。"
    done
    EMAIL="$(prompt '请输入 ACME 账户邮箱（默认随机邮箱）: ')"
    if [[ -z "${EMAIL}" ]]; then
      EMAIL="$(openssl rand -hex 4)@example.com"
    fi
    choice="$(prompt 'ACME 验证方式 [1=HTTP-01(默认,需放行80端口) / 2=Cloudflare DNS-01]: ')"
    if [[ "${choice}" == "2" ]]; then
      ACME_TYPE="dns"
      while true; do
        CF_TOKEN="$(prompt '请输入 Cloudflare API Token（需 Zone:Read, Zone.DNS:Write 权限）: ')"
        [[ -n "${CF_TOKEN}" ]] && break
        warn "API Token 不能为空。"
      done
    fi
    SNI="${DOMAIN}"
    INSECURE="0"
    CLASH_HOST="${DOMAIN}"
    URI_HOST="${DOMAIN}"
  else
    CERT_DOMAIN="$(prompt '请输入自签名证书域名（默认 bing.com）: ')"
    [[ -n "${CERT_DOMAIN}" ]] || CERT_DOMAIN="bing.com"
    CERT_FILE="${INSTALL_DIR}/cert.crt"
    KEY_FILE="${INSTALL_DIR}/cert.key"

    info "生成 ECDSA P-256 自签名证书 (CN=${CERT_DOMAIN})..."
    openssl req -x509 -nodes -newkey ec:<(openssl ecparam -name prime256v1) \
      -keyout "${KEY_FILE}" -out "${CERT_FILE}" \
      -subj "/CN=${CERT_DOMAIN}" -days 3650 >/dev/null 2>&1
    chmod 600 "${KEY_FILE}"
    chmod 644 "${CERT_FILE}"

    SNI="${CERT_DOMAIN}"
    INSECURE="1"

    local ip="" mode=""
    while true; do
      mode="$(prompt '客户端连接地址模式 [1=IPv4(默认) / 2=IPv6 / 3=手动输入公网IP或域名]: ')"
      case "${mode}" in
        1|""|2)
          if [[ "${mode}" == "2" ]]; then
            ip="$(detect_public_ip 6 || true)"
          else
            ip="$(detect_public_ip 4 || true)"
          fi
          if [[ -n "${ip}" ]]; then
            CLASH_HOST="${ip}"
            if [[ "${mode}" == "2" ]]; then URI_HOST="[${ip}]"; else URI_HOST="${ip}"; fi
            break
          fi
          warn "自动检测公网 IP 失败，请改为手动输入。"
          mode="3"
          ;;
        3) ;;
        *) warn "请输入 1、2 或 3。"; continue ;;
      esac
      ip="$(prompt '请输入公网 IP 或域名（IPv6 直接填裸地址，无需方括号）: ')"
      if [[ -n "${ip}" ]]; then
        CLASH_HOST="${ip}"
        if [[ "${ip}" == *:* ]]; then URI_HOST="[${ip}]"; else URI_HOST="${ip}"; fi
        break
      fi
      warn "地址不能为空。"
    done
    info "客户端连接地址：${CLASH_HOST}"
  fi
}

read_port_hop() {
  local ans=""
  HOP_ENABLED="no"
  HOP_START=""
  HOP_END=""
  ans="$(prompt '是否开启端口跳跃 [回车=不开启 / 1=开启]: ')"
  [[ "${ans}" == "1" ]] || return 0

  while true; do
    HOP_START="$(prompt '请输入起始端口: ')"
    HOP_END="$(prompt '请输入结束端口: ')"
    if is_port "${HOP_START}" && is_port "${HOP_END}" && (( 10#${HOP_START} < 10#${HOP_END} )); then
      HOP_START=$(( 10#${HOP_START} ))
      HOP_END=$(( 10#${HOP_END} ))
      HOP_ENABLED="yes"
      PORT="${HOP_START}"
      info "已开启端口跳跃：${HOP_START}-${HOP_END}（内核自动管理防火墙规则）"
      return 0
    fi
    warn "起止端口需为 1-65535 且起始端口小于结束端口。"
  done
}

# ------------------------------------------------------------------------------
# 主功能
# ------------------------------------------------------------------------------
install_shortcut() {
  local self
  if command -v readlink >/dev/null 2>&1 && self="$(readlink -f "$0" 2>/dev/null)" && [[ -f "${self}" ]]; then
    :
  else
    self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  fi
  cp -f "${self}" "${SHORTCUT}"
  chmod 755 "${SHORTCUT}"
}

do_install() {
  require_root
  info "===== 安装 / 重装 Hysteria2 ====="
  if service_running; then
    warn "检测到已运行的 Hysteria2 服务，先停止以便重装。"
    systemctl stop "${SERVICE_NAME}"
  fi
  mkdir -p "${INSTALL_DIR}"
  install_shortcut || warn "创建 hy2 快捷命令失败，可稍后手动复制。"

  if ! get_latest_version; then
    LATEST_VERSION=""
    warn "暂时无法获取官方最新版本号，将直接下载官方 latest 内核。"
  else
    info "官方最新版本：${LATEST_VERSION}"
  fi

  read_port
  read_password
  read_masquerade
  read_cert
  read_port_hop

  # 下载内核到临时文件，校验通过后才替换，避免中断导致服务不可用
  if [[ -z "${LATEST_VERSION}" ]]; then
    local tmp="${BIN_PATH}.new.$$"
    info "下载官方 latest 内核..."
    if ! wget -O "${tmp}" "https://download.hysteria.network/app/latest/hysteria-linux-${ARCH}"; then
      rm -f "${tmp}"
      die "下载内核失败。"
    fi
    chmod 755 "${tmp}"
    if [[ ! -s "${tmp}" ]] || ! "${tmp}" version >/dev/null 2>&1; then
      rm -f "${tmp}"
      die "下载的内核校验失败。"
    fi
    mv -f "${tmp}" "${BIN_PATH}"
  else
    download_binary "${BIN_PATH}"
  fi

  generate_config
  write_service

  # 仅由 systemd 启动，避免多实例抢占端口
  systemctl enable "${SERVICE_NAME}" >/dev/null
  systemctl restart "${SERVICE_NAME}"
  sleep 1
  if ! service_running; then
    error "服务启动失败，最近日志："
    journalctl -u "${SERVICE_NAME}" -n 20 --no-pager || true
    die "请检查 ${INSTALL_DIR}/config.yaml 与端口占用情况。"
  fi

  if [[ "${HOP_ENABLED}" == "yes" ]]; then
    CONN_PORT="${HOP_START}"
    URI_PORT="${HOP_START}-${HOP_END}"
  else
    CONN_PORT="${PORT}"
    URI_PORT="${PORT}"
  fi

  info "配置已写入 ${INSTALL_DIR}/config.yaml"
  info "服务状态：运行中（开机自启已启用）"
  echo "------------------------------------------------------------"
  echo "Mihomo / Clash.Meta 节点配置（${INSTALL_DIR}/clash-mate.yaml）："
  cat "${INSTALL_DIR}/clash-mate.yaml"
  echo "------------------------------------------------------------"
  echo "Hysteria2 分享链接（${INSTALL_DIR}/neko.txt）："
  generate_client_files
  echo "------------------------------------------------------------"
  info "安装完成。常用命令：hy2（管理菜单）、systemctl status hysteria.service"
}

do_uninstall() {
  require_root
  info "===== 卸载 Hysteria2 ====="
  if service_exists; then
    systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
    systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1 || true
    rm -f "${SERVICE_FILE}"
    systemctl daemon-reload
  fi

  # 精确匹配安装目录下的进程，避免 pgrep -f 误杀脚本自身
  if [[ -n "${BIN_PATH}" && -f "${BIN_PATH}" ]]; then
    pkill -f "^${BIN_PATH}" 2>/dev/null || true
  fi

  rm -rf "${INSTALL_DIR}"
  rm -f "${SHORTCUT}"
  info "卸载完成（服务、二进制、配置与快捷命令均已删除）。"
}

do_show_config() {
  require_root
  if [[ ! -f "${INSTALL_DIR}/config.yaml" ]]; then
    die "未找到配置文件：${INSTALL_DIR}/config.yaml"
  fi
  echo "===== ${INSTALL_DIR}/config.yaml ====="
  cat "${INSTALL_DIR}/config.yaml"
  echo "===== ${INSTALL_DIR}/neko.txt ====="
  [[ -f "${INSTALL_DIR}/neko.txt" ]] && cat "${INSTALL_DIR}/neko.txt" || echo "(无)"
  echo "===== ${INSTALL_DIR}/clash-mate.yaml ====="
  [[ -f "${INSTALL_DIR}/clash-mate.yaml" ]] && cat "${INSTALL_DIR}/clash-mate.yaml" || echo "(无)"
}

do_update() {
  require_root
  [[ -x "${BIN_PATH}" ]] || die "尚未安装 Hysteria2，请先选择安装。"
  info "===== 在线更新内核 ====="
  local old_version
  old_version="$(get_installed_version)"
  info "当前版本：${old_version}"
  get_latest_version || die "无法获取官方最新版本。"
  info "最新版本：${LATEST_VERSION}"

  # 下载到临时文件并校验，保留旧二进制用于回滚
  local tmp="${BIN_PATH}.new.$$"
  local primary="https://download.hysteria.network/app/latest/hysteria-linux-${ARCH}"
  local fallback="https://github.com/apernet/hysteria/releases/download/app/${LATEST_VERSION}/hysteria-linux-${ARCH}"
  info "下载新内核..."
  if ! wget -O "${tmp}" "${primary}"; then
    warn "主源失败，尝试 GitHub Releases..."
    wget -O "${tmp}" "${fallback}" || { rm -f "${tmp}"; die "下载失败，原服务未受影响。"; }
  fi
  chmod 755 "${tmp}"
  if [[ ! -s "${tmp}" ]] || ! "${tmp}" version >/dev/null 2>&1; then
    rm -f "${tmp}"
    die "新内核校验失败，原服务未受影响。"
  fi

  local had_service="no"
  service_exists && had_service="yes"
  cp -f "${BIN_PATH}" "${BIN_PATH}.bak"
  [[ "${had_service}" == "yes" ]] && systemctl stop "${SERVICE_NAME}"

  mv -f "${tmp}" "${BIN_PATH}"
  if [[ "${had_service}" == "yes" ]]; then
    systemctl start "${SERVICE_NAME}"
    sleep 1
    if ! service_running; then
      error "更新后服务启动失败，正在回滚..."
      systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
      mv -f "${BIN_PATH}.bak" "${BIN_PATH}"
      systemctl start "${SERVICE_NAME}" || true
      die "已回滚到 ${old_version}，请查看 systemctl status ${SERVICE_NAME}"
    fi
  fi
  rm -f "${BIN_PATH}.bak"
  info "更新完成：${old_version} -> $(get_installed_version)"
}

do_manage() {
  require_root
  service_exists || die "未找到服务文件，请先安装。"
  echo "1. 启动   2. 停止   3. 重启   4. 查看状态"
  local ans
  ans="$(prompt '请选择: ')"
  case "${ans}" in
    1) systemctl start "${SERVICE_NAME}"  && info "已启动" ;;
    2) systemctl stop "${SERVICE_NAME}"   && info "已停止" ;;
    3) systemctl restart "${SERVICE_NAME}" && info "已重启" ;;
    4) systemctl status "${SERVICE_NAME}" --no-pager || true ;;
    *) warn "无效选择。" ;;
  esac
}

# 从自己的 GitHub 仓库拉取最新管理脚本，替换 hy2 快捷命令与当前脚本
do_self_update() {
  require_root
  info "===== 更新管理脚本 ====="
  local tmp="/tmp/hy2-installer.$$.sh"
  if ! wget -qO "${tmp}" "${REPO_RAW_URL}"; then
    rm -f "${tmp}"
    die "拉取远端脚本失败，请检查网络或 REPO_RAW_URL。"
  fi
  if [[ ! -s "${tmp}" ]] || ! grep -q '^main "\$@"' "${tmp}" || ! bash -n "${tmp}"; then
    rm -f "${tmp}"
    die "远端脚本内容或语法校验失败，已保留本地版本。"
  fi
  chmod 755 "${tmp}"
  cp -f "${tmp}" "${SHORTCUT}"
  local self
  self="$(readlink -f "$0" 2>/dev/null || true)"
  if [[ -n "${self}" && "${self}" != "${SHORTCUT}" && -f "${self}" && -w "${self}" ]]; then
    cp -f "${tmp}" "${self}"
  fi
  rm -f "${tmp}"
  info "管理脚本已更新，请重新执行 hy2 生效。"
}

show_menu() {
  local installed latest=""
  installed="$(get_installed_version)"
  if get_latest_version; then
    latest="${LATEST_VERSION}"
  else
    latest="查询失败"
  fi
  local status="未运行"
  service_running && status="运行中"

  echo ""
  echo "==================== Hysteria2 管理菜单 ===================="
  echo " 1. 安装 / 重装"
  echo " 2. 卸载"
  echo " 3. 查看配置与节点信息"
  echo " 4. 退出"
  echo " 5. 在线更新内核"
  echo " 6. 服务管理（启动/停止/重启/状态）"
  echo " 7. 更新管理脚本（从自己的 GitHub 仓库拉取）"
  echo "-----------------------------------------------------------"
  echo " 当前版本: ${installed}   最新版本: ${latest}   状态: ${status}"
  echo "==========================================================="
}

main() {
  if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    awk 'NR>1 && /^#/{print; next} NR>1{exit}' "$0"
    exit 0
  fi
  require_root
  detect_os
  detect_arch
  install_deps

  while true; do
    show_menu
    local choice
    choice="$(prompt '请输入操作编号: ')"
    case "${choice}" in
      1) do_install ;;
      2) do_uninstall ;;
      3) do_show_config ;;
      4) info "已退出。"; exit 0 ;;
      5) do_update ;;
      6) do_manage ;;
      7) do_self_update ;;
      *) warn "无效的选择，请输入 1-7。" ;;
    esac
  done
}

main "$@"
