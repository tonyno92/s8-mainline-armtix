# Architettura tecnica: Linux Mainline su Samsung Galaxy S8 (Exynos 8895)

Questa guida spiega nel dettaglio cosa accade a basso livello durante l'installazione di un sistema Linux standard (**ARMtix / Artix Linux ARM64**) con kernel **Linux Mainline (`exynos8895-mainline`)** sulla memoria interna di un **Samsung Galaxy S8 (`SM-G950F`)**, senza usare Android né memorie esterne.

---

## 1. Perché uno smartphone Android non è come un PC x86

Su un PC tradizionale (x86_64), tra l'hardware e il sistema operativo esiste un firmware standardizzato (**BIOS/UEFI**):
- UEFI espone tabelle **ACPI** e bus auto-descrittivi (**PCIe**, SATA/NVMe, USB).
- Un singolo kernel Linux generico può avviarsi su quasi qualunque PC perché interroga UEFI/ACPI per scoprire quanta RAM c'è, quali dischi esistono e su quali indirizzi rispondono le periferiche.

Su uno smartphone ARM Android come il Galaxy S8, tutto questo **non esiste**:
1. **Nessun UEFI/BIOS standard:** il bootloader è proprietario (**S-Boot** di Samsung), chiuso e pensato esclusivamente per avviare un'immagine di boot in formato Android.
2. **Nessun ACPI / hardware non auto-descrittivo:** la maggior parte dei componenti interni al SoC (**System-on-Chip**, in questo caso **Samsung Exynos 8895**) è saldata su bus interni non enumerabili dinamicamente. Per sapere a quali indirizzi di memoria, clock, interrupt e pin GPIO rispondono schermo, touchscreen, controller UFS, audio o porta USB-C, il kernel Linux ha bisogno di una mappa binaria compilata appositamente per quella scheda madre: il **Device Tree Blob (`.dtb`)**.
3. **Memoria flash UFS partizionata staticamente:** invece di un SSD con tabella EFI modificabile liberamente, lo smartphone usa un chip **UFS (Universal Flash Storage)** con decine di partizioni dedicate (bootloader secondari, modem radio, parametri di fabbrica, kernel, recovery, sistema Android, dati utente).
4. **Microcontrollori interni privi di firmware permanente:** Wi-Fi, Bluetooth, DSP audio, decodificatore video e gestione frequenze CPU non hanno il proprio software salvato in una ROM interna permanente; all'accensione la loro RAM è vuota e il kernel Linux deve caricarci sopra i rispettivi **firmware binari** (spesso proprietari del produttore).

---

## 2. Il SoC Exynos 8895 e le varianti del Galaxy S8

Il Galaxy S8 è stato commercializzato in due famiglie hardware completamente diverse sotto la stessa scocca:
- **Modelli Europei/Globali (`SM-G950F`, `SM-G950FD`, nome in codice `dreamlte`):** montano il SoC **Samsung Exynos 8895** (CPU octa-core ARM64: 4 core Exynos M2 fino a ~2,31 GHz + 4 core Cortex-A53 fino a ~1,69 GHz, GPU **ARM Mali-G71 MP20**). Il bootloader è sbloccabile e la community ha sviluppato il porting del kernel **Linux Mainline**.
- **Modelli USA/Cina (`SM-G950U`, `SM-G9500`, ecc.):** montano Qualcomm Snapdragon 835 con bootloader bloccato/firmato: questo progetto **non** è compatibile con essi.

Anche all'interno dello stesso `SM-G950F` possono esistere piccole differenze di componentistica (ad esempio il modulo Wi-Fi/Bluetooth Broadcom `BCM4361` prodotto da **Semco** oppure da **Murata**). Per questo la fase di analisi legge la partizione di fabbrica `EFS` prima di copiare i firmware.

---

## 3. Mappa delle partizioni UFS sull'S8 e il caso Non-Treble

Nella TWRP dell'S8 i link simbolici alle partizioni si trovano tipicamente in `/dev/block/platform/11120000.ufs/by-name/`. Le partizioni rilevanti per il nostro progetto sono:

- **`BOOT` (`/dev/block/sda7`):** contiene il kernel e l'avvio iniziale. È la partizione che sostituiamo con la nostra `boot-mainline.img`.
- **`RECOVERY` (`/dev/block/sda8`):** contiene la **TWRP**. Non la tocchiamo: resta sempre il nostro ambiente di emergenza e manutenzione.
- **`EFS` (`/dev/block/sda3`):** partizione critica di fabbrica contenente IMEI, numero seriale, calibrazioni radio, indirizzo MAC Bluetooth (`/efs/bluetooth/bt_addr`) e il file `HwPartInform` (usato per identificare se il chip Wi-Fi/BT è `semco` o `murata`). **Non va mai formattata né modificata:** va salvata su PC e montata su Linux solo in lettura (`ro`).
- **`SYSTEM` (`/dev/block/sda17`) e `VENDOR` (`/dev/block/sda18`):**
  Su Android moderno (da **Project Treble**, Android 8/9+ nativo), tutti i driver/firmware del produttore stanno nella partizione `VENDOR`. Il Galaxy S8 però nacque con Android 7 Nougat (pre-Treble): su molti `SM-G950F` (anche aggiornati ad Android 9), la partizione `VENDOR` esiste ma è **vuota**, mentre tutti i firmware originali risiedono ancora dentro `SYSTEM` nella cartella **`/system/vendor/`**.
  Ecco perché `02_device_backup.sh` ispeziona dinamicamente sia `VENDOR` che `SYSTEM/system/vendor`, e perché **non bisogna formattare `SYSTEM`** prima di aver estratto i firmware.
- **`USERDATA` (`/dev/block/sda26`, ~51 GB utilizzabili):** è la memoria interna dati di Android (originariamente cifrata). È qui che formattiamo un filesystem **`ext4`** pulito (label `armtix`) per installarvi l'intero sistema operativo Linux nativo, senza usare schede SD o SSD esterne.

---

## 4. Il Bootloader `S-Boot` e il trucco dello `shim`

Non possiamo scrivere un kernel Linux ARM64 standard direttamente nella partizione `BOOT` perché il bootloader proprietario **S-Boot** di Samsung impone tre vincoli rigidi:

1. **Formato Android `boot.img` + intestazione `DTBH`:** `S-Boot` controlla che nella partizione `BOOT` sia presente l'intestazione Android classica (`mkbootimg`) con in coda una tabella binaria proprietaria Samsung chiamata **`DTBH`** (*Device Tree Blob Header*). Se manca, rifiuta di avviare.
2. **Indirizzo di caricamento in RAM non standard:** `S-Boot` copia l'immagine del kernel in memoria fisica all'indirizzo `0x10008000` (scelta legacy dei vecchi kernel Android 4.4). Il protocollo di avvio dei kernel **Linux ARM64 moderni** richiede invece che l'immagine sia allineata a **2 MiB**.
3. **Selezione modello tramite `bootargs`:** `S-Boot` passa al kernel una stringa di argomenti (`bootargs`) contenente il codice del telefono (`G950` per S8, `G955` per S8+, `N950` per Note 8).

### Come `exynos8895-mainline` risolve tutto senza toccare `S-Boot`
1. Con `extract-dtbh.py`, estraiamo dal vecchio `boot-stock.img` la tabella `DTBH` (`dt-4.4.img`) e la alleghiamo alla nuova immagine **solo come guscio formale** per soddisfare i controlli iniziali di `S-Boot`.
2. Compiliamo un piccolo programma bare-metal in Assembly e C chiamato **`shim`** (`shim.S`, `boot.c`, `lz4.c`), dentro il quale vengono incorporati:
   - tutti e 3 i Device Tree mainline (`exynos8895-dreamlte.dtb` per S8, `dream2lte.dtb` per S8+, `greatlte.dtb` per Note 8),
   - il vero **kernel Linux Mainline** (`Image`, compilato con `initramfs` integrato).
3. All'accensione, `S-Boot` carica `boot-mainline.img` e salta dentro lo `shim` credendolo un vecchio kernel Android.
4. Lo `shim` legge `G950` dai `bootargs`, seleziona `exynos8895-dreamlte.dtb`, sposta/allinea il kernel Linux in RAM secondo le specifiche ARM64 e cede il controllo a **Linux Mainline**.
5. Compilando lo `shim` con **`DEV_RECOVERY=1`**, se il kernel va in crash nelle prime fasi di avvio, il sistema non resta bloccato in bootloop ma riavvia automaticamente in **TWRP** (dove i log restano leggibili in `pstore`).

---

