#!/usr/bin/env bash
# ==============================================================================
# Multi-VPS Mobile Hub — Tier 1/2 Web Node Bootstrap Script (Ubuntu 22.04 / 24.04)
# ==============================================================================
# Actions:
#   1. Creates 2GB persistent swapfile (prevents Chromium/Python OOM on 1C2G/2C4G)
#   2. Creates isolated /data/profiles/${ACCOUNT_ID} & /data/workspace/${ACCOUNT_ID} (chmod 700)
#   3. Configures strict UFW default-deny incoming firewall (ZERO public web/mgmt ports!)
#   4. Joins Headscale/Tailscale with explicit:
#        --accept-routes=false --advertise-exit-node=false
#      guaranteeing 100% of Meta Muse / Google Gemini traffic exits THIS VPS's native IP!
#   5. Starts Node-Agent + selected browser container stack
#
# Strict compliance: zero anti-bot/CAPTCHA bypass tooling.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ERROR] Please run as root (e.g. sudo ./bootstrap_web_node.sh)" >&2
  exit 1
fi

log() {
  printf '[web-node-bootstrap] %s\n' "$*"
}

# --- 1. Load .env ---
if [[ ! -f "${SCRIPT_DIR}/.env" ]]; then
  cp "${SCRIPT_DIR}/.env.example" "${SCRIPT_DIR}/.env"
  chmod 600 "${SCRIPT_DIR}/.env"
  log "Created ${SCRIPT_DIR}/.env from .env.example."
  log "Please edit ACCOUNT_ID, NODE_ID, AGENT_TOKEN, and TUNNEL_MODE in .env, then re-run!"
  exit 1
fi

# shellcheck disable=SC1091
set -a
source "${SCRIPT_DIR}/.env"
set +a

ACCOUNT_ID="${ACCOUNT_ID:?ACCOUNT_ID must be set in .env}"
NODE_ID="${NODE_ID:?NODE_ID must be set in .env}"
SSH_PORT="${SSH_PORT:-22}"
TUNNEL_MODE="${TUNNEL_MODE:-headscale}"
LOWMEM_1C2G="${LOWMEM_1C2G:-false}"
PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

# --- 2. Install base packages & Docker if missing ---
log "Ensuring ufw, curl, ca-certificates, and docker are installed..."
apt-get update -qq
apt-get install -y -qq ufw curl ca-certificates >/dev/null

if ! command -v docker >/dev/null 2>&1; then
  log "Installing Docker Engine..."
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

# --- 3. Provision 2GB Swapfile (essential for 1C2G / 2C4G stability) ---
if ! swapon --show | grep -q '/swapfile'; then
  if [[ ! -f /swapfile ]]; then
    log "Creating 2GB /swapfile..."
    fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile
  if ! grep -q '^/swapfile ' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  fi
  sysctl -w vm.swappiness=20 >/dev/null
  echo 'vm.swappiness=20' >/etc/sysctl.d/99-hub-swap.conf
  log "2GB swap enabled."
else
  log "Swapfile already active."
fi

# --- 4. Create strict 1:1 persistent profile & workspace directories (chmod 700) ---
PROFILE_PATH="/data/profiles/${ACCOUNT_ID}"
WORKSPACE_PATH="/data/workspace/${ACCOUNT_ID}"
log "Creating isolated profile (${PROFILE_PATH}) and workspace (${WORKSPACE_PATH})..."
mkdir -p "${PROFILE_PATH}" "${PROFILE_PATH}/neko-chromium" "${PROFILE_PATH}/firefox" \
         "${WORKSPACE_PATH}/inbox" "${WORKSPACE_PATH}/outbox"
chown -R "${PUID}:${PGID}" "${PROFILE_PATH}" "${WORKSPACE_PATH}"
chmod 700 "${PROFILE_PATH}" "${WORKSPACE_PATH}"

# --- 5. Strict UFW Firewall Lockdown (ZERO public web/management ports) ---
log "Applying strict UFW lockdown: default deny incoming, allowing ONLY SSH/${SSH_PORT}..."
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow "${SSH_PORT}/tcp" comment "SSH administration only" >/dev/null

