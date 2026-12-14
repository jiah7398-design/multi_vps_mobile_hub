#!/usr/bin/env bash
# ==============================================================================
# Multi-VPS Mobile Hub — Control Plane Bootstrap Script (Ubuntu 22.04 / 24.04)
# ==============================================================================
# Actions:
#   1. Enables Linux TCP BBR congestion control
#   2. Configures strict UFW firewall (SSH + 80/443 + WireGuard + frps ONLY)
#   3. Generates secure random secrets in .env (if absent)
#   4. Initializes Headscale minimal config.yaml (if absent)
#   5. Generates private mTLS Root CA + server cert + phone-importable .p12 bundle
#   6. Launches Control Plane Docker Compose stack
#
# Strict compliance: zero anti-bot/CAPTCHA bypass tooling.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ERROR] Please run as root (e.g. sudo ./bootstrap_control_plane.sh)" >&2
  exit 1
fi

log() {
  printf '[control-plane-bootstrap] %s\n' "$*"
}

# --- 1. Load or initialize .env ---
if [[ ! -f "${SCRIPT_DIR}/.env" ]]; then
  log "Creating .env from .env.example with freshly generated secrets..."
  cp "${SCRIPT_DIR}/.env.example" "${SCRIPT_DIR}/.env"
  chmod 600 "${SCRIPT_DIR}/.env"

  GEN_JWT="$(openssl rand -hex 32)"
  GEN_AGENT="$(openssl rand -hex 32)"
  GEN_FRP="$(openssl rand -hex 24)"
  GEN_FRP_PASS="$(openssl rand -hex 16)"
  GEN_P12_PASS="$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16)"

  sed -i "s|^CP_JWT_SECRET=.*|CP_JWT_SECRET=${GEN_JWT}|" "${SCRIPT_DIR}/.env"
  sed -i "s|^CP_AGENT_TOKEN=.*|CP_AGENT_TOKEN=${GEN_AGENT}|" "${SCRIPT_DIR}/.env"
  sed -i "s|^FRP_AUTH_TOKEN=.*|FRP_AUTH_TOKEN=${GEN_FRP}|" "${SCRIPT_DIR}/.env"
  sed -i "s|^FRP_DASHBOARD_PASSWORD=.*|FRP_DASHBOARD_PASSWORD=${GEN_FRP_PASS}|" "${SCRIPT_DIR}/.env"
  sed -i "s|^MTLS_P12_PASSWORD=.*|MTLS_P12_PASSWORD=${GEN_P12_PASS}|" "${SCRIPT_DIR}/.env"

  log "Generated secrets saved to ${SCRIPT_DIR}/.env (chmod 600)."
  log "IMPORTANT: Edit HUB_DOMAIN and ACME_EMAIL in .env before exposing publicly!"
fi

# shellcheck disable=SC1091
set -a
source "${SCRIPT_DIR}/.env"
set +a

SSH_PORT="${SSH_PORT:-22}"
FRP_BIND_PORT="${FRP_BIND_PORT:-7000}"
WG_PORT="${WG_PORT:-41641}"
HUB_DOMAIN="${HUB_DOMAIN:-hub.example.com}"
MTLS_CLIENT_CN="${MTLS_CLIENT_CN:-mobile-hub-phone}"
MTLS_P12_PASSWORD="${MTLS_P12_PASSWORD:-change-me-p12-pass}"

# --- 2. Install base packages if missing ---
log "Ensuring openssl, ufw, curl, and docker compose are available..."
apt-get update -qq
apt-get install -y -qq openssl ufw curl ca-certificates >/dev/null

if ! command -v docker >/dev/null 2>&1; then
  log "Docker not found; installing official Docker Engine..."
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

# --- 3. Enable TCP BBR congestion control ---
log "Enabling Linux TCP BBR congestion control..."
cat >/etc/sysctl.d/99-hub-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.ip_forward=0
EOF
sysctl --system >/dev/null
log "Active congestion control: $(sysctl -n net.ipv4.tcp_congestion_control)"

