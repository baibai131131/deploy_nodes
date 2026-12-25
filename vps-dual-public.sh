#!/usr/bin/env bash
# vps-dual-public.sh - VLESS TCP REALITY + Hysteria2 dual-entry installer
# Based on baibai131131/deploy_nodes@b7bba12fb04d66daa750c1623bcbf250922b4f5b.
# Dedicated public IPv4 listeners, per-port credentials and HTTPS IP subscriptions.
# Independent services and pinned release binaries. Run with help for details.

set -Eeuo pipefail
umask 077

readonly APP_NAME="vps-dual-public"
readonly APP_DIR="/etc/${APP_NAME}"
readonly CONFIG_FILE="${APP_DIR}/config.json"
readonly STATE_FILE="${APP_DIR}/state.env"
readonly SHARE_FILE="${APP_DIR}/share.txt"
readonly CERT_DIR="${APP_DIR}/tls"
readonly UNIT_FILE="/etc/systemd/system/${APP_NAME}.service"
readonly HY2_CONFIG_FILE="${APP_DIR}/hysteria.yaml"
readonly HY2_UNIT_FILE="/etc/systemd/system/${APP_NAME}-hy2.service"
readonly SUB_DIR="${APP_DIR}/subscriptions"
readonly SUB_SERVER_FILE="${APP_DIR}/subscription_server.py"
readonly SUB_UNIT_FILE="/etc/systemd/system/${APP_NAME}-subscriptions.service"
readonly XRAY_BIN="${APP_DIR}/bin/xray"
readonly HYSTERIA_BIN="${APP_DIR}/bin/hysteria"
readonly SUB_TOKEN_FILE="${APP_DIR}/subscription.token"
readonly ACME_DIR="${APP_DIR}/acme"
readonly CERTBOT="${ACME_DIR}/venv/bin/certbot"
readonly IP_TLS="${ACME_DIR}/config/live/subscription"
readonly LEGO_TLS="${ACME_DIR}/lego/certificates/subscription"
SUB_PROVIDER=certbot
readonly RENEW_UNIT="${APP_NAME}-renew"
readonly GUARD_UNIT="${APP_NAME}-source"
SOCKS_BIND=""
DIRECT_ACCESS=""
declare -a ADS_PORTS=()
declare -A ADS_USERS=() ADS_PASSWORDS=()

ACTION="${1:-help}"
[[ "$ACTION" == --* ]] && ACTION="${ACTION#--}"

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 运行：sudo bash $0 $ACTION"
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"; }

valid_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 1 <= 10#$1 && 10#$1 <= 65535 ))
}

valid_name() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

valid_host() {
  [[ "$1" =~ ^[A-Za-z0-9._:-]+$ ]]
}

check_platform() {
  [[ "$(uname -s)" == Linux ]] || die "请在 Linux VPS 的终端执行安装命令"
  case "$(uname -m)" in
    x86_64|amd64|aarch64|arm64) ;;
    *) die "需要 amd64 或 arm64 架构的 Linux 系统" ;;
  esac
  if [[ -r /etc/os-release ]]; then
    info "当前系统 $(. /etc/os-release && printf '%s' "${PRETTY_NAME:-Linux}") ($(uname -m))"
  fi
  need_cmd systemctl
  [[ -d /run/systemd/system ]] || die "需要运行 systemd 的 VPS，未检测到 systemd"
}

install_dependencies() {
  local missing=() cmd
  for cmd in curl unzip openssl ip ss python3 sysctl; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  ((${#missing[@]} == 0)) && return 0

  info "安装依赖：${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y ca-certificates curl unzip openssl iproute2 python3 procps
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y ca-certificates curl unzip openssl iproute python3 procps-ng
  elif command -v yum >/dev/null 2>&1; then
    yum install -y ca-certificates curl unzip openssl iproute python3 procps-ng
  else
    die "仅自动支持 apt/dnf/yum；请先安装 curl、unzip、openssl、iproute2、python3、procps"
  fi
}

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    IFS=, read -r -a ADS_PORTS <<<"$SOCKS_PORTS"
  fi
}

save_state() {
  local port
  {
    printf 'DIRECT_ACCESS=%q\n' "$DIRECT_ACCESS"
    printf 'SOCKS_BIND=%q\n' "$SOCKS_BIND"
    printf 'SOCKS_ENABLED=%q\n' "$SOCKS_ENABLED"
    printf 'SOCKS_PORTS=%q\n' "$SOCKS_PORTS"
    for port in "${ADS_PORTS[@]}"; do
      printf 'ADS_USERS[%s]=%q\n' "$port" "${ADS_USERS[$port]}"
      printf 'ADS_PASSWORDS[%s]=%q\n' "$port" "${ADS_PASSWORDS[$port]}"
    done
    printf 'UUID=%q\n' "$UUID"
    printf 'HY2_PASSWORD=%q\n' "$HY2_PASSWORD"
    printf 'HY2_OBFS_PASSWORD=%q\n' "$HY2_OBFS_PASSWORD"
    printf 'HY2_PIN_SHA256=%q\n' "$HY2_PIN_SHA256"
    printf 'HY2_CERT_FINGERPRINT=%q\n' "$HY2_CERT_FINGERPRINT"
    printf 'REALITY_PRIVATE_KEY=%q\n' "$REALITY_PRIVATE_KEY"
    printf 'REALITY_PUBLIC_KEY=%q\n' "$REALITY_PUBLIC_KEY"
    printf 'REALITY_SHORT_ID=%q\n' "$REALITY_SHORT_ID"
    printf 'REALITY_PORT=%q\n' "$REALITY_PORT"
    printf 'HY2_PORT=%q\n' "$HY2_PORT"
    printf 'REALITY_SNI=%q\n' "$REALITY_SNI"
    printf 'HY2_SNI=%q\n' "$HY2_SNI"
    printf 'SERVER_ADDR=%q\n' "$SERVER_ADDR"
    printf 'CERT_KIND=%q\n' "$CERT_KIND"
    printf 'SUB_TOKEN=%q\n' "$SUB_TOKEN"
    printf 'SUB_PORT=%q\n' "$SUB_PORT"
    printf 'CLASH_MIXED_PORT=%q\n' "$CLASH_MIXED_PORT"
    printf 'SUB_ENABLED=%q\n' "$SUB_ENABLED"
    printf 'SUB_SCHEME=%q\n' "$SUB_SCHEME"
    printf 'SUB_HOST=%q\n' "$SUB_HOST"
    printf 'SUB_PROVIDER=%q\n' "$SUB_PROVIDER"
    if [[ "$SUB_PROVIDER" == http ]]; then printf 'PRE_HTTP_PORT=%q\n' "$PRE_HTTP_PORT"; fi
  } >"${STATE_FILE}.new"
  mv -f "${STATE_FILE}.new" "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

detect_server_addr() {
  local value=""
  value="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ -n "$value" ]] || value="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  printf '%s' "$value"
}

# Pinned official releases. Extract only the executable into this instance's private directory.
install_binary() (
  local name="$1" dest="$APP_DIR/bin/$1" work url digest
  case "$name:$(uname -m)" in
    lego:x86_64|lego:amd64)
      url="https://github.com/go-acme/lego/releases/download/v5.10.3/lego_v5.10.3_linux_amd64.tar.gz"
      digest="7cc659e72831edb002a772269b8c23eddb258f620ab2b3406bda52ea3223aa24" ;;
    lego:aarch64|lego:arm64)
      url="https://github.com/go-acme/lego/releases/download/v5.10.3/lego_v5.10.3_linux_arm64.tar.gz"
      digest="0332bfe7917da3799c1d0e0cba9e4720bdcb757cd7bd2d25495580079be42999" ;;
    xray:x86_64|xray:amd64)
      url="https://github.com/XTLS/Xray-core/releases/download/v26.6.27/Xray-linux-64.zip"
      digest="b3e5902d06d6282fe53cfa2fc426058b9aeaa429b2c812e20887cd47f26d08bf" ;;
    xray:aarch64|xray:arm64)
      url="https://github.com/XTLS/Xray-core/releases/download/v26.6.27/Xray-linux-arm64-v8a.zip"
      digest="13a251379bea366c2cf10363ad71e75734193d401f26f518bf0c25e5c8f8c931" ;;
    hysteria:x86_64|hysteria:amd64)
      url="https://github.com/HyNetworks/hysteria/releases/download/app/v2.14.1/hysteria-linux-amd64"
      digest="365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115" ;;
    hysteria:aarch64|hysteria:arm64)
      url="https://github.com/HyNetworks/hysteria/releases/download/app/v2.14.1/hysteria-linux-arm64"
      digest="01dc94b66fbe0b59e8ccfcc9884bf86436f705aa85d5ad91b41e4392edc2ac18" ;;
    *) die "仅支持 Linux amd64 / arm64" ;;
  esac
  mkdir -p "$APP_DIR/bin"
  work="$(mktemp -d "$APP_DIR/bin/tmp.XXXXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  info "下载并验证 $name"
  curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 240 "$url" -o "$work/download"
  printf '%s  %s\n' "$digest" "$work/download" | sha256sum -c - >/dev/null || die "$name SHA-256 校验失败"
  if [[ "$name" == xray ]]; then
    unzip -p "$work/download" xray >"$work/core"
  elif [[ "$name" == lego ]]; then
    tar -xOzf "$work/download" lego >"$work/core"
  else
    mv "$work/download" "$work/core"
  fi
  chmod 700 "$work/core"
  if [[ "$name" == lego ]]; then
    "$work/core" --version >/dev/null
  else
    "$work/core" version >/dev/null
  fi
  mv -f "$work/core" "$dest"
)

make_keys() {
  UUID="${UUID:-$($XRAY_BIN uuid)}"
  HY2_PASSWORD="${HY2_PASSWORD:-$(openssl rand -hex 18)}"
  HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-$(openssl rand -hex 16)}"
  REALITY_SHORT_ID="${REALITY_SHORT_ID:-$(openssl rand -hex 8)}"

  if [[ -z "${REALITY_PRIVATE_KEY:-}" || -z "${REALITY_PUBLIC_KEY:-}" ]]; then
    local pair
    pair="$($XRAY_BIN x25519)"
    REALITY_PRIVATE_KEY="$(awk -F': *' '/PrivateKey/{print $2; exit}' <<<"$pair")"
    REALITY_PUBLIC_KEY="$(awk -F': *' '/PublicKey|Password/{print $2; exit}' <<<"$pair")"
  else
    local expected_public_key
    expected_public_key="$($XRAY_BIN x25519 -i "$REALITY_PRIVATE_KEY" | \
      awk -F': *' '$1 == "Password (PublicKey)" || $1 == "Password" || $1 == "PublicKey" {print $2; exit}')"
    [[ -n "$expected_public_key" && "$expected_public_key" == "$REALITY_PUBLIC_KEY" ]] || \
      die "现有 REALITY 密钥对不匹配；已停止安装，避免生成无法连接的节点"
  fi
  [[ -n "$REALITY_PRIVATE_KEY" && -n "$REALITY_PUBLIC_KEY" ]] || die "无法生成 REALITY 密钥"
}

