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
    if ! confirm_action "Vuoi procedere ora a configurare l'ambiente Linux Desktop/Mini-PC (Wi-Fi persistente, GPU Panfrost, Sway, seatd, VNC 1080p e s8-touch-ui)?"; then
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
# 4. Aggiornamento pacman + Sway + swaybg + Mesa Panfrost + WayVNC + seatd
#    Nota: installa solo `seatd` (senza `seatd-openrc`) per evitare
#    conflitto init-logind con `elogind-openrc` già attivo di default.
# ------------------------------------------------------------------
log_info "Aggiornamento sistema e installazione pacchetti base, Sway, Mesa Panfrost e WayVNC..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_HOST}" '
  set -e
  pacman -Syu --noconfirm
  pacman -S --noconfirm --needed \
    sudo nano htop git tmux curl wget usbutils \
    mesa mesa-utils sway swaybg foot wofi waybar xorg-xwayland ttf-dejavu wayvnc seatd
' 2>&1 | tee -a "$LOG_FILE"

# ------------------------------------------------------------------
# 5. Utente armtix, sudoers, seatd, config Sway, s8-vnc-1080p e s8-touch-ui
# ------------------------------------------------------------------
log_info "Configurazione utente 'armtix', seatd, Sway, s8-vnc-1080p e /usr/local/bin/s8-touch-ui..."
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

  # Comando di sistema per uscita desktop Full HD via wayvnc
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

  # Comando di sistema per UI touch sullo schermo del Galaxy S8
  cat << 'EOT' > /usr/local/bin/s8-touch-ui
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo "❌ Esegui questo script come utente normale ('armtix'), non come root."
  exit 1
fi

STATE_DIR="$HOME/.local/state/s8-touch-ui"
BACKUP_DIR="$STATE_DIR/backups"
FILES_MANIFEST="$STATE_DIR/created_files.txt"
PKGS_MANIFEST="$STATE_DIR/added_pkgs.txt"

SWAY_TOUCH_CFG="$HOME/.config/sway/config.touch"
WAYBAR_CFG="$HOME/.config/waybar/touch-config.jsonc"
WAYBAR_CSS="$HOME/.config/waybar/touch-style.css"
KBD_BIN="/usr/local/bin/wvkbd-mobintl"

TOUCH_SCALE="${S8_TOUCH_SCALE:-3}"
KBD_HEIGHT_PORTRAIT="${S8_KBD_H:-320}"
KBD_HEIGHT_LANDSCAPE="${S8_KBD_L:-200}"
KBD_FONT="${S8_KBD_FONT:-DejaVu Sans 18}"
AUTO_YES=0

log_i() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
log_ok() { printf '\033[1;32m[OK]\033[0m   %s\n' "$*"; }
log_w() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }

confirm() {
  local prompt="$1"
  [[ "$AUTO_YES" -eq 1 ]] && return 0
  local ans
  read -rp "$prompt [s/N]: " ans
  [[ "$ans" =~ ^[sS]$ ]]
}

record_file() {
  local path="$1"
  mkdir -p "$STATE_DIR"
  touch "$FILES_MANIFEST"
  grep -qxF "$path" "$FILES_MANIFEST" || echo "$path" >> "$FILES_MANIFEST"
}

record_pkg() {
  local pkg="$1"
  mkdir -p "$STATE_DIR"
  touch "$PKGS_MANIFEST"
  grep -qxF "$pkg" "$PKGS_MANIFEST" || echo "$pkg" >> "$PKGS_MANIFEST"
}

install_missing_pkgs() {
  local missing=()
  for p in "$@"; do
    if ! pacman -Qq "$p" >/dev/null 2>&1; then
      missing+=("$p")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    log_i "Installazione pacchetti mancanti: ${missing[*]}"
    sudo pacman -S --needed --noconfirm "${missing[@]}"
    for p in "${missing[@]}"; do
      record_pkg "$p"
    done
  fi
}

setup_env() {
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  export LIBSEAT_BACKEND=seatd
  export WLR_LIBINPUT_NO_DEVICES=1
  export WLR_NO_HARDWARE_CURSORS=1
  export MOZ_ENABLE_WAYLAND=1
  export QT_QPA_PLATFORM="wayland;xcb"
  export GDK_BACKEND="wayland,x11"
  if [[ -f /usr/local/lib/armtix/gpu-env ]]; then
    # shellcheck source=/dev/null
    . /usr/local/lib/armtix/gpu-env
  fi
}

