#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths; load_config ""; load_meta

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
[[ -f "$WORKSPACE_DIR/ssh_id_ed25519" ]] && SSH_OPTS+=(-i "$WORKSPACE_DIR/ssh_id_ed25519")

if run_in_box "adb get-state 2>/dev/null | grep -q recovery"; then
  log_info "Il telefono è in TWRP. Riavvio in Linux Mainline..."
  run_in_box "adb reboot"
  log_info "Attendo 25 secondi per avvio OpenRC e usbnet..."
  sleep 25
fi

if ! ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@${TARGET_USB_IP}" "true" 2>/dev/null; then
  USB_IF="${HOST_USB_IFACE:-}"
  [[ -z "$USB_IF" ]] && USB_IF=$(ip -o link show | awk -F': ' '{print $2}' | grep -E '^(usb|enp.*u|enx)' | head -n1 || true)
  if [[ -n "$USB_IF" ]]; then
    if ! ip -4 addr show dev "$USB_IF" | grep -q "${HOST_USB_IP%/*}"; then
      log_info "Rilevata interfaccia USB RNDIS '$USB_IF'. Comando: sudo ip addr add $HOST_USB_IP dev $USB_IF && sudo ip link set $USB_IF up"
      if confirm_action "Applicare temporaneamente $HOST_USB_IP su $USB_IF con sudo?"; then
        sudo ip addr add "$HOST_USB_IP" dev "$USB_IF" 2>/dev/null || true
        sudo ip link set "$USB_IF" up
      fi
    fi
  else
    log_warn "Nessuna interfaccia USB RNDIS rilevata automaticamente. Configura $HOST_USB_IP manualmente."
  fi
fi

log_info "Verifica SSH e stato hardware su root@${TARGET_USB_IP}..."
ssh "${SSH_OPTS[@]}" "root@${TARGET_USB_IP}" '
  set -e
  echo "Kernel: $(uname -a)"
  df -h /
  free -h
  echo "GPU driver: $(basename "$(readlink /sys/class/drm/renderD128/device/driver)")"
  echo "CPU max freq (kHz): $(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_max_freq | tr "\n" " ")"
  ip -br link show dev wlan0
' | tee -a "$LOG_FILE"

DO_WIFI=0
if [[ -n "${WIFI_SSID:-}" ]]; then
  DO_WIFI=1
elif [[ "${NON_INTERACTIVE:-0}" -eq 0 ]] && confirm_action "Vuoi collegare e verificare anche il Wi-Fi (wlan0) adesso?"; then
  read -rp "SSID Wi-Fi: " WIFI_SSID
  prompt_secret_if_empty "WIFI_PSK" "Password Wi-Fi"
  DO_WIFI=1
fi

if [[ "$DO_WIFI" -eq 1 ]]; then
  log_info "Configurazione e test Wi-Fi per SSID '$WIFI_SSID'..."
  { printf '%s\n' "$WIFI_SSID"; printf '%s\n' "$WIFI_PSK"; } | ssh "${SSH_OPTS[@]}" "root@${TARGET_USB_IP}" '
    IFS= read -r S_SSID
    IFS= read -r S_PSK
    wpa_passphrase "$S_SSID" "$S_PSK" > /etc/wpa_supplicant/wpa_supplicant.conf
    chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
    killall wpa_supplicant 2>/dev/null || true
    wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/wpa_supplicant.conf >/dev/null 2>&1
    sleep 6
    dhcpcd -4 -t 15 wlan0 >/dev/null 2>&1 || true
    ip -4 addr show dev wlan0
    ping -c 2 artixlinux.org
  '
fi

#echo ""
#echo "=================================================================="
#echo "  RIEPILOGO INFORMATIVO STEP 7 (NON ESEGUITO AUTOMATICAMENTE)"
#echo "=================================================================="
#cat "$REPO_ROOT/docs/STEP7_NEXT.md"

mark_phase_done "05_first_boot_verify" "verified"
