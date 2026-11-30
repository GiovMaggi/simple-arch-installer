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

## Everything optional is optional

Only the base system, the kernel, `sudo`, `nano`, the bootloader and a network manager are
always installed. Everything else is a question, and the extras are a checklist you can switch
on or off (all default on, set any of them to `no` in a config file):

| Key | What it does |
|---|---|
| `MICROCODE` | CPU microcode updates (intel-ucode / amd-ucode) |
| `LINUX_FIRMWARE` | linux-firmware (default off inside VMs) |
| `BASIC_TOOLS` | vim, git, curl, wget, htop, rsync, man pages, zip/7z, bash-completion |
| `TIME_SYNC` | systemd-timesyncd |
| `TRIM` | weekly fstrim, and TRIM through LUKS |
| `PACMAN_TWEAKS` | color, 10 parallel downloads, ILoveCandy |
| `CACHE_CLEANUP` | weekly paccache.timer |
| `MIRROR_REFRESH` | weekly reflector.timer |
| `QUIET_BOOT` | `loglevel=3 quiet` |
| `COPY_WIFI` | copy Wi-Fi networks joined on the ISO (only shown if there are any) |
| `VM_TOOLS` | guest tools (only shown in a VM) |
| `LAPTOP_POWER` | power-profiles-daemon (only shown on laptops with a desktop) |
| `UEFI_FALLBACK` | also install GRUB to the UEFI fallback path (whole-disk UEFI installs) |