cmd_install() {
  mkdir -p "$STATE_DIR" "$BACKUP_DIR" "$HOME/.config/sway" "$HOME/.config/waybar"
  touch "$FILES_MANIFEST" "$PKGS_MANIFEST"

  log_i "Verifica pacchetti base UI touch (sway, swaybg, waybar, foot, wofi, ttf-dejavu)..."
  install_missing_pkgs sway swaybg waybar foot wofi ttf-dejavu

  for f in "$SWAY_TOUCH_CFG" "$WAYBAR_CFG" "$WAYBAR_CSS"; do
    if [[ -f "$f" ]] && ! grep -qxF "$f" "$FILES_MANIFEST"; then
      cp -a "$f" "$BACKUP_DIR/$(basename "$f").bak"
    fi
  done

  log_i "Creazione configurazione Sway touch ($SWAY_TOUCH_CFG, scale=${TOUCH_SCALE})..."
  cat << EOF > "$SWAY_TOUCH_CFG"
include ${HOME}/.config/sway/output.conf

set \$mod Mod4
set \$term foot
set \$menu wofi --show drun

output DSI-1 enable
output DSI-1 scale ${TOUCH_SCALE}
output DSI-1 bg #1b202b solid_color

workspace_layout default
default_orientation vertical

font pango:DejaVu Sans 11
default_border normal 2
default_floating_border normal 2
gaps inner 4

input type:touch {
    events enabled
    map_to_output DSI-1
}

exec waybar -c ${WAYBAR_CFG} -s ${WAYBAR_CSS}

bindsym \$mod+Return exec \$term
bindsym \$mod+d exec \$menu
bindsym \$mod+Shift+q kill
bindsym \$mod+Shift+e exec swaymsg exit
EOF
  record_file "$SWAY_TOUCH_CFG"

  log_i "Creazione Waybar touch ($WAYBAR_CFG)..."
  cat << EOF > "$WAYBAR_CFG"
{
    "layer": "top",
    "position": "top",
    "height": 42,
    "modules-left": ["custom/apps", "custom/kbd", "custom/term", "custom/swap", "custom/layout", "custom/float", "custom/rotate", "custom/close"],
    "modules-right": ["battery", "clock"],

    "custom/apps": {
        "format": " Apps ",
        "on-click": "pkill -x wofi || wofi --show drun",
        "tooltip": false
    },
    "custom/kbd": {
        "format": " Kbd ",
        "on-click": "sh -c 'if pgrep -x wvkbd-mobintl >/dev/null; then pkill -x wvkbd-mobintl; else wvkbd-mobintl -H ${KBD_HEIGHT_PORTRAIT} -L ${KBD_HEIGHT_LANDSCAPE} --fn \"${KBD_FONT}\" & fi'",
        "tooltip": false
    },
    "custom/term": {
        "format": " >_ ",
        "on-click": "foot &",
        "tooltip": false
    },
    "custom/swap": {
        "format": " ⇅ ",
        "on-click": "sh -c 'swaymsg move down | grep -q \"true\" || swaymsg move up'",
        "tooltip": false
    },
    "custom/layout": {
        "format": " ⊞ ",
        "on-click": "swaymsg layout toggle splitv tabbed splith",
        "tooltip": false
    },
    "custom/float": {
        "format": " ❐ ",
        "on-click": "swaymsg floating toggle",
        "tooltip": false
    },
    "custom/rotate": {
        "format": " ↻ ",
        "on-click": "sh -c 'if swaymsg -t get_outputs | grep -q \"\\\"transform\\\": \\\"normal\\\"\"; then swaymsg output DSI-1 transform 90; else swaymsg output DSI-1 transform normal; fi'",
        "tooltip": false
    },
    "custom/close": {
        "format": " ✕ ",
        "on-click": "swaymsg kill",
        "tooltip": false
    },
    "battery": {
        "format": "{capacity}%",
        "interval": 30
    },
    "clock": {
        "format": "{:%H:%M}"
    }
}
EOF
  record_file "$WAYBAR_CFG"

  cat << 'EOF' > "$WAYBAR_CSS"
* {
    font-family: "DejaVu Sans", sans-serif;
    font-size: 13px;
    border: none;
    border-radius: 6px;
}
window#waybar {
    background-color: #161821;
    color: #e6e8f0;
}
#custom-apps, #custom-kbd, #custom-term, #custom-swap, #custom-layout, #custom-float, #custom-rotate, #custom-close {
    background-color: #2b3042;
    color: #ffffff;
    margin: 4px 2px;
    padding: 4px 6px;
}
#custom-close {
    background-color: #7c2d3b;
}
#battery, #clock {
    margin: 4px 4px;
    padding: 4px 4px;
}
EOF
  record_file "$WAYBAR_CSS"

  if [[ -x "$KBD_BIN" ]]; then
    log_ok "Tastiera virtuale già presente: $KBD_BIN"
  elif confirm "Vuoi compilare e installare anche la tastiera su schermo (wvkbd-mobintl)?"; then
    log_i "Installazione dipendenze temporanee per wvkbd-mobintl..."
    install_missing_pkgs git base-devel pkgconf wayland wayland-protocols pango cairo libxkbcommon
    local tmp_kbd="/tmp/wvkbd-build-$$"
    rm -rf "$tmp_kbd"
    git clone --depth 1 https://github.com/jjsullivan5196/wvkbd.git "$tmp_kbd"
    make -C "$tmp_kbd" -j"$(nproc)" wvkbd-mobintl
    sudo install -m 755 "$tmp_kbd/wvkbd-mobintl" "$KBD_BIN"
    rm -rf "$tmp_kbd"
    record_file "$KBD_BIN"
    log_ok "Tastiera touch installata in $KBD_BIN"
  else
    log_i "Tastiera virtuale saltata (potrai installarla dopo rilanciando: s8-touch-ui install)."
  fi

  echo ""
  log_ok "UI touch installata!"
  echo "  - Avvio UI touch:         s8-touch-ui"
  echo "  - Disinstallazione/clean: s8-touch-ui uninstall"
}

