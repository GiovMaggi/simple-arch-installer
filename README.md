# Simple Arch Installer

A guided, feature-rich Arch Linux installer written in plain bash (no archinstall).
Run it from the official Arch ISO:

```sh
curl -LO https://raw.githubusercontent.com/GiovMaggi/simple-arch-installer/main/install.sh
bash install.sh            # guided install
bash install.sh --dry-run  # ask everything, show the plan, touch nothing
bash install.sh --config my.conf [--unattended]
```

Every question can be preset in a config file as `KEY=value` (see `CONFIG_VARS` at the top of
`install.sh`); option 3 on the summary screen saves your answers to one. Unattended runs also
need `USER_PASSWORD`, `ROOT_PASSWORD` (or `ROOT_SAME_PASSWORD=yes`), `LUKS_PASSWORD` if
encrypting, and `CONFIRM=yes`.

Highlights: UEFI + BIOS, erase or dual-boot (free space) mode, btrfs/ext4/xfs/f2fs, LUKS2,
snapper, zram/swapfile, GRUB or systemd-boot, kernel choice, desktops (KDE, GNOME, Xfce,
Cinnamon, MATE, LXQt, Hyprland, Sway), GPU auto-detect, SSH server with optional root login,
key import from GitHub, firewalld, fail2ban, AUR helper, portable USB installs.