## 5. La catena completa di avvio (dal tasto Power al prompt Linux)

    [1] Tasto Power -> ROM interna -> BL1/BL2 -> S-Boot (bootloader Samsung)
            |
            v
    [2] Partizione BOOT (boot-mainline.img)
        - Header Android + DTBH fittizia (per superare i controlli di S-Boot)
        - shim (seleziona DTB "G950" -> exynos8895-dreamlte.dtb, allinea RAM)
            |
            v
    [3] Kernel Linux Mainline 7.x (aarch64) + initramfs integrato in RAM
        - L'initramfs contiene busybox.static (aarch64) + piccoli helper (rbt, devmem, chgmode)
        - Inizializza il controller UFS (/dev/sda*)
        - Cerca la partizione GPT chiamata USERDATA (/dev/sda26)
        - Monta USERDATA ed esegue switch_root verso /sbin/init
            |
            v
    [4] Userspace: ARMtix (Artix Linux ARM64 con OpenRC) su USERDATA
        - /sbin/init -> /usr/bin/openrc-init (PID 1)
        - Avvia udev, mount fstab (swapfile + /efs in sola lettura), usbnet (172.16.42.1), sshd

---

## 6. Perché Kernel e Sistema Operativo sono separati (e come si incastrano)

In Linux **kernel** e **distribuzione (userspace)** sono per architettura indipendenti e comunicano attraverso l'ABI delle chiamate di sistema e i filesystem virtuali (`/dev`, `/sys`, `/proc`):
- **`exynos8895-mainline`** fornisce il lato hardware: kernel Linux 7.x, patch Exynos 8895, `shim`, `.dtb` e moduli `.ko`.
- **`armtix-openrc-*.tar`** è un userspace ARM64 generico di Artix Linux (`glibc`, `OpenRC`, `pacman`, `sshd`, `wpa_supplicant`), privo dei driver specifici del Galaxy S8.

Per incastrare i due mondi nella fase `04_flash_device.sh`, installiamo dentro il rootfs di ARMtix tre gruppi di file:

1. **Moduli del kernel (`/usr/lib/modules/<versione>/`) + `modules.dep`:**
   Compilati insieme al nostro kernel (altrimenti il controllo `vermagic` impedirebbe il caricamento di Wi-Fi, Bluetooth, bridge, ecc.). L'indice `modules.dep` viene generato con `depmod` nel container prima della copia.

2. **Regole `udev` e script di adattamento (`rootfs/`):**
   - `60-by-name.rules`: crea i link simbolici `/dev/block/by-name/*` così `/etc/fstab` e gli script trovano sempre `EFS`, `BOOT`, `USERDATA`.
   - `usbnet`: servizio OpenRC che configura il gadget USB `configfs` (RNDIS) esponendo al PC l'interfaccia di rete `usb0` con IP `172.16.42.1`.
   - `armtix-gpu-env` / `armtix-session.sh`: imposta le variabili d'ambiente per far usare alle applicazioni **Mesa / Panfrost** su `/dev/dri/renderD128`.
   - `50-mainline.conf` (PulseAudio): imposta `exit-idle-time = -1` per evitare che l'amplificatore audio dell'altoparlante si spenga e riaccenda generando fastidiosi *pop*.
   - `armtix-btaddr` e `armtix-audio`: helper OpenRC per leggere il MAC Bluetooth da `/efs/bluetooth/bt_addr` e configurare il routing audio CS47L93/ABOX.

3. **Firmware binari proprietari (`/usr/lib/firmware/`):**
   Estratti dal telefono originale (nessun blob proprietario viene distribuito nel repository Git):
   - **CPU DVFS (`exynos8895_acpm_dvfs.fw`):** su Exynos 8895 il plugin che gestisce lo scaling dinamico delle frequenze CPU (portando i core a 1,69 GHz / 2,31 GHz anziché lasciarli bloccati al ~50% iniziale del bootloader) era inglobato dentro al binario del vecchio kernel Android. Il tool `tools/twrp/kfw.c` scansiona `boot-stock.img` / `recovery-twrp.img` sul PC e lo estrae verificandone l'SHA-256 esatto.
   - **Wi-Fi (`brcm/brcmfmac4361-pcie.{bin,txt,clm_blob}`):** estratti da `/system/vendor/etc/wifi/` (`bcmdhd_sta.bin_b0`, `nvram.txt_r02j_b0`, `bcmdhd_clm.blob`).
   - **Bluetooth (`brcm/BCM4347B0.hcd`):** estratto da `bcm4361B0_semco.hcd` (o `_murata.hcd` in base a `HwPartInform`).
   - **Codec Video MFC (`s5p-mfc-v11.fw`):** estratto da `mfc_fw.bin`, abilita la decodifica hardware H.264/HEVC/VP8/VP9 via V4L2 (`/dev/video*`).
   - **DSP Audio (`calliope_*.bin` e `abox/*.bin`):** firmware per l'audio interno Samsung ABOX + MAX98506.

