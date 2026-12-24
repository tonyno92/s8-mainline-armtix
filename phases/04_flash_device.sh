#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths; load_config ""; load_meta

REPO_DIR="$WORKSPACE_DIR/exynos8895-mainline"
BOOT_IMG="$REPO_DIR/out/boot-mainline.img"
DVFS_FW="$REPO_DIR/out/firmware/exynos8895_acpm_dvfs.fw"
BUSYBOX_BIN="$WORKSPACE_DIR/busybox-unpack/bin/busybox.static"
ARMTIX_TAR="${ARMTIX_TAR:-$(ls -1 "$WORKSPACE_DIR"/armtix-dl/armtix-*.tar | tail -n1)}"

[[ -s "$BOOT_IMG" && -s "$ARMTIX_TAR" && -x "$BUSYBOX_BIN" ]] || die "Artefatti mancanti (esegui fase 03)."

log_warn "ATTENZIONE: Questa fase FORMATTA USERDATA sull'S8 e sostituisce BOOT."
log_info "I backup restano in: $WORKSPACE_DIR/backup/"
confirm_action "Confermi formattazione USERDATA e installazione ARMtix + Linux Mainline?" || die "Annullato."

prompt_secret_if_empty "TARGET_PASSWORD" "Password da impostare per root e armtix sull'S8"
PASS_HASH=$(openssl passwd -6 "$TARGET_PASSWORD")
export PASS_HASH

TEMP_SSH_PUB=""
if [[ "${DEPLOY_WORKSPACE_SSH_KEY:-1}" == "1" ]]; then
  if [[ ! -f "$WORKSPACE_DIR/ssh_id_ed25519" ]]; then
    ssh-keygen -t ed25519 -N "" -f "$WORKSPACE_DIR/ssh_id_ed25519" >/dev/null
    chmod 600 "$WORKSPACE_DIR/ssh_id_ed25519"
  fi
  TEMP_SSH_PUB=$(cat "$WORKSPACE_DIR/ssh_id_ed25519.pub")
fi
export TEMP_SSH_PUB

STAGE_R="$WORKSPACE_DIR/stage_rootfs"
rm -rf "$STAGE_R"
mkdir -p \
  "$STAGE_R/etc/udev/rules.d" "$STAGE_R/etc/init.d" "$STAGE_R/etc/profile.d" \
  "$STAGE_R/etc/pulse/daemon.conf.d" "$STAGE_R/etc/ssh/sshd_config.d" \
  "$STAGE_R/usr/local/lib/armtix" "$STAGE_R/usr/local/bin" "$STAGE_R/usr/share/applications"

for rule in 60-by-name.rules 70-dma-heap.rules 90-backlight.rules 90-flashlight.rules; do
  [[ -f "$REPO_DIR/rootfs/$rule" ]] && cp "$REPO_DIR/rootfs/$rule" "$STAGE_R/etc/udev/rules.d/"
done
install -m 755 "$REPO_DIR/rootfs/usbnet" "$STAGE_R/etc/init.d/usbnet"
install -m 755 "$REPO_DIR/rootfs/armtix-btaddr" "$STAGE_R/etc/init.d/armtix-btaddr"
install -m 755 "$REPO_DIR/rootfs/armtix-audio" "$STAGE_R/etc/init.d/armtix-audio"
install -m 644 "$REPO_DIR/rootfs/armtix-gpu-env" "$STAGE_R/usr/local/lib/armtix/gpu-env"
install -m 644 "$REPO_DIR/rootfs/armtix-session.sh" "$STAGE_R/etc/profile.d/armtix-session.sh"
for bin in armtix-battery armtix-brightness armtix-flashlight armtix-power-menu armtix-sway; do
  [[ -f "$REPO_DIR/rootfs/$bin" ]] && install -m 755 "$REPO_DIR/rootfs/$bin" "$STAGE_R/usr/local/bin/$bin"
done
[[ -f "$REPO_DIR/rootfs/armtix-flashlight.desktop" ]] && cp "$REPO_DIR/rootfs/armtix-flashlight.desktop" "$STAGE_R/usr/share/applications/"

