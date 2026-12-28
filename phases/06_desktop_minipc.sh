#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths
load_config "${CUSTOM_CONF:-}"
load_meta

# ------------------------------------------------------------------
# 1. Decisione interattiva o da config se eseguire Fase 6
# ------------------------------------------------------------------
case "${SETUP_DESKTOP_ENV:-ask}" in
  no|NO|0|false)
    log_info "SETUP_DESKTOP_ENV=no: salto la configurazione desktop/Mini-PC."
    exit 0
    ;;
  yes|YES|1|true)
    ;;
  ask|*)
    if [[ "${NON_INTERACTIVE:-0}" -eq 1 ]]; then
      die "SETUP_DESKTOP_ENV='ask' non valido con --non-interactive. Imposta SETUP_DESKTOP_ENV=yes oppure no in config/local.conf."
    fi
    if ! confirm_action "Vuoi procedere ora a configurare l'ambiente Linux Desktop/Mini-PC (Wi-Fi persistente, GPU Panfrost, Sway, seatd e VNC 1080p)?"; then
      log_info "Configurazione ambiente Linux saltata su richiesta dell'utente."
      log_info "Potrai eseguirla in qualsiasi momento con: ./bootstrap --only 6"
      exit 0
    fi
    ;;
esac

# ------------------------------------------------------------------
# 2. Connessione SSH all'S8 (USB RNDIS o Wi-Fi se configurato)
# ------------------------------------------------------------------
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
[[ -f "$WORKSPACE_DIR/ssh_id_ed25519" ]] && SSH_OPTS+=(-i "$WORKSPACE_DIR/ssh_id_ed25519")

TARGET_HOST="${TARGET_USB_IP}"
if ! ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@${TARGET_HOST}" "true" 2>/dev/null; then
  if [[ -n "${TARGET_WIFI_IP:-}" ]] && ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@${TARGET_WIFI_IP}" "true" 2>/dev/null; then
    TARGET_HOST="$TARGET_WIFI_IP"
  else
    USB_IF="${HOST_USB_IFACE:-}"
    [[ -z "$USB_IF" ]] && USB_IF=$(ip -o link show | awk -F': ' '{print $2}' | grep -E '^(usb|enp.*u|enx)' | head -n1 || true)
    if [[ -n "$USB_IF" ]] && ! ip -4 addr show dev "$USB_IF" | grep -q "${HOST_USB_IP%/*}"; then
      log_info "Configuro interfaccia USB '$USB_IF' con $HOST_USB_IP..."
      if [[ "${NON_INTERACTIVE:-0}" -eq 0 ]] && confirm_action "Applicare temporaneamente $HOST_USB_IP su $USB_IF con sudo?"; then
        sudo ip addr add "$HOST_USB_IP" dev "$USB_IF" 2>/dev/null || true
        sudo ip link set "$USB_IF" up
      fi
    fi
  fi
fi

ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" "true" || die "Impossibile raggiungere root@${TARGET_HOST} via SSH."
log_ok "Connesso via SSH a root@${TARGET_HOST}"

# ------------------------------------------------------------------
# 3. Fix pacman (DisableSandbox per kernel senza Landlock) + Internet/Wi-Fi
# ------------------------------------------------------------------
log_info "Applico fix DisableSandbox in /etc/pacman.conf e verifico connessione Internet sull'S8..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
  set -e
  grep -q "^DisableSandbox" /etc/pacman.conf || sed -i "/^\[options\]/a DisableSandbox" /etc/pacman.conf
'

if ! ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" "ping -c 1 -W 3 artixlinux.org >/dev/null 2>&1"; then
  # Prova prima ad avviare eventuale wpa_supplicant.conf già creato in Fase 5
  ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
    if [ -s /etc/wpa_supplicant/wpa_supplicant.conf ]; then
      killall wpa_supplicant 2>/dev/null || true
      wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/wpa_supplicant.conf >/dev/null 2>&1 || true
      sleep 5
      dhcpcd -4 -t 15 wlan0 >/dev/null 2>&1 || true
    fi
  ' || true