# --- 4. Configure strict UFW firewall ---
log "Configuring UFW firewall (allowing ONLY SSH/${SSH_PORT}, 80/443, frps/${FRP_BIND_PORT}, WireGuard/${WG_PORT})..."
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow "${SSH_PORT}/tcp" comment "SSH administration" >/dev/null
ufw allow 80/tcp comment "Caddy ACME HTTP-01 challenge" >/dev/null
ufw allow 443/tcp comment "Caddy HTTPS/WSS + mTLS" >/dev/null
ufw allow 443/udp comment "Caddy HTTP/3 QUIC" >/dev/null
ufw allow "${FRP_BIND_PORT}/tcp" comment "frps TLS tunnel ingress" >/dev/null
ufw allow "${WG_PORT}/udp" comment "WireGuard / Headscale mesh" >/dev/null
ufw --force enable >/dev/null
ufw status verbose

# --- 5. Initialize Headscale configuration (if absent) ---
HEADSCALE_CFG_DIR="${SCRIPT_DIR}/headscale/config"
mkdir -p "${HEADSCALE_CFG_DIR}"
if [[ ! -f "${HEADSCALE_CFG_DIR}/config.yaml" ]]; then
  log "Generating minimal Headscale config at ${HEADSCALE_CFG_DIR}/config.yaml..."
  cat >"${HEADSCALE_CFG_DIR}/config.yaml" <<EOF
