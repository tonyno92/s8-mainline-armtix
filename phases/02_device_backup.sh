#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths; load_config ""; load_meta

BACKUP_DIR="$WORKSPACE_DIR/backup"
mkdir -p "$BACKUP_DIR"

log_info "Collega il Galaxy S8 avviato in TWRP (Volume Su + Bixby + Power) via USB."
if [[ "${FORCE:-0}" -eq 0 && -s "$BACKUP_DIR/boot-stock.img" && -s "$BACKUP_DIR/efs-backup.img" && -s "$BACKUP_DIR/recovery-twrp.img" ]]; then
  log_ok "Backup già presenti in $BACKUP_DIR."
else
  run_in_box "
    set -euo pipefail
    adb wait-for-recovery
    BYNAME=\$(adb shell 'dirname \"\$(find /dev/block -name BOOT 2>/dev/null | head -n1)\"' | tr -d '\r')
    [ -n \"\$BYNAME\" ] || { echo 'Partizioni by-name non trovate!'; exit 1; }
    adb shell \"dd if=\$BYNAME/BOOT of=/tmp/boot-stock.img && dd if=\$BYNAME/EFS of=/tmp/efs-backup.img && dd if=\$BYNAME/RECOVERY of=/tmp/recovery-twrp.img\"
    adb pull /tmp/boot-stock.img '$BACKUP_DIR/boot-stock.img'
    adb pull /tmp/efs-backup.img '$BACKUP_DIR/efs-backup.img'
    adb pull /tmp/recovery-twrp.img '$BACKUP_DIR/recovery-twrp.img'
    adb shell 'rm -f /tmp/boot-stock.img /tmp/efs-backup.img /tmp/recovery-twrp.img'
  "
fi

log_info "Ispezione sola lettura di HwPartInform e sorgente firmware..."
PROBE_OUT=$(run_in_box "
  set -euo pipefail
  adb wait-for-recovery
  adb shell '
    BYNAME=\$(dirname \"\$(find /dev/block -name BOOT 2>/dev/null | head -n1)\")
    mkdir -p /mnt_efs /mnt_v /mnt_s
    HWMOD=semco
    if mount -o ro \"\$BYNAME/EFS\" /mnt_efs 2>/dev/null; then
      grep -q \"\\\"WIFI\\\":\\\"murata\" /mnt_efs/FactoryApp/HwPartInform 2>/dev/null && HWMOD=murata
      umount /mnt_efs 2>/dev/null || true
    fi
    FWSRC=none
    if [ -e \"\$BYNAME/VENDOR\" ] && mount -o ro \"\$BYNAME/VENDOR\" /mnt_v 2>/dev/null; then
      [ -f /mnt_v/firmware/mfc_fw.bin ] && FWSRC=VENDOR:root
      umount /mnt_v 2>/dev/null || true
    fi
    if [ \"\$FWSRC\" = none ] && mount -o ro \"\$BYNAME/SYSTEM\" /mnt_s 2>/dev/null; then
      if [ -f /mnt_s/system/vendor/firmware/mfc_fw.bin ]; then FWSRC=SYSTEM:system/vendor
      elif [ -f /mnt_s/vendor/firmware/mfc_fw.bin ]; then FWSRC=SYSTEM:vendor
      fi
      umount /mnt_s 2>/dev/null || true
    fi
    echo \"PROBE_RESULT:\$HWMOD:\$FWSRC\"
  '
")

RESULT_LINE=$(printf '%s\n' "$PROBE_OUT" | grep 'PROBE_RESULT:' | tail -n1 | tr -d '\r')
HWMOD=$(printf '%s' "$RESULT_LINE" | cut -d: -f2)
FWSRC=$(printf '%s' "$RESULT_LINE" | cut -d: -f3-)
[[ -n "$HWMOD" && "$FWSRC" != "none" && -n "$FWSRC" ]] || die "Firmware Samsung non trovati su VENDOR né SYSTEM."

save_meta "WIFI_BT_MODULE" "$HWMOD"
save_meta "FW_SOURCE" "$FWSRC"
log_ok "Rilevato Wi-Fi/BT='$HWMOD', sorgente firmware='$FWSRC'."

for f in boot-stock.img efs-backup.img recovery-twrp.img; do
  [[ -s "$BACKUP_DIR/$f" ]] || die "Backup mancante: $BACKUP_DIR/$f"
done

mark_phase_done "02_device_backup" "hw=$HWMOD fw_src=$FWSRC"