fi

if ! ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" "ping -c 1 -W 3 artixlinux.org >/dev/null 2>&1"; then
  if [[ -z "${WIFI_SSID:-}" ]]; then
    [[ "${NON_INTERACTIVE:-0}" -eq 1 ]] && die "S8 offline e WIFI_SSID vuoto in --non-interactive."
    read -rp "S8 offline. Inserisci SSID Wi-Fi: " WIFI_SSID
  fi
  prompt_secret_if_empty "WIFI_PSK" "Password Wi-Fi per '$WIFI_SSID'"

  log_info "Connessione Wi-Fi per '$WIFI_SSID'..."
  { printf '%s\n' "$WIFI_SSID"; printf '%s\n' "$WIFI_PSK"; } | ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
    set -e
    IFS= read -r S_SSID
    IFS= read -r S_PSK
    wpa_passphrase "$S_SSID" "$S_PSK" > /etc/wpa_supplicant/wpa_supplicant.conf
    chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
    killall wpa_supplicant 2>/dev/null || true
    wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/wpa_supplicant.conf >/dev/null 2>&1
    sleep 6
    dhcpcd -4 -t 20 wlan0 >/dev/null 2>&1 || true
    ping -c 2 artixlinux.org >/dev/null
  '
fi

log_info "Rendo persistente il Wi-Fi al boot (/etc/conf.d/wpa_supplicant)..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
  set -e
  if [ -s /etc/wpa_supplicant/wpa_supplicant.conf ]; then
    cat << "EOW" > /etc/conf.d/wpa_supplicant
rc_want="dev-settle"
wpa_supplicant_args="-i wlan0 -c /etc/wpa_supplicant/wpa_supplicant.conf"
EOW
    rc-update add wpa_supplicant default >/dev/null 2>&1 || true
  fi
'
log_ok "Rete e Wi-Fi persistente pronti."

# ------------------------------------------------------------------
# 4. Aggiornamento pacman + Sway + Mesa Panfrost + WayVNC + seatd
#    Nota: installa solo `seatd` (senza `seatd-openrc`) per evitare
#    conflitto init-logind con `elogind-openrc` già attivo di default.
# ------------------------------------------------------------------
log_info "Aggiornamento sistema e installazione pacchetti base, Sway, Mesa Panfrost e WayVNC..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
  set -e
  pacman -Syu --noconfirm
  pacman -S --noconfirm --needed \
    sudo nano htop git tmux curl wget usbutils \
    mesa mesa-utils sway foot wofi waybar xorg-xwayland ttf-dejavu wayvnc seatd
' 2>&1 | tee -a "$LOG_FILE"

# ------------------------------------------------------------------
# 5. Utente armtix, sudoers, demone seatd, config Sway e s8-vnc-1080p
# ------------------------------------------------------------------
log_info "Configurazione utente 'armtix', demone seatd, Sway (scale ${SWAY_PHONE_SCALE:-3}) e s8-vnc-1080p..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" "SWAY_SCALE='${SWAY_PHONE_SCALE:-3}' bash -s" << 'EOF_REMOTE'
  set -e

  getent group seat >/dev/null || groupadd seat
  usermod -aG wheel,video,render,input,audio,seat armtix
  echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
  chmod 440 /etc/sudoers.d/10-wheel

  mkdir -p /etc/local.d
  cat << 'EOS' > /etc/local.d/seatd.start
