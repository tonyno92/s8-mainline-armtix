# Samsung Galaxy S8 (SM-G950F) — Linux Mainline + ARMtix Bootstrap

Repository autonomo e idempotente per compilare e installare **Linux Mainline (`exynos8895-mainline`) + ARMtix (Artix Linux ARM64 OpenRC)** sulla memoria interna (`USERDATA`) di un Galaxy S8 (`SM-G950F` / `dreamlte`), isolando la toolchain su PC dentro **Distrobox**.

Il bootstrap si arresta allo stato verificato di fine Step 6 e mostra la guida informativa per lo Step 7 (`docs/STEP7_NEXT.md`).

Per capire nel dettaglio come funzionano a basso livello SoC Exynos 8895, bootloader S-Boot, shim, partizioni e firmware Samsung, leggi [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Prerequisiti hardware (non automatizzabili)
1. Samsung Galaxy S8 Exynos `SM-G950F` / `SM-G950FD` (`dreamlte`).
2. Bootloader sbloccato e TWRP già installata.
3. Firmware Samsung presente su `VENDOR` oppure dentro `SYSTEM` (`/system/vendor`).
4. Macchina host Linux con `distrobox`, `podman` (o `docker`), `ssh`, `ip`, `git`, `curl`, `openssl`, `tar` e >= 15 GB liberi.

## Utilizzo rapido

    ./doctor
    cp config/local.conf.example config/local.conf && chmod 600 config/local.conf   # opzionale
    ./bootstrap

Opzioni principali:
- `./bootstrap --from <1..6>` / `--to <1..6>` / `--only <1..6>`
- `./bootstrap --force`
- `./bootstrap --config <file>`
- `./cleanup` (preserva i backup in `workspace/backup/`) | `./cleanup --all`