cmd_start() {
  if [[ ! -f "$SWAY_TOUCH_CFG" ]]; then
    log_w "UI touch non ancora configurata. Eseguo prima 'install'..."
    cmd_install
  fi

  setup_env

  if [[ ! -S /run/seatd.sock ]]; then
    log_w "/run/seatd.sock assente. Provo ad avviare seatd via sudo..."
    if [[ -x /etc/local.d/seatd.start ]]; then
      sudo /etc/local.d/seatd.start
      sleep 1
    else
      echo "❌ seatd non attivo. Verifica /etc/local.d/seatd.start."
      exit 1
    fi
  fi

  local existing_sock
  existing_sock=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2>/dev/null | head -n1 || true)
  if [[ -n "$existing_sock" ]]; then
    export SWAYSOCK="$existing_sock"
    log_i "Sway già in esecuzione: commuto su schermo DSI-1 (scale ${TOUCH_SCALE})..."
    swaymsg output DSI-1 enable >/dev/null 2>&1 || true
    swaymsg output DSI-1 scale "${TOUCH_SCALE}" >/dev/null 2>&1 || true
    for h in $(swaymsg -t get_outputs 2>/dev/null | grep -oE 'HEADLESS-[0-9]+' || true); do
      swaymsg output "$h" disable >/dev/null 2>&1 || true
    done
    log_ok "Schermo telefono riattivato in modalità touch."
    exit 0
  fi

  log_i "Avvio interfaccia touch Sway su Galaxy S8..."
  exec armtix-sway -c "$SWAY_TOUCH_CFG"
}

cmd_stop() {
  setup_env
  log_i "Arresto componenti UI touch..."
  pkill -x wvkbd-mobintl 2>/dev/null || true
  pkill -f "waybar -c $WAYBAR_CFG" 2>/dev/null || true

  local existing_sock
  existing_sock=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.*.sock 2>/dev/null | head -n1 || true)
  if [[ -n "$existing_sock" ]] && pgrep -af "config\.touch" >/dev/null 2>&1; then
    SWAYSOCK="$existing_sock" swaymsg exit >/dev/null 2>&1 || true
    sleep 1
  fi
  log_ok "UI touch arrestata."
}