make_certificate() {
  mkdir -p "$CERT_DIR"
  if [[ -z "${HY2_CERT_FILE:-}${HY2_KEY_FILE:-}" && ( -L "$CERT_DIR/server.crt" || -L "$CERT_DIR/server.key" ) ]]; then
    [[ -s "$CERT_DIR/server.crt" && -s "$CERT_DIR/server.key" ]] || die "已有证书链接无效，请检查源文件"
    CERT_KIND=provided
  elif [[ -n "${HY2_CERT_FILE:-}" || -n "${HY2_KEY_FILE:-}" ]]; then
    [[ -f "${HY2_CERT_FILE:-}" && -f "${HY2_KEY_FILE:-}" ]] || die "HY2_CERT_FILE 与 HY2_KEY_FILE 必须同时存在"
    local cert_source key_source
    cert_source="$(cd "$(dirname "$HY2_CERT_FILE")" && pwd -P)/$(basename "$HY2_CERT_FILE")"
    key_source="$(cd "$(dirname "$HY2_KEY_FILE")" && pwd -P)/$(basename "$HY2_KEY_FILE")"
    ln -sfn "$cert_source" "$CERT_DIR/server.crt"
    ln -sfn "$key_source" "$CERT_DIR/server.key"
    CERT_KIND="provided"
  elif [[ ! -s "$CERT_DIR/server.crt" || ! -s "$CERT_DIR/server.key" ]]; then
    local san="DNS:${HY2_SNI}"
    [[ "$HY2_SNI" =~ ^[0-9.]+$ || "$HY2_SNI" == *:* ]] && san="IP:${HY2_SNI}"
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 825 \
      -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.crt" \
      -subj "/CN=${HY2_SNI}" -addext "subjectAltName=${san}" >/dev/null 2>&1
    CERT_KIND="self-signed"
  else
    CERT_KIND="${CERT_KIND:-self-signed}"
  fi
  if [[ "$CERT_KIND" == "self-signed" ]]; then
    chmod 600 "$CERT_DIR/server.crt" "$CERT_DIR/server.key"
  fi
  HY2_CERT_FINGERPRINT="$(openssl x509 -noout -fingerprint -sha256 -in "$CERT_DIR/server.crt" | cut -d= -f2)"
  # The HY2 URI and Mihomo both pin the certificate, not just its public key.
  HY2_PIN_SHA256="${HY2_CERT_FINGERPRINT//:/}"
  [[ "$HY2_PIN_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || die "无法计算 HY2 证书指纹"
}

check_reality_target() {
  if ! timeout 5 bash -c "</dev/tcp/${REALITY_SNI}/443" 2>/dev/null; then
    warn "本机无法连接 REALITY 目标 ${REALITY_SNI}:443；配置仍会生成，但建议更换可直连且支持 TLS 1.3 的域名"
  fi
}

# Do not replace other listeners, including panel-managed Xray inbounds.
check_listener() {
  local proto="$1" port="$2" unit="$3" pid rows
  rows="$(ss -H -lnp"$proto" "sport = :$port")" || die "无法检查端口 $port"
  [[ -n "$rows" ]] || return 0
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
  if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]] || grep -Fv "pid=$pid," <<<"$rows" >/dev/null; then
    die "端口 $port 已有其他服务占用，请换端口。没有停止现有服务。"
  fi
}

select_socks_ports() {
  local start="$1" list="$2" port i
  local -A seen=()
  [[ -z "$start" || -z "$list" ]] || die "SOCKS_PORT 和 SOCKS_PORTS 只能指定一个"
  if [[ -z "$start" && -z "$list" ]]; then
    list="${SOCKS_PORTS:-}"
  fi
  if [[ -n "$list" ]]; then
    [[ "$list" =~ ^([1-9][0-9]{0,4},){9}[1-9][0-9]{0,4}$ ]] || die "SOCKS_PORTS 需要 10 个用英文逗号分隔的端口"
    IFS=, read -r -a ADS_PORTS <<<"$list"
  else
    start="${start:-${SOCKS_PORT:-30852}}"
    valid_port "$start" && (( start <= 65526 )) || die "SOCKS_PORT 须为 1 到 65526，或使用 SOCKS_PORTS 单独指定 10 个端口"
    ADS_PORTS=()
    for ((i=0; i<10; i++)); do ADS_PORTS+=("$((start+i))"); done
  fi
  for port in "${ADS_PORTS[@]}"; do
    valid_port "$port" || die "SOCKS5 端口无效 $port"
    [[ -z "${seen[$port]:-}" ]] || die "SOCKS5 端口重复 $port"
    seen[$port]=1
  done
  local IFS=,
  SOCKS_PORTS="${ADS_PORTS[*]}"
}

check_ports() {
  local port
  if [[ "$SUB_ENABLED" == 1 ]]; then
    [[ "$REALITY_PORT" != 80 && "$SUB_PORT" != 80 ]] || die "TCP/80 预留给证书验证"
    local http_listeners
    http_listeners="$(ss -H -lnt 'sport = :80')" || die "不能检查 TCP/80"
    [[ -z "$http_listeners" ]] || die "TCP/80 已被占用，证书验证和自动续签需要此端口。也可选择 install-file"
  fi
  [[ "$SOCKS_ENABLED" == 0 || "$SOCKS_ENABLED" == 1 ]] || die "SOCKS_ENABLED 只能是 0 或 1"
  if [[ "$SUB_ENABLED" == 1 && "$REALITY_PORT" == "$SUB_PORT" ]]; then
    die "订阅端口和 REALITY 端口重复"
  fi
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    for port in "${ADS_PORTS[@]}"; do
      [[ "$port" != "$REALITY_PORT" && "$port" != 80 ]] || die "SOCKS5 端口 $port 与 REALITY 或证书验证冲突"
      [[ "$SUB_ENABLED" == 0 || "$port" != "$SUB_PORT" ]] || die "SOCKS5 与订阅端口 $port 重复"
      check_listener t "$port" "$APP_NAME.service"
    done
  fi
  check_listener t "$REALITY_PORT" "$APP_NAME.service"
  check_listener u "$HY2_PORT" "$APP_NAME-hy2.service"
  if [[ "$SUB_ENABLED" == 1 ]]; then
    check_listener t "$SUB_PORT" "$APP_NAME-subscriptions.service"
  fi
}

prepare_socks() {
  local port
  for port in "${ADS_PORTS[@]}"; do
    ADS_USERS[$port]="${ADS_USERS[$port]:-ads_${port}_$(openssl rand -hex 5)}"
    ADS_PASSWORDS[$port]="${ADS_PASSWORDS[$port]:-$(openssl rand -hex 18)}"
    [[ "${ADS_USERS[$port]}" =~ ^[a-zA-Z0-9_-]{1,64}$ && "${ADS_PASSWORDS[$port]}" =~ ^[a-zA-Z0-9_-]{16,128}$ ]] || die "SOCKS5 端口 $port 的凭据格式错误"
  done
}

socks_probe() {
  [[ "${SOCKS_ENABLED:-0}" == 1 ]] || return 0
  python3 - "$CONFIG_FILE" "$SOCKS_BIND" "${ADS_PORTS[@]}" <<'PY'
import json, socket, sys, time
with open(sys.argv[1], encoding="utf-8") as f:
    inbounds = [i for i in json.load(f)["inbounds"] if i["protocol"] == "socks"]
if not inbounds or [i["port"] for i in inbounds] != list(map(int, sys.argv[3:])):
    sys.exit("SOCKS5 配置与保存的端口列表不符")
def field(value):
    data = value.encode()
    return bytes([len(data)]) + data
users, passwords = set(), set()
for inbound in inbounds:
    port = inbound["port"]
    settings = inbound["settings"]
    if inbound["listen"] != sys.argv[2] or settings.get("auth") != "password" or len(settings["accounts"]) != 1:
        sys.exit(f"SOCKS5 端口 {port} 的监听地址或认证设置有误")
    user = settings["accounts"][0]
    if user["user"] in users or user["pass"] in passwords:
        sys.exit(f"SOCKS5 端口 {port} 的账号或密码重复")
    users.add(user["user"])
    passwords.add(user["pass"])
    for attempt in range(25):
        try:
            conn = socket.create_connection((sys.argv[2], port), timeout=3)
            break
        except OSError:
            if attempt == 24:
                sys.exit(f"SOCKS5 端口 {port} 未监听")
            time.sleep(.2)
    with conn, conn.makefile("rb") as reader:
        conn.sendall(bytes([5, 2, 0, 2]))
        if reader.read(2) != bytes([5, 2]):
            sys.exit(f"SOCKS5 端口 {port} 未要求用户名密码")
        conn.sendall(bytes([1]) + field(user["user"]) + field(user["pass"]))
        if reader.read(2) != bytes([1, 0]):
            sys.exit(f"SOCKS5 端口 {port} 认证失败")
print(f"SOCKS5 本机认证通过，共 {len(inbounds)} 个端口")
PY
}

write_config() {
  # Xray detects the configuration format from the final file extension.
  # Keep `.json` as the suffix while validating the candidate configuration.
  local candidate_config="${CONFIG_FILE%.json}.new.json"
  local socks_entry="" port
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    for port in "${ADS_PORTS[@]}"; do
      socks_entry+="$(cat <<EOF
    {
      "tag": "ads-socks5-${port}",
      "listen": "${SOCKS_BIND}",
      "port": ${port},
      "protocol": "socks",
      "settings": {"auth": "password", "udp": false,
                   "accounts": [{"user": "${ADS_USERS[$port]}", "pass": "${ADS_PASSWORDS[$port]}"}]}
    },
EOF
)"$'\n'
    done
  fi
  cat >"$candidate_config" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
