#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths; load_config ""; load_meta

BOX_HOME="$WORKSPACE_DIR/box-home"
mkdir -p "$BOX_HOME" "$WORKSPACE_DIR/backup" "$WORKSPACE_DIR/samsung-src" "$WORKSPACE_DIR/armtix-dl"

if distrobox list 2>/dev/null | grep -qE "\b${DISTROBOX_NAME}\b"; then
  log_ok "Container '$DISTROBOX_NAME' già presente."
else
  log_info "Creazione container Distrobox '$DISTROBOX_NAME' (HOME isolata: $BOX_HOME)..."
  distrobox create --name "$DISTROBOX_NAME" --image "$DISTROBOX_IMAGE" --home "$BOX_HOME" --yes
fi

log_info "Verifica/installazione pacchetti di compilazione e ADB dentro '$DISTROBOX_NAME'..."
run_in_box "
  set -euo pipefail
  NEEDED=(
    gcc-aarch64-linux-gnu g++-aarch64-linux-gnu build-essential bc bison flex
    libssl-dev libelf-dev device-tree-compiler lz4 xz-utils cpio file kmod
    python3 python3-pip git curl wget ca-certificates android-sdk-platform-tools openssl
  )
  MISSING=()
  for p in \"\${NEEDED[@]}\"; do
    dpkg -s \"\$p\" >/dev/null 2>&1 || MISSING+=(\"\$p\")
  done
  if (( \${#MISSING[@]} > 0 )); then
    sudo apt-get update && sudo apt-get install -y \"\${MISSING[@]}\"
  else
    echo 'Pacchetti nel container già installati.'
  fi
"

run_in_box "command -v aarch64-linux-gnu-gcc >/dev/null && command -v adb >/dev/null && command -v depmod >/dev/null" \
  || die "Verifica toolchain nel container fallita."

mark_phase_done "01_host_container" "container=$DISTROBOX_NAME"