server_url: ${HEADSCALE_SERVER_URL:-https://hs.example.com}
listen_addr: 0.0.0.0:8080
metrics_listen_addr: 0.0.0.0:9090
private_key_path: /var/lib/headscale/private.key
noise:
  private_key_path: /var/lib/headscale/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
derp:
  server:
    enabled: false
  urls:
    - https://controlplane.tailscale.com/derpmap/default
  auto_update_enabled: true
  update_frequency: 24h
database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
dns:
  magic_dns: true
  base_domain: hub.internal
  nameservers:
    global:
      - 1.1.1.1
      - 9.9.9.9
EOF
fi

# --- 6. Generate Private mTLS Root CA + Server + Mobile Client .p12 ---
CERT_PUBLIC_DIR="${SCRIPT_DIR}/certs/public"
CERT_PRIVATE_DIR="${SCRIPT_DIR}/certs/private"
mkdir -p "${CERT_PUBLIC_DIR}" "${CERT_PRIVATE_DIR}"
chmod 755 "${CERT_PUBLIC_DIR}"
chmod 700 "${CERT_PRIVATE_DIR}"

if [[ ! -f "${CERT_PUBLIC_DIR}/ca.crt" || ! -f "${CERT_PRIVATE_DIR}/ca.key" ]]; then
  log "Generating private mTLS Root CA (ECDSA P-256, 10-year validity)..."
  openssl ecparam -name prime256v1 -genkey -noout -out "${CERT_PRIVATE_DIR}/ca.key"
  chmod 600 "${CERT_PRIVATE_DIR}/ca.key"
  openssl req -x509 -new -nodes \
    -key "${CERT_PRIVATE_DIR}/ca.key" \
    -sha256 -days 3650 \
    -subj "/O=MultiVPSHub/CN=MultiVPSHub-Private-Root-CA" \
    -out "${CERT_PUBLIC_DIR}/ca.crt"
  chmod 644 "${CERT_PUBLIC_DIR}/ca.crt"
else
  log "Existing Root CA found at ${CERT_PUBLIC_DIR}/ca.crt (reusing)."
fi

if [[ ! -f "${CERT_PRIVATE_DIR}/server.crt" ]]; then
  log "Generating internal mTLS server certificate for ${HUB_DOMAIN}..."
  openssl ecparam -name prime256v1 -genkey -noout -out "${CERT_PRIVATE_DIR}/server.key"
  chmod 600 "${CERT_PRIVATE_DIR}/server.key"
  openssl req -new \
    -key "${CERT_PRIVATE_DIR}/server.key" \
    -subj "/O=MultiVPSHub/CN=${HUB_DOMAIN}" \
    -out "${CERT_PRIVATE_DIR}/server.csr"

  cat >"${CERT_PRIVATE_DIR}/server.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${HUB_DOMAIN},DNS:control-plane,DNS:frps,IP:127.0.0.1
EOF

  openssl x509 -req \
    -in "${CERT_PRIVATE_DIR}/server.csr" \
    -CA "${CERT_PUBLIC_DIR}/ca.crt" \
    -CAkey "${CERT_PRIVATE_DIR}/ca.key" \
    -CAcreateserial \
    -out "${CERT_PRIVATE_DIR}/server.crt" \
    -days 825 -sha256 \
    -extfile "${CERT_PRIVATE_DIR}/server.ext"
  rm -f "${CERT_PRIVATE_DIR}/server.csr" "${CERT_PRIVATE_DIR}/server.ext"
  chmod 644 "${CERT_PRIVATE_DIR}/server.crt"
fi

if [[ ! -f "${CERT_PRIVATE_DIR}/mobile-client.p12" ]]; then
  log "Generating mobile client mTLS certificate (CN=${MTLS_CLIENT_CN}) and PKCS#12 (.p12) bundle..."
  openssl ecparam -name prime256v1 -genkey -noout -out "${CERT_PRIVATE_DIR}/mobile-client.key"
  chmod 600 "${CERT_PRIVATE_DIR}/mobile-client.key"
  openssl req -new \
    -key "${CERT_PRIVATE_DIR}/mobile-client.key" \
    -subj "/O=MultiVPSHub/CN=${MTLS_CLIENT_CN}" \
    -out "${CERT_PRIVATE_DIR}/mobile-client.csr"

  cat >"${CERT_PRIVATE_DIR}/client.ext" <<'EOF'
basicConstraints=CA:FALSE
keyUsage=digitalSignature
extendedKeyUsage=clientAuth
EOF

  openssl x509 -req \
    -in "${CERT_PRIVATE_DIR}/mobile-client.csr" \
    -CA "${CERT_PUBLIC_DIR}/ca.crt" \
    -CAkey "${CERT_PRIVATE_DIR}/ca.key" \
    -CAcreateserial \
    -out "${CERT_PRIVATE_DIR}/mobile-client.crt" \
    -days 825 -sha256 \
    -extfile "${CERT_PRIVATE_DIR}/client.ext"
  rm -f "${CERT_PRIVATE_DIR}/mobile-client.csr" "${CERT_PRIVATE_DIR}/client.ext"
  chmod 644 "${CERT_PRIVATE_DIR}/mobile-client.crt"

  # OpenSSL 3.x defaults break older iOS/Android .p12 importers unless -legacy is passed
  if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
    openssl pkcs12 -export -legacy \
      -inkey "${CERT_PRIVATE_DIR}/mobile-client.key" \
      -in "${CERT_PRIVATE_DIR}/mobile-client.crt" \
      -certfile "${CERT_PUBLIC_DIR}/ca.crt" \
      -name "MultiVPSHub Mobile Client (${MTLS_CLIENT_CN})" \
      -passout "pass:${MTLS_P12_PASSWORD}" \
      -out "${CERT_PRIVATE_DIR}/mobile-client.p12"
  else
    openssl pkcs12 -export \
      -inkey "${CERT_PRIVATE_DIR}/mobile-client.key" \
      -in "${CERT_PRIVATE_DIR}/mobile-client.crt" \
      -certfile "${CERT_PUBLIC_DIR}/ca.crt" \
      -name "MultiVPSHub Mobile Client (${MTLS_CLIENT_CN})" \
      -passout "pass:${MTLS_P12_PASSWORD}" \
      -out "${CERT_PRIVATE_DIR}/mobile-client.p12"
  fi
  chmod 600 "${CERT_PRIVATE_DIR}/mobile-client.p12"
  log "Phone client bundle generated: ${CERT_PRIVATE_DIR}/mobile-client.p12"
fi

# --- 7. Start Docker Compose stack ---
log "Building and starting Control Plane stack..."
docker compose up -d --build

log "Waiting for Control Plane healthz..."
for _ in $(seq 1 15); do
  if curl -fsS http://127.0.0.1:8080/healthz >/dev/null 2>&1; then
    log "Control Plane is HEALTHY on 127.0.0.1:8080!"
    break
  fi
  sleep 2
done

# --- 8. Mint Owner Mobile HS256 JWT & Print 1-Paste Pairing JSON ---
mint_owner_jwt() {
  local secret="$1"
  local subject="${2:-mobile-owner}"
  local ttl="${3:-31536000}"

  if command -v python3 >/dev/null 2>&1; then
    JWT_SECRET_ENV="${secret}" JWT_SUB_ENV="${subject}" JWT_TTL_ENV="${ttl}" python3 - <<'PYEOF'
import base64, hashlib, hmac, json, os, time

secret = os.environ["JWT_SECRET_ENV"]
sub = os.environ["JWT_SUB_ENV"]
ttl = int(os.environ["JWT_TTL_ENV"])
now = int(time.time())

def b64u(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")

hdr = b64u(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":"), sort_keys=True).encode("utf-8"))
pld = b64u(json.dumps({"exp": now + ttl, "iat": now, "sub": sub}, separators=(",", ":"), sort_keys=True).encode("utf-8"))
sig_input = f"{hdr}.{pld}".encode("ascii")
sig = b64u(hmac.new(secret.encode("utf-8"), sig_input, hashlib.sha256).digest())
print(f"{hdr}.{pld}.{sig}")
PYEOF
    return 0
  fi

  # Pure OpenSSL fallback (RFC 7519 HS256 compatible with backend/shared/auth.py)
  local now exp hdr_json pld_json hdr_b64 pld_b64 sig_b64
  now="$(date +%s)"
  exp="$((now + ttl))"
  hdr_json='{"alg":"HS256","typ":"JWT"}'
  pld_json="$(printf '{"exp":%d,"iat":%d,"sub":"%s"}' "${exp}" "${now}" "${subject}")"
  hdr_b64="$(printf '%s' "${hdr_json}" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  pld_b64="$(printf '%s' "${pld_json}" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  sig_b64="$(printf '%s.%s' "${hdr_b64}" "${pld_b64}" \
    | openssl dgst -sha256 -hmac "${secret}" -binary \
    | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  printf '%s.%s.%s\n' "${hdr_b64}" "${pld_b64}" "${sig_b64}"
}

OWNER_MOBILE_JWT="$(mint_owner_jwt "${CP_JWT_SECRET}" "mobile-owner" 31536000)"

MTLS_ENABLED_BOOL="false"
if [[ "${CP_REQUIRE_MTLS:-false}" =~ ^(1|true|TRUE|yes|YES|on|ON)$ || "${CADDY_TLS_MODE:-standard}" == "mtls" ]]; then
  MTLS_ENABLED_BOOL="true"
fi

PAIRING_JSON_COMPACT="$(printf '{"control_plane_url":"https://%s","jwt_token":"%s","mtls_enabled":%s}' \
  "${HUB_DOMAIN}" "${OWNER_MOBILE_JWT}" "${MTLS_ENABLED_BOOL}")"