printf 'exit-idle-time = -1\n' > "$STAGE_R/etc/pulse/daemon.conf.d/50-mainline.conf"
printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' > "$STAGE_R/etc/ssh/sshd_config.d/99-usb-ssh.conf"

tar -cf "$WORKSPACE_DIR/stage_rootfs.tar" -C "$STAGE_R" .
tar -cf "$WORKSPACE_DIR/modules.tar" -C "$REPO_DIR/out/modules/lib" modules
rm -rf "$STAGE_R"

BOOT_SHA=$(sha256sum "$BOOT_IMG" | awk '{print $1}')
BOOT_SZ=$(wc -c < "$BOOT_IMG")
HWMOD="${WIFI_BT_MODULE:-semco}"
FWSRC="${FW_SOURCE:-SYSTEM:system/vendor}"
FW_PART="${FWSRC%%:*}"
FW_SUB="${FWSRC#*:}"

run_in_box "
  set -euo pipefail
  adb wait-for-recovery
  adb push '$BUSYBOX_BIN' /tmp/busybox
  adb shell 'chmod 755 /tmp/busybox'

  adb shell '
    set -e
    BYNAME=\$(dirname \"\$(find /dev/block -name BOOT 2>/dev/null | head -n1)\")
    DATA=\$(readlink -f \"\$BYNAME/USERDATA\")
    for m in /sdcard /data/media /data /storage/emulated /armtix_root; do umount -l \"\$m\" 2>/dev/null || true; done
    grep -q \" /data \" /proc/mounts && { echo \"/data occupata\"; exit 1; }
    MKE2FS=\$(command -v mke2fs || echo /sbin/mke2fs)
    \"\$MKE2FS\" -F -t ext4 -U ${USERDATA_UUID} -L ${USERDATA_LABEL} \"\$DATA\"
    mkdir -p /armtix_root && mount -t ext4 \"\$DATA\" /armtix_root
  '

  adb push '$ARMTIX_TAR' /armtix_root/armtix-rootfs.tar
  adb shell '
    set -e
    sync && echo 3 > /proc/sys/vm/drop_caches || true
    /tmp/busybox tar -xpf /armtix_root/armtix-rootfs.tar -C /armtix_root
    rm -f /armtix_root/armtix-rootfs.tar
    [ -x /armtix_root/usr/bin/openrc-init ]
  '

  adb push '$WORKSPACE_DIR/modules.tar' /armtix_root/modules.tar
  adb push '$WORKSPACE_DIR/stage_rootfs.tar' /armtix_root/stage_rootfs.tar
  adb pull /armtix_root/etc/shadow '$WORKSPACE_DIR/shadow.orig'
  awk -F: -v OFS=: -v h=\"\$PASS_HASH\" '(\$1==\"root\" || \$1==\"armtix\") {\$2=h} {print}' '$WORKSPACE_DIR/shadow.orig' > '$WORKSPACE_DIR/shadow.new'
  adb push '$WORKSPACE_DIR/shadow.new' /armtix_root/etc/shadow
  rm -f '$WORKSPACE_DIR/shadow.orig' '$WORKSPACE_DIR/shadow.new'

  adb shell '
    set -e
    chmod 640 /armtix_root/etc/shadow
    mkdir -p /armtix_root/usr/lib /armtix_root/vendor /armtix_root/efs
    /tmp/busybox tar -xf /armtix_root/modules.tar -C /armtix_root/usr/lib/
    /tmp/busybox tar -xpf /armtix_root/stage_rootfs.tar -C /armtix_root/
    rm -f /armtix_root/modules.tar /armtix_root/stage_rootfs.tar
    ln -sf /etc/init.d/usbnet /armtix_root/etc/runlevels/default/usbnet
    ln -sf /etc/init.d/sshd /armtix_root/etc/runlevels/default/sshd
  '

  if [[ -n \"\$TEMP_SSH_PUB\" ]]; then
    printf '%s\n' \"\$TEMP_SSH_PUB\" | adb shell 'mkdir -p /armtix_root/root/.ssh && chmod 700 /armtix_root/root/.ssh && cat >> /armtix_root/root/.ssh/authorized_keys && chmod 600 /armtix_root/root/.ssh/authorized_keys'
  fi

  adb shell '
    set -e
    BYNAME=\$(dirname \"\$(find /dev/block -name BOOT 2>/dev/null | head -n1)\")
    mkdir -p /armtix_fwsrc && mount -o ro \"\$BYNAME/${FW_PART}\" /armtix_fwsrc
    if [ \"${FW_SUB}\" = \"root\" ]; then V=/armtix_fwsrc; else V=/armtix_fwsrc/${FW_SUB}; fi
    FW=/armtix_root/usr/lib/firmware
    mkdir -p \"\$FW/brcm\" \"\$FW/abox\"
    cp \"\$V/etc/wifi/bcmdhd_sta.bin_b0\" \"\$FW/brcm/brcmfmac4361-pcie.bin\"
    cp \"\$V/etc/wifi/nvram.txt_r02j_b0\" \"\$FW/brcm/brcmfmac4361-pcie.txt\"
    cp \"\$V/etc/wifi/bcmdhd_clm.blob\" \"\$FW/brcm/brcmfmac4361-pcie.clm_blob\"
    cp \"\$V/firmware/bcm4361B0_${HWMOD}.hcd\" \"\$FW/brcm/BCM4347B0.hcd\"
    cp \"\$V/firmware/mfc_fw.bin\" \"\$FW/s5p-mfc-v11.fw\"
    [ -f \"\$V/firmware/companion_fw_2l2_3h1.bin\" ] && cp \"\$V/firmware/companion_fw_2l2_3h1.bin\" \"\$FW/\"
    for f in calliope_sram.bin calliope_dram.bin calliope_iva.bin; do cp \"\$V/firmware/\$f\" \"\$FW/\$f\"; done
    for f in SoundBoosterParam.bin dsm.bin dsm_tune.bin APBargeIn_AUDIO_SLSI.bin APBiBF_AUDIO_SLSI.bin AP_AUDIO_SLSI.bin; do
      [ -f \"\$V/firmware/\$f\" ] && cp \"\$V/firmware/\$f\" \"\$FW/abox/\$f\"
    done
    umount /armtix_fwsrc
  '
  [[ -f '$DVFS_FW' ]] && adb push '$DVFS_FW' /armtix_root/usr/lib/firmware/exynos8895_acpm_dvfs.fw

  adb shell '
    set -e
    /tmp/busybox dd if=/dev/zero of=/armtix_root/swapfile bs=1M count=${SWAP_MB}
    chmod 600 /armtix_root/swapfile && /tmp/busybox mkswap /armtix_root/swapfile
    grep -q \"/swapfile\" /armtix_root/etc/fstab || echo \"/swapfile none swap sw 0 0\" >> /armtix_root/etc/fstab
    grep -q \"/efs\" /armtix_root/etc/fstab || echo \"/dev/block/by-name/EFS /efs ext4 ro,nofail 0 0\" >> /armtix_root/etc/fstab
    sync && umount /armtix_root
  '

  adb push '$BOOT_IMG' /tmp/boot-mainline.img
  adb shell '
    set -e
    BYNAME=\$(dirname \"\$(find /dev/block -name BOOT 2>/dev/null | head -n1)\")
    BOOT=\$(readlink -f \"\$BYNAME/BOOT\")
    /tmp/busybox dd if=/tmp/boot-mainline.img of=\"\$BOOT\" bs=1M
    sync && rm -f /tmp/boot-mainline.img /tmp/busybox
    BSUM=\$(head -c ${BOOT_SZ} \"\$BOOT\" | sha256sum | cut -d\" \" -f1)
    [ \"\$BSUM\" = \"${BOOT_SHA}\" ] || { echo \"SHA-256 BOOT errato!\"; exit 1; }
    echo \"✅ BOOT verificato: \$BSUM\"
  '
"

rm -f "$WORKSPACE_DIR/modules.tar" "$WORKSPACE_DIR/stage_rootfs.tar"
mark_phase_done "04_flash_device" "boot_sha=$BOOT_SHA"