rm -f /run/seatd.sock
seatd -g seat >/var/log/seatd.log 2>&1 &
EOS
  chmod +x /etc/local.d/seatd.start
  pgrep -x seatd >/dev/null || { /etc/local.d/seatd.start; sleep 1; }
  [ -S /run/seatd.sock ]

  SWAY_CFG="/home/armtix/.config/sway/config"
  mkdir -p /home/armtix/.config/sway
  [ -f "$SWAY_CFG" ] || cp /etc/sway/config "$SWAY_CFG"
  grep -q 'output.conf' "$SWAY_CFG" || sed -i '1i include ~/.config/sway/output.conf' "$SWAY_CFG"
  sed -i 's|^set \$term .*|set $term foot|' "$SWAY_CFG"
  sed -i 's|^set \$menu .*|set $menu wofi --show drun|' "$SWAY_CFG"
  grep -q '^output DSI-1 scale' "$SWAY_CFG" || echo "output DSI-1 scale ${SWAY_SCALE}" >> "$SWAY_CFG"

  BASH_PROF="/home/armtix/.bash_profile"
  grep -q 'gpu-env' "$BASH_PROF" 2>/dev/null || \
    echo '[ -f /usr/local/lib/armtix/gpu-env ] && . /usr/local/lib/armtix/gpu-env' >> "$BASH_PROF"
  grep -q 'WLR_NO_HARDWARE_CURSORS' "$BASH_PROF" 2>/dev/null || \
    echo 'export WLR_NO_HARDWARE_CURSORS=1' >> "$BASH_PROF"
  chown -R armtix:armtix /home/armtix

  cat << 'EOV' > /usr/local/bin/s8-vnc-1080p
#!/bin/sh
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2>/dev/null | head -n1)
for s in "$XDG_RUNTIME_DIR"/wayland-[0-9]*; do
  [ -S "$s" ] && { export WAYLAND_DISPLAY=$(basename "$s"); break; }
done
if [ -z "$SWAYSOCK" ] || [ -z "$WAYLAND_DISPLAY" ]; then
  echo "ERRORE: avvia prima 'armtix-sway' per l'utente armtix."
  exit 1
fi
swaymsg create_output >/dev/null 2>&1 || true
sleep 1
HEADLESS=$(swaymsg -t get_outputs | grep -oE 'HEADLESS-[0-9]+' | head -n1)
if [ -n "$HEADLESS" ]; then
  swaymsg output "$HEADLESS" mode 1920x1080@60Hz
  echo "Schermo virtuale $HEADLESS (1920x1080) pronto su VNC porta 5900 ($WAYLAND_DISPLAY)"
  exec wayvnc 0.0.0.0 5900 -o "$HEADLESS"
else
  exec wayvnc 0.0.0.0 5900
fi
EOV
  chmod 755 /usr/local/bin/s8-vnc-1080p

  # Verifica live GPU Panfrost
  if [ -f /usr/local/lib/armtix/gpu-env ]; then
    . /usr/local/lib/armtix/gpu-env
  fi
  eglinfo -B 2>/dev/null | grep -iE 'Mali-G71|Panfrost|OpenGL core profile version' | head -n 5 || true
EOF_REMOTE

# ------------------------------------------------------------------
# 6. Installazione opzionale programmi desktop di base
# ------------------------------------------------------------------
DO_APPS=0
case "${INSTALL_BASE_APPS:-ask}" in
  yes|YES|1|true) DO_APPS=1 ;;
  no|NO|0|false) DO_APPS=0 ;;
  ask|*)
    if [[ "${NON_INTERACTIVE:-0}" -eq 0 ]] && confirm_action "Vuoi installare anche i programmi desktop di base (${BASE_APPS_PKGS})?"; then
      DO_APPS=1
    fi
    ;;
esac

if [[ "$DO_APPS" -eq 1 ]]; then
  log_info "Installazione programmi desktop di base (${BASE_APPS_PKGS})..."
  ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" "pacman -S --noconfirm --needed ${BASE_APPS_PKGS}" 2>&1 | tee -a "$LOG_FILE"
  log_ok "Programmi desktop di base installati."
else
  log_info "Installazione programmi desktop di base saltata."
fi

mark_phase_done "06_desktop_minipc" "configured"