---

## 7. Perché si usa un container Distrobox e le trappole risolte sul campo

1. **Cross-compilazione isolata su PC:**
   Compilare il kernel ARM64 direttamente sul telefono sarebbe lentissimo. Sul PC x86_64 usiamo invece un **cross-compilatore (`aarch64-linux-gnu-gcc`)** isolato dentro un container **Distrobox** (`ubuntu:24.04` con `--home` privata in `workspace/box-home`). In questo modo la distribuzione host (es. Fedora) rimane completamente pulita e la build è replicabile ovunque.

2. **Perché `busybox.static` `aarch64` al posto di quello del PC o della TWRP:**
   - L'`initramfs` gira sul telefono prima di montare ARMtix: serve quindi un eseguibile `busybox` compilato staticamente per **ARM64** (preso dai pacchetti ufficiali Alpine `aarch64`), non quello x86_64 dell'host.
   - Inoltre, il vecchio comando `tar` integrato nella TWRP dell'S8 soffre di un grave memory leak durante l'estrazione di archivi `.tar` molto grandi con header estesi (supera i 3 GB di RAM finché il kernel 4.4 della TWRP non lo termina con *Out of Memory*). Per evitarlo:
     - decomprimiamo `.tar.xz -> .tar` sul PC (così il telefono non deve decomprimere `xz` in RAM),
     - inviamo sulla TWRP lo stesso `busybox.static` moderno di Alpine e usiamo `/tmp/busybox tar -xpf` dopo aver svuotato la cache di pagina (`/proc/sys/vm/drop_caches`).

3. **Accelerazione GPU (Panfrost) e stato uscita HDMI (DeX):**
   - Su Android i driver grafici proprietari Mali (`libGLES_mali.so`) usano l'ABI Android (`Bionic`, `gralloc`, `hwcomposer`) e non possono essere copiati su Linux desktop standard (`glibc`/Wayland).
   - Sul kernel Linux Mainline 7.x invece entra in gioco **`panfrost`**, il driver kernel open-source integrato con **Mesa**, che fornisce accelerazione 3D reale sulla Mali-G71 dell'S8 (`/dev/dri/renderD128`).
   - L'uscita video diretta **HDMI / DisplayPort Alt Mode via USB-C** (quella usata da Samsung DeX) non è invece ancora implementata su questo kernel mainline (il display funziona nativamente sul pannello interno `DSI-1`). In ambiente Wayland (`sway`), per usare il dispositivo come Mini-PC su uno schermo grande si utilizza un output virtuale `1920x1080` proiettato via rete con **`wayvnc`**.

---

## 8. Mappa del repository e responsabilità dei file

- **`doctor`**: verifica in sola lettura prerequisiti dell'host (`distrobox`, `podman`/`docker`, cross-tool di rete, spazio disco >= 15 GB), permessi di `config/local.conf`, raggiungibilità mirror e stato eventuale del device, terminando con exit code `0` (OK), `2` (avvisi) o `1` (errori bloccanti).
- **`bootstrap`**: orchestratore guidato idempotente con supporto a ripresa (`--from`, `--only`, `--force`), logging sanitizzato (`logs/`) e checkpoint (`state/*.done`).
- **`phases/01_host_container.sh`**: prepara `workspace/` e il container `s8-builder` isolato.
- **`phases/02_device_backup.sh`**: acquisisce i backup grezzi `BOOT`, `EFS`, `RECOVERY` e rileva `semco`/`murata` e percorso firmware (`VENDOR` vs `SYSTEM`).
- **`phases/03_build_artifacts.sh`**: scarica `busybox.static` (`aarch64`), compila kernel + `depmod`, `shim` + `boot-mainline.img`, estrae `exynos8895_acpm_dvfs.fw` e scarica/decomprime ARMtix.
- **`phases/04_flash_device.sh`**: previa conferma esplicita, formatta `USERDATA`, estrae ARMtix via `busybox.static`, installa moduli, `rootfs/`, firmware, swap + `fstab`, imposta le credenziali locali e flasha `BOOT` verificando l'SHA-256.
- **`phases/05_first_boot_verify.sh`**: riavvia il telefono, configura la rete USB RNDIS sull'host (`172.16.42.2/24` <-> `172.16.42.1`), verifica SSH, `panfrost`, CPU DVFS, `wlan0` e mostra la guida informativa allo **Step 7** (`docs/STEP7_NEXT.md`).
- **`cleanup`**: rimuove container e file di build preservando di default `workspace/backup/` (oppure tutto con `--all`).