${socks_entry}
    {
      "tag": "vless-reality-tcp",
      "listen": "::",
      "port": ${REALITY_PORT},
      "protocol": "vless",
      "settings": {
        "clients": [{"id": "${UUID}", "flow": "xtls-rprx-vision", "email": "primary"}],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "target": "${REALITY_SNI}:443",
          "serverNames": ["${REALITY_SNI}"],
          "privateKey": "${REALITY_PRIVATE_KEY}",
          "shortIds": ["${REALITY_SHORT_ID}"],
          "limitFallbackUpload": {"afterBytes": 0, "bytesPerSec": 65536, "burstBytesPerSec": 131072},
          "limitFallbackDownload": {"afterBytes": 0, "bytesPerSec": 262144, "burstBytesPerSec": 524288}
        }
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "metadataOnly": false}
    }
  ],
  "outbounds": [
    {"tag": "direct", "protocol": "freedom"},
    {"tag": "block", "protocol": "blackhole"}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
          "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
          "224.0.0.0/4", "240.0.0.0/4",
          "::1/128", "fc00::/7", "fe80::/10", "ff00::/8"
        ],
        "outboundTag": "block"
      },
      {"type": "field", "protocol": ["bittorrent"], "outboundTag": "block"}
    ]
  }
}
EOF
  "$XRAY_BIN" run -test -config "$candidate_config" || die "Xray 配置校验失败；旧配置未被覆盖"
  mv -f "$candidate_config" "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
}

# Test the actual REALITY handshake against the local TCP listener. A config
# syntax check or a successful TCP connect does not prove that clients can use it.
tcp_local_probe() (
  local work socks_port probe_pid='' code='' url
  work="$(mktemp -d)"
  trap 'if [[ -n "$probe_pid" ]]; then kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
  socks_port="$(python3 - <<'PY'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
)"

  python3 - "$work/client.json" "$socks_port" "$REALITY_PORT" "$UUID" \
    "$REALITY_SNI" "$REALITY_PUBLIC_KEY" "$REALITY_SHORT_ID" <<'PY'
import json
import sys

path, socks_port, server_port, uuid, sni, public_key, short_id = sys.argv[1:]
config = {
    "log": {"loglevel": "warning"},
    "inbounds": [{"listen": "127.0.0.1", "port": int(socks_port),
                  "protocol": "socks", "settings": {"auth": "noauth"}}],
    "outbounds": [{
        "protocol": "vless",
        "settings": {"vnext": [{"address": "127.0.0.1", "port": int(server_port),
                               "users": [{"id": uuid, "encryption": "none",
                                          "flow": "xtls-rprx-vision"}]}]},
        "streamSettings": {
            "network": "raw", "security": "reality",
            "realitySettings": {"serverName": sni, "fingerprint": "chrome",
                                "password": public_key, "shortId": short_id}
        }
    }]
}
with open(path, "w", encoding="utf-8") as output:
    json.dump(config, output)
PY
  "$XRAY_BIN" run -test -config "$work/client.json" >/dev/null
  "$XRAY_BIN" run -config "$work/client.json" >"$work/client.log" 2>&1 &
  probe_pid=$!

  for ((i=0; i<25; i++)); do
    ss -lnt "( sport = :${socks_port} )" | grep -q 'LISTEN' && break
    kill -0 "$probe_pid" 2>/dev/null || break
    sleep 0.2
  done

  for url in https://www.gstatic.com/generate_204 https://www.cloudflare.com/cdn-cgi/trace; do
    if code="$(curl --noproxy '' --socks5-hostname "127.0.0.1:${socks_port}" \
      --connect-timeout 5 --max-time 15 -sS -o /dev/null -w '%{http_code}' \
      "$url" 2>/dev/null)" && [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then
      ok "TCP REALITY 本机握手及 HTTPS 出站测试通过（HTTP ${code}）"
      return 0
    fi
  done
  warn "TCP REALITY 本机握手/出站测试失败；检查目标域名、密钥和 VPS 出站网络"
  tail -n 10 "$work/client.log" >&2 || true
  return 1
)

write_hy2_config() {
  local sni_guard="strict"
  [[ "$CERT_KIND" == "self-signed" ]] && sni_guard="disable"
  cat >"${HY2_CONFIG_FILE}.new" <<EOF
listen: :${HY2_PORT}
tls:
  cert: ${CERT_DIR}/server.crt
  key: ${CERT_DIR}/server.key
  sniGuard: ${sni_guard}
auth:
  type: password
  password: ${HY2_PASSWORD}
obfs:
  type: salamander
  salamander:
    password: ${HY2_OBFS_PASSWORD}
congestion:
  type: bbr
  bbrProfile: standard
udpIdleTimeout: 60s
EOF
  mv -f "${HY2_CONFIG_FILE}.new" "$HY2_CONFIG_FILE"
  chmod 600 "$HY2_CONFIG_FILE"
}

clash_tcp_proxy() {
  cat <<EOF
  - name: ${tcp_name}
    type: vless
    server: "${SERVER_ADDR}"
    port: ${REALITY_PORT}
    uuid: "${UUID}"
    network: tcp
    udp: true
    flow: xtls-rprx-vision
    packet-encoding: xudp
    tls: true
    servername: "${REALITY_SNI}"
    client-fingerprint: chrome
    reality-opts:
      public-key: "${REALITY_PUBLIC_KEY}"
      short-id: "${REALITY_SHORT_ID}"
EOF
}

clash_hy2_proxy() {
  cat <<EOF
  - name: ${hy2_name}
    type: hysteria2
    server: "${SERVER_ADDR}"
    port: ${HY2_PORT}
    password: "${HY2_PASSWORD}"
    obfs: salamander
    obfs-password: "${HY2_OBFS_PASSWORD}"
    sni: "${HY2_SNI}"
    skip-cert-verify: false
    alpn:
      - h3
EOF
  if [[ "$CERT_KIND" == "self-signed" ]]; then
    printf '    fingerprint: "%s"\n' "$HY2_CERT_FINGERPRINT"
  fi
}

clash_header() {
  cat <<EOF
mixed-port: ${CLASH_MIXED_PORT}
allow-lan: false
mode: rule
log-level: info
ipv6: true
proxies:
EOF
}

