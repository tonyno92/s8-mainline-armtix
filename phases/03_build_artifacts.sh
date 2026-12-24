#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/lib/common.sh"
source "$REPO_ROOT/lib/state.sh"
init_paths; load_config ""; load_meta

BACKUP_DIR="$WORKSPACE_DIR/backup"
REPO_DIR="$WORKSPACE_DIR/exynos8895-mainline"
OUT_ARMTIX="$WORKSPACE_DIR/armtix-dl"
DVFS_SHA256="a272830513378dc2fc5bfa23a3d08dbff38fffdf47b5b6c3de572cd4d0eea7e2"

[[ -s "$BACKUP_DIR/boot-stock.img" ]] || die "Manca $BACKUP_DIR/boot-stock.img (esegui fase 02)."

log_info "Download e compilazione artefatti dentro '$DISTROBOX_NAME'..."
run_in_box "
  set -euo pipefail
  WORKSPACE='$WORKSPACE_DIR'
  REPO_DIR='$REPO_DIR'
  BACKUP_DIR='$BACKUP_DIR'
  OUT_ARMTIX='$OUT_ARMTIX'

  BUSYBOX_BIN=\"\$WORKSPACE/busybox-unpack/bin/busybox.static\"
  if [[ ! -x \"\$BUSYBOX_BIN\" ]] || ! file \"\$BUSYBOX_BIN\" | grep -q 'ARM aarch64'; then
    BUSYBOX_APK=\$(curl -fsSL '${ALPINE_AARCH64_MIRROR}/' | grep -oE 'busybox-static-[0-9][^\"]+\.apk' | head -n1)
    [[ -n \"\$BUSYBOX_APK\" ]] || { echo 'busybox-static non trovato'; exit 1; }
    curl -fsSL '${ALPINE_AARCH64_MIRROR}/'\"\$BUSYBOX_APK\" -o \"\$WORKSPACE/busybox-static.apk\"
    rm -rf \"\$WORKSPACE/busybox-unpack\" && mkdir -p \"\$WORKSPACE/busybox-unpack\"
    tar -xzf \"\$WORKSPACE/busybox-static.apk\" -C \"\$WORKSPACE/busybox-unpack\" 2>/dev/null || true
    file \"\$BUSYBOX_BIN\" | grep -q 'ARM aarch64'
    chmod +x \"\$BUSYBOX_BIN\"
  fi

  if [[ ! -d \"\$REPO_DIR/.git\" ]]; then
    git clone '$EXYNOS_REPO_URL' \"\$REPO_DIR\"
  else
    git -C \"\$REPO_DIR\" pull --ff-only || true
  fi
  cd \"\$REPO_DIR\"
  [[ -n '${EXYNOS_COMMIT}' ]] && git checkout '${EXYNOS_COMMIT}'
  mkdir -p backup out/firmware

  [[ -d linux ]] || tools/get-linux.sh
  BUSYBOX=\"\$BUSYBOX_BIN\" DEV='${KERNEL_DEV_MODE}' ./build.sh
  KVER=\$(basename \"\$(ls -d out/modules/lib/modules/* | head -n1)\")
  depmod -b out/modules \"\$KVER\"

  tools/extract-dtbh.py \"\$BACKUP_DIR/boot-stock.img\" backup/dt-4.4.img
  DEV_RECOVERY='${DEV_RECOVERY}' make -C shim
  tools/mkbootimg.py --kernel shim/shim.bin --dt backup/dt-4.4.img -o out/boot-mainline.img

  if [[ ! -f out/firmware/exynos8895_acpm_dvfs.fw ]]; then
    gcc -O2 -Wall tools/twrp/kfw.c -o \"\$WORKSPACE/kfw-host\"
    for img in \"\$BACKUP_DIR/boot-stock.img\" \"\$BACKUP_DIR/recovery-twrp.img\"; do
      [[ -f \"\$img\" ]] || continue
      \"\$WORKSPACE/kfw-host\" \"\$img\" exynos8895_acpm_dvfs.fw \"\$WORKSPACE/dvfs_try\" >/dev/null 2>&1 || true
      for f in \"\$WORKSPACE\"/dvfs_try.*; do
        [[ -f \"\$f\" ]] || continue
        if [[ \"\$(sha256sum \"\$f\" | awk '{print \$1}')\" == '$DVFS_SHA256' ]]; then
          mv \"\$f\" out/firmware/exynos8895_acpm_dvfs.fw
          break 2
        fi
      done
      rm -f \"\$WORKSPACE\"/dvfs_try.*
    done
    rm -f \"\$WORKSPACE\"/dvfs_try.*
  fi
  if [[ ! -f out/firmware/exynos8895_acpm_dvfs.fw && -f \"\$WORKSPACE/samsung-src/firmware/exynos8895_acpm_dvfs.fw.ihex\" ]]; then
    tools/get-firmware.sh \"\$WORKSPACE/samsung-src\"
  fi

  mkdir -p \"\$OUT_ARMTIX\"
  ARMTIX_FILE='${ARMTIX_IMAGE_FILE}'
  if [[ -z \"\$ARMTIX_FILE\" ]]; then
    ARMTIX_FILE=\$(curl -fsSL '${ARMTIX_IMAGES_URL}/' | grep -oE 'armtix[^\"]*openrc[^\"]*\.tar\.xz' | sort -u | tail -n1)
  fi
  [[ -n \"\$ARMTIX_FILE\" ]] || { echo 'Immagine ARMtix non trovata.'; exit 1; }
  [[ -f \"\$OUT_ARMTIX/\$ARMTIX_FILE\" ]] || curl -fL '${ARMTIX_IMAGES_URL}/'\"\$ARMTIX_FILE\" -o \"\$OUT_ARMTIX/\$ARMTIX_FILE\"
  ARMTIX_TAR=\"\$OUT_ARMTIX/\${ARMTIX_FILE%.xz}\"
  [[ -s \"\$ARMTIX_TAR\" ]] || xz -dk \"\$OUT_ARMTIX/\$ARMTIX_FILE\"
"

ARMTIX_TAR=$(ls -1 "$OUT_ARMTIX"/armtix-*.tar | tail -n1)
[[ -s "$REPO_DIR/out/boot-mainline.img" ]] || die "boot-mainline.img non generato."
[[ -s "$ARMTIX_TAR" ]] || die "Tarball ARMtix mancante."
save_meta "ARMTIX_TAR" "$ARMTIX_TAR"

mark_phase_done "03_build_artifacts" "boot=out/boot-mainline.img"
