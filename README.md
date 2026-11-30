# Simple Arch Installer

A guided, feature-rich Arch Linux installer written in plain bash (no archinstall).
Run it from the official Arch ISO:

```sh
curl -LO https://raw.githubusercontent.com/GiovMaggi/simple-arch-installer/v2-rewrite/install.sh
bash install.sh            # guided install
bash install.sh --dry-run  # ask everything, show the plan, touch nothing
bash install.sh --config my.conf [--unattended]
```

Every question can be preset in a config file as `KEY=value` (see `CONFIG_VARS` at the top of
`install.sh`); option 3 on the summary screen saves your answers to one. Unattended runs also
need `USER_PASSWORD`, `ROOT_PASSWORD` (or `ROOT_SAME_PASSWORD=yes`), `LUKS_PASSWORD` if
encrypting, and `CONFIRM=yes`.

## Disk layout (automatic)

Works on both **UEFI** and **legacy BIOS** machines, and always uses **GRUB**.

| Firmware | Partition table | Partitions |
|---|---|---|
| UEFI | GPT | 1 GiB EFI (FAT32) at `/boot/efi`, 4 GiB swap, rest = root |
| Legacy BIOS | MBR (GPT if the disk is over 2 TiB) | 1 GiB `/boot` (ext4), 4 GiB swap, rest = root (+ 1 MiB BIOS boot partition on GPT) |

You are asked whether the root partition should be **ext4** or **btrfs** (btrfs gets
`@`, `@home`, `@log`, `@pkg` subvolumes, zstd compression and optional snapper snapshots).
Choose **erase** to use the whole disk, or **free** to keep existing partitions (dual-boot)
and install into the largest unallocated space. `EFI_SIZE` and `SWAP_SIZE` (GiB) can be
changed in a config file.

With encryption (LUKS2): on UEFI the passphrase is asked once by GRUB (a key file in the
encrypted initramfs unlocks root); on BIOS `/boot` stays unencrypted and the passphrase is
asked at boot. Swap is then re-encrypted with a random key every boot.

Static IP: choose DHCP or a static address for the wired interface (`IP_MODE=static`,
`STATIC_IFACE`, `STATIC_IP=192.168.1.50/24`, `STATIC_GATEWAY`, `STATIC_DNS`); works with
NetworkManager and systemd-networkd.

Other features: kernel choice, desktops (KDE, GNOME, Xfce, Cinnamon, MATE, LXQt, Hyprland,
Sway), GPU auto-detect, SSH server with optional root login, key import from GitHub,
firewalld, fail2ban, AUR helper, portable USB installs.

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
