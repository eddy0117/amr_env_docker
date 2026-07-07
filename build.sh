#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── Constants ──────────────────────────────────────────────────────────────
RMEM_MAX=2147483647
SYSCTL_CONF=/etc/sysctl.d/10-ros2-dds.conf
DOCKER_PIN='5:27.5.1-1~ubuntu.22.04~jammy'

log()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[build]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[build]\033[0m %s\n' "$*" >&2; exit 1; }

# ── 0. Architecture check ──────────────────────────────────────────────────
arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
if [[ "$arch" != "arm64" && "$arch" != "aarch64" ]]; then
  die "This script only supports arm64 / Jetson (detected '$arch'). For amd64, run 'docker compose build' directly."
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

# Invoking (non-root) user, used by compose for the /home/<user>/AMRapp mount.
export AMR_USER="${AMR_USER:-${SUDO_USER:-$(id -un)}}"
log "AMR_USER=$AMR_USER"

# ── 3. docker compose build ────────────────────────────────────────────────
log "=== docker compose build ${*:-} ==="
sudo docker compose build "$@"
log "Done. Next you can run 'docker compose up -d'."
