#!/usr/bin/env bash
# vps-dual-ads.sh - VLESS TCP REALITY + Hysteria2 dual-entry installer
# Based on baibai131131/deploy_nodes@b7bba12fb04d66daa750c1623bcbf250922b4f5b.
# Adds an authenticated SSH-local SOCKS5 listener and protects plaintext subscriptions.
# Independent services and pinned release binaries. Run with help for details.

set -Eeuo pipefail
umask 077

readonly APP_NAME="vps-dual-ads"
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

ACTION="${1:-install}"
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
  fi
}

save_state() {
  {
    printf 'SOCKS_ENABLED=%q\n' "$SOCKS_ENABLED"
    printf 'SOCKS_PORT=%q\n' "$SOCKS_PORT"
    printf 'SOCKS_USER=%q\n' "$SOCKS_USER"
    printf 'SOCKS_PASS=%q\n' "$SOCKS_PASS"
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
    printf 'UFW_TCP_ADDED=%q\n' "$UFW_TCP_ADDED"
    printf 'UFW_UDP_ADDED=%q\n' "$UFW_UDP_ADDED"
    printf 'FIREWALLD_TCP_ADDED=%q\n' "$FIREWALLD_TCP_ADDED"
    printf 'FIREWALLD_UDP_ADDED=%q\n' "$FIREWALLD_UDP_ADDED"
    printf 'SUB_TOKEN=%q\n' "$SUB_TOKEN"
    printf 'SUB_PORT=%q\n' "$SUB_PORT"
    printf 'CLASH_MIXED_PORT=%q\n' "$CLASH_MIXED_PORT"
    printf 'SUB_ENABLED=%q\n' "$SUB_ENABLED"
    printf 'SUB_SCHEME=%q\n' "$SUB_SCHEME"
    printf 'SUB_HOST=%q\n' "$SUB_HOST"
    printf 'SUB_UFW_ADDED=%q\n' "$SUB_UFW_ADDED"
    printf 'SUB_FIREWALLD_ADDED=%q\n' "$SUB_FIREWALLD_ADDED"
  } >"${STATE_FILE}.new"
  mv -f "${STATE_FILE}.new" "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

detect_server_addr() {
  local value=""
  value="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ -n "$value" ]] || value="$(curl -6fsS --max-time 5 https://api64.ipify.org 2>/dev/null || true)"
  [[ -n "$value" ]] || value="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  printf '%s' "$value"
}

# Pinned official releases. Extract only the executable into this instance's private directory.
install_binary() (
  local name="$1" dest="$APP_DIR/bin/$1" work url digest
  case "$name:$(uname -m)" in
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
  else
    mv "$work/download" "$work/core"
  fi
  chmod 700 "$work/core"
  "$work/core" version >/dev/null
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
  HY2_PIN_SHA256="$(openssl x509 -pubkey -in "$CERT_DIR/server.crt" 2>/dev/null | \
    openssl pkey -pubin -outform DER 2>/dev/null | \
    openssl dgst -sha256 -binary 2>/dev/null | base64 | tr -d '\r\n')"
  HY2_CERT_FINGERPRINT="$(openssl x509 -noout -fingerprint -sha256 -in "$CERT_DIR/server.crt" | cut -d= -f2)"
  [[ -n "$HY2_PIN_SHA256" ]] || die "无法计算 HY2 证书指纹"
  [[ -n "$HY2_CERT_FINGERPRINT" ]] || die "无法计算 Mihomo 证书指纹"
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

check_ports() {
  valid_port "$SOCKS_PORT" || die "SOCKS_PORT 无效"
  [[ "$SOCKS_ENABLED" == 0 || "$SOCKS_ENABLED" == 1 ]] || die "SOCKS_ENABLED 只能是 0 或 1"
  if [[ "$SUB_ENABLED" == 1 && "$REALITY_PORT" == "$SUB_PORT" ]]; then
    die "订阅端口和 REALITY 端口重复"
  fi
  if [[ "$SUB_ENABLED" == 1 && "$SUB_PORT" == "$CLASH_MIXED_PORT" ]]; then
    die "订阅转发端口和 Clash 本地端口重复"
  fi
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    [[ "$SOCKS_PORT" != "$REALITY_PORT" && "$SOCKS_PORT" != "$CLASH_MIXED_PORT" ]] || die "SOCKS5 端口冲突"
    [[ "$SUB_ENABLED" == 0 || "$SOCKS_PORT" != "$SUB_PORT" ]] || die "SOCKS5 与订阅端口重复"
    check_listener t "$SOCKS_PORT" "$APP_NAME.service"
  fi
  check_listener t "$REALITY_PORT" "$APP_NAME.service"
  check_listener u "$HY2_PORT" "$APP_NAME-hy2.service"
  if [[ "$SUB_ENABLED" == 1 ]]; then
    check_listener t "$SUB_PORT" "$APP_NAME-subscriptions.service"
  fi
}

prepare_socks() {
  SOCKS_USER="${SOCKS_USER:-ads_$(openssl rand -hex 5)}"
  SOCKS_PASS="${SOCKS_PASS:-$(openssl rand -hex 18)}"
  [[ "$SOCKS_USER" =~ ^[a-zA-Z0-9_-]{1,64}$ && "$SOCKS_PASS" =~ ^[a-zA-Z0-9_-]{16,128}$ ]] || die "SOCKS5 凭据格式错误"
}

socks_probe() {
  [[ "${SOCKS_ENABLED:-0}" == 1 ]] || return 0
  python3 - "$CONFIG_FILE" <<'PY'
import json, socket, sys, time
with open(sys.argv[1], encoding="utf-8") as f:
    inbound = next(i for i in json.load(f)["inbounds"] if i["tag"] == "ads-socks5")
user = inbound["settings"]["accounts"][0]
def field(value):
    data = value.encode()
    return bytes([len(data)]) + data
for attempt in range(25):
    try:
        conn = socket.create_connection(("127.0.0.1", inbound["port"]), timeout=3)
        break
    except OSError:
        if attempt == 24:
            sys.exit("SOCKS5 未监听")
        time.sleep(.2)
with conn, conn.makefile("rb") as reader:
    conn.sendall(bytes([5, 2, 0, 2]))
    if reader.read(2) != bytes([5, 2]):
        sys.exit("SOCKS5 未要求用户名密码")
    conn.sendall(bytes([1]) + field(user["user"]) + field(user["pass"]))
    if reader.read(2) != bytes([1, 0]):
        sys.exit("SOCKS5 认证失败")
print("SOCKS5 本机认证通过")
PY
}

write_config() {
  # Xray detects the configuration format from the final file extension.
  # Keep `.json` as the suffix while validating the candidate configuration.
  local candidate_config="${CONFIG_FILE%.json}.new.json"
  local socks_entry=""
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    socks_entry="$(cat <<EOF
    {
      "tag": "ads-socks5",
      "listen": "127.0.0.1",
      "port": ${SOCKS_PORT},
      "protocol": "socks",
      "settings": {"auth": "password", "udp": false,
                   "accounts": [{"user": "${SOCKS_USER}", "pass": "${SOCKS_PASS}"}]}
    },
EOF
)"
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
  - name: TCP-REALITY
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
  - name: HY2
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

write_subscription_files() {
  mkdir -p "$SUB_DIR"
  {
    clash_header
    clash_tcp_proxy
    cat <<'EOF'
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - TCP-REALITY
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${SUB_DIR}/clash-tcp.yaml"

  {
    clash_header
    clash_hy2_proxy
    cat <<'EOF'
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - HY2
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${SUB_DIR}/clash-hy2.yaml"

  {
    clash_header
    clash_tcp_proxy
    clash_hy2_proxy
    cat <<'EOF'
proxy-groups:
  - name: AUTO
    type: url-test
    proxies:
      - HY2
      - TCP-REALITY
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 80
    lazy: true
  - name: FAILOVER
    type: fallback
    proxies:
      - HY2
      - TCP-REALITY
    url: https://www.gstatic.com/generate_204
    interval: 60
    lazy: false
  - name: PROXY
    type: select
    proxies:
      - FAILOVER
      - AUTO
      - HY2
      - TCP-REALITY
      - DIRECT
rules:
  - MATCH,PROXY
EOF
  } >"${SUB_DIR}/clash-all.yaml"
  chmod 600 "${SUB_DIR}"/*.yaml

  SUB_TOKEN="${SUB_TOKEN:-$(openssl rand -hex 24)}"
  SUB_PORT="${SUB_PORT:-18081}"
  SUB_ENABLED="${SUB_ENABLED:-1}"
  valid_port "$SUB_PORT" || die "SUB_PORT 无效：$SUB_PORT"
  if [[ "$CERT_KIND" == "provided" ]]; then
    SUB_SCHEME="https"
    SUB_HOST="$HY2_SNI"
  else
    SUB_SCHEME="http"
    SUB_HOST="127.0.0.1"
    warn "未提供正式证书，Clash 订阅仅通过本地 SSH 转发获取，不对公网开放 HTTP"
  fi

  printf '%s' "$SUB_TOKEN" >"$SUB_TOKEN_FILE"
  chmod 600 "$SUB_TOKEN_FILE"
  cat >"$SUB_SERVER_FILE" <<'PY'
#!/usr/bin/env python3
import http.server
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
        if len(parts) != 2 or parts[0] != token or parts[1] not in allowed:
            self.send_error(404)
            return
        with open(os.path.join(root, parts[1]), "rb") as stream:
            self._send(stream.read())

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, fmt, *args):
        return

bind = "0.0.0.0" if len(sys.argv) == 6 else "127.0.0.1"
server = http.server.ThreadingHTTPServer((bind, port), Handler)
if len(sys.argv) == 6:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(sys.argv[4], sys.argv[5])
    server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
  chmod 700 "$SUB_SERVER_FILE"
}

subscription_probe() {
  [[ "${SUB_ENABLED:-0}" == 1 ]] || return 0
  python3 - "$SUB_DIR" "$SUB_TOKEN_FILE" "$SUB_PORT" "$SUB_SCHEME" "$SUB_HOST" <<'PY'
import http.client
from pathlib import Path
import socket
import ssl
import sys
import time

root, token_file, port, scheme, host = sys.argv[1:]
token = Path(token_file).read_text(encoding="ascii").strip()
context = ssl.create_default_context() if scheme == "https" else None
for i in range(20):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), timeout=3):
            break
    except OSError:
        if i == 19:
            sys.exit("订阅服务未开始监听")
        time.sleep(0.25)
for name in ("clash-all.yaml", "clash-tcp.yaml", "clash-hy2.yaml"):
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=5)
    try:
        conn.connect()
        if context:
            conn.sock = context.wrap_socket(conn.sock, server_hostname=host)
        conn.request("GET", "/" + token + "/" + name, headers={"Host": host})
        response = conn.getresponse()
        if response.status != 200 or response.read() != (Path(root) / name).read_bytes():
            sys.exit("订阅内容校验失败：" + name)
    finally:
        conn.close()
print("Clash 三份订阅下载校验通过")
PY
}

write_unit() {
  local python_bin sub_exec tcp_was_active=0 hy2_was_active=0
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
  if [[ "$SUB_ENABLED" == 1 ]]; then
    python_bin="$(command -v python3)"
    sub_exec="${python_bin} ${SUB_SERVER_FILE} ${SUB_DIR} ${SUB_TOKEN_FILE} ${SUB_PORT}"
    if [[ "$SUB_SCHEME" == "https" ]]; then
      sub_exec+=" ${CERT_DIR}/server.crt ${CERT_DIR}/server.key"
    fi
    cat >"$SUB_UNIT_FILE" <<EOF
[Unit]
Description=Token-protected Clash subscription server for ${APP_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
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

open_firewall() {
  UFW_TCP_ADDED="${UFW_TCP_ADDED:-0}"
  UFW_UDP_ADDED="${UFW_UDP_ADDED:-0}"
  FIREWALLD_TCP_ADDED="${FIREWALLD_TCP_ADDED:-0}"
  FIREWALLD_UDP_ADDED="${FIREWALLD_UDP_ADDED:-0}"
  SUB_UFW_ADDED="${SUB_UFW_ADDED:-0}"
  SUB_FIREWALLD_ADDED="${SUB_FIREWALLD_ADDED:-0}"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    if ! ufw status 2>/dev/null | grep -Eq "(^|[[:space:]])${REALITY_PORT}/tcp([[:space:]]|$)"; then
      ufw allow "${REALITY_PORT}/tcp" comment "$APP_NAME" >/dev/null
      UFW_TCP_ADDED=1
    fi
    if ! ufw status 2>/dev/null | grep -Eq "(^|[[:space:]])${HY2_PORT}/udp([[:space:]]|$)"; then
      ufw allow "${HY2_PORT}/udp" comment "$APP_NAME" >/dev/null
      UFW_UDP_ADDED=1
    fi
    if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == https ]] && ! ufw status 2>/dev/null | grep -Eq "(^|[[:space:]])${SUB_PORT}/tcp([[:space:]]|$)"; then
      ufw allow "${SUB_PORT}/tcp" comment "$APP_NAME-subscriptions" >/dev/null
      SUB_UFW_ADDED=1
    fi
    ok "已添加 UFW 规则"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if ! firewall-cmd --permanent --query-port="${REALITY_PORT}/tcp" >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="${REALITY_PORT}/tcp" >/dev/null
      FIREWALLD_TCP_ADDED=1
    fi
    if ! firewall-cmd --permanent --query-port="${HY2_PORT}/udp" >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="${HY2_PORT}/udp" >/dev/null
      FIREWALLD_UDP_ADDED=1
    fi
    if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == https ]] && ! firewall-cmd --permanent --query-port="${SUB_PORT}/tcp" >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="${SUB_PORT}/tcp" >/dev/null
      SUB_FIREWALLD_ADDED=1
    fi
    firewall-cmd --reload >/dev/null
    ok "已添加 firewalld 规则"
  else
    warn "未检测到活动的 UFW/firewalld；请在 VPS 厂商安全组放行 TCP/${REALITY_PORT}、UDP/${HY2_PORT}"
    if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == https ]]; then
      warn "请同时放行 HTTPS 订阅 TCP/${SUB_PORT}"
    fi
  fi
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

write_shares() {
  local host insecure pin_arg sub_url_host
  host="$(uri_host)"
  insecure=0
  pin_arg=""
  if [[ "$CERT_KIND" == "self-signed" ]]; then
    insecure=1
    pin_arg="&pinSHA256=$(uri_encode "$HY2_PIN_SHA256")"
  fi
  cat >"$SHARE_FILE" <<EOF
VLESS-TCP-REALITY（主用）
vless://${UUID}@${host}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp&headerType=none#VPS-TCP-REALITY

Hysteria2（网络支持 UDP 时备用/加速）
hysteria2://${HY2_PASSWORD}@${host}:${HY2_PORT}/?obfs=salamander&obfs-password=${HY2_OBFS_PASSWORD}&sni=${HY2_SNI}&insecure=${insecure}${pin_arg}#VPS-HY2
EOF
  if [[ "$SUB_ENABLED" == 1 ]]; then
    sub_url_host="$SUB_HOST"
    [[ "$sub_url_host" == *:* && "$sub_url_host" != \[*\] ]] && sub_url_host="[$sub_url_host]"
    cat >>"$SHARE_FILE" <<EOF

Clash/Mihomo 订阅（请妥善保管随机路径）
TCP：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-tcp.yaml
HY2：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-hy2.yaml
自动选择+故障切换：${SUB_SCHEME}://${sub_url_host}:${SUB_PORT}/${SUB_TOKEN}/clash-all.yaml
EOF
  fi
  if [[ "$SOCKS_ENABLED" == 1 ]]; then
    cat >>"$SHARE_FILE" <<EOF

AdsPower：自定义 → Socks5（仅限 SSH 本地转发）
主机：127.0.0.1    端口：${SOCKS_PORT}
账号：${SOCKS_USER}
密码：${SOCKS_PASS}
FinalShell 本地隧道：127.0.0.1:${SOCKS_PORT} → 127.0.0.1:${SOCKS_PORT}
EOF
  fi
  if [[ "$SUB_ENABLED" == 1 && "$SUB_SCHEME" == http ]]; then
    printf '\n更新 Clash 订阅前先开启本地隧道 127.0.0.1:%s → 127.0.0.1:%s\n' "$SUB_PORT" "$SUB_PORT" >>"$SHARE_FILE"
  fi
  chmod 600 "$SHARE_FILE"
}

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

remove_firewall() {
  if command -v ufw >/dev/null 2>&1; then
    [[ "${UFW_TCP_ADDED:-0}" == 1 ]] && ufw --force delete allow "${REALITY_PORT}/tcp" >/dev/null 2>&1 || true
    [[ "${UFW_UDP_ADDED:-0}" == 1 ]] && ufw --force delete allow "${HY2_PORT}/udp" >/dev/null 2>&1 || true
    [[ "${SUB_UFW_ADDED:-0}" == 1 ]] && ufw --force delete allow "${SUB_PORT}/tcp" >/dev/null 2>&1 || true
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    [[ "${FIREWALLD_TCP_ADDED:-0}" == 1 ]] && firewall-cmd --permanent --remove-port="${REALITY_PORT}/tcp" >/dev/null 2>&1 || true
    [[ "${FIREWALLD_UDP_ADDED:-0}" == 1 ]] && firewall-cmd --permanent --remove-port="${HY2_PORT}/udp" >/dev/null 2>&1 || true
    [[ "${SUB_FIREWALLD_ADDED:-0}" == 1 ]] && firewall-cmd --permanent --remove-port="${SUB_PORT}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

remove_old_firewall_if_ports_changed() {
  local old_tcp="$1" old_udp="$2" old_sub="${3:-}"
  if [[ -n "$old_tcp" && "$old_tcp" != "$REALITY_PORT" ]]; then
    if [[ "${UFW_TCP_ADDED:-0}" == 1 ]] && command -v ufw >/dev/null 2>&1; then
      ufw --force delete allow "${old_tcp}/tcp" >/dev/null 2>&1 || true
    fi
    if [[ "${FIREWALLD_TCP_ADDED:-0}" == 1 ]] && command -v firewall-cmd >/dev/null 2>&1; then
      firewall-cmd --permanent --remove-port="${old_tcp}/tcp" >/dev/null 2>&1 || true
    fi
    UFW_TCP_ADDED=0
    FIREWALLD_TCP_ADDED=0
  fi
  if [[ -n "$old_udp" && "$old_udp" != "$HY2_PORT" ]]; then
    if [[ "${UFW_UDP_ADDED:-0}" == 1 ]] && command -v ufw >/dev/null 2>&1; then
      ufw --force delete allow "${old_udp}/udp" >/dev/null 2>&1 || true
    fi
    if [[ "${FIREWALLD_UDP_ADDED:-0}" == 1 ]] && command -v firewall-cmd >/dev/null 2>&1; then
      firewall-cmd --permanent --remove-port="${old_udp}/udp" >/dev/null 2>&1 || true
    fi
    UFW_UDP_ADDED=0
    FIREWALLD_UDP_ADDED=0
  fi
  if [[ -n "$old_sub" && ( "$old_sub" != "$SUB_PORT" || "$SUB_ENABLED" == 0 || "$SUB_SCHEME" != https ) ]]; then
    if [[ "${SUB_UFW_ADDED:-0}" == 1 ]] && command -v ufw >/dev/null 2>&1; then
      ufw --force delete allow "${old_sub}/tcp" >/dev/null 2>&1 || true
    fi
    if [[ "${SUB_FIREWALLD_ADDED:-0}" == 1 ]] && command -v firewall-cmd >/dev/null 2>&1; then
      firewall-cmd --permanent --remove-port="${old_sub}/tcp" >/dev/null 2>&1 || true
    fi
    SUB_UFW_ADDED=0
    SUB_FIREWALLD_ADDED=0
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

uninstall_app() {
  require_root
  load_state
  systemctl disable --now "${APP_NAME}.service" >/dev/null 2>&1 || true
  systemctl disable --now "${APP_NAME}-hy2.service" >/dev/null 2>&1 || true
  systemctl disable --now "${APP_NAME}-subscriptions.service" >/dev/null 2>&1 || true
  [[ -n "${REALITY_PORT:-}" && -n "${HY2_PORT:-}" ]] && remove_firewall
  rm -f "$UNIT_FILE"
  rm -f "$HY2_UNIT_FILE"
  rm -f "$SUB_UNIT_FILE"
  rm -rf -- "$APP_DIR"
  systemctl daemon-reload
  ok "已移除 $APP_NAME 的服务、配置和防火墙规则；已移除本版本专用核心"
}

install_app() {
  require_root
  install_dependencies
  [[ ! -L "$APP_DIR" ]] || die "配置目录不能为符号链接"
  mkdir -p "$APP_DIR"
  chmod 700 "$APP_DIR"
  local requested_socks_enabled="${SOCKS_ENABLED-}" requested_socks_port="${SOCKS_PORT-}"
  local requested_reality_port="${REALITY_PORT-}"
  local requested_hy2_port="${HY2_PORT-}"
  local requested_reality_sni="${REALITY_SNI-}"
  local requested_hy2_sni="${HY2_SNI-}"
  local requested_server_addr="${SERVER_ADDR-}"
  local requested_sub_port="${SUB_PORT-}"
  local requested_clash_mixed_port="${CLASH_MIXED_PORT-}"
  local requested_sub_enabled="${SUB_ENABLED-}"
  load_state
  SOCKS_ENABLED="${requested_socks_enabled:-${SOCKS_ENABLED:-1}}"
  SOCKS_PORT="${requested_socks_port:-${SOCKS_PORT:-30852}}"
  local old_reality_port="${REALITY_PORT-}"
  local old_hy2_port="${HY2_PORT-}"
  local old_sub_port="${SUB_PORT-}"

  REALITY_PORT="${requested_reality_port:-${REALITY_PORT:-14443}}"
  HY2_PORT="${requested_hy2_port:-${HY2_PORT:-18443}}"
  REALITY_SNI="${requested_reality_sni:-${REALITY_SNI:-www.cloudflare.com}}"
  SERVER_ADDR="${requested_server_addr:-${SERVER_ADDR:-$(detect_server_addr)}}"
  HY2_SNI="${requested_hy2_sni:-${HY2_SNI:-$SERVER_ADDR}}"
  SUB_PORT="${requested_sub_port:-${SUB_PORT:-18081}}"
  CLASH_MIXED_PORT="${requested_clash_mixed_port:-${CLASH_MIXED_PORT:-7897}}"
  SUB_ENABLED="${requested_sub_enabled:-${SUB_ENABLED:-1}}"
  SUB_TOKEN="${SUB_TOKEN:-$(openssl rand -hex 24)}"
  SUB_SCHEME="${SUB_SCHEME:-http}"
  SUB_HOST="${SUB_HOST:-$SERVER_ADDR}"
  UFW_TCP_ADDED="${UFW_TCP_ADDED:-0}"
  UFW_UDP_ADDED="${UFW_UDP_ADDED:-0}"
  FIREWALLD_TCP_ADDED="${FIREWALLD_TCP_ADDED:-0}"
  FIREWALLD_UDP_ADDED="${FIREWALLD_UDP_ADDED:-0}"
  SUB_UFW_ADDED="${SUB_UFW_ADDED:-0}"
  SUB_FIREWALLD_ADDED="${SUB_FIREWALLD_ADDED:-0}"

  valid_port "$REALITY_PORT" || die "REALITY_PORT 无效：$REALITY_PORT"
  valid_port "$HY2_PORT" || die "HY2_PORT 无效：$HY2_PORT"
  valid_port "$SUB_PORT" || die "SUB_PORT 无效：$SUB_PORT"
  valid_port "$CLASH_MIXED_PORT" || die "CLASH_MIXED_PORT 无效：$CLASH_MIXED_PORT"
  [[ "$SUB_ENABLED" == 0 || "$SUB_ENABLED" == 1 ]] || die "SUB_ENABLED 只能是 0 或 1"
  [[ "$REALITY_PORT" != "$HY2_PORT" ]] || warn "TCP 与 UDP 可使用同一个数字端口，但排障时容易混淆"
  valid_name "$REALITY_SNI" || die "REALITY_SNI 格式无效"
  valid_host "$HY2_SNI" || die "HY2_SNI 格式无效"
  [[ -n "$SERVER_ADDR" ]] || die "无法检测公网地址，请设置 SERVER_ADDR=你的IP或域名"
  valid_host "$SERVER_ADDR" || die "SERVER_ADDR 格式无效"
  check_ports
  prepare_socks
  if [[ -e /etc/x-ui/x-ui.db ]]; then
    warn "检测到 3X-UI，本脚本独立运行，不同步面板节点。"
  fi

  install_binary xray
  install_binary hysteria
  make_keys
  make_certificate
  check_reality_target
  write_config
  write_hy2_config
  write_subscription_files
  save_state
  write_unit
  remove_old_firewall_if_ports_changed "$old_reality_port" "$old_hy2_port" "$old_sub_port"
  open_firewall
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
  ok "部署完成。查看订阅及账号：sudo cat $SHARE_FILE （请勿公开）"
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
用法：sudo bash vps-dual-ads.sh [install|show|status|diagnose|restart|update|uninstall]
独立版本：安装自己的核心、配置和 systemd 服务，不修改 vps-dual.sh 或 3X-UI。
Linux amd64/arm64 + systemd，建议 Ubuntu 24.04。默认 install。
公网节点：VLESS REALITY TCP/14443，Hysteria2 UDP/18443。请在云安全组允许这两个端口。
订阅：无正式证书仅在 127.0.0.1:18081 监听。用 SSH 本地转发同一端口后，
在 Clash Verge 的订阅页导入 show 输出的 clash-all.yaml 链接。刷新订阅也要开隧道。
AdsPower：自定义 Socks5，主机 127.0.0.1，端口 30852，账号密码见 show。
FinalShell → SSH连接 → 隧道：添加两条“本地”，绑定和目标均为 127.0.0.1，
监听端口/目标端口分别为 18081/18081、30852/30852。也可以在电脑上运行：
  ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18081:127.0.0.1:18081 -L 127.0.0.1:30852:127.0.0.1:30852 root@你的VPS地址
SOCKS5 走 SSH，不用在公网开放 30852。两种连接默认共用同一个 VPS 出口。
已有其他代理时可设 SOCKS_ENABLED=0，不新增本脚本的 SOCKS5，不读取外部账号。
正式证书模式：提供域名、完整证书链和私钥后，订阅改为公网 HTTPS，需放行 TCP/18081。
  sudo HY2_SNI=sub.example.com HY2_CERT_FILE=/path/fullchain.pem HY2_KEY_FILE=/path/privkey.pem bash vps-dual-ads.sh install
证书续签后执行 restart。show 包含敏感信息，勿外发。update 重新下载本版锁定的核心。
自定义端口示例：
  sudo REALITY_PORT=14443 HY2_PORT=18443 SUB_PORT=18081 SOCKS_PORT=30852 bash vps-dual-ads.sh install
其他选项：SERVER_ADDR=公网IPv4或域名、REALITY_SNI=目标域名、CLASH_MIXED_PORT=7897、SUB_ENABLED=0
EOF
}

case "$ACTION" in
  install)   install_app ;;
  show)      show_config ;;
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
