#!/usr/bin/env bash
# ==============================================================================
# Multi-VPS Mobile Hub — Tier 3 Android (ReDroid + ws-scrcpy) Bootstrap Script
# ==============================================================================
# Preflight & Provisioning Actions:
#   1. Checks kernel CONFIG_ANDROID_BINDER / CONFIG_ASHMEM support
#   2. Installs linux-modules-extra-$(uname -r) and loads binder_linux
#      (devices="binder,hwbinder,vndbinder") + ashmem_linux (when present)
#   3. Persists kernel modules cleanly across reboots (/etc/modules-load.d & /etc/modprobe.d)
#   4. Detects CPU architecture (aarch64 vs x86_64) & selects optimal ReDroid image/guidance
#   5. Auto-detects /dev/dri GPU vs SwiftShader CPU guest rendering mode
#   6. Creates 4GB swapfile & chmod 700 /data/redroid/${ACCOUNT_ID}
#   7. Enforces UFW ZERO public inbound lockdown (ONLY SSH allowed; ADB/ws-scrcpy 127.0.0.1 only)
#   8. Joins Headscale/Tailscale with --accept-routes=false --advertise-exit-node=false
#      so 100% of Android app traffic exits THIS VPS's native public IP!
#
# Strict compliance: zero anti-bot/CAPTCHA bypass tooling.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ERROR] Please run as root (e.g. sudo ./bootstrap_android_node.sh)" >&2
  exit 1
fi

log() {
  printf '[android-node-bootstrap] %s\n' "$*"
}

warn() {
  printf '[android-node-bootstrap][WARN] %s\n' "$*" >&2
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
REDROID_IMAGE="${REDROID_IMAGE:-redroid/redroid:13.0.0-arm64}"
REDROID_GPU_MODE="${REDROID_GPU_MODE:-guest}"

# --- 2. Base packages & Docker ---
log "Ensuring ufw, curl, kmod, ca-certificates, and docker are installed..."
apt-get update -qq
apt-get install -y -qq ufw curl kmod ca-certificates >/dev/null

if ! command -v docker >/dev/null 2>&1; then
  log "Installing Docker Engine..."
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

# --- 3. Kernel Preflight: CONFIG_ANDROID_BINDER / ashmem & linux-modules-extra ---
KERNEL_RELEASE="$(uname -r)"
KERNEL_CFG="/boot/config-${KERNEL_RELEASE}"
log "Running ReDroid kernel preflight for Linux ${KERNEL_RELEASE}..."

if [[ -f "${KERNEL_CFG}" ]]; then
  grep -E "CONFIG_ANDROID_BINDER|CONFIG_ASHMEM" "${KERNEL_CFG}" || true
else
  warn "Kernel config ${KERNEL_CFG} not found; checking live module availability..."
fi

log "Installing linux-modules-extra-${KERNEL_RELEASE} (required for binder_linux on Ubuntu/Debian)..."
if ! apt-get install -y -qq "linux-modules-extra-${KERNEL_RELEASE}" >/dev/null 2>&1; then
  warn "Package linux-modules-extra-${KERNEL_RELEASE} is unavailable in APT for this custom kernel."
  warn "If binder_linux fails to load below, install DKMS modules from https://github.com/remote-android/redroid-modules"
fi

log "Loading binder_linux (devices=binder,hwbinder,vndbinder)..."
if ! modprobe binder_linux devices="binder,hwbinder,vndbinder"; then
  echo "[ERROR] Failed to load binder_linux kernel module!" >&2
  echo "        Ensure your VPS runs a standard Ubuntu/Debian kernel with CONFIG_ANDROID_BINDERFS/BINDER" >&2
  echo "        or build DKMS modules via https://github.com/remote-android/redroid-modules" >&2
  exit 1
fi

ASHMEM_LOADED=false
if modprobe ashmem_linux 2>/dev/null; then
  ASHMEM_LOADED=true
  log "Loaded ashmem_linux kernel module."
else
  log "ashmem_linux not present (normal on Linux >= 5.18; ReDroid will use androidboot.use_memfd=true)."
fi

# Persist kernel module loading properly across reboots:
# module names in /etc/modules-load.d/, options in /etc/modprobe.d/
cat >/etc/modules-load.d/redroid.conf <<EOF
binder_linux
EOF
if [[ "${ASHMEM_LOADED}" == "true" ]]; then
  echo "ashmem_linux" >>/etc/modules-load.d/redroid.conf
fi
cat >/etc/modprobe.d/redroid.conf <<'EOF'
options binder_linux devices="binder,hwbinder,vndbinder"
EOF

if [[ ! -e /dev/binder && ! -e /dev/binderfs/binder ]]; then
  echo "[ERROR] Neither /dev/binder nor /dev/binderfs/binder appeared after modprobe!" >&2
  exit 1
fi
log "Binder device check passed: $(ls -1 /dev/binder* 2>/dev/null | tr '\n' ' ')"

# --- 4. Detect CPU Architecture (aarch64 vs x86_64) ---
ARCH="$(uname -m)"
log "Detected host architecture: ${ARCH}"
case "${ARCH}" in
  aarch64|arm64)
    log "ARM64 (aarch64) detected — OPTIMAL for native ARM Android APK execution (zero translation overhead)."
    log "Recommended image: redroid/redroid:13.0.0-arm64 (current: ${REDROID_IMAGE})"
    ;;
  x86_64|amd64)
    warn "x86_64 host detected! ARM-only Android APKs require libndk/libhoudini translation."
    warn "Recommended: switch to an ARM64 4C8G VPS OR build an x86_64 + libndk ReDroid image (https://github.com/remote-android/redroid-doc)."
    if [[ "${REDROID_IMAGE}" == *"-arm64"* ]]; then
      log "Auto-switching REDROID_IMAGE from ARM64 tag to x86_64 tag (redroid/redroid:13.0.0-latest) in .env..."
      REDROID_IMAGE="redroid/redroid:13.0.0-latest"
      sed -i "s|^REDROID_IMAGE=.*|REDROID_IMAGE=${REDROID_IMAGE}|" "${SCRIPT_DIR}/.env"
    fi
    ;;
  *)
    warn "Unrecognized architecture '${ARCH}'; verify ReDroid image compatibility manually."
    ;;