render_profiles() {
  local dest="$1" tcp_name="\"${SERVER_ADDR} - TCP-REALITY\"" hy2_name="\"${SERVER_ADDR} - HY2\""
  mkdir -p "$dest"
  {
    clash_header
    clash_tcp_proxy
    cat <<EOF
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - ${tcp_name}
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${dest}/clash-tcp.yaml"

  {
    clash_header
    clash_hy2_proxy
    cat <<EOF
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - ${hy2_name}
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${dest}/clash-hy2.yaml"

  {
    clash_header
    clash_tcp_proxy
    clash_hy2_proxy
    cat <<EOF
proxy-groups:
  - name: AUTO
    type: url-test
    proxies:
      - ${hy2_name}
      - ${tcp_name}
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 80
    lazy: true
  - name: FAILOVER
    type: fallback
    proxies:
      - ${hy2_name}
      - ${tcp_name}
    url: https://www.gstatic.com/generate_204
    interval: 60
    lazy: false
  - name: PROXY
    type: select
    proxies:
      - FAILOVER
      - AUTO
      - ${hy2_name}
      - ${tcp_name}
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${dest}/clash-all.yaml"
  chmod 600 "${dest}"/*.yaml
}

write_subscription_files() {
  if [[ "${1:-}" != existing ]]; then render_profiles "$SUB_DIR"; fi
  [[ "$SUB_ENABLED" == 1 ]] || return 0

  SUB_TOKEN="${SUB_TOKEN:-$(openssl rand -hex 24)}"
  SUB_PORT="${SUB_PORT:-18081}"
  SUB_ENABLED="${SUB_ENABLED:-1}"
  valid_port "$SUB_PORT" || die "SUB_PORT 无效：$SUB_PORT"
  if [[ "$SUB_PROVIDER" == http ]]; then
    SUB_SCHEME=http
  else
    SUB_SCHEME=https
  fi
  if [[ "$SUB_PROVIDER" != cloudflare ]]; then SUB_HOST="$SERVER_ADDR"; fi
  printf '%s' "$SUB_TOKEN" >"$SUB_TOKEN_FILE"
  chmod 600 "$SUB_TOKEN_FILE"
  cat >"$SUB_SERVER_FILE" <<'PY'
#!/usr/bin/env python3
import http.server
import hmac
import os
import ssl
import sys
from urllib.parse import urlsplit

root, port = sys.argv[1], int(sys.argv[3])
with open(sys.argv[2], encoding="ascii") as f:
    token = f.read().strip()
if not token:
    raise SystemExit("Missing subscription token")
allowed = {"clash-tcp.yaml", "clash-hy2.yaml", "clash-all.yaml"}

class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "text/yaml; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        parts = urlsplit(self.path).path.strip("/").split("/")
        if len(parts) != 2 or not hmac.compare_digest(parts[0].encode(), token.encode()) or parts[1] not in allowed:
            self.send_error(404)
            return
        with open(os.path.join(root, parts[1]), "rb") as stream:
            self._send(stream.read())

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, fmt, *args):
        return

class SubscriptionServer(http.server.ThreadingHTTPServer):
    def get_request(self):
        sock, address = self.socket.accept()
        sock.settimeout(8)
        return sock, address

    def process_request_thread(self, sock, address):
        try:
            if context:
                sock = context.wrap_socket(sock, server_side=True)
            self.finish_request(sock, address)
        except (OSError, ValueError):
            pass
        finally:
            self.shutdown_request(sock)

if len(sys.argv) == 6 and sys.argv[4] == "--http":
    context = None
    allowed = {"clash-all.yaml"}
elif len(sys.argv) == 7:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(sys.argv[4], sys.argv[5])
else:
    raise SystemExit("Missing subscription server parameters")
server = SubscriptionServer((sys.argv[-1], port), Handler)
server.serve_forever()
PY
  chmod 700 "$SUB_SERVER_FILE"
}

subscription_probe() {
  [[ "${SUB_ENABLED:-0}" == 1 ]] || return 0
  python3 - "$SUB_DIR" "$SUB_TOKEN_FILE" "$SUB_PORT" "$SERVER_ADDR" "$SUB_SCHEME" "$SUB_HOST" <<'PY'
import http.client
from pathlib import Path
import socket
import ssl
import sys
import time

root, token_file, port, target, scheme, hostname = sys.argv[1:]
token = Path(token_file).read_text(encoding="ascii").strip()
if scheme == "http":
    names = ("clash-all.yaml",)
    def connect():
        return http.client.HTTPConnection(target, int(port), timeout=5)
elif scheme == "https":
    names = ("clash-all.yaml", "clash-tcp.yaml", "clash-hy2.yaml")
    context = ssl.create_default_context()
    def connect():
        # Connect to this machine even before DNS caches expire. Send SNI and check the certificate.
        conn = http.client.HTTPSConnection(hostname, int(port), timeout=5, context=context)
        sock = socket.create_connection((target, int(port)), timeout=5)
        conn.sock = context.wrap_socket(sock, server_hostname=hostname)
        return conn
else:
    sys.exit("无效的订阅类型")
for i in range(20):
    try:
        with socket.create_connection((target, int(port)), timeout=3):
            break
    except OSError:
        if i == 19:
            sys.exit("订阅服务未开始监听")
        time.sleep(0.25)
for name in names:
    conn = connect()
    try:
        conn.request("GET", "/" + token + "/" + name)
        response = conn.getresponse()
        if response.status != 200 or response.read() != (Path(root) / name).read_bytes():
            sys.exit("订阅内容校验失败：" + name)
    finally:
        conn.close()
conn = connect()
try:
    conn.request("GET", "/invalid/clash-all.yaml")
    if conn.getresponse().status != 404:
        sys.exit("无效订阅令牌未被拒绝")
finally:
    conn.close()
print("Clash 综合订阅已通过本机校验" if scheme == "http" else "Clash 三份 HTTPS 订阅证书、内容和访问校验通过")
PY
}

write_unit() {
  local tcp_was_active=0 hy2_was_active=0
  systemctl is-active --quiet "${APP_NAME}.service" && tcp_was_active=1
  systemctl is-active --quiet "${APP_NAME}-hy2.service" && hy2_was_active=1
  cat >"$UNIT_FILE" <<EOF
[Unit]
Description=VLESS REALITY and Hysteria2 dual-entry service
Documentation=https://xtls.github.io/
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${XRAY_BIN} run -config ${CONFIG_FILE}
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=read-only
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
  cat >"$HY2_UNIT_FILE" <<EOF
[Unit]
Description=Hysteria2 UDP entry for ${APP_NAME}
Documentation=https://v2.hysteria.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${HYSTERIA_BIN} server -c ${HY2_CONFIG_FILE}
Restart=always
RestartSec=3s
Nice=-5
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=read-only
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
  write_sub_unit
  start_units "$tcp_was_active" "$hy2_was_active"
}

write_sub_unit() {
  local python_bin sub_exec identity="User=root"
  if [[ "$SUB_ENABLED" == 1 ]]; then
    python_bin="$(command -v python3)"
    sub_exec="${python_bin} ${SUB_SERVER_FILE} ${SUB_DIR} ${SUB_TOKEN_FILE} ${SUB_PORT}"
    if [[ "$SUB_PROVIDER" == http || "$SUB_PROVIDER" == cloudflare ]]; then
      # Never grant the subscription process access to the DNS API token or the ACME account.
      identity="DynamicUser=yes
CapabilityBoundingSet=
LimitNOFILE=256
TasksMax=64
LoadCredential=serve.py:$SUB_SERVER_FILE
LoadCredential=token:$SUB_TOKEN_FILE
LoadCredential=clash-all.yaml:$SUB_DIR/clash-all.yaml"
      sub_exec="$python_bin -I -B %d/serve.py %d %d/token $SUB_PORT"
      if [[ "$SUB_PROVIDER" == cloudflare ]]; then
        identity+="
LoadCredential=clash-tcp.yaml:$SUB_DIR/clash-tcp.yaml
LoadCredential=clash-hy2.yaml:$SUB_DIR/clash-hy2.yaml
LoadCredential=fullchain.pem:$ACME_DIR/dns/certificates/$SUB_HOST.crt
LoadCredential=private.pem:$ACME_DIR/dns/certificates/$SUB_HOST.key"
        sub_exec+=" %d/fullchain.pem %d/private.pem $SERVER_ADDR"
      else
        sub_exec+=" --http $SERVER_ADDR"
      fi
    elif [[ "$SUB_PROVIDER" == lego ]]; then
      sub_exec+=" ${LEGO_TLS}.crt ${LEGO_TLS}.key ${SERVER_ADDR}"
    else
      sub_exec+=" ${IP_TLS}/fullchain.pem ${IP_TLS}/privkey.pem ${SERVER_ADDR}"
    fi
    cat >"$SUB_UNIT_FILE" <<EOF
[Unit]
Description=Token-protected Clash subscription server for ${APP_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
${identity}
ExecStart=${sub_exec}
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=read-only
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
  else
    systemctl disable --now "${APP_NAME}-subscriptions.service" >/dev/null 2>&1 || true
    rm -f "$SUB_UNIT_FILE"
  fi
}

start_units() {
  local tcp_was_active="$1" hy2_was_active="$2"
  systemctl daemon-reload
  systemctl enable --now "${APP_NAME}.service"
  if (( tcp_was_active )); then
    systemctl restart "${APP_NAME}.service"
  fi
  systemctl enable --now "${APP_NAME}-hy2.service"
  if (( hy2_was_active )); then
    systemctl restart "${APP_NAME}-hy2.service"
  fi
  if [[ "$SUB_ENABLED" == 1 ]]; then
    systemctl enable "${APP_NAME}-subscriptions.service"
    systemctl restart "${APP_NAME}-subscriptions.service"
  fi
}

validate_ipv4() {
  python3 - "$1" <<'PY'
from ipaddress import IPv4Address
import sys
try:
    ip = IPv4Address(sys.argv[1])
except ValueError:
    sys.exit("需要有效的公网 IPv4 地址")
if not ip.is_global or ip.is_multicast or ip.is_reserved:
    sys.exit("需要可路由的公网 IPv4 地址")
PY
}

source_from_ssh() {
  local client="${SSH_CONNECTION:-}"
  client="${client%% *}"
  validate_ipv4 "$client" || die "无法读取 SSH 来源公网 IPv4，未更改白名单"
  printf '%s' "$client"
}

prepare_access() {
  local scope="$1" consent="$2"
  [[ "$ACTION" == install-file || "$consent" == --agree-tos ]] || die "请先阅读 Let's Encrypt 订户协议 https://letsencrypt.org/repository/ ，同意后在命令末尾添加 --agree-tos"
  case "$scope" in
    any) DIRECT_ACCESS=any ;;
    current) DIRECT_ACCESS="$(source_from_ssh)" ;;
    *) die "请选择 install current --agree-tos 或 install any --agree-tos，详见 help" ;;
  esac
  warn "标准 SOCKS5 的用户名密码以明文传输，请只在可信网络使用。仅代理账号通过认证后才能使用。"
}

check_address() {
  validate_ipv4 "$SERVER_ADDR" || die "请指定 SERVER_ADDR=本机公网IPv4"
  ip -o -4 addr show | awk '{split($4,a,"/"); print a[1]}' | grep -Fx "$SERVER_ADDR" >/dev/null ||
    die "公网地址不在本机网卡上，此版本需要直接绑定公网 IPv4 的 VPS"
}

# Limit access before the SOCKS greeting. Use only our own nftables table.
write_source_rules() {
  local path="$1"
  validate_ipv4 "$DIRECT_ACCESS"
  cat >"$path" <<EOF
table ip vps_dual_public
flush table ip vps_dual_public
table ip vps_dual_public {
  chain inbound {
    type filter hook input priority -10; policy accept;
    iifname != "lo" ip daddr $SERVER_ADDR tcp dport { $SOCKS_PORTS } ip saddr != $DIRECT_ACCESS drop
  }
}
EOF
  nft --check -f "$path"
}

configure_source() {
  [[ "$DIRECT_ACCESS" != any && "$SOCKS_ENABLED" == 1 ]] || return 0
  local nftbin
  nftbin="$(command -v nft)"
  write_source_rules "$APP_DIR/source.nft.new"
  mv -f "$APP_DIR/source.nft.new" "$APP_DIR/source.nft"
  cat >"/etc/systemd/system/$GUARD_UNIT.service" <<EOF
[Unit]
Description=Source filter for $APP_NAME
Before=$APP_NAME.service
After=nftables.service
[Service]
Type=oneshot
ExecStart=$nftbin -f $APP_DIR/source.nft
EOF
  mkdir -p "$UNIT_FILE.d"
  cat >"$UNIT_FILE.d/source.conf" <<EOF
[Unit]
Requires=$GUARD_UNIT.service
After=$GUARD_UNIT.service
EOF
  nft -f "$APP_DIR/source.nft"
}

replace_source() {
  require_root
  [[ -s "$STATE_FILE" ]] || die "尚未安装"
  load_state
  [[ "$DIRECT_ACCESS" != any && "$SOCKS_ENABLED" == 1 ]] || die "仅 current 模式需要更新来源"
  DIRECT_ACCESS="$(source_from_ssh)"
  configure_source
  save_state
  write_shares
  ok "仅允许新来源 $DIRECT_ACCESS 使用 SOCKS5，订阅和密码没有变化"
}

# Use a private Certbot installation and renewal database. Do not change HY2 TLS.
prepare_certbot() {
  local -a packages=()
  command -v apt-get >/dev/null || die "公网版自动安装依赖需要 Debian 或 Ubuntu"
  if [[ "$SUB_ENABLED" == 1 && ! -x "$CERTBOT" ]]; then packages+=(python3-venv); fi
  if [[ "$DIRECT_ACCESS" != any ]] && ! command -v nft >/dev/null; then packages+=(nftables); fi
  if (( ${#packages[@]} )); then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends "${packages[@]}"
  fi
  [[ "$SUB_ENABLED" == 1 ]] || return 0
  mkdir -p "$ACME_DIR"/{config,work,logs}
  if [[ ! -x "$CERTBOT" ]]; then
    python3 -m venv "$ACME_DIR/venv"
    "$ACME_DIR/venv/bin/python" -m pip install --disable-pip-version-check --index-url https://pypi.org/simple 'certbot>=5.4,<7'
  fi
  "$CERTBOT" --version
}

issue_subscription_certificate() {
  if [[ -s "$IP_TLS/fullchain.pem" && -s "$IP_TLS/privkey.pem" ]] &&
     openssl x509 -in "$IP_TLS/fullchain.pem" -noout -checkend 86400 >/dev/null &&
     openssl verify -verify_ip "$SERVER_ADDR" -untrusted "$IP_TLS/chain.pem" "$IP_TLS/cert.pem" >/dev/null 2>&1; then
    return 0
  fi
  info "通过 TCP/80 验证 $SERVER_ADDR，申请订阅专用 HTTPS 证书"
  "$CERTBOT" certonly --non-interactive --standalone --agree-tos --register-unsafely-without-email \
    --config-dir "$ACME_DIR/config" --work-dir "$ACME_DIR/work" --logs-dir "$ACME_DIR/logs" \
    --cert-name subscription --preferred-profile shortlived --ip-address "$SERVER_ADDR" \
    --http-01-address "$SERVER_ADDR" --keep-until-expiring ||
    die "证书签发失败，请检查 TCP/80 入站。无需重装，可用 bash $0 install-file ${access} 生成离线 YAML。不会降级为 HTTP。"
  openssl verify -verify_ip "$SERVER_ADDR" -untrusted "$IP_TLS/chain.pem" "$IP_TLS/cert.pem" ||
    die "证书链或 IP 不匹配，已停止部署"
}

write_renewal() {
  local renew_exec
  if [[ "$SUB_PROVIDER" == lego ]]; then
    renew_exec="$ACME_DIR/issue-ip --deploy-hook $ACME_DIR/reload-subscription"
  elif [[ "$SUB_PROVIDER" == cloudflare ]]; then
    renew_exec="$ACME_DIR/issue-dns --deploy-hook $ACME_DIR/reload-subscription"
  else
    renew_exec="$CERTBOT renew --non-interactive --no-random-sleep-on-renew --cert-name subscription --config-dir $ACME_DIR/config --work-dir $ACME_DIR/work --logs-dir $ACME_DIR/logs --deploy-hook \"/usr/bin/systemctl try-restart $APP_NAME-subscriptions.service\""
  fi
  cat >"/etc/systemd/system/$RENEW_UNIT.service" <<EOF
[Unit]
Description=Renew the $APP_NAME subscription certificate
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
UMask=0077
ExecStart=$renew_exec
EOF
  cat >"/etc/systemd/system/$RENEW_UNIT.timer" <<EOF
[Unit]
Description=Check $APP_NAME subscription certificate every 12 hours
[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=1800
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$RENEW_UNIT.timer"
  systemctl is-active --quiet "$RENEW_UNIT.timer" || die "证书续签定时器未启动"
}

remove_direct_units() {
  rm -f "/etc/systemd/system/$RENEW_UNIT.timer" "/etc/systemd/system/$RENEW_UNIT.service"
  if [[ -f "$UNIT_FILE.d/source.conf" ]]; then
    rm -f "$UNIT_FILE.d/source.conf" "/etc/systemd/system/$GUARD_UNIT.service"
    nft delete table ip vps_dual_public 2>/dev/null || true
  fi
}

# Only add rules to a firewall which the administrator already uses.
public_firewall() {
  local port key mode="" record="${2:-$APP_DIR/added-rules}"
  local -a ports=(80)
  if [[ "$1" == tls-alpn ]]; then
    ports=(443)
  elif [[ "$1" == subscription ]]; then
    ports=("$SUB_PORT")
  elif [[ "$1" == services ]]; then
    ports=("$REALITY_PORT")
    if [[ "$SUB_ENABLED" == 1 ]]; then ports+=("$SUB_PORT"); fi
    if [[ "$SOCKS_ENABLED" == 1 ]]; then ports+=("${ADS_PORTS[@]}"); fi
  fi
  if command -v ufw >/dev/null && LC_ALL=C ufw status | grep '^Status: active' >/dev/null; then
    mode=ufw
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    mode=firewalld
  fi
  if [[ -z "$mode" ]]; then
    if [[ "$1" == services ]]; then
      warn "请检查云安全组 TCP/${ports[*]} 和 UDP/$HY2_PORT"
    else
      warn "请确认云安全组已允许 TCP/${ports[*]} 入站"
    fi
    return 0
  fi
  local -a rules=()
  for port in "${ports[@]}"; do rules+=("$port/tcp"); done
  if [[ "$1" == services ]]; then rules+=("$HY2_PORT/udp"); fi
  for key in "${rules[@]}"; do
    if [[ "$mode" == ufw ]]; then
      if ! LC_ALL=C ufw status | awk -v p="$key" '$1==p && $2=="ALLOW" && $3=="Anywhere" {found=1} END{exit !found}'; then
        ufw allow "$key" comment "$APP_NAME" >/dev/null
        printf 'ufw %s\n' "$key" >>"$record"
      fi
    elif ! firewall-cmd --permanent --query-port="$key" >/dev/null; then
      firewall-cmd --permanent --add-port="$key" >/dev/null
      firewall-cmd --add-port="$key" >/dev/null
      printf 'firewalld %s\n' "$key" >>"$record"
    fi
  done
}

remove_firewall() {
  local record="${1:-$APP_DIR/added-rules}"
  [[ -r "$record" ]] || return 0
  local manager key
  while read -r manager key; do
    [[ "$key" =~ ^[0-9]+/(tcp|udp)$ ]] || continue
    if [[ "$manager" == ufw ]] && command -v ufw >/dev/null; then
      if LC_ALL=C ufw status | grep -F "$APP_NAME" | awk -v p="$key" '$1==p {found=1} END{exit !found}'; then
        ufw --force delete allow "$key" >/dev/null || true
      fi
    elif [[ "$manager" == firewalld ]] && command -v firewall-cmd >/dev/null; then
      firewall-cmd --permanent --remove-port="$key" >/dev/null || true
      firewall-cmd --remove-port="$key" >/dev/null || true
    fi
  done <"$record"
}

uri_host() {
  if [[ "$SERVER_ADDR" == *:* && "$SERVER_ADDR" != \[*\] ]]; then
    printf '[%s]' "$SERVER_ADDR"
  else
    printf '%s' "$SERVER_ADDR"
  fi
}

uri_encode() {
  local value="$1" out="" char hex i LC_ALL=C
  for ((i=0; i<${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      [a-zA-Z0-9.~_-]) out+="$char" ;;
      *) printf -v hex '%%%02X' "'$char"; out+="$hex" ;;
    esac
  done
  printf '%s' "$out"
}

print_map() {
  local port
  printf 'VPS 地址  %s\n' "$SERVER_ADDR"
  if [[ "$SUB_ENABLED" == 1 ]]; then
    printf 'Clash 订阅备注  %s - Clash     订阅入口  %s:%s\n' "$SERVER_ADDR" "$SUB_HOST" "$SUB_PORT"
  else
    printf 'Clash 本地配置文件  %s/clash-all.yaml\n' "$SUB_DIR"
    printf '通过 FinalShell 下载并导入 Clash Verge。当前没有在线订阅，也无需开启 SSH 转发。\n'
  fi
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    if [[ "$DIRECT_ACCESS" == any ]]; then
      printf 'SOCKS5 公网直连，允许任意来源凭账号密码访问。\n'
    else
      printf 'SOCKS5 公网直连，允许来源  %s\n' "$DIRECT_ACCESS"
    fi
    printf '标准 SOCKS5 登录不加密，请只在可信网络使用。\n'
    printf 'AdsPower 环境备注                    代理地址\n'
    for port in "${ADS_PORTS[@]}"; do
      printf '%-36s %s:%s\n' "${SERVER_ADDR} - ADS-${port}" "$SOCKS_BIND" "$port"
    done
  fi
}

write_shares() {
  local out="${1:-$SHARE_FILE}" host insecure pin_arg sub_url_host port
  host="$(uri_host)"
  insecure=0
  pin_arg=""
  if [[ "$CERT_KIND" == "self-signed" ]]; then
    insecure=1
    pin_arg="&pinSHA256=$(uri_encode "$HY2_PIN_SHA256")"
  fi
  print_map >"$out"
  cat >>"$out" <<EOF

以下内容含账号和订阅密钥，请勿截图分享。
VLESS-TCP-REALITY（主用）
vless://${UUID}@${host}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp&headerType=none#$(uri_encode "$SERVER_ADDR")-TCP-REALITY

Hysteria2（网络支持 UDP 时备用/加速）
hysteria2://${HY2_PASSWORD}@${host}:${HY2_PORT}/?obfs=salamander&obfs-password=${HY2_OBFS_PASSWORD}&sni=${HY2_SNI}&insecure=${insecure}${pin_arg}#$(uri_encode "$SERVER_ADDR")-HY2
EOF
  if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == http ]]; then
    printf '\nClash 综合订阅（HTTP 明文，请勿分享）\nhttp://%s:%s/%s/clash-all.yaml\n' \
      "$SERVER_ADDR" "$SUB_PORT" "$SUB_TOKEN" >>"$out"
  elif [[ "$SUB_ENABLED" == 1 ]]; then
    sub_url_host="$SUB_HOST"
    [[ "$sub_url_host" == *:* && "$sub_url_host" != \[*\] ]] && sub_url_host="[$sub_url_host]"
    cat >>"$out" <<EOF

Clash/Mihomo 订阅  ${SERVER_ADDR}
TCP：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-tcp.yaml?vps=${SERVER_ADDR}
HY2：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-hy2.yaml?vps=${SERVER_ADDR}
自动选择+故障切换：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-all.yaml
EOF
  fi
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    {
      printf '\nAdsPower 选择自定义 Socks5，按上表端口对应备注，每行一个环境。默认共用 VPS %s 的出口。\n' "$SERVER_ADDR"
      printf '主机:端口:账号:密码\n'
      for port in "${ADS_PORTS[@]}"; do
        printf '%s:%s:%s:%s\n' "$SOCKS_BIND" "$port" "${ADS_USERS[$port]}" "${ADS_PASSWORDS[$port]}"
      done
    } >>"$out"
  fi
  chmod 600 "$out"
}

# The initial issuance and the renewal timer use identical TLS-ALPN-01 settings.
issue_ip_443() {
  mkdir -p "$ACME_DIR/lego"
  chmod 700 "$ACME_DIR" "$ACME_DIR/lego"
  cat >"$ACME_DIR/issue-ip" <<EOF
#!/bin/sh
set -eu
umask 077
exec "$APP_DIR/bin/lego" run --accept-tos --path "$ACME_DIR/lego" --cert.name subscription --domains "$SERVER_ADDR" --profile shortlived --tls --tls.address "$SERVER_ADDR:443" "\$@"
EOF
  cat >"$ACME_DIR/reload-subscription" <<EOF
#!/bin/sh
exec /usr/bin/systemctl try-restart "$APP_NAME-subscriptions.service"
EOF
  chmod 700 "$ACME_DIR/issue-ip" "$ACME_DIR/reload-subscription"
  info "通过 TCP/443 验证 $SERVER_ADDR 并申请 Let's Encrypt 证书"
  "$ACME_DIR/issue-ip" ||
    die "证书申请未成功。若提示超时，请确认服务商允许公网 TCP/443 入站，修复后重新执行升级命令。"
  [[ -s "$LEGO_TLS.key" && -s "$LEGO_TLS.crt" ]] &&
    openssl verify -verify_ip "$SERVER_ADDR" -untrusted "$LEGO_TLS.crt" "$LEGO_TLS.crt" >/dev/null ||
    die "HTTPS 证书链或公网 IP 校验失败"
}

# Use Cloudflare DNS only for the fixed subdomain. The script never edits existing records.
subscription_dns() {
  python3 - "$1" "$2" "$SUB_HOST" "$SERVER_ADDR" <<'PY'
from pathlib import Path
import http.client
import json
import re
import sys
import urllib.parse

mode, temp, host, address = sys.argv[1:]
folder = Path(temp)
marker = folder / "new-dns"
auth = (folder / "cloudflare.token").read_text(encoding="ascii").strip()

def api(method, path, data=None):
    conn = http.client.HTTPSConnection("api.cloudflare.com", timeout=20)
    try:
        headers = {"Authorization": "Bearer " + auth, "Content-Type": "application/json"}
        conn.request(method, "/client/v4" + path, json.dumps(data) if data else None, headers)
        response = conn.getresponse()
        reply = json.loads(response.read())
        if not 200 <= response.status < 300 or reply.get("success") is not True:
            sys.exit("Cloudflare 请求失败，检查该域名的 Zone Read 和 DNS Edit 权限，HTTP %d" % response.status)
        return reply["result"]
    except (OSError, ValueError, KeyError, http.client.HTTPException):
        sys.exit("Cloudflare 接口暂时不可用，请检查网络或重试")
    finally:
        conn.close()

def match(row):
    return (row.get("name") == host and row.get("type") == "A"
            and row.get("content") == address and row.get("proxied") is False)

if mode == "undo":
    path = marker.read_text(encoding="ascii")
    if not re.fullmatch(r"/zones/[a-f0-9]{32}/dns_records/[a-f0-9]{32}", path):
        sys.exit("记录 ID 无效，未自动清理")
    if not match(api("GET", path)):
        sys.exit("记录已更改，未自动清理")
    api("DELETE", path)
else:
    zone = host[4:]
    zones = api("GET", "/zones?" + urllib.parse.urlencode({"name": zone}))
    active = [z for z in zones if z.get("name") == zone and z.get("status") == "active"]
    if len(active) != 1:
        sys.exit("请确认输入的是 Cloudflare 中状态为 Active 的根域名，且令牌仅授权该域名")
    path = "/zones/" + active[0]["id"] + "/dns_records"
    rows = api("GET", path + "?" + urllib.parse.urlencode({"name": host, "per_page": 100}))
    if rows and (len(rows) != 1 or not match(rows[0])):
        sys.exit(host + " 已有其他解析或开启了代理，未覆盖原记录")
    if mode == "create" and not rows:
        row = api("POST", path, {"name": host, "type": "A", "content": address, "ttl": 300, "proxied": False})
        marker.write_text(path + "/" + row["id"], encoding="ascii")
        if not match(row):
            sys.exit("Cloudflare DNS 记录检查失败")
PY
}

issue_dns_certificate() {
  local work="$1" zone token cert
  set +x
  info "请输入 Cloudflare 中已生效的根域名。脚本将为 sub 子域名申请证书并添加仅 DNS 的 A 记录。"
  read -r -p "根域名（例如 12345678.xyz）> " zone || die "未输入域名"
  zone="${zone%$'\r'}"
  zone="${zone,,}"
  zone="${zone%.}"
  [[ "${#zone}" -le 249 && "$zone" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$ ]] ||
    die "域名格式无效，请去掉 https://、端口和路径"
  SUB_HOST="sub.$zone"
  info "为 $SUB_HOST 申请证书。使用仅限 $zone 的 Zone Read 和 DNS Edit 令牌，保存在 VPS 供自动续签。"
  read -r -s -p "Cloudflare API Token（粘贴后回车，不回显）> " token || die "未输入令牌"
  token="${token%$'\r'}"
  printf '\n'
  [[ "${#token}" -ge 16 && "${#token}" -le 256 && "$token" =~ ^[a-zA-Z0-9._-]+$ ]] || die "令牌格式无效，请使用 API Token"
  printf '%s' "$token" >"$work/cloudflare.token"
  unset token
  subscription_dns check "$work"
  mkdir -p "$ACME_DIR/dns"
  chmod 700 "$ACME_DIR" "$ACME_DIR/dns"
  cat >"$work/issue-dns" <<EOF
#!/bin/sh
set -eu
umask 077
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_DNS_API_TOKEN CLOUDFLARE_ZONE_API_TOKEN CF_API_EMAIL CF_API_KEY CF_DNS_API_TOKEN CF_ZONE_API_TOKEN CLOUDFLARE_BASE_URL CLOUDFLARE_BASE_URL_FILE
export CLOUDFLARE_DNS_API_TOKEN_FILE="\$(dirname "\$0")/cloudflare.token"
exec "$APP_DIR/bin/lego" run --accept-tos --path "$ACME_DIR/dns" --cert.name "$SUB_HOST" --domains "$SUB_HOST" --dns cloudflare "\$@"
EOF
  cat >"$work/reload-subscription" <<EOF
#!/bin/sh
exec /usr/bin/systemctl try-restart "$APP_NAME-subscriptions.service"
EOF
  chmod 700 "$work/issue-dns" "$work/reload-subscription"
  info "通过 DNS 验证 $SUB_HOST，等待证书签发"
  "$work/issue-dns" || die "证书申请未完成，请检查域名是否已生效及令牌权限"
  cert="$ACME_DIR/dns/certificates/$SUB_HOST"
  [[ -s "$cert.key" && -s "$cert.crt" ]] &&
    openssl verify -verify_hostname "$SUB_HOST" -untrusted "$cert.crt" "$cert.crt" >/dev/null ||
    die "订阅证书链或域名校验失败"
  subscription_dns create "$work"
}

print_link() {
  [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" =~ ^https?$ && "$SUB_TOKEN" =~ ^[0-9a-f]{48}$ &&
     "$SUB_TOKEN" == "$(<"$SUB_TOKEN_FILE")" ]] || die "在线订阅未启用或密钥不匹配"
  printf '\nClash 综合订阅链接（请妥善保存，请勿公开）\n%s://%s:%s/%s/clash-all.yaml\n' \
    "$SUB_SCHEME" "$SUB_HOST" "$SUB_PORT" "$SUB_TOKEN"
}

# Promote a file-only installation without re-rendering profiles or restarting either proxy.
subscribe() (
  require_root
  [[ -s "$STATE_FILE" && ! -L "$APP_DIR" ]] || die "没有找到 vps-dual-public 的安装状态"
  check_platform
  need_cmd flock
  exec 9>"$APP_DIR/subscribe.lock"
  flock -n 9 || die "另一条订阅升级命令正在执行"
  load_state
  check_address
  valid_port "$SUB_PORT" || die "订阅端口无效"
  local migrating=0 was_active=0
  if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == http && "$ACTION" == subscribe-dns ]]; then
    [[ "$SUB_PROVIDER" == http && -s "$SUB_UNIT_FILE" && -s "$SUB_TOKEN_FILE" && -s "$SUB_SERVER_FILE" ]] ||
      die "无法确认现有 HTTP 订阅的配置，未作变更"
    migrating=1
    if systemctl is-active --quiet "$APP_NAME-subscriptions.service"; then was_active=1; fi
  elif [[ "$SUB_ENABLED" == 1 ]]; then
    if [[ "$SUB_SCHEME" == http ]]; then
      warn "已有 HTTP 明文订阅。传输中的链接和节点凭据可被读取或篡改。"
      [[ "$ACTION" != subscribe ]] || die "请先用 http-off 关闭明文订阅，再启用 HTTPS"
    fi
    subscription_probe || die "已有在线订阅，但本机自检未通过。请检查订阅服务。"
    print_link
    exit 0
  fi
  [[ "$migrating" == 1 || ( "$SUB_ENABLED" == 0 && "$SUB_SCHEME" == file ) ]] || die "无法识别现有订阅状态"
  local name port pending touched=0
  local -a ports profiles
  if [[ "$ACTION" == subscribe-dns ]]; then
    [[ "${1:-}" == --agree-tos ]] || die "同意 https://letsencrypt.org/repository/ 的订户协议后添加 --agree-tos"
    SUB_PROVIDER=cloudflare
    ports=("$SUB_PORT")
    profiles=(clash-tcp.yaml clash-hy2.yaml clash-all.yaml)
  elif [[ "$ACTION" == subscribe-http ]]; then
    warn "HTTP 明文传输，链路上的第三方可能读取订阅链接、节点凭据或篡改配置。"
    [[ "${1:-}" == --allow-http ]] || die "只有明确接受此风险才可添加 --allow-http"
    PRE_HTTP_PORT="$SUB_PORT"
    SUB_PROVIDER=http
    SUB_PORT=18080
    ports=("$SUB_PORT")
    profiles=(clash-all.yaml)
  else
    [[ "$ACTION" == subscribe && "${1:-}" == --agree-tos ]] ||
      die "当前为本地文件模式。如同意 https://letsencrypt.org/repository/ 的订户协议，运行 bash $0 subscribe --agree-tos"
    [[ "$SUB_PORT" != 443 ]] || die "订阅端口不能与证书验证端口 443 重复"
    SUB_PROVIDER=lego
    ports=(443 "$SUB_PORT")
    profiles=(clash-tcp.yaml clash-hy2.yaml clash-all.yaml)
  fi
  for name in "${profiles[@]}"; do
    [[ -s "$SUB_DIR/$name" && ! -L "$SUB_DIR/$name" ]] || die "缺少本地配置文件 $name 或文件为符号链接"
  done
  local rows
  for port in "${ports[@]}"; do
    [[ "$REALITY_PORT" != "$port" && ",$SOCKS_PORTS," != *",$port,"* ]] || die "端口 $port 与已有节点冲突"
    if (( migrating )); then
      check_listener t "$port" "$APP_NAME-subscriptions.service"
      continue
    fi
    rows="$(ss -H -lnt "sport = :$port")" || die "无法检查 TCP/$port"
    [[ -z "$rows" ]] || die "TCP/$port 已被占用。已停止升级，未关闭任何现有服务。"
  done
  if [[ "$SUB_PROVIDER" == lego || "$SUB_PROVIDER" == cloudflare ]]; then
    need_cmd tar
    need_cmd sha256sum
    install_binary lego
  fi
  pending="$(mktemp -d "$APP_DIR/subscribe.XXXXXXXX")"
  touch "$pending/rules"
  cp "$SHARE_FILE" "$pending/old-share"
  cp "$STATE_FILE" "$pending/old-state"
  if (( migrating )); then
    cp -p "$SUB_UNIT_FILE" "$pending/old-unit"
    cp -p "$SUB_SERVER_FILE" "$pending/old-server"
    cp -p "$SUB_TOKEN_FILE" "$pending/old-token"
  fi
  rollback_subscription() {
    set +e
    if (( touched )); then
      if [[ "$SUB_PROVIDER" == lego || "$SUB_PROVIDER" == cloudflare ]]; then
        systemctl disable --now "$RENEW_UNIT.timer" >/dev/null 2>&1
        systemctl stop "$RENEW_UNIT.service" >/dev/null 2>&1
        rm -f "/etc/systemd/system/$RENEW_UNIT.timer" "/etc/systemd/system/$RENEW_UNIT.service"
      fi
      systemctl disable --now "$APP_NAME-subscriptions.service" >/dev/null 2>&1
      rm -f "$SUB_UNIT_FILE"
      systemctl daemon-reload
      mv -f "$pending/old-share" "$SHARE_FILE"
      mv -f "$pending/old-state" "$STATE_FILE"
      if (( migrating )); then
        mv -f "$pending/old-token" "$SUB_TOKEN_FILE"
        mv -f "$pending/old-server" "$SUB_SERVER_FILE"
        mv -f "$pending/old-unit" "$SUB_UNIT_FILE"
        systemctl daemon-reload
        systemctl enable "$APP_NAME-subscriptions.service"
        if (( was_active )); then systemctl start "$APP_NAME-subscriptions.service"; fi
      else
        rm -f "$SUB_TOKEN_FILE" "$SUB_SERVER_FILE"
      fi
    fi
    if [[ "$SUB_PROVIDER" == cloudflare ]]; then
      if [[ -s "$pending/new-dns" ]]; then
        subscription_dns undo "$pending" || warn "请手动检查新建的 $SUB_HOST 记录"
      fi
      if (( touched )); then rm -f "$ACME_DIR/cloudflare.token" "$ACME_DIR/issue-dns"; fi
    fi
    remove_firewall "$pending/rules"
    rm -rf -- "$pending"
    warn "本次升级未完成，保留原节点和本地 YAML。"
  }
  trap rollback_subscription EXIT
  if [[ "$SUB_PROVIDER" == lego ]]; then
    public_firewall tls-alpn "$pending/rules"
    issue_ip_443
  elif [[ "$SUB_PROVIDER" == cloudflare ]]; then
    issue_dns_certificate "$pending"
  fi
  SUB_ENABLED=1
  SUB_TOKEN="$(openssl rand -hex 24)"
  [[ "$SUB_TOKEN" =~ ^[0-9a-f]{48}$ ]] || die "无法生成随机订阅密钥"
  touched=1
  if [[ "$SUB_PROVIDER" == cloudflare ]]; then
    install -m 600 "$pending/cloudflare.token" "$ACME_DIR/cloudflare.token"
    install -m 700 "$pending/issue-dns" "$ACME_DIR/issue-dns"
    install -m 700 "$pending/reload-subscription" "$ACME_DIR/reload-subscription"
  fi
  if (( migrating )); then systemctl stop "$APP_NAME-subscriptions.service"; fi
  write_subscription_files existing
  write_sub_unit
  systemctl daemon-reload
  systemctl enable --now "$APP_NAME-subscriptions.service"
  subscription_probe || die "订阅自检失败"
  if [[ "$SUB_PROVIDER" == lego || "$SUB_PROVIDER" == cloudflare ]]; then write_renewal; fi
  public_firewall subscription "$pending/rules"
  write_shares "$pending/share"
  mv -f "$pending/share" "$SHARE_FILE"
  save_state
  if [[ "$SUB_PROVIDER" == http ]]; then
    mv -f "$pending/rules" "$APP_DIR/http-rules"
  else
    if (( migrating )) && [[ -f "$APP_DIR/http-rules" ]]; then
      cat "$APP_DIR/http-rules" >>"$pending/rules"
    fi
    cat "$pending/rules" >>"$APP_DIR/added-rules"
  fi
  trap - EXIT
  if (( migrating )); then rm -f "$APP_DIR/http-rules"; fi
  rm -rf -- "$pending"
  print_link
)

http_off() (
  require_root
  [[ -s "$STATE_FILE" && ! -L "$APP_DIR" ]] || die "尚未安装"
  exec 9>"$APP_DIR/subscribe.lock"
  flock -n 9 || die "另一条订阅命令正在执行"
  load_state
  [[ "$SUB_PROVIDER" == http && "$SUB_SCHEME" == http ]] || die "没有可关闭的 HTTP 明文订阅"
  systemctl disable --now "$APP_NAME-subscriptions.service"
  remove_firewall "$APP_DIR/http-rules"
  rm -f "$SUB_UNIT_FILE" "$SUB_TOKEN_FILE" "$SUB_SERVER_FILE" "$APP_DIR/http-rules"
  systemctl daemon-reload
  SUB_ENABLED=0
  SUB_PORT="${PRE_HTTP_PORT:-18081}"
  SUB_PROVIDER=certbot
  SUB_SCHEME=file
  SUB_TOKEN=""
  write_shares "$SHARE_FILE.new"
  mv -f "$SHARE_FILE.new" "$SHARE_FILE"
  save_state
  ok "HTTP 订阅已关闭。原有节点和本地 YAML 已保留。"
)

show_config() {
  require_root
  [[ -f "$STATE_FILE" && -f "$SHARE_FILE" ]] || die "尚未安装"
  load_state
  printf '\n%s\n\n' "$(cat "$SHARE_FILE")"
  printf 'TCP 服务：'; systemctl is-active "${APP_NAME}.service" || true
  printf 'HY2 服务：'; systemctl is-active "${APP_NAME}-hy2.service" || true
  if [[ "${SUB_ENABLED:-0}" == 1 ]]; then
    printf '订阅服务：'; systemctl is-active "${APP_NAME}-subscriptions.service" || true
  fi
  printf 'REALITY：TCP/%s，SNI=%s\n' "$REALITY_PORT" "$REALITY_SNI"
  printf 'HY2：UDP/%s，SNI=%s，证书=%s\n' "$HY2_PORT" "$HY2_SNI" "$CERT_KIND"
  printf 'HY2 调优：Restart=%s，Nice=%s，rmem=%s，wmem=%s\n' \
    "$(systemctl show "${APP_NAME}-hy2.service" -p Restart --value 2>/dev/null || echo unknown)" \
    "$(systemctl show "${APP_NAME}-hy2.service" -p Nice --value 2>/dev/null || echo unknown)" \
    "$(sysctl -n net.core.rmem_max 2>/dev/null || echo unknown)" \
    "$(sysctl -n net.core.wmem_max 2>/dev/null || echo unknown)"
}

diagnose() {
  require_root
  [[ -f "$STATE_FILE" ]] || die "尚未安装"
  load_state
  echo "== service =="
  systemctl --no-pager --full status "${APP_NAME}.service" || true
  systemctl --no-pager --full status "${APP_NAME}-hy2.service" || true
  [[ "${SUB_ENABLED:-0}" == 1 ]] && systemctl --no-pager --full status "${APP_NAME}-subscriptions.service" || true
  echo "== listeners =="
  ss -lntup | awk -v tcp=":${REALITY_PORT}" -v udp=":${HY2_PORT}" 'NR==1 || index($0,tcp) || index($0,udp)'
  socks_probe
  echo "== HY2 stability tuning =="
  systemctl show "${APP_NAME}-hy2.service" -p Restart -p Nice -p NRestarts || true
  sysctl net.core.rmem_max net.core.wmem_max 2>/dev/null || true
  echo "== routes and MTU =="
  ip route show || true
  ip -br link || true
  echo "== kernel network counters =="
  if command -v nstat >/dev/null 2>&1; then
    nstat -az | grep -E 'TcpRetransSegs|TcpExtTCPTimeouts|IpInDiscards|IpOutDiscards|UdpInErrors|UdpRcvbufErrors|UdpSndbufErrors' || true
  fi
  ip -s link || true
  echo "== active TCP congestion/retransmission =="
  ss -tin state established || true
  if command -v ping >/dev/null 2>&1; then
    echo "== short outbound loss sample (not the client path) =="
    ping -c 5 -W 1 1.1.1.1 || true
    ping -c 5 -W 1 8.8.8.8 || true
  fi
  echo "== config test =="
  "$XRAY_BIN" run -test -config "$CONFIG_FILE"
  subscription_probe
  echo "== recent log =="
  journalctl -u "${APP_NAME}.service" -n 30 --no-pager || true
  journalctl -u "${APP_NAME}-hy2.service" -n 30 --no-pager || true
  [[ "${SUB_ENABLED:-0}" == 1 ]] && journalctl -u "${APP_NAME}-subscriptions.service" -n 30 --no-pager || true
}

uninstall_app() {
  require_root
  load_state
  systemctl disable --now "${RENEW_UNIT}.timer" >/dev/null 2>&1 || true
  systemctl stop "${RENEW_UNIT}.service" >/dev/null 2>&1 || true
  systemctl disable --now "${APP_NAME}.service" >/dev/null 2>&1 || true
  systemctl disable --now "${APP_NAME}-hy2.service" >/dev/null 2>&1 || true
  systemctl disable --now "${APP_NAME}-subscriptions.service" >/dev/null 2>&1 || true
  remove_firewall
  remove_firewall "$APP_DIR/http-rules"
  remove_direct_units
  rm -f "$UNIT_FILE"
  rm -f "$HY2_UNIT_FILE"
  rm -f "$SUB_UNIT_FILE"
  rm -rf -- "$APP_DIR"
  systemctl daemon-reload
  ok "已移除 $APP_NAME 的服务、配置和防火墙规则；已移除本版本专用核心"
}

install_app() {
  require_root
  check_platform
  local access="${1:-}" consent="${2:-}"
  [[ "$access" == current || "$access" == any ]] || die "请选择 current 或 any，详见 help"
  [[ "$ACTION" == install-file || "$consent" == --agree-tos ]] || die "请阅读 help，选择访问范围并确认订户协议"
  install_dependencies
  [[ ! -L "$APP_DIR" ]] || die "配置目录不能为符号链接"
  mkdir -p "$APP_DIR"
  chmod 700 "$APP_DIR"
  local requested_socks_enabled="${SOCKS_ENABLED-}" requested_socks_port="${SOCKS_PORT-}"
  local requested_socks_ports="${SOCKS_PORTS-}"
  unset SOCKS_PORT SOCKS_PORTS
  local requested_reality_port="${REALITY_PORT-}"
  local requested_hy2_port="${HY2_PORT-}"
  local requested_reality_sni="${REALITY_SNI-}"
  local requested_hy2_sni="${HY2_SNI-}"
  local requested_server_addr="${SERVER_ADDR-}"
  local requested_sub_port="${SUB_PORT-}"
  local requested_clash_mixed_port="${CLASH_MIXED_PORT-}"
  load_state
  if [[ -s "$STATE_FILE" ]]; then
    [[ "$SUB_PROVIDER" != cloudflare ]] || die "已启用域名 HTTPS 订阅。用 link 查看链接，update 更新内核。"
    [[ "$SUB_PROVIDER" != http ]] || die "已开启 HTTP 订阅。查看链接用 link，关闭明文订阅用 http-off。"
    [[ "$SUB_PROVIDER" != lego ]] || die "已启用 443 验证。查看订阅请运行 bash $0 link，更新内核请用 update"
    [[ "$ACTION" != install-file || "$SUB_ENABLED" == 0 ]] || die "已有 HTTPS 订阅，不做降级。请直接下载 $SUB_DIR/clash-all.yaml"
    if [[ "$DIRECT_ACCESS" == any && "$access" != any || "$DIRECT_ACCESS" != any && "$access" != current ]]; then
      die "重跑安装须保留原来的访问范围，已停止避免误开放"
    fi
    [[ -z "$requested_server_addr" || "$requested_server_addr" == "$SERVER_ADDR" ]] || die "已安装机器不支持直接更换公网 IP"
    [[ -z "$requested_socks_port$requested_socks_ports$requested_reality_port$requested_sub_port$requested_hy2_port" ]] ||
      die "重复安装请省略端口参数，会自动沿用已保存的端口"
  else
    prepare_access "$access" "$consent"
  fi
  SOCKS_ENABLED="${requested_socks_enabled:-${SOCKS_ENABLED:-1}}"
  select_socks_ports "$requested_socks_port" "$requested_socks_ports"

  REALITY_PORT="${requested_reality_port:-${REALITY_PORT:-14443}}"
  HY2_PORT="${requested_hy2_port:-${HY2_PORT:-18443}}"
  REALITY_SNI="${requested_reality_sni:-${REALITY_SNI:-www.cloudflare.com}}"
  SERVER_ADDR="${requested_server_addr:-${SERVER_ADDR:-$(detect_server_addr)}}"
  HY2_SNI="${requested_hy2_sni:-${HY2_SNI:-$SERVER_ADDR}}"
  SUB_PORT="${requested_sub_port:-${SUB_PORT:-18081}}"
  CLASH_MIXED_PORT="${requested_clash_mixed_port:-${CLASH_MIXED_PORT:-7897}}"
  if [[ "$ACTION" == install-file ]]; then
    SUB_ENABLED=0
    SUB_TOKEN=""
    SUB_SCHEME=file
  else
    SUB_ENABLED=1
    SUB_TOKEN="${SUB_TOKEN:-$(openssl rand -hex 24)}"
    [[ "$SUB_TOKEN" =~ ^[0-9a-f]{48}$ ]] || die "订阅路径需要 48 位随机十六进制字符"
    SUB_SCHEME=https
  fi
  SUB_HOST="$SERVER_ADDR"
  SOCKS_BIND="$SERVER_ADDR"

  valid_port "$REALITY_PORT" || die "REALITY_PORT 无效：$REALITY_PORT"
  valid_port "$HY2_PORT" || die "HY2_PORT 无效：$HY2_PORT"
  valid_port "$SUB_PORT" || die "SUB_PORT 无效：$SUB_PORT"
  valid_port "$CLASH_MIXED_PORT" || die "CLASH_MIXED_PORT 无效：$CLASH_MIXED_PORT"
  check_address
  [[ "$REALITY_PORT" != "$HY2_PORT" ]] || warn "TCP 与 UDP 可使用同一个数字端口，但排障时容易混淆"
  valid_name "$REALITY_SNI" || die "REALITY_SNI 格式无效"
  valid_host "$HY2_SNI" || die "HY2_SNI 格式无效"
  [[ -n "$SERVER_ADDR" ]] || die "无法检测公网地址，请设置 SERVER_ADDR=你的公网IPv4"
  valid_host "$SERVER_ADDR" || die "SERVER_ADDR 格式无效"
  check_ports
  prepare_socks
  if [[ -e /etc/x-ui/x-ui.db ]]; then
    warn "检测到 3X-UI，本脚本独立运行，不同步面板节点。"
  fi

  install_binary xray
  install_binary hysteria
  prepare_certbot
  if [[ "$SUB_ENABLED" == 1 ]]; then
    public_firewall challenge
    issue_subscription_certificate
  fi
  configure_source
  make_keys
  make_certificate
  check_reality_target
  write_config
  write_hy2_config
  write_subscription_files
  save_state
  write_unit
  if [[ "$SUB_ENABLED" == 1 ]]; then write_renewal; fi
  public_firewall services
  write_shares
  save_state

  systemctl is-active --quiet "${APP_NAME}.service" || {
    journalctl -u "${APP_NAME}.service" -n 30 --no-pager || true
    die "TCP REALITY 服务未能启动"
  }
  systemctl is-active --quiet "${APP_NAME}-hy2.service" || {
    journalctl -u "${APP_NAME}-hy2.service" -n 30 --no-pager || true
    die "HY2 服务未能启动"
  }
  if [[ "$SUB_ENABLED" == 1 ]]; then
    systemctl is-active --quiet "${APP_NAME}-subscriptions.service" || {
      journalctl -u "${APP_NAME}-subscriptions.service" -n 30 --no-pager || true
      die "订阅服务未能启动"
    }
  fi
  socks_probe || die "SOCKS5 认证自检失败"
  subscription_probe || die "订阅自检失败，请检查服务及证书链"
  tcp_local_probe || die "TCP REALITY 实际连通性测试未通过；未将该节点标记为可用"
  print_map
  ok "部署完成。查看节点及账号：sudo cat $SHARE_FILE （请勿公开）"
}

update_core() {
  require_root
  [[ -f "$STATE_FILE" ]] || die "尚未安装"
  install_dependencies
  load_state
  install_binary xray
  install_binary hysteria
  "$XRAY_BIN" run -test -config "$CONFIG_FILE"
  systemctl restart "${APP_NAME}.service"
  systemctl restart "${APP_NAME}-hy2.service"
  [[ "${SUB_ENABLED:-0}" == 1 ]] && systemctl restart "${APP_NAME}-subscriptions.service"
  socks_probe
  ok "核心升级并重启完成：$($XRAY_BIN version | head -n1)；$($HYSTERIA_BIN version 2>/dev/null | head -n1 || true)"
}

usage() {
  cat <<'EOF'
Ubuntu 24.04 / 26.04，amd64 或 arm64，需要 systemd 和独立公网 IPv4。
此独立版使用 /etc/vps-dual-public，不会迁移或停止旧服务。端口冲突时停止。
本地文件模式不申请公网证书，不需要 TCP/80 或 18081，不创建在线订阅。
  bash vps-dual-public.sh install-file any
  bash vps-dual-public.sh install-file current
下载 /etc/vps-dual-public/subscriptions/clash-all.yaml 后导入 Clash Verge。
可选的 HTTP 明文订阅仅提供综合配置，使用 TCP/18080。链路上的第三方可读取链接和节点密码或篡改配置。
仅在接受明文传输风险时执行，已有 HTTPS 订阅不会被降级。更改本地 YAML 后重启订阅服务以更新内容。
  bash vps-dual-public.sh subscribe-http --allow-http
仅关闭 HTTP 明文订阅并保留节点。
  bash vps-dual-public.sh http-off
开通 HTTPS 订阅前，请阅读 Let's Encrypt 订户协议 https://letsencrypt.org/repository/ ，同意后选择对应命令。
使用 Cloudflare 接管的新域名，从文件或 HTTP 模式直接升级到 HTTPS。无需开放 80 或 443 来验证域名。
  bash vps-dual-public.sh subscribe-dns --agree-tos
输入根域名和仅限该域名的 Zone Read、DNS Edit 令牌。令牌仅在 VPS 保存供续签，切勿分享。
脚本为 sub.根域名 添加直连 A 记录，不覆盖冲突记录。保留订阅端口，更换订阅路径，旧 HTTP 链接失效。
卸载后请在 Cloudflare 撤销专用令牌并删除不再需要的 sub 记录。
已安装文件模式时，单独开通 HTTPS 订阅。TCP/443 用于验证和自动续签，默认 TCP/18081 提供订阅。
  bash vps-dual-public.sh subscribe --agree-tos
仅验证并显示现有综合订阅链接。
  bash vps-dual-public.sh link
直接安装带在线订阅的版本使用 TCP/80 验证和续签。
  bash vps-dual-public.sh install any --agree-tos
  bash vps-dual-public.sh install current --agree-tos
any 允许从任意网络凭密码使用 SOCKS5。current 限制为当前 SSH 来源公网 IPv4，换网后执行 allow-current。
标准 SOCKS5 登录没有传输加密，请在可信网络使用。10 个端口默认共用 VPS 出口。
Clash 在订阅页导入以 clash-all.yaml 开头的综合配置链接。无需 SSH 转发。IP 证书自动续签。
云安全组需允许 TCP 14443、30852 到 30861 以及 UDP 18443。在线模式另需订阅端口，HTTPS 另需验证端口。
首次安装可指定 SERVER_ADDR、REALITY_PORT、HY2_PORT、SUB_PORT、SOCKS_PORT 或 SOCKS_PORTS。
  SOCKS_PORT=32001 bash vps-dual-public.sh install any --agree-tos
  SOCKS_PORTS=30852,31020,32030,33040,34050,35060,36070,37080,38090,39100 bash vps-dual-public.sh install any --agree-tos
管理命令  bash vps-dual-public.sh [map|show|status|restart|diagnose|allow-current|update|uninstall]
map 仅打印地址端口。show 显示完整订阅和密码，不要截图公开。重新运行安装会沿用原账号和端口。
EOF
}

case "$ACTION" in
  subscribe|subscribe-dns|subscribe-http|link) subscribe "${2:-}" ;;
  http-off) http_off ;;
  install|install-file) install_app "${2:-}" "${3:-}" ;;
  allow-current) replace_source ;;
  show)      show_config ;;
  map)       require_root; [[ -f "$STATE_FILE" ]] || die "尚未安装"; load_state; print_map ;;
  status)    require_root; load_state; systemctl --no-pager --full status "${APP_NAME}.service" "${APP_NAME}-hy2.service" || true; [[ "${SUB_ENABLED:-0}" == 1 ]] && systemctl --no-pager --full status "${APP_NAME}-subscriptions.service" || true ;;
  diagnose)  diagnose ;;
  restart)
    require_root
    [[ -f "$STATE_FILE" ]] || die "尚未安装"
    load_state
    systemctl restart "${APP_NAME}.service" "${APP_NAME}-hy2.service"
    if [[ "$SUB_ENABLED" == 1 ]]; then
      systemctl restart "${APP_NAME}-subscriptions.service"
    fi
    socks_probe
    subscription_probe
    ok "重启完成"
    ;;
  update)    update_core ;;
  uninstall) uninstall_app ;;
  help|-h)   usage ;;
  *)         usage; exit 2 ;;
esac
