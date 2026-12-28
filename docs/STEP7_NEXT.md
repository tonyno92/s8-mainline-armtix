# Step 7 (Guida informativa post-bootstrap)

"Questa configurazione è ora automatizzata e opzionale nella Fase 6 (./bootstrap --only 6)"

Il processo `./bootstrap` si arresta intenzionalmente allo stato verificato di fine Step 6:
- Galaxy S8 avviato su kernel Linux Mainline (`aarch64`) da memoria interna (`USERDATA`);
- Accesso SSH operativo su rete USB (`172.16.42.1`);
- Accelerazione GPU Mali-G71 (`panfrost`), CPU DVFS e Wi-Fi (`wlan0`) verificati.

I comandi seguenti NON vengono eseguiti automaticamente dal bootstrap. Puoi eseguirli manualmente via SSH sull'S8 quando vuoi installare l'ambiente desktop Wayland/Mini-PC:

## 1. Aggiornamento e pacchetti desktop Sway + Panfrost + WayVNC

    pacman -Syu --noconfirm
    pacman -S --noconfirm \
      sudo nano htop git tmux curl wget usbutils \
      mesa mesa-utils seatd seatd-openrc \
      sway foot wofi waybar xorg-xwayland ttf-dejavu wayvnc

## 2. Abilitazione seatd e permessi utente armtix

    rc-service seatd start
    rc-update add seatd default
    usermod -aG wheel,video,render,input,audio,seat armtix
    echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
    chmod 440 /etc/sudoers.d/10-wheel

## 3. Persistenza Wi-Fi al riavvio (verificare prima /etc/conf.d/wpa_supplicant)

    cat /etc/conf.d/wpa_supplicant
    rc-update add wpa_supplicant default