esac

# --- 5. Auto-detect Physical GPU (/dev/dri) vs SwiftShader CPU Guest Rendering ---
if [[ -e /dev/dri/renderD128 || -e /dev/dri/card0 ]]; then
  log "Physical GPU DRM device detected under /dev/dri: $(ls -1 /dev/dri | tr '\n' ' ')"
  if [[ "${REDROID_GPU_MODE}" == "auto" ]]; then
    REDROID_GPU_MODE="host"
    sed -i "s|^REDROID_GPU_MODE=.*|REDROID_GPU_MODE=host|" "${SCRIPT_DIR}/.env"
    log "Set REDROID_GPU_MODE=host in .env."
  else
    log "Keeping configured REDROID_GPU_MODE=${REDROID_GPU_MODE} (set REDROID_GPU_MODE=host to use hardware GPU)."
  fi
else
  log "No /dev/dri physical GPU detected — enforcing SwiftShader CPU software rendering (REDROID_GPU_MODE=guest)."
  REDROID_GPU_MODE="guest"
  sed -i "s|^REDROID_GPU_MODE=.*|REDROID_GPU_MODE=guest|" "${SCRIPT_DIR}/.env"
fi

# --- 6. Provision 4GB Swap & Strict Isolated Persistent Volumes (chmod 700) ---
if ! swapon --show | grep -q '/swapfile'; then
  if [[ ! -f /swapfile ]]; then
    log "Creating 4GB /swapfile for ReDroid Android memory headroom..."
    fallocate -l 4G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=4096 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile
  if ! grep -q '^/swapfile ' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >>/etc/fstab
  fi
  sysctl -w vm.swappiness=20 >/dev/null
  echo 'vm.swappiness=20' >/etc/sysctl.d/99-hub-swap.conf
fi

REDROID_DATA_DIR="/data/redroid/${ACCOUNT_ID}"
WORKSPACE_DIR="/data/workspace/${ACCOUNT_ID}"
log "Creating persistent Android /data (${REDROID_DATA_DIR}) and workspace (${WORKSPACE_DIR})..."
mkdir -p "${REDROID_DATA_DIR}" "${WORKSPACE_DIR}/inbox" "${WORKSPACE_DIR}/outbox"
chmod 700 "${REDROID_DATA_DIR}" "${WORKSPACE_DIR}"

# --- 7. Strict UFW Firewall Lockdown (ZERO public inbound ports except SSH) ---
log "Enforcing strict UFW lockdown (ONLY SSH/${SSH_PORT} publicly allowed; ADB 5555 & ws-scrcpy 8000 stay 127.0.0.1 only)..."
ufw --force reset >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow "${SSH_PORT}/tcp" comment "SSH administration only" >/dev/null

if [[ "${TUNNEL_MODE}" == "headscale" ]]; then
  ufw allow in on tailscale0 to any port "${LISTEN_PORT:-8090}" proto tcp comment "Private mesh Control Plane -> Android Node-Agent" >/dev/null
fi

ufw --force enable >/dev/null
ufw status verbose

# --- 8. East-West Tunnel Setup (STRICTLY NO Exit Node -> Native VPS Egress IP) ---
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
  else
    log "HEADSCALE_URL or HEADSCALE_AUTHKEY is empty; skipping automatic tailscale up."
    log "Run manually: tailscale up --login-server=<URL> --authkey=<KEY> --hostname=${NODE_ID} --accept-routes=false --advertise-exit-node=false"
  fi
elif [[ "${TUNNEL_MODE}" == "frp" ]]; then
  FRP_REMOTE_PORT="${FRP_REMOTE_PORT:-18011}"
  log "Updating frpc.toml remotePort=${FRP_REMOTE_PORT} for outbound-only frp tunnel..."
  sed -i "s|^remotePort = .*|remotePort = ${FRP_REMOTE_PORT}|" "${SCRIPT_DIR}/frpc.toml"
fi

NATIVE_IP="$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo 'unavailable')"
log "Verified native public egress IP for Android node ${ACCOUNT_ID}: ${NATIVE_IP}"

# --- 9. Start Tier 3 ReDroid + ws-scrcpy + Node-Agent Stack ---
COMPOSE_ARGS=()
if [[ "${TUNNEL_MODE}" == "frp" ]]; then
  COMPOSE_ARGS+=(--profile frp)
fi

log "Building and starting Tier 3 Android stack (image=${REDROID_IMAGE}, gpu=${REDROID_GPU_MODE})..."
docker compose "${COMPOSE_ARGS[@]}" up -d --build

log "Tier 3 Android Node (${NODE_ID} / ${ACCOUNT_ID}) bootstrap complete!"
log "Allow 30-60s for Android initial boot; verify locally via: docker exec hub-node-agent-android adb connect 127.0.0.1:5555"