cmd_status() {
  echo "=== Stato S8 Touch UI ==="
  echo "Config Sway touch:   $([[ -f "$SWAY_TOUCH_CFG" ]] && echo 'presente' || echo 'assente')"
  echo "Config Waybar touch: $([[ -f "$WAYBAR_CFG" ]] && echo 'presente' || echo 'assente')"
  echo "Tastiera wvkbd:      $([[ -x "$KBD_BIN" ]] && echo 'presente' || echo 'assente')"
  echo "seatd socket:        $([[ -S /run/seatd.sock ]] && echo 'attivo' || echo 'non attivo')"
  echo "Sway attivo:         $(pgrep -x sway >/dev/null 2>&1 && echo 'sì' || echo 'no')"
  echo "wvkbd attiva:        $(pgrep -x wvkbd-mobintl >/dev/null 2>&1 && echo 'sì' || echo 'no')"
  if [[ -f "$PKGS_MANIFEST" ]] && [[ -s "$PKGS_MANIFEST" ]]; then
    echo "Pacchetti aggiunti dallo script: $(tr '\n' ' ' < "$PKGS_MANIFEST")"
  else
    echo "Pacchetti aggiunti dallo script: nessuno"
  fi
}

cmd_uninstall() {
  echo "⚠️  Verranno rimossi tutti i file e le configurazioni della UI touch,"
  echo "   ripristinando eventuali backup e tornando alla situazione precedente."
  confirm "Vuoi procedere con disinstallazione e cleanup completo?" || { echo "Annullato."; exit 0; }

  cmd_stop

  if [[ -f "$FILES_MANIFEST" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if [[ "$f" == /usr/local/* ]]; then
        sudo rm -f "$f"
      else
        rm -f "$f"
      fi
    done < "$FILES_MANIFEST"
  fi

  rm -f "$SWAY_TOUCH_CFG" "$WAYBAR_CFG" "$WAYBAR_CSS"

  if [[ -d "$BACKUP_DIR" ]]; then
    for bak in "$BACKUP_DIR"/*.bak; do
      [[ -f "$bak" ]] || continue
      local base
      base=$(basename "$bak" .bak)
      case "$base" in
        config.touch) mv -f "$bak" "$SWAY_TOUCH_CFG" ;;
        touch-config.jsonc) mv -f "$bak" "$WAYBAR_CFG" ;;
        touch-style.css) mv -f "$bak" "$WAYBAR_CSS" ;;
      esac
    done
  fi

  if [[ -f "$PKGS_MANIFEST" ]] && [[ -s "$PKGS_MANIFEST" ]]; then
    mapfile -t added_pkgs < "$PKGS_MANIFEST"
    if (( ${#added_pkgs[@]} > 0 )); then
      echo "Pacchetti installati da questo script: ${added_pkgs[*]}"
      if confirm "Vuoi disinstallare anche questi pacchetti con pacman -Rns?"; then
        sudo pacman -Rns --noconfirm "${added_pkgs[@]}" || true
      fi
    fi
  fi

  rm -rf "$STATE_DIR"
  rmdir "$HOME/.config/waybar" 2>/dev/null || true

  log_ok "Cleanup completato! L'S8 è tornato esattamente allo stato precedente."
  echo "ℹ️  Comando di sistema rimasto in /usr/local/bin/s8-touch-ui (per rimuoverlo: sudo rm -f /usr/local/bin/s8-touch-ui)."
}

usage() {
  cat << 'EOU'
Uso: s8-touch-ui [comando] [opzioni]

Comandi:
  (nessuno) | start [--scale N] Avvia UI touch (installa alla prima esecuzione)
  install [--scale N] [--yes]   Configura UI touch e compila wvkbd se richiesto
  stop                          Arresta Sway touch, Waybar touch e tastiera
  status                        Mostra stato componenti e pacchetti tracciati
  uninstall | cleanup [--yes]   Rimuove tutto e ripristina lo stato precedente

Opzioni:
  --scale <valore>              Fattore di scala display DSI-1 (default: 3)
  --yes, -y                     Conferma automatica alle domande
  --help, -h                    Mostra questo aiuto
EOU
}

CMD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scale) TOUCH_SCALE="${2:-3}"; shift 2 ;;
    --yes|-y) AUTO_YES=1; shift ;;
    --help|-h) usage; exit 0 ;;
    -*) echo "Opzione sconosciuta: $1" >&2; usage; exit 1 ;;
    *)
      if [[ -z "$CMD" ]]; then
        CMD="$1"
      else
        echo "Argomento inatteso: $1" >&2; usage; exit 1
      fi
      shift
      ;;
  esac
done

CMD="${CMD:-start}"

case "$CMD" in
  install|setup) cmd_install ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  uninstall|cleanup) cmd_uninstall ;;
  help) usage ;;
  *) echo "Comando non valido: $CMD" >&2; usage; exit 1 ;;
esac
EOT
  chmod 755 /usr/local/bin/s8-touch-ui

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