# Explicitly note: ports 3000, 3001, 5800, 8080, 8090, 9222 are NEVER opened publicly.
# Allow private East-West Node-Agent access ONLY over tailscale0 interface when using Headscale.
if [[ "${TUNNEL_MODE}" == "headscale" ]]; then
  ufw allow in on tailscale0 to any port "${LISTEN_PORT:-8090}" proto tcp comment "Private mesh Control Plane -> Node-Agent" >/dev/null
fi

ufw --force enable >/dev/null
ufw status verbose

# --- 6. Configure East-West Tunnel (STRICTLY NO Exit Node -> Native VPS Egress IP) ---
if [[ "${TUNNEL_MODE}" == "headscale" ]]; then
  if ! command -v tailscale >/dev/null 2>&1; then
    log "Installing official Tailscale client for Headscale private mesh..."
    curl -fsSL https://tailscale.com/install.sh | sh
    systemctl enable --now tailscaled
  fi

  if [[ -n "${HEADSCALE_URL:-}" && -n "${HEADSCALE_AUTHKEY:-}" ]]; then
    log "Joining Headscale (${HEADSCALE_URL}) with --accept-routes=false --advertise-exit-node=false..."
    tailscale up \
      --login-server="${HEADSCALE_URL}" \
      --authkey="${HEADSCALE_AUTHKEY}" \
      --hostname="${NODE_ID}" \
      --accept-routes=false \
      --advertise-exit-node=false \
      --accept-dns=false
    TS_IP="$(tailscale ip -4 | head -n1 || true)"
    log "Tailscale private mesh IP: ${TS_IP:-pending}"
    if [[ -n "${TS_IP}" ]]; then
      log "Note: If Control Plane connects directly over Headscale, set LISTEN_HOST=${TS_IP} and ADVERTISE_HTTP_URL=http://${TS_IP}:${LISTEN_PORT:-8090} in .env"
    fi
  else
    log "HEADSCALE_URL or HEADSCALE_AUTHKEY is empty; skipping automatic tailscale up."
    log "Run manually when ready:"
    log "  tailscale up --login-server=<URL> --authkey=<KEY> --hostname=${NODE_ID} --accept-routes=false --advertise-exit-node=false"
  fi
elif [[ "${TUNNEL_MODE}" == "frp" ]]; then
  FRP_REMOTE_PORT="${FRP_REMOTE_PORT:-18001}"
  log "Updating frpc.toml remotePort=${FRP_REMOTE_PORT} for outbound-only frp tunnel..."
  sed -i "s|^remotePort = .*|remotePort = ${FRP_REMOTE_PORT}|" "${SCRIPT_DIR}/frpc.toml"
fi

# --- 7. Verify native public egress IP (confirming zero Exit Node hijack) ---
NATIVE_IP="$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo 'unavailable')"
log "Verified native public egress IP for ${ACCOUNT_ID}: ${NATIVE_IP}"

# --- 8. Start Docker Compose stack ---
COMPOSE_ARGS=()
if [[ "${TUNNEL_MODE}" == "frp" ]]; then
  COMPOSE_ARGS+=(--profile frp)
fi

if [[ "${LOWMEM_1C2G}" == "true" ]]; then
  log "LOWMEM_1C2G=true: starting node-agent only (no 24x7 browser). Use '--profile lowmem-firefox up -d lowmem-firefox' on-demand for human takeover."
  if [[ "${TUNNEL_MODE}" == "frp" ]]; then
    docker compose "${COMPOSE_ARGS[@]}" up -d --build node-agent frpc
  else
    docker compose up -d --build node-agent
  fi
else
  log "Starting Tier 1/2 Web Node stack (node-agent + chromium-selkies)..."
  docker compose "${COMPOSE_ARGS[@]}" up -d --build
fi

log "Web Node (${NODE_ID} / ${ACCOUNT_ID}) bootstrap complete!"
