#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── Constants ──────────────────────────────────────────────────────────────
RMEM_MAX=2147483647
SYSCTL_CONF=/etc/sysctl.d/10-ros2-dds.conf
DOCKER_PIN='5:27.5.1-1~ubuntu.22.04~jammy'
NETWORK_JSON="$SCRIPT_DIR/network.json"
NETPLAN_OUT=/etc/netplan/network-manager.yaml
AUTOSTART_NAME=amr-env
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"

log()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[build]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[build]\033[0m %s\n' "$*" >&2; exit 1; }

# ── 0. Architecture check ──────────────────────────────────────────────────
arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
if [[ "$arch" != "arm64" && "$arch" != "aarch64" ]]; then
  die "This script only supports arm64 / Jetson (detected '$arch'). For amd64, run 'docker compose build' directly."
fi

# ── 0b. Bootstrap: relocate the workspace to /opt/ros/lips_amr_ws ────────────
# The image / compose / Dockerfile all hardcode /opt/ros/lips_amr_ws, but this
# checkout may start anywhere. If we're not already there, copy the whole
# workspace (parent of docker/) to that path, fix /opt ownership, then re-exec
# from the copy so the rest of the run uses the canonical paths.
WS_DST=/opt/ros/lips_amr_ws
WS_SRC="$(dirname "$SCRIPT_DIR")"          # workspace root = parent of docker/
if [[ "$WS_SRC" != "$WS_DST" ]]; then
  owner="${SUDO_USER:-$USER}"
  log "workspace: copying $WS_SRC -> $WS_DST, then re-exec from there."
  sudo mkdir -p "$WS_DST"
  sudo cp -a "$WS_SRC"/. "$WS_DST"/        # /. copies contents (incl. dotfiles) into WS_DST
  sudo chown -R "$owner:$owner" /opt
  exec "$WS_DST/docker/build.sh" "$@"
fi

# ── 1. Prerequisite (idempotent) ───────────────────────────────────────────
prereq_sysctl() {
  local cur; cur="$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)"
  if [[ "$cur" == "$RMEM_MAX" ]] && grep -qs "net.core.rmem_max=$RMEM_MAX" "$SYSCTL_CONF"; then
    log "sysctl: net.core.rmem_max is already $RMEM_MAX, skipping."
    return
  fi
  log "sysctl: setting net.core.rmem_max=$RMEM_MAX and persisting it."
  sudo sysctl -w "net.core.rmem_max=$RMEM_MAX"
  echo "net.core.rmem_max=$RMEM_MAX" | sudo tee "$SYSCTL_CONF" >/dev/null
  sudo sysctl -p "$SYSCTL_CONF" >/dev/null
}

prereq_docker() {
  local cur; cur="$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null || true)"
  if [[ "$cur" == "$DOCKER_PIN" ]]; then
    log "docker-ce: already pinned to $DOCKER_PIN, skipping."
    return
  fi
  log "docker-ce: currently '${cur:-not installed}', downgrading and pinning to $DOCKER_PIN."

  sudo apt-get update
  sudo apt-get install -y ca-certificates curl gnupg lsb-release

  # Docker official GPG key + apt repo (ARM64)
  sudo mkdir -p /etc/apt/keyrings
  if [[ ! -f /etc/apt/keyrings/docker.gpg ]]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
      | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  fi
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
    $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update

  sudo apt-mark unhold docker-ce docker-ce-cli 2>/dev/null || true
  sudo apt-get install -y --allow-downgrades \
    "docker-ce=$DOCKER_PIN" \
    "docker-ce-cli=$DOCKER_PIN" \
    docker-compose-plugin
  sudo apt-mark hold docker-ce docker-ce-cli
}

prereq_nvidia_toolkit() {
  local installed runtime_ok
  installed="$(dpkg-query -W -f='${Version}' nvidia-container-toolkit 2>/dev/null || true)"
  runtime_ok="$(docker info 2>/dev/null | grep -ci nvidia || true)"
  if [[ -n "$installed" && "$runtime_ok" -gt 0 ]]; then
    log "nvidia-container-toolkit: already installed ($installed) and runtime registered, skipping."
    return
  fi
  log "nvidia-container-toolkit: installing and registering the nvidia runtime (as default)."

  if [[ ! -f /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg ]]; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
      | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
      | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
      | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
  fi

  sudo apt-get update
  sudo apt-get install -y nvidia-container-toolkit
  sudo nvidia-ctk runtime configure --runtime=docker --set-as-default
  sudo systemctl restart docker
  docker info 2>/dev/null | grep -iA2 'Runtimes' || warn "nvidia runtime not found in 'docker info', please check."
}

setup_netplan() {
  if command -v netplan >/dev/null 2>&1; then
    log "netplan: already installed, skipping install."
  else
    log "netplan: installing netplan.io."
    sudo apt-get update
    sudo apt-get install -y netplan.io
  fi

  [[ -f "$NETWORK_JSON" ]] || die "network.json not found: $NETWORK_JSON"

  # Camera device IPs from network.json (config.ip1 .. config.ipN, N = count).
  local ips=()
  while IFS= read -r ip; do ips+=("$ip"); done < <(python3 - "$NETWORK_JSON" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cfg = d.get("config", {})
for i in range(1, int(d.get("count", 0)) + 1):
    print(cfg["ip%d" % i])
PY
)
  local ncam=${#ips[@]}
  (( ncam > 0 )) || die "network.json has no camera IPs (count=0?)."

  # Host NICs named lan1..lanX (renamed on the host), numerically sorted.
  local lans=()
  while IFS= read -r n; do lans+=("$n"); done < <(
    ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' \
      | grep -E '^lan[0-9]+$' | sort -V
  )
  (( ${#lans[@]} >= ncam )) || \
    die "found ${#lans[@]} lan* interface(s) but network.json needs $ncam. Rename NICs to lan1..lan$ncam."

  log "netplan: generating $ncam cam interface(s) → $NETPLAN_OUT"
  local tmp; tmp="$(mktemp)"
  {
    echo "network:"
    echo "  version: 2"
    echo "  renderer: NetworkManager"
    echo "  ethernets:"
    local i mac host
    for i in "${!ips[@]}"; do
      mac="$(tr 'a-z' 'A-Z' < "/sys/class/net/${lans[$i]}/address")"
      host="${ips[$i]%.*}.101/24"                 # same /24 subnet, host = .101
      echo "    cam$i:"
      echo "      match:"
      echo "        macaddress: $mac"
      echo "      addresses:"
      echo "        - $host"
      echo ""
    done
  } > "$tmp"

  sudo install -m 600 -o root -g root "$tmp" "$NETPLAN_OUT"
  rm -f "$tmp"
  sudo netplan apply
  log "netplan: applied $NETPLAN_OUT"
}

# Desktop-login autostart: runs `docker compose up -d` when AMR_USER logs into the
# desktop, so it inherits DISPLAY/XAUTHORITY from that session (GUI works) and also
# re-creates the container after a `compose down`. Complements compose's
# `restart: unless-stopped` (which alone handles daemon/boot restarts).
setup_desktop_autostart() {
  local docker_bin; docker_bin="$(command -v docker || true)"
  [[ -n "$docker_bin" ]] || die "docker not found; cannot create autostart entry."

  # The entry runs as the desktop user with no tty, so docker must work without
  # sudo → ensure AMR_USER is in the docker group (effective next login = when
  # autostart fires).
  if id -nG "$AMR_USER" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
    log "docker group: $AMR_USER already a member, skipping."
  else
    log "docker group: adding $AMR_USER (effective next login)."
    sudo usermod -aG docker "$AMR_USER"
  fi

  local home; home="$(getent passwd "$AMR_USER" | cut -d: -f6)"
  [[ -n "$home" ]] || die "cannot resolve home directory for $AMR_USER."
  local dir="$home/.config/autostart"
  local desktop="$dir/${AUTOSTART_NAME}.desktop"

  log "autostart: writing $desktop"
  local tmp; tmp="$(mktemp)"
  cat > "$tmp" <<EOF
[Desktop Entry]
Type=Application
Name=LIPSedge AMR env
Comment=docker compose up -d at desktop login
Exec=env AMR_USER=$AMR_USER $docker_bin compose -f $COMPOSE_FILE up -d
Terminal=false
X-GNOME-Autostart-enabled=true
EOF

  # Place it owned by AMR_USER whether build.sh runs as that user or via sudo.
  if [[ "$(id -un)" == "$AMR_USER" ]]; then
    mkdir -p "$dir"
    install -m 644 "$tmp" "$desktop"
  else
    sudo -u "$AMR_USER" mkdir -p "$dir"
    sudo install -m 644 -o "$AMR_USER" -g "$AMR_USER" "$tmp" "$desktop"
  fi
  rm -f "$tmp"
  log "autostart: enabled for $AMR_USER (runs on next desktop login)."
}

# Auto-enter the amr-env container in interactive terminals by appending a guarded
# block to AMR_USER's ~/.bashrc. Guards: interactive shells only ($- has 'i'), skip
# if already inside (IN_AMR_ENV), skip if docker/container absent. Exiting the
# container returns to the host shell.
setup_bashrc_autoenter() {
  local home; home="$(getent passwd "$AMR_USER" | cut -d: -f6)"
  [[ -n "$home" ]] || die "cannot resolve home directory for $AMR_USER."
  local rc="$home/.bashrc"
  local marker="# >>> amr-env auto-enter >>>"

  if grep -qF "$marker" "$rc" 2>/dev/null; then
    log "bashrc: amr-env auto-enter block already present, skipping."
    return
  fi

  log "bashrc: adding amr-env auto-enter block to $rc"
  local block
  block="$(cat <<'EOF'

# >>> amr-env auto-enter >>>
# Auto-enter the amr-env container in interactive terminals (exit returns to host).
if [[ $- == *i* ]] && [[ -z "${IN_AMR_ENV:-}" ]] && command -v docker >/dev/null 2>&1; then
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx amr-env; then
    docker exec -it -e IN_AMR_ENV=1 amr-env bash
  fi
fi
# <<< amr-env auto-enter <<<
EOF
)"

  if [[ "$(id -un)" == "$AMR_USER" ]]; then
    printf '%s\n' "$block" >> "$rc"
  else
    printf '%s\n' "$block" | sudo -u "$AMR_USER" tee -a "$rc" >/dev/null
  fi
  log "bashrc: done (opens amr-env in new interactive terminals)."
}

if [[ "${SKIP_PREREQ:-0}" == "1" ]]; then
  warn "SKIP_PREREQ=1, skipping the entire prerequisite stage."
else
  log "=== Prerequisite (idempotent checks) ==="
  prereq_sysctl
  prereq_docker
  prereq_nvidia_toolkit
fi

export CUDA_ARCH_BIN="${CUDA_ARCH_BIN:-8.7}"   # 8.7 = Orin; use 7.2 for Xavier
log "CUDA_ARCH_BIN=$CUDA_ARCH_BIN"

# Invoking (non-root) user; used for /opt ownership, docker group, autostart and .bashrc.
export AMR_USER="${AMR_USER:-${SUDO_USER:-$(id -un)}}"
log "AMR_USER=$AMR_USER"

# ── 3. docker compose build ────────────────────────────────────────────────
log "=== docker compose build ${*:-} ==="
sudo docker compose build "$@"

# ── 4. Host network config (netplan) ───────────────────────────────────────
setup_netplan

# ── 5. Desktop-login autostart (docker compose up -d) ──────────────────────
setup_desktop_autostart

# ── 6. Auto-enter the container in new interactive terminals ────────────────
# setup_bashrc_autoenter

log "Done. Container auto-starts on next desktop login; start now with 'docker compose up -d'."