printf '%s\n' "${PAIRING_JSON_COMPACT}" >"${CERT_PRIVATE_DIR}/mobile-pairing.json"
chmod 600 "${CERT_PRIVATE_DIR}/mobile-pairing.json"

cat <<EOF

================================================================================
Control Plane Deployment Complete!
================================================================================
Public HTTPS Gateway : https://${HUB_DOMAIN} (CADDY_TLS_MODE=${CADDY_TLS_MODE:-standard})
Local Healthcheck    : http://127.0.0.1:8080/healthz
Uptime Kuma (local)  : http://127.0.0.1:3001  (use ssh -L 3001:127.0.0.1:3001)
ntfy (internal)      : http://127.0.0.1:8082
Bark Server (local)  : http://127.0.0.1:8083
mTLS Root CA         : ${CERT_PUBLIC_DIR}/ca.crt
Phone Client .p12    : ${CERT_PRIVATE_DIR}/mobile-client.p12
Saved Pairing JSON   : ${CERT_PRIVATE_DIR}/mobile-pairing.json (chmod 600)

To enable strict mTLS after importing mobile-client.p12 onto your phone:
  1. Set CADDY_TLS_MODE=mtls and CP_REQUIRE_MTLS=true in ${SCRIPT_DIR}/.env
  2. Run: docker compose up -d --force-recreate caddy control-plane

================================================================================
📱 手机 App 一键粘贴配对 JSON (Copy & Tap "一键从剪贴板导入配对 JSON" in App)
================================================================================
${PAIRING_JSON_COMPACT}
================================================================================
EOF
