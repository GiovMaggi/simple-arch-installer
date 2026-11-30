#!/usr/bin/env bash
#
#  Simple Arch Installer
#  A guided, feature-rich installer for Arch Linux, run from the official Arch ISO.
#
#  Usage:   bash install.sh [options]
#  Help:    bash install.sh --help
#
set -Eeuo pipefail
shopt -s nullglob extglob

readonly VERSION="2.0.0"
readonly MNT=/mnt
readonly LOG_FILE=/tmp/arch-install.log
readonly CRYPT_NAME=cryptroot
readonly MIN_ROOT_GIB=8
readonly RECOMMENDED_DESKTOP_ROOT_GIB=20

# ---------------------------------------------------------------------------
#  Every setting the installer knows about. Any of them can be preset in a
#  config file (--config); anything not preset is asked interactively.
# ---------------------------------------------------------------------------
readonly CONFIG_VARS=(
  DISK INSTALL_MODE FILESYSTEM ENCRYPT SNAPPER SWAP_SIZE EFI_SIZE
  KERNEL KERNEL_HEADERS LTS_FALLBACK KERNEL_PARAMS BOOTLOADER BOOTLOADER_ID OS_PROBER REMOVABLE
  HOST_NAME TIMEZONE LOCALE KEYMAP
  USER_NAME ROOT_SAME_PASSWORD USER_SHELL USER_SUDO
  DESKTOP DESKTOP_APPS GPU_DRIVER BLUETOOTH PRINTING FLATPAK
  NETWORK IP_MODE STATIC_IFACE STATIC_IP STATIC_GATEWAY STATIC_DNS SSH SSH_PORT SSH_ROOT_LOGIN SSH_PASSWORD_AUTH SSH_KEYS SSH_GITHUB_USER FIREWALL FAIL2BAN
  MULTILIB AUR_HELPER EXTRA_PACKAGES MIRROR_COUNTRY AFTER_INSTALL
  MICROCODE LINUX_FIRMWARE BASIC_TOOLS TIME_SYNC TRIM PACMAN_TWEAKS CACHE_CLEANUP MIRROR_REFRESH
  COPY_WIFI VM_TOOLS LAPTOP_POWER UEFI_FALLBACK QUIET_BOOT
)
readonly SECRET_VARS=(USER_PASSWORD ROOT_PASSWORD LUKS_PASSWORD)

# Runtime state
UNATTENDED=0
DRY_RUN=0
CONFIG_FILE=''
CONFIRM=''
BOOT_MODE=bios
CPU_VENDOR=unknown
VIRT=none
DETECTED_GPUS=''
IS_LAPTOP=0
RAM_GIB=1
DETECTED_TZ=''
DETECTED_COUNTRY=''
PRESET_VARS=()
WARNINGS=()
INSTALL_STARTED=0
INSTALL_DONE=0
START_TIME=$SECONDS

# Disk layout (computed by plan_layout)
LAYOUT_DESC=()
EFI_PART='' BIOSBOOT_PART='' BOOT_PART='' SWAP_PART='' ROOT_PART='' ROOT_DEV=''
DISK_LABEL=gpt
ROLES=() SIZES_MIB=() NUMS=()
FREE_START=0 FREE_SECTORS=0 SECTOR_SIZE=512
ROOT_SIZE_GIB=0

# ---------------------------------------------------------------------------
#  Output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\e[0m' C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_RED=$'\e[31m' C_GREEN=$'\e[32m'
  C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m' C_MAGENTA=$'\e[35m' C_CYAN=$'\e[36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_MAGENTA='' C_CYAN=''
fi

info()    { printf '%s==>%s %s\n' "$C_GREEN$C_BOLD" "$C_RESET" "$*"; }
sub()     { printf '  %s->%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
warn()    { printf '%s[!]%s %s\n' "$C_YELLOW$C_BOLD" "$C_RESET" "$*" >&2; }
die()     { printf '\n%s[ERROR]%s %s\n\n' "$C_RED$C_BOLD" "$C_RESET" "$*" >&2; exit 1; }
section() { printf '\n%s━━━ %s %s%s\n' "$C_MAGENTA$C_BOLD" "$*" "$(printf '━%.0s' $(seq 1 $((60 - ${#1}))))" "$C_RESET"; }

STEP_NO=0
STEP_TOTAL=12
step() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n%s[%d/%d] %s%s\n' "$C_CYAN$C_BOLD" "$STEP_NO" "$STEP_TOTAL" "$*" "$C_RESET"
}

banner() {
  printf '%s' "$C_CYAN$C_BOLD"
  cat <<'EOF'
     _             _       ___           _        _ _
    / \   _ __ ___| |__   |_ _|_ __  ___| |_ __ _| | | ___ _ __
   / _ \ | '__/ __| '_ \   | || '_ \/ __| __/ _` | | |/ _ \ '__|
  / ___ \| | | (__| | | |  | || | | \__ \ || (_| | | |  __/ |
 /_/   \_\_|  \___|_| |_| |___|_| |_|___/\__\__,_|_|_|\___|_|
EOF
  printf '%s  Simple Arch Installer v%s%s\n' "$C_RESET$C_DIM" "$VERSION" "$C_RESET"
}

usage() {
  cat <<EOF
Simple Arch Installer v$VERSION

Usage: bash install.sh [options]

Options:
  -c, --config FILE   Load answers from FILE (KEY=value lines). Anything not set
                      there is asked interactively.
  -u, --unattended    Never ask: use the config file and defaults for everything.
                      Requires DISK, USER_NAME and passwords in the config, plus
                      CONFIRM=yes to allow the disk to be written.
  -n, --dry-run       Ask everything and show the full plan (partitions, packages,
                      services) without touching any disk.
  -h, --help          Show this help.
  -V, --version       Show the version.

See README.md for every config key and its allowed values.
EOF
}

# ---------------------------------------------------------------------------
#  Error handling and cleanup
# ---------------------------------------------------------------------------
on_error() {
  local rc=$? line=$1 cmd=$2
  trap - ERR
  printf '\n%s[ERROR]%s Command failed (exit %d) at line %d:\n  %s\n' "$C_RED$C_BOLD" "$C_RESET" "$rc" "$line" "$cmd" >&2
  if ((INSTALL_STARTED)); then
    printf 'The full log is in %s\n' "$LOG_FILE" >&2
  fi
  exit "$rc"
}
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

cleanup() {
  local rc=$?
  if ((INSTALL_STARTED && !INSTALL_DONE)); then
    warn 'Installation did not finish. Unmounting the target so you can retry...'
    umount -R "$MNT" 2>/dev/null || umount -Rl "$MNT" 2>/dev/null || true
    cryptsetup close "$CRYPT_NAME" 2>/dev/null || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'echo; die "Interrupted."' INT

# Runs a step whose failure should not abort the whole installation.
optional() {
  local desc=$1 rc
  shift
  set +e
  (trap - ERR; set -e; "$@")
  rc=$?
  set -e
  if ((rc != 0)); then
    warn "$desc failed (exit $rc) - continuing without it."
    WARNINGS+=("$desc failed - see $LOG_FILE")
  fi
  return 0
}

in_chroot() { arch-chroot "$MNT" "$@"; }

# ---------------------------------------------------------------------------
#  Small utilities
# ---------------------------------------------------------------------------
contains() { local x=$1; shift; local e; for e in "$@"; do [[ $e == "$x" ]] && return 0; done; return 1; }
is_yes() { [[ ${1,,} == @(y|yes|true|1|on) ]]; }
is_uefi() { [[ $BOOT_MODE == uefi ]]; }
has_desktop() { [[ $DESKTOP != none ]]; }

normalize_yesno() {
  local v=$1
  case "${!v,,}" in
    y|yes|true|1|on) printf -v "$v" yes ;;
    n|no|false|0|off) printf -v "$v" no ;;
    *) die "Invalid value for $v: '${!v}' (use yes or no)" ;;
  esac
}

part_path() {
  case "$1" in
    *[0-9]) printf '%sp%s\n' "$1" "$2" ;;   # nvme0n1 -> nvme0n1p1, mmcblk0 -> mmcblk0p1, loop0 -> loop0p1
    *)      printf '%s%s\n' "$1" "$2" ;;    # sda -> sda1, vda -> vda1
  esac
}

human_bytes() { numfmt --to=iec-i --suffix=B --format='%.1f' "$1" 2>/dev/null || echo "$1 bytes"; }

pair_value() {  # pair_value 'KEY="v" KEY2="w"' KEY2 -> w
  local re="(^| )$2=\"([^\"]*)\""
  [[ $1 =~ $re ]] && printf '%s' "${BASH_REMATCH[2]}"
  return 0
}

wait_for_block() {
  local dev=$1 _
  for _ in $(seq 1 40); do
    [[ -b $dev ]] && return 0
    udevadm settle 2>/dev/null || true
    sleep 0.5
  done
  die "Device did not appear: $dev"
}

reload_partitions() {
  partprobe "$1" 2>/dev/null || blockdev --rereadpt "$1" 2>/dev/null || true
  udevadm settle 2>/dev/null || true
  sleep 1
}

# set_conf FILE KEY VALUE   -> replaces (or appends) KEY="VALUE" in a shell-style config
set_conf() {
  local file=$1 key=$2 value=$3
  sed -i -E "/^#?[[:space:]]*${key}=/d" "$file"
  printf '%s="%s"\n' "$key" "$value" >> "$file"
}

# ---------------------------------------------------------------------------
#  Validators (print a reason and return 1 when invalid)
# ---------------------------------------------------------------------------
v_hostname() {
  [[ $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] && return 0
  echo "  Hostname: letters, digits and '-', 1-63 chars, not starting/ending with '-'."; return 1
}
v_username() {
  if [[ ! $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    echo "  Username: lowercase letters, digits, '_' or '-', starting with a letter or '_'."; return 1
  fi
  if contains "$1" root bin daemon mail ftp http nobody dbus systemd-network systemd-resolve sshd git; then
    echo "  '$1' is a reserved system account name."; return 1
  fi
}
v_timezone() {
  [[ -n $1 && $1 != *..* && -f /usr/share/zoneinfo/$1 ]] && return 0
  echo "  Unknown timezone. Examples: Europe/Rome, America/New_York, UTC (see /usr/share/zoneinfo)."; return 1
}
v_locale() {
  grep -q "^${1//./\\.} " /usr/share/i18n/SUPPORTED 2>/dev/null && return 0
  echo "  Unknown locale. Examples: en_US.UTF-8, it_IT.UTF-8, de_DE.UTF-8."; return 1
}
v_keymap() {
  local f
  for f in /usr/share/kbd/keymaps/**/"$1".map.gz; do return 0; done
  if find /usr/share/kbd/keymaps -name "$1.map.gz" 2>/dev/null | grep -q .; then return 0; fi
  echo "  Unknown keymap. Examples: us, it, de-latin1, fr-latin1, uk, es."; return 1
}
v_port() {
  [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )) && return 0
  echo "  Port must be a number between 1 and 65535."; return 1
}
v_size() {
  [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 1024 )) && return 0
  echo "  Size must be a whole number of GiB (1-1024)."; return 1
}
v_ssh_key() {
  [[ -z $1 || $1 =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-[a-z0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\ [A-Za-z0-9+/=]+ ]] && return 0
  echo "  That does not look like an SSH public key (it should start with ssh-ed25519, ssh-rsa, ecdsa-...)."; return 1
}
v_github_user() {
  [[ -z $1 || $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]] && return 0
  echo "  Not a valid GitHub username."; return 1
}
v_bootloader_id() {
  [[ $1 =~ ^[A-Za-z0-9._-]{1,32}$ ]] && return 0
  echo "  Use 1-32 letters, digits, '.', '_' or '-'."; return 1
}
v_any() { return 0; }
v_ipv4() {
  local IFS=. o
  local -a parts
  if [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    read -r -a parts <<<"$1"
    for o in "${parts[@]}"; do ((10#$o <= 255)) || { echo "  Not a valid IPv4 address."; return 1; }; done
    return 0
  fi
  echo "  Not a valid IPv4 address (example: 192.168.1.1)."; return 1
}
v_ipv4_cidr() {
  local addr prefix
  if [[ $1 =~ ^([0-9.]+)/([0-9]+)$ ]]; then
    addr=${BASH_REMATCH[1]} prefix=${BASH_REMATCH[2]}
    if v_ipv4 "$addr" >/dev/null && ((10#$prefix >= 1 && 10#$prefix <= 32)); then return 0; fi
  fi
  echo "  Use address/prefix, for example 192.168.1.50/24."; return 1
}
v_dns_list() {
  local d
  [[ -n $1 ]] || { echo "  Give at least one DNS server."; return 1; }
  for d in ${1//,/ }; do v_ipv4 "$d" >/dev/null || { echo "  '$d' is not a valid IPv4 DNS server."; return 1; }; done
}
v_iface() {
  [[ $1 =~ ^[A-Za-z0-9._-]{1,15}$ ]] && return 0
  echo "  Not a valid interface name (examples: enp3s0, eth0)."; return 1
}

# ---------------------------------------------------------------------------
#  Prompt helpers. Each one skips the question when the variable is already
#  set (from the config file); in unattended mode it takes the default.
# ---------------------------------------------------------------------------
ask_text() {  # ask_text VAR "Question" default validator
  local var=$1 q=$2 def=${3-} validator=${4:-v_any} ans msg
  if [[ -n ${!var+x} ]]; then
    msg=$($validator "${!var}") || die "Invalid value for $var in config: '${!var}'"$'\n'"$msg"
    return 0
  fi
  if ((UNATTENDED)); then
    msg=$($validator "$def") || die "$var is required in unattended mode (no valid default)."$'\n'"$msg"
    printf -v "$var" '%s' "$def"; return 0
  fi
  while true; do
    if [[ -n $def ]]; then
      read -r -p "${C_BOLD}${q}${C_RESET} [${def}]: " ans || die 'Input closed.'
    else
      read -r -p "${C_BOLD}${q}${C_RESET}: " ans || die 'Input closed.'
    fi
    ans=${ans:-$def}
    if msg=$($validator "$ans"); then printf -v "$var" '%s' "$ans"; return 0; fi
    printf '%s%s%s\n' "$C_YELLOW" "$msg" "$C_RESET"
  done
}

ask_choice() {  # ask_choice VAR "Question" default key "label" [key "label"]...
  local var=$1 q=$2 def=$3 i ans k mark
  shift 3
  local -a keys=() labels=()
  while (($#)); do keys+=("$1"); labels+=("$2"); shift 2; done
  if [[ -n ${!var+x} ]]; then
    contains "${!var}" "${keys[@]}" && return 0
    die "Invalid value for $var: '${!var}' (allowed: ${keys[*]})"
  fi
  if ((UNATTENDED)); then printf -v "$var" '%s' "$def"; return 0; fi
  printf '\n%s%s%s\n' "$C_BOLD" "$q" "$C_RESET"
  for i in "${!keys[@]}"; do
    mark=''
    [[ ${keys[i]} == "$def" ]] && mark=" ${C_GREEN}(default)${C_RESET}"
    printf '  %s%2d)%s %-14s %s%s%s%s\n' "$C_CYAN" $((i + 1)) "$C_RESET" "${keys[i]}" "$C_DIM" "${labels[i]}" "$C_RESET" "$mark"
  done
  while true; do
    read -r -p "  Choice [${def}]: " ans || die 'Input closed.'
    ans=${ans:-$def}
    if [[ $ans =~ ^[0-9]+$ ]] && ((ans >= 1 && ans <= ${#keys[@]})); then ans=${keys[ans - 1]}; fi
    for k in "${keys[@]}"; do
      if [[ $ans == "$k" ]]; then printf -v "$var" '%s' "$k"; return 0; fi
    done
    printf '%s  Pick a number 1-%d or one of: %s%s\n' "$C_YELLOW" "${#keys[@]}" "${keys[*]}" "$C_RESET"
  done
}

ask_yesno() {  # ask_yesno VAR "Question" default(yes|no)
  local var=$1 q=$2 def=$3 ans hint
  if [[ -n ${!var+x} ]]; then normalize_yesno "$var"; return 0; fi
  if ((UNATTENDED)); then printf -v "$var" '%s' "$def"; return 0; fi
  [[ $def == yes ]] && hint='Y/n' || hint='y/N'
  while true; do
    read -r -p "${C_BOLD}${q}${C_RESET} [${hint}]: " ans || die 'Input closed.'
    ans=${ans:-$def}
    case "${ans,,}" in
      y|yes) printf -v "$var" yes; return 0 ;;
      n|no)  printf -v "$var" no; return 0 ;;
    esac
    printf '%s  Answer y or n.%s\n' "$C_YELLOW" "$C_RESET"
  done
}

ask_password() {  # ask_password VAR "Question" min_length
  local var=$1 q=$2 min=${3:-1} p1 p2
  if [[ -n ${!var+x} ]]; then
    [[ -n ${!var} ]] || die "$var in the config is empty."
    local val=${!var}
    ((${#val} >= min)) || die "$var must be at least $min characters."
    return 0
  fi
  ((UNATTENDED)) && die "$var must be set in the config file for unattended mode."
  while true; do
    read -r -s -p "${C_BOLD}${q}${C_RESET}: " p1 || die 'Input closed.'; echo
    if ((${#p1} < min)); then printf '%s  Must be at least %d characters.%s\n' "$C_YELLOW" "$min" "$C_RESET"; continue; fi
    read -r -s -p "${C_BOLD}Repeat to confirm${C_RESET}: " p2 || die 'Input closed.'; echo
    if [[ $p1 == "$p2" ]]; then printf -v "$var" '%s' "$p1"; return 0; fi
    printf '%s  Passwords do not match, try again.%s\n' "$C_YELLOW" "$C_RESET"
  done
}

# On/off checklist: ask_toggles "Title" VAR default "label" [VAR default "label"]...
# Each VAR ends up yes/no. Preset values from the config are the starting state.
ask_toggles() {
  local title=$1 v i ans n all_preset=1 mark
  shift
  local -a vars=() labels=()
  while (($#)); do
    v=$1
    vars+=("$v"); labels+=("$3")
    if [[ -n ${!v+x} ]]; then normalize_yesno "$v"; else all_preset=0; printf -v "$v" '%s' "$2"; fi
    shift 3
  done
  ((${#vars[@]})) || return 0
  ((UNATTENDED || all_preset)) && return 0
  while true; do
    printf '\n%s%s%s\n' "$C_BOLD" "$title" "$C_RESET"
    for i in "${!vars[@]}"; do
      v=${vars[i]}
      if [[ ${!v} == yes ]]; then mark="${C_GREEN}[x]${C_RESET}"; else mark='[ ]'; fi
      printf '  %s%2d)%s %s %s\n' "$C_CYAN" $((i + 1)) "$C_RESET" "$mark" "${labels[i]}"
    done
    read -r -p "  Numbers to switch on/off (e.g. '2 5'), 'a' = all, 'n' = none, Enter = done: " ans || die 'Input closed.'
    [[ -z $ans ]] && return 0
    case "${ans,,}" in
      a|all)  for v in "${vars[@]}"; do printf -v "$v" yes; done; continue ;;
      n|none) for v in "${vars[@]}"; do printf -v "$v" no; done; continue ;;
    esac
    for n in ${ans//,/ }; do
      if [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#vars[@]})); then
        v=${vars[n - 1]}
        if [[ ${!v} == yes ]]; then printf -v "$v" no; else printf -v "$v" yes; fi
      else
        printf '%s  Ignoring "%s" (pick 1-%d).%s\n' "$C_YELLOW" "$n" "${#vars[@]}" "$C_RESET"
      fi
    done
  done
}

# Forces a value (used when an earlier answer makes a question irrelevant).
force_value() {  # force_value VAR value "reason"
  local var=$1 val=$2 why=$3
  if [[ -n ${!var+x} && ${!var} != "$val" ]] && contains "$var" "${PRESET_VARS[@]}"; then
    warn "$var=${!var} ignored: $why. Using $val."
  fi
  printf -v "$var" '%s' "$val"
}

# ---------------------------------------------------------------------------
#  Argument parsing and config loading
# ---------------------------------------------------------------------------
parse_args() {
  while (($#)); do
    case "$1" in
      -c|--config) [[ -n ${2-} ]] || die "--config needs a file."; CONFIG_FILE=$2; shift ;;
      --config=*) CONFIG_FILE=${1#*=} ;;
      -u|--unattended) UNATTENDED=1 ;;
      -n|--dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      -V|--version) echo "$VERSION"; exit 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
  done
}

load_config() {
  local v
  # Never inherit these from the environment ($HOSTNAME etc. are set by bash itself).
  unset "${CONFIG_VARS[@]}" "${SECRET_VARS[@]}"
  [[ -n $CONFIG_FILE ]] || return 0
  [[ -r $CONFIG_FILE ]] || die "Cannot read config file: $CONFIG_FILE"
  bash -n "$CONFIG_FILE" 2>/dev/null || die "Config file has a syntax error: $CONFIG_FILE"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  if [[ -n ${UNATTENDED_MODE-} ]] && is_yes "$UNATTENDED_MODE"; then UNATTENDED=1; fi
  for v in "${CONFIG_VARS[@]}" "${SECRET_VARS[@]}"; do
    [[ -n ${!v+x} ]] && PRESET_VARS+=("$v")
  done
  info "Loaded ${#PRESET_VARS[@]} setting(s) from $CONFIG_FILE"
}

write_config() {  # write_config FILE  (never writes passwords)
  local file=$1 v
  {
    echo "# Simple Arch Installer v$VERSION - saved $(date '+%F %T')"
    echo "# Re-run with: bash install.sh --config $(basename "$file")"
    echo "# Passwords are never saved; add USER_PASSWORD / ROOT_PASSWORD / LUKS_PASSWORD"
    echo "# yourself if you want a fully unattended run (and set CONFIRM=yes)."
    for v in "${CONFIG_VARS[@]}"; do
      [[ -n ${!v+x} ]] && printf '%s=%q\n' "$v" "${!v}"
    done
  } > "$file"
}

reset_answers() {
  local v
  for v in "${CONFIG_VARS[@]}" "${SECRET_VARS[@]}"; do
    contains "$v" "${PRESET_VARS[@]}" || unset "$v"
  done
}

# ---------------------------------------------------------------------------
#  Hardware / environment detection
# ---------------------------------------------------------------------------
detect_system() {
  [[ -d /sys/firmware/efi/efivars ]] && BOOT_MODE=uefi || BOOT_MODE=bios

  if grep -q GenuineIntel /proc/cpuinfo; then CPU_VENDOR=intel
  elif grep -q AuthenticAMD /proc/cpuinfo; then CPU_VENDOR=amd
  fi

  VIRT=$(systemd-detect-virt 2>/dev/null || true)
  [[ -n $VIRT ]] || VIRT=none

  local gpus=''
  if command -v lspci >/dev/null; then
    local l
    l=$(lspci -mm 2>/dev/null | grep -Ei '"(VGA|3D|Display)' || true)
    if grep -qi nvidia <<<"$l"; then gpus+=' nvidia'; fi
    if grep -Eqi 'Advanced Micro|AMD/ATI|\bATI\b' <<<"$l"; then gpus+=' amd'; fi
    if grep -qi intel <<<"$l"; then gpus+=' intel'; fi
  fi
  if [[ $VIRT != none ]]; then gpus+=' vm'; fi
  DETECTED_GPUS=${gpus# }

  local _bat
  for _bat in /sys/class/power_supply/BAT*; do IS_LAPTOP=1; done

  RAM_GIB=$(awk '/MemTotal/ {printf "%d", ($2 / 1048576) + 0.5}' /proc/meminfo)
  ((RAM_GIB >= 1)) || RAM_GIB=1
}

secure_boot_enabled() {
  local f
  for f in /sys/firmware/efi/efivars/SecureBoot-*; do
    [[ $(od -An -t u1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ') == 1 ]] && return 0
  done
  return 1
}

has_internet() { curl -fsS --max-time 8 -o /dev/null https://archlinux.org 2>/dev/null; }

detect_geo() {
  DETECTED_TZ=$(curl -fsS --max-time 5 https://ipapi.co/timezone 2>/dev/null || true)
  [[ $DETECTED_TZ =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)*$ && -f /usr/share/zoneinfo/$DETECTED_TZ ]] || DETECTED_TZ=''
  DETECTED_COUNTRY=$(curl -fsS --max-time 5 https://ipapi.co/country 2>/dev/null || true)
  [[ $DETECTED_COUNTRY =~ ^[A-Z]{2}$ ]] || DETECTED_COUNTRY=''
}

iso_boot_disk() {
  local src pk
  src=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
  [[ -n $src ]] || return 0
  pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)
  [[ -n $pk ]] && echo "/dev/$pk"
  return 0
}

preflight() {
  section 'Pre-flight checks'
  if ((DRY_RUN)); then
    info 'Dry run: nothing will be written to any disk.'
  fi
  if [[ $EUID -ne 0 ]]; then
    ((DRY_RUN)) && warn 'Not running as root (fine for a dry run).' || die 'Run the installer as root (the Arch ISO logs you in as root).'
  fi

  local c missing=()
  for c in lsblk sfdisk blkid blockdev findmnt partprobe udevadm wipefs mkfs.fat mkfs.ext4 \
           pacstrap genfstab arch-chroot curl awk sed grep numfmt cryptsetup; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if ((${#missing[@]})); then
    ((DRY_RUN)) && warn "Missing tools (fine for a dry run): ${missing[*]}" \
      || die "Missing required tools: ${missing[*]}. Run this from the official Arch ISO."
  fi

  detect_system
  info "Boot mode: ${BOOT_MODE^^}"
  info "CPU: $CPU_VENDOR | RAM: ${RAM_GIB} GiB | GPU: ${DETECTED_GPUS:-unknown} | Virtualization: $VIRT$( ((IS_LAPTOP)) && echo ' | Laptop (battery found)')"
  if is_uefi && secure_boot_enabled; then
    warn 'Secure Boot is ENABLED. The installed bootloader is not signed and will not boot until you'
    warn 'disable Secure Boot in the firmware (or set up sbctl after installing).'
  fi

  if ! has_internet; then
    if ((DRY_RUN)); then
      warn 'No internet connection (fine for a dry run).'
    elif ((UNATTENDED)); then
      die 'No internet connection.'
    else
      warn 'No internet connection detected.'
      local ans
      while ! has_internet; do
        echo '  For Wi-Fi, run:  iwctl station wlan0 connect "<network name>"'
        read -r -p "  [w] open iwctl now, [r] retry, [q] quit: " ans || die 'Input closed.'
        case "${ans,,}" in
          w) iwctl || true ;;
          q) exit 1 ;;
        esac
      done
    fi
  fi
  if has_internet; then
    info 'Internet connection: OK'
    detect_geo
    [[ -n $DETECTED_TZ ]] && info "Detected timezone: $DETECTED_TZ ($DETECTED_COUNTRY)"
  fi
  if ((!DRY_RUN)); then
    timedatectl set-ntp true 2>/dev/null || true
  fi
  return 0
}

# ---------------------------------------------------------------------------
#  Questions
# ---------------------------------------------------------------------------
choose_disk() {
  local iso line name size tran model ro i
  local -a disks=() descs=()
  iso=$(iso_boot_disk)
  while IFS= read -r line; do
    [[ $(pair_value "$line" TYPE) == disk || ( $(pair_value "$line" TYPE) == loop && $(pair_value "$line" NAME) == "${DISK-}" ) ]] || continue
    name=$(pair_value "$line" NAME)
    [[ $name == /dev/zram* || $name == "$iso" ]] && continue
    ro=$(pair_value "$line" RO)
    [[ $ro == 1 ]] && continue
    size=$(pair_value "$line" SIZE)
    tran=$(pair_value "$line" TRAN)
    model=$(pair_value "$line" MODEL)
    disks+=("$name")
    descs+=("$(printf '%-9s %-5s %s' "$(human_bytes "$size")" "${tran:--}" "${model:-Unknown model}")")
  done < <(lsblk -dpnbP -o NAME,TYPE,SIZE,TRAN,MODEL,RO 2>/dev/null)

  ((${#disks[@]})) || { lsblk; die 'No usable disks found.'; }

  if [[ -n ${DISK+x} ]]; then
    [[ -b $DISK ]] || die "DISK=$DISK is not a block device."
    contains "$DISK" "${disks[@]}" || die "DISK=$DISK is not an installable disk (it may be the install medium)."
  else
    ((UNATTENDED)) && die 'DISK must be set in the config for unattended mode.'
    local -a args=()
    for i in "${!disks[@]}"; do args+=("${disks[i]}" "${descs[i]}"); done
    if [[ -n $iso ]]; then printf '%s(The install medium %s is hidden from this list.)%s\n' "$C_DIM" "$iso" "$C_RESET"; fi
    ask_choice DISK 'Which disk should Arch Linux be installed on?' "${disks[0]}" "${args[@]}"
  fi

  if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q .; then
    die "$DISK has mounted partitions (or active swap). Unmount them first (umount -R /mnt; swapoff -a)."
  fi

  if ((!UNATTENDED)) && [[ -z ${INSTALL_MODE+x} ]]; then
    echo
    echo "${C_BOLD}Current contents of $DISK:${C_RESET}"
    lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$DISK" | sed 's/^/  /'
  fi
}

ask_questions() {
  local def

  section 'Disk'
  choose_disk
  [[ ${INSTALL_MODE-} == all ]] && INSTALL_MODE=free   # alias from v1
  ask_choice INSTALL_MODE 'How should the disk be used?' erase \
    erase 'Wipe the whole disk and use it all for Arch (DESTROYS everything on it)' \
    free  'Keep existing partitions (dual-boot) and install into the largest free space'
  # Sizes are automatic (1 GiB /boot/efi or /boot, 4 GiB swap); a config file may override them.
  [[ -n ${EFI_SIZE+x} ]] || EFI_SIZE=1
  [[ -n ${SWAP_SIZE+x} ]] || SWAP_SIZE=4
  v_size "$EFI_SIZE" >/dev/null || die "Invalid EFI_SIZE: $EFI_SIZE"
  v_size "$SWAP_SIZE" >/dev/null || die "Invalid SWAP_SIZE: $SWAP_SIZE"
  plan_layout

  section 'Storage'
  ask_choice FILESYSTEM 'Filesystem for the root partition:' ext4 \
    ext4  'Classic, rock-solid journaling filesystem' \
    btrfs 'Copy-on-write, zstd compression, subvolumes, snapshots'
  ask_yesno ENCRYPT 'Encrypt the root partition with LUKS2 (password asked at every boot)?' no
  if [[ $ENCRYPT == yes ]]; then
    ask_password LUKS_PASSWORD 'Disk encryption passphrase (min 8 characters)' 8
  fi
  if [[ $FILESYSTEM == btrfs ]]; then
    ask_yesno SNAPPER 'Enable automatic Btrfs snapshots (snapper + pre/post pacman snapshots)?' yes
  else
    force_value SNAPPER no 'snapshots need Btrfs'
  fi

  section 'System'
  ask_choice KERNEL 'Kernel:' linux \
    linux          'Latest stable kernel' \
    linux-lts      'Long-term support kernel (most conservative)' \
    linux-zen      'Tuned for desktop responsiveness and gaming' \
    linux-hardened 'Security-focused kernel'
  ask_yesno KERNEL_HEADERS 'Install kernel headers (needed for DKMS modules such as NVIDIA or VirtualBox)?' yes
  if [[ $KERNEL != linux-lts ]]; then
    ask_yesno LTS_FALLBACK 'Also install linux-lts as a backup kernel in the boot menu?' no
  else
    force_value LTS_FALLBACK no 'the main kernel is already linux-lts'
  fi
  # GRUB works for both UEFI and legacy BIOS and can read kernels from the root partition.
  force_value BOOTLOADER grub 'GRUB is the bootloader for both UEFI and BIOS (kernels live on the root partition)'
  if is_uefi; then
    ask_yesno REMOVABLE 'Portable install (USB drive that should boot on any PC)? No firmware boot entry is written' no
  else
    force_value REMOVABLE no 'only relevant for UEFI'
  fi
  ask_text BOOTLOADER_ID 'Name of the UEFI boot entry' Arch v_bootloader_id
  if [[ $BOOTLOADER == grub ]]; then
    def=no; [[ $INSTALL_MODE == free ]] && def=yes
    ask_yesno OS_PROBER 'Search for other operating systems (Windows, other Linux) and add them to GRUB?' "$def"
  else
    force_value OS_PROBER no 'only GRUB uses os-prober'
  fi
  ask_text KERNEL_PARAMS 'Extra kernel parameters (blank for none)' '' v_any

  ask_text HOST_NAME 'Hostname' archlinux v_hostname
  ask_text TIMEZONE 'Timezone' "${DETECTED_TZ:-UTC}" v_timezone
  ask_text LOCALE 'System language (locale)' en_US.UTF-8 v_locale
  def=us
  [[ $LOCALE == it_* ]] && def=it
  [[ $LOCALE == de_* ]] && def=de-latin1
  [[ $LOCALE == fr_* ]] && def=fr-latin1
  [[ $LOCALE == es_* ]] && def=es
  [[ $LOCALE == en_GB* ]] && def=uk
  ask_text KEYMAP 'Console keyboard layout' "$def" v_keymap
  if ((!DRY_RUN && !UNATTENDED)) && [[ -d /run/archiso ]]; then loadkeys "$KEYMAP" 2>/dev/null || true; fi

  section 'Users'
  ask_text USER_NAME 'Username for your account' '' v_username
  ask_password USER_PASSWORD "Password for $USER_NAME"
  ask_yesno ROOT_SAME_PASSWORD 'Use the same password for root?' yes
  if [[ $ROOT_SAME_PASSWORD == yes ]]; then
    ROOT_PASSWORD=$USER_PASSWORD
  else
    ask_password ROOT_PASSWORD 'Root password'
  fi
  ask_choice USER_SHELL 'Default shell for your user:' bash \
    bash 'GNU Bash' \
    zsh  'Z shell, with the grml config (completion, prompt, history)' \
    fish 'Friendly interactive shell'
  ask_choice USER_SUDO "sudo for $USER_NAME:" password \
    password 'sudo asks for your password (recommended)' \
    nopasswd 'sudo never asks for a password' \
    none     'No sudo access'

  section 'Desktop'
  ask_choice DESKTOP 'Desktop environment:' none \
    none     'No desktop - console / server' \
    kde      'KDE Plasma + SDDM' \
    gnome    'GNOME + GDM' \
    xfce     'Xfce + LightDM' \
    cinnamon 'Cinnamon + LightDM' \
    mate     'MATE + LightDM' \
    lxqt     'LXQt + SDDM' \
    hyprland 'Hyprland tiling Wayland compositor + SDDM' \
    sway     'Sway tiling Wayland compositor + SDDM'
  if has_desktop; then
    ask_yesno DESKTOP_APPS 'Install common apps (Firefox, fonts, archive tools, media codecs)?' yes
    ask_choice GPU_DRIVER "Graphics driver (detected: ${DETECTED_GPUS:-none}):" auto \
      auto    'Pick automatically from the detected hardware' \
      amd     'AMD (Mesa, Vulkan)' \
      intel   'Intel (Mesa, Vulkan, VA-API)' \
      nvidia  'NVIDIA proprietary (open kernel modules, GTX 16xx / RTX and newer)' \
      nouveau 'NVIDIA open-source (older cards)' \
      vm      'Virtual machine graphics' \
      none    'Do not install any graphics driver'
    ask_yesno BLUETOOTH 'Enable Bluetooth?' yes
    ask_yesno PRINTING 'Enable printing (CUPS)?' no
    ask_yesno FLATPAK 'Install Flatpak with Flathub?' no
  else
    force_value DESKTOP_APPS no 'no desktop selected'
    ask_choice GPU_DRIVER 'Graphics driver:' none \
      none   'None (recommended for servers)' \
      auto   'Pick automatically from the detected hardware' \
      nvidia 'NVIDIA proprietary (e.g. for CUDA)' \
      amd    'AMD' \
      intel  'Intel'
    ask_yesno BLUETOOTH 'Enable Bluetooth?' no
    ask_yesno PRINTING 'Enable printing (CUPS)?' no
    ask_yesno FLATPAK 'Install Flatpak?' no
  fi
  resolve_gpu_driver

  section 'Network & remote access'
  def=networkmanager
  has_desktop || def=networkmanager
  ask_choice NETWORK 'Network manager:' "$def" \
    networkmanager 'NetworkManager (easy Wi-Fi, nmtui/nmcli, desktop applets)' \
    networkd       'systemd-networkd + iwd + resolved (lean, good for servers)'
  ask_choice IP_MODE 'IP address for the wired connection:' dhcp \
    dhcp   'Automatic (DHCP)' \
    static 'Static IP address (fixed, good for servers)'
  if [[ $IP_MODE == static ]]; then
    local cur_dev='' cur_gw='' cur_ip='' wired
    read -r cur_gw cur_dev < <(ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) {if ($i=="via") g=$(i+1); if ($i=="dev") d=$(i+1)}; print g, d; exit}') || true
    [[ $cur_dev == wl* ]] && cur_dev=''
    if [[ -z $cur_dev ]]; then
      for wired in /sys/class/net/e*; do cur_dev=$(basename "$wired"); break; done
    fi
    [[ -n $cur_dev ]] && cur_ip=$(ip -4 -o addr show dev "$cur_dev" 2>/dev/null | awk '{print $4; exit}')
    if [[ -n $cur_ip ]]; then printf '%s  (Defaults below are what this live system currently has on %s.)%s\n' "$C_DIM" "$cur_dev" "$C_RESET"; fi
    ask_text STATIC_IFACE 'Wired network interface' "${cur_dev:-eth0}" v_iface
    if [[ ! -e /sys/class/net/$STATIC_IFACE ]]; then
      warn "Interface $STATIC_IFACE does not exist on this machine right now; make sure the name is right."
    fi
    ask_text STATIC_IP 'IP address with prefix (e.g. 192.168.1.50/24)' "$cur_ip" v_ipv4_cidr
    ask_text STATIC_GATEWAY 'Gateway (router) address' "$cur_gw" v_ipv4
    ask_text STATIC_DNS 'DNS servers (space separated)' '1.1.1.1 9.9.9.9' v_dns_list
  else
    force_value STATIC_IFACE '' 'IP_MODE is dhcp'
    force_value STATIC_IP '' 'IP_MODE is dhcp'
    force_value STATIC_GATEWAY '' 'IP_MODE is dhcp'
    force_value STATIC_DNS '' 'IP_MODE is dhcp'
  fi
  ask_yesno SSH 'Enable the SSH server?' yes
  if [[ $SSH == yes ]]; then
    ask_text SSH_PORT 'SSH port' 22 v_port
    ask_choice SSH_ROOT_LOGIN 'Allow root to log in over SSH?' no \
      yes  'Yes - root can log in with password or key (PermitRootLogin yes)' \
      keys 'Only with an SSH key (PermitRootLogin prohibit-password)' \
      no   'No - log in as your user and use sudo'
    ask_text SSH_KEYS 'Paste an SSH public key to authorize (blank to skip)' '' v_ssh_key
    ask_text SSH_GITHUB_USER 'Import public keys from a GitHub username (blank to skip)' '' v_github_user
    ask_yesno SSH_PASSWORD_AUTH 'Allow password logins over SSH?' yes
    if [[ $SSH_PASSWORD_AUTH == no && -z $SSH_KEYS && -z $SSH_GITHUB_USER ]]; then
      warn 'Password logins disabled but no SSH key given - that would lock you out. Keeping password logins on.'
      SSH_PASSWORD_AUTH=yes
    fi
    if [[ $SSH_ROOT_LOGIN == keys && -z $SSH_KEYS && -z $SSH_GITHUB_USER ]]; then
      warn 'Root SSH login is key-only but no key was given: root cannot log in over SSH until you add one.'
    fi
    ask_yesno FAIL2BAN 'Install fail2ban (bans IPs after repeated failed SSH logins)?' "$([[ $SSH_ROOT_LOGIN == yes ]] && echo yes || echo no)"
  else
    force_value SSH_ROOT_LOGIN no 'SSH is disabled'
    force_value SSH_PASSWORD_AUTH no 'SSH is disabled'
    force_value SSH_PORT 22 'SSH is disabled'
    force_value SSH_KEYS '' 'SSH is disabled'
    force_value SSH_GITHUB_USER '' 'SSH is disabled'
    force_value FAIL2BAN no 'SSH is disabled'
  fi
  ask_yesno FIREWALL 'Enable a firewall (firewalld; only SSH is let in)?' yes
  ask_text MIRROR_COUNTRY 'Country code for the fastest package mirrors (blank = worldwide)' "$DETECTED_COUNTRY" v_any

  section 'Extras'
  ask_yesno MULTILIB 'Enable the multilib repository (32-bit libraries, needed for Steam/Wine)?' "$(has_desktop && echo yes || echo no)"
  ask_choice AUR_HELPER 'AUR helper:' none \
    none 'None' \
    yay  'yay' \
    paru 'paru'
  ask_text EXTRA_PACKAGES 'Extra packages to install, separated by spaces (blank for none)' '' v_any

  section 'Optional tweaks'
  local -a t=()
  if [[ $CPU_VENDOR == unknown ]]; then
    force_value MICROCODE no 'CPU vendor not detected'
  else
    t+=(MICROCODE yes "CPU microcode updates ($CPU_VENDOR-ucode) - security and stability fixes")
  fi
  t+=(LINUX_FIRMWARE "$([[ $VIRT == none ]] && echo yes || echo no)" 'linux-firmware - drivers for Wi-Fi, GPUs, etc. (needed on real hardware)')
  t+=(BASIC_TOOLS yes 'Everyday tools: vim, git, curl, wget, htop, rsync, man pages, zip/7z, bash-completion')
  t+=(TIME_SYNC yes 'Keep the clock in sync over the network (systemd-timesyncd)')
  t+=(TRIM yes 'Weekly SSD TRIM (fstrim.timer)'"$([[ $ENCRYPT == yes ]] && echo ', and allow TRIM through encryption' || true)")
  t+=(PACMAN_TWEAKS yes 'pacman: colored output, 10 parallel downloads, progress-bar candy')
  t+=(CACHE_CLEANUP yes 'Weekly package-cache cleanup, keeping the last 3 versions (paccache.timer)')
  t+=(MIRROR_REFRESH yes 'Weekly mirror-list refresh with reflector (reflector.timer)')
  t+=(QUIET_BOOT yes 'Quiet boot (hide kernel messages: loglevel=3 quiet)')
  if [[ -d /var/lib/iwd ]] && compgen -G '/var/lib/iwd/*.psk' >/dev/null; then
    t+=(COPY_WIFI yes 'Copy the Wi-Fi networks you joined on this live ISO to the new system')
  else
    force_value COPY_WIFI no 'no Wi-Fi networks saved on the live ISO'
  fi
  if [[ $VIRT != none ]]; then
    t+=(VM_TOOLS yes "Guest tools for this virtual machine ($VIRT)")
  else
    force_value VM_TOOLS no 'not a virtual machine'
  fi
  if ((IS_LAPTOP)) && has_desktop; then
    t+=(LAPTOP_POWER yes 'Laptop power profiles (power-profiles-daemon)')
  else
    force_value LAPTOP_POWER no 'only for laptops with a desktop'
  fi
  if is_uefi && [[ $BOOTLOADER == grub && $INSTALL_MODE == erase && $REMOVABLE == no ]]; then
    t+=(UEFI_FALLBACK yes 'Also put GRUB in the UEFI fallback path (boots even if the firmware forgets its entry)')
  else
    force_value UEFI_FALLBACK no 'only for GRUB on a whole-disk UEFI install'
  fi
  ask_toggles 'Optional tweaks (all are safe to leave as they are):' "${t[@]}"

  if ((UNATTENDED)); then
    ask_choice AFTER_INSTALL 'After installing:' none none '' reboot '' poweroff ''
  fi
}

resolve_gpu_driver() {
  GPU_PKGS=()
  local d drivers=()
  if [[ $GPU_DRIVER == auto ]]; then
    for d in $DETECTED_GPUS; do drivers+=("$d"); done
  elif [[ $GPU_DRIVER != none ]]; then
    drivers=("$GPU_DRIVER")
  fi
  for d in "${drivers[@]}"; do
    case "$d" in
      amd)     GPU_PKGS+=(mesa vulkan-radeon) ; [[ $MULTILIB_PREVIEW == yes ]] && GPU_PKGS+=(lib32-mesa lib32-vulkan-radeon) ;;
      intel)   GPU_PKGS+=(mesa vulkan-intel intel-media-driver) ; [[ $MULTILIB_PREVIEW == yes ]] && GPU_PKGS+=(lib32-mesa lib32-vulkan-intel) ;;
      nvidia)  GPU_PKGS+=(nvidia-open-dkms nvidia-utils nvidia-settings egl-wayland) ; [[ $MULTILIB_PREVIEW == yes ]] && GPU_PKGS+=(lib32-nvidia-utils) ;;
      nouveau) GPU_PKGS+=(mesa vulkan-nouveau xf86-video-nouveau) ;;
      vm)      GPU_PKGS+=(mesa) ;;
    esac
  done
  return 0
}
MULTILIB_PREVIEW=no
GPU_PKGS=()

# ---------------------------------------------------------------------------
#  Disk layout planning
# ---------------------------------------------------------------------------
used_part_numbers() { sfdisk -d "$1" 2>/dev/null | sed -n -E 's|^/dev/[^ ]*[^0-9]([0-9]+) :.*|\1|p'; }


# Partition type for a role, for the current label (gpt or dos).
role_type() {
  if [[ $DISK_LABEL == gpt ]]; then
    case "$1" in
      esp) echo U ;; biosgrub) echo 21686148-6449-6E6F-744E-656564454649 ;;
      swap) echo S ;; *) echo L ;;
    esac
  else
    case "$1" in
      esp) echo ef ;; swap) echo 82 ;; *) echo 83 ;;
    esac
  fi
}

role_desc() {
  case "$1" in
    esp)      echo 'EFI system partition (FAT32) -> /boot/efi' ;;
    biosgrub) echo 'BIOS boot partition (GRUB core, GPT disks only)' ;;
    boot)     echo '/boot (ext4)' ;;
    swap)     echo "swap$([[ ${ENCRYPT-} == yes ]] && echo ' (encrypted with a random key at every boot)' || true)" ;;
    root)     echo 'root (/)' ;;
  esac
}

# Layout: UEFI  -> [EFI 1G /boot/efi] [swap 4G] [root = rest]       (GPT)
#         BIOS  -> [/boot 1G] [swap 4G] [root = rest]               (MBR; GPT + 1M BIOS boot if > 2 TiB)
plan_layout() {
  local mib=$((1024 * 1024)) disk_bytes need_mib total_mib i
  LAYOUT_DESC=() ROLES=() SIZES_MIB=() NUMS=()
  EFI_PART='' BIOSBOOT_PART='' BOOT_PART='' SWAP_PART='' ROOT_PART=''
  disk_bytes=$(lsblk -dbno SIZE "$DISK")

  if [[ $INSTALL_MODE == erase ]]; then
    if is_uefi || ((disk_bytes > 2 * 1024 * 1024 * mib)); then DISK_LABEL=gpt; else DISK_LABEL=dos; fi
  else
    if ((DRY_RUN)) && [[ $EUID -ne 0 ]]; then
      LAYOUT_DESC+=("(free-space layout is computed when run as root)")
      return 0
    fi
    DISK_LABEL=$(sfdisk -d "$DISK" 2>/dev/null | sed -n 's/^label: //p')
    [[ $DISK_LABEL == gpt || $DISK_LABEL == dos ]] \
      || die "$DISK has no partition table, so there is nothing to keep. Choose 'erase' instead."
    if is_uefi && [[ $DISK_LABEL == dos ]]; then
      die "$DISK uses an MBR partition table; UEFI installs into free space need GPT. Choose 'erase' or convert the disk."
    fi
  fi

  if is_uefi; then
    ROLES=(esp swap root)
  elif [[ $DISK_LABEL == gpt ]]; then
    ROLES=(biosgrub boot swap root)
  else
    ROLES=(boot swap root)
  fi
  for i in "${!ROLES[@]}"; do
    case "${ROLES[i]}" in
      esp|boot) SIZES_MIB+=($((EFI_SIZE * 1024))) ;;
      biosgrub) SIZES_MIB+=(1) ;;
      swap)     SIZES_MIB+=($((SWAP_SIZE * 1024))) ;;
      root)     SIZES_MIB+=(0) ;;
    esac
  done
  need_mib=0
  for i in "${SIZES_MIB[@]}"; do need_mib=$((need_mib + i)); done

  if [[ $INSTALL_MODE == erase ]]; then
    total_mib=$((disk_bytes / mib - 2))   # partition-table overhead
    NUMS=()
    for i in "${!ROLES[@]}"; do NUMS+=($((i + 1))); done
  else
    SECTOR_SIZE=$(blockdev --getss "$DISK")
    local start end cur best_start=0 best_sectors=0 align free_end
    while read -r start end; do
      cur=$((end - start + 1))
      if ((cur > best_sectors)); then best_start=$start; best_sectors=$cur; fi
    done < <(sfdisk --list-free "$DISK" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {print $1, $2}')
    ((best_sectors > 0)) || die "No unallocated space found on $DISK. Shrink a partition first (e.g. from Windows Disk Management)."
    align=$((mib / SECTOR_SIZE))
    FREE_START=$(((best_start + align - 1) / align * align))
    free_end=$(((best_start + best_sectors) / align * align - 1))
    FREE_SECTORS=$((free_end - FREE_START + 1))
    ((FREE_SECTORS > 0)) || die 'The free space is too small after alignment.'
    total_mib=$((FREE_SECTORS * SECTOR_SIZE / mib))

    local -a used=()
    local n max=128
    mapfile -t used < <(used_part_numbers "$DISK")
    if [[ $DISK_LABEL == dos ]]; then
      max=4
      for n in "${used[@]}"; do
        ((n > 4)) && die "$DISK has logical partitions (MBR extended partition); this installer cannot add to it. Choose 'erase' or use GPT."
      done
    fi
    for n in $(seq 1 "$max"); do
      contains "$n" "${used[@]}" || NUMS+=("$n")
      ((${#NUMS[@]} >= ${#ROLES[@]})) && break
    done
    ((${#NUMS[@]} >= ${#ROLES[@]})) || die "An MBR disk holds at most 4 primary partitions and $DISK has only ${#NUMS[@]} free slot(s); ${#ROLES[@]} are needed."
  fi

  ROOT_SIZE_GIB=$(((total_mib - need_mib) / 1024))
  ((ROOT_SIZE_GIB >= MIN_ROOT_GIB)) || die "Not enough space: $((total_mib / 1024)) GiB available, at least $((need_mib / 1024 + MIN_ROOT_GIB)) GiB is needed (boot + ${SWAP_SIZE} GiB swap + ${MIN_ROOT_GIB} GiB root)."

  local dev size new=''
  [[ $INSTALL_MODE == free ]] && new='NEW '
  for i in "${!ROLES[@]}"; do
    dev=$(part_path "$DISK" "${NUMS[i]}")
    case "${ROLES[i]}" in
      esp) EFI_PART=$dev ;; biosgrub) BIOSBOOT_PART=$dev ;; boot) BOOT_PART=$dev ;;
      swap) SWAP_PART=$dev ;; root) ROOT_PART=$dev ;;
    esac
    if ((SIZES_MIB[i] == 0)); then size="~${ROOT_SIZE_GIB} GiB"
    elif ((SIZES_MIB[i] < 1024)); then size="${SIZES_MIB[i]} MiB"
    else size="$((SIZES_MIB[i] / 1024)) GiB"; fi
    LAYOUT_DESC+=("$(printf '%-16s %-9s %s%s' "$dev" "$size" "$new" "$(role_desc "${ROLES[i]}")")")
  done
  LAYOUT_DESC+=("Partition table: $([[ $DISK_LABEL == gpt ]] && echo GPT || echo 'MBR (msdos)')$([[ $INSTALL_MODE == free ]] && echo " - existing partitions on $DISK are left untouched" || true)")
}

build_package_list() {
  CORE_PKGS=(base "$KERNEL" sudo nano)
  [[ $LINUX_FIRMWARE == yes ]] && CORE_PKGS+=(linux-firmware)
  OPT_PKGS=()
  local k
  local -a kernels=("$KERNEL")
  [[ $LTS_FALLBACK == yes ]] && kernels+=(linux-lts) && CORE_PKGS+=(linux-lts)
  if [[ $KERNEL_HEADERS == yes ]] || contains nvidia-open-dkms "${GPU_PKGS[@]}"; then
    for k in "${kernels[@]}"; do CORE_PKGS+=("$k-headers"); done
  fi
  if [[ $MICROCODE == yes ]]; then
    [[ $CPU_VENDOR == intel ]] && CORE_PKGS+=(intel-ucode)
    [[ $CPU_VENDOR == amd ]] && CORE_PKGS+=(amd-ucode)
  fi

  # Filesystems and boot
  CORE_PKGS+=(e2fsprogs dosfstools)
  case "$FILESYSTEM" in
    btrfs) CORE_PKGS+=(btrfs-progs) ;;
  esac
  [[ $ENCRYPT == yes ]] && CORE_PKGS+=(cryptsetup)
  if [[ $BOOTLOADER == grub ]]; then
    CORE_PKGS+=(grub)
    [[ $OS_PROBER == yes ]] && CORE_PKGS+=(os-prober ntfs-3g)
  fi
  is_uefi && CORE_PKGS+=(efibootmgr)

  # Networking
  if [[ $NETWORK == networkmanager ]]; then CORE_PKGS+=(networkmanager); else CORE_PKGS+=(iwd); fi

  if [[ $BASIC_TOOLS == yes ]]; then
    OPT_PKGS+=(vim git curl wget rsync htop less which man-db man-pages texinfo bash-completion
               unzip zip p7zip lsof usbutils pciutils smartmontools)
  fi
  [[ $CACHE_CLEANUP == yes ]] && OPT_PKGS+=(pacman-contrib)
  [[ $MIRROR_REFRESH == yes ]] && OPT_PKGS+=(reflector)
  case "$USER_SHELL" in
    zsh)  OPT_PKGS+=(zsh zsh-completions zsh-autosuggestions zsh-syntax-highlighting grml-zsh-config) ;;
    fish) OPT_PKGS+=(fish) ;;
  esac
  [[ $SSH == yes ]] && CORE_PKGS+=(openssh)
  [[ $FIREWALL == yes ]] && OPT_PKGS+=(firewalld)
  [[ $FAIL2BAN == yes ]] && OPT_PKGS+=(fail2ban nftables)
  if [[ $SNAPPER == yes ]]; then
    OPT_PKGS+=(snapper snap-pac)
    [[ $BOOTLOADER == grub ]] && OPT_PKGS+=(grub-btrfs inotify-tools)
  fi
  [[ $AUR_HELPER != none ]] && OPT_PKGS+=(base-devel git)

  # Virtual machine guest tools
  [[ $VM_TOOLS == yes ]] && case "$VIRT" in
    kvm|qemu) OPT_PKGS+=(qemu-guest-agent); has_desktop && OPT_PKGS+=(spice-vdagent) ;;
    oracle)   if has_desktop; then OPT_PKGS+=(virtualbox-guest-utils); else OPT_PKGS+=(virtualbox-guest-utils-nox); fi ;;
    vmware)   OPT_PKGS+=(open-vm-tools); has_desktop && OPT_PKGS+=(gtkmm3) ;;
    microsoft) OPT_PKGS+=(hyperv) ;;
  esac

  # Desktop
  case "$DESKTOP" in
    kde)      OPT_PKGS+=(plasma-meta sddm konsole dolphin kate ark spectacle gwenview okular kcalc) ;;
    gnome)    OPT_PKGS+=(gnome gdm gnome-tweaks) ;;
    xfce)     OPT_PKGS+=(xfce4 xfce4-goodies lightdm lightdm-gtk-greeter) ;;
    cinnamon) OPT_PKGS+=(cinnamon nemo gnome-terminal lightdm lightdm-gtk-greeter) ;;
    mate)     OPT_PKGS+=(mate mate-extra lightdm lightdm-gtk-greeter) ;;
    lxqt)     OPT_PKGS+=(lxqt breeze-icons sddm) ;;
    hyprland) OPT_PKGS+=(hyprland kitty wofi waybar dunst hyprpolkitagent xdg-desktop-portal-hyprland qt5-wayland qt6-wayland sddm) ;;
    sway)     OPT_PKGS+=(sway swaybg swaylock swayidle foot wmenu waybar mako xdg-desktop-portal-wlr polkit-gnome sddm) ;;
  esac
  if has_desktop; then
    OPT_PKGS+=(xorg-server xorg-xwayland pipewire pipewire-alsa pipewire-pulse pipewire-jack wireplumber
               xdg-user-dirs xdg-utils noto-fonts noto-fonts-emoji ttf-dejavu ttf-liberation)
    [[ $NETWORK == networkmanager ]] && contains "$DESKTOP" xfce mate lxqt hyprland sway && OPT_PKGS+=(network-manager-applet)
  fi
  [[ $LAPTOP_POWER == yes ]] && OPT_PKGS+=(power-profiles-daemon)
  if [[ $DESKTOP_APPS == yes ]]; then
    OPT_PKGS+=(firefox vlc gst-plugins-good gst-plugins-bad gst-plugins-ugly gst-libav ffmpeg)
  fi
  OPT_PKGS+=("${GPU_PKGS[@]}")
  if [[ $BLUETOOTH == yes ]]; then
    OPT_PKGS+=(bluez bluez-utils)
    contains "$DESKTOP" xfce mate lxqt hyprland sway && OPT_PKGS+=(blueman)
  fi
  if [[ $PRINTING == yes ]]; then
    OPT_PKGS+=(cups cups-pdf)
    has_desktop && OPT_PKGS+=(system-config-printer)
  fi
  [[ $FLATPAK == yes ]] && OPT_PKGS+=(flatpak)

  local p
  # shellcheck disable=SC2086
  for p in $EXTRA_PACKAGES; do OPT_PKGS+=("$p"); done

  # De-duplicate while keeping order
  local -A seen=()
  local -a out=()
  for p in "${CORE_PKGS[@]}"; do [[ -n ${seen[$p]+x} ]] || { seen[$p]=1; out+=("$p"); }; done
  CORE_PKGS=("${out[@]}")
  out=()
  for p in "${OPT_PKGS[@]}"; do [[ -n ${seen[$p]+x} ]] || { seen[$p]=1; out+=("$p"); }; done
  OPT_PKGS=("${out[@]}")
}

# Drops optional packages that do not exist in the repos (so one renamed
# package can't break the whole install); missing core packages are fatal.
validate_packages() {
  local p missing=() kept=()
  for p in "${CORE_PKGS[@]}"; do
    pacman -Si "$p" >/dev/null 2>&1 || pacman -Sg "$p" >/dev/null 2>&1 || missing+=("$p")
  done
  ((${#missing[@]} == 0)) || die "Required packages not found in the repositories: ${missing[*]}"
  for p in "${OPT_PKGS[@]}"; do
    if pacman -Si "$p" >/dev/null 2>&1 || pacman -Sg "$p" >/dev/null 2>&1; then
      kept+=("$p")
    else
      warn "Package '$p' was not found in the repositories - skipping it."
      WARNINGS+=("Package '$p' not found - skipped")
    fi
  done
  OPT_PKGS=("${kept[@]}")
}

collect_services() {
  SERVICES=()
  [[ $TIME_SYNC == yes ]] && SERVICES+=(systemd-timesyncd.service)
  [[ $TRIM == yes ]] && SERVICES+=(fstrim.timer)
  [[ $CACHE_CLEANUP == yes ]] && SERVICES+=(paccache.timer)
  [[ $MIRROR_REFRESH == yes ]] && SERVICES+=(reflector.timer)
  if [[ $NETWORK == networkmanager ]]; then
    SERVICES+=(NetworkManager.service)
  else
    SERVICES+=(systemd-networkd.service systemd-resolved.service iwd.service)
  fi
  [[ $SSH == yes ]] && SERVICES+=(sshd.service)
  [[ $FIREWALL == yes ]] && SERVICES+=(firewalld.service)
  [[ $FAIL2BAN == yes ]] && SERVICES+=(fail2ban.service)
  [[ $BLUETOOTH == yes ]] && SERVICES+=(bluetooth.service)
  [[ $PRINTING == yes ]] && SERVICES+=(cups.socket)
  [[ $SNAPPER == yes ]] && SERVICES+=(snapper-timeline.timer snapper-cleanup.timer)
  [[ $SNAPPER == yes && $BOOTLOADER == grub ]] && SERVICES+=(grub-btrfsd.service)
  [[ $VM_TOOLS == yes ]] && case "$VIRT" in
    kvm|qemu) SERVICES+=(qemu-guest-agent.service) ;;
    oracle)   SERVICES+=(vboxservice.service) ;;
    vmware)   SERVICES+=(vmtoolsd.service) ;;
    microsoft) SERVICES+=(hv_kvp_daemon.service hv_vss_daemon.service) ;;
  esac
  [[ $LAPTOP_POWER == yes ]] && SERVICES+=(power-profiles-daemon.service)
  case "$DESKTOP" in
    kde|lxqt|hyprland|sway) SERVICES+=(sddm.service) ;;
    gnome)                  SERVICES+=(gdm.service) ;;
    xfce|cinnamon|mate)     SERVICES+=(lightdm.service) ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
#  Summary
# ---------------------------------------------------------------------------
enabled_tweaks() {
  local v out=()
  for v in MICROCODE LINUX_FIRMWARE BASIC_TOOLS TIME_SYNC TRIM PACMAN_TWEAKS CACHE_CLEANUP MIRROR_REFRESH \
           QUIET_BOOT COPY_WIFI VM_TOOLS LAPTOP_POWER UEFI_FALLBACK; do
    [[ ${!v-} == yes ]] && out+=("${v,,}")
  done
  echo "${out[*]:-none}"
}

show_summary() {
  local l
  MULTILIB_PREVIEW=$MULTILIB
  resolve_gpu_driver
  build_package_list
  collect_services

  section 'Installation summary'
  printf '  %-20s %s\n' \
    'Disk' "$DISK ($(human_bytes "$(lsblk -dbno SIZE "$DISK")"))" \
    'Mode' "$([[ $INSTALL_MODE == erase ]] && echo "${C_RED}${C_BOLD}ERASE ENTIRE DISK${C_RESET}" || echo 'Install into free space (keep existing data)')" \
    'Boot mode' "${BOOT_MODE^^}" \
    'Filesystem' "$FILESYSTEM$([[ $ENCRYPT == yes ]] && echo ' on LUKS2 encryption')$([[ $SNAPPER == yes ]] && echo ', snapper snapshots')" \
    'Swap' "${SWAP_SIZE} GiB partition$([[ $ENCRYPT == yes ]] && echo ' (encrypted, random key each boot)' || true)" \
    'Kernel' "$KERNEL$([[ $LTS_FALLBACK == yes ]] && echo ' + linux-lts')$([[ $KERNEL_HEADERS == yes ]] && echo ' (with headers)')" \
    'Bootloader' "$BOOTLOADER$([[ $OS_PROBER == yes ]] && echo ' + detect other OSes')$([[ $REMOVABLE == yes ]] && echo ' (portable: fallback path, no NVRAM entry)')" \
    'Hostname' "$HOST_NAME" \
    'Timezone / locale' "$TIMEZONE / $LOCALE / keymap $KEYMAP" \
    'User' "$USER_NAME (shell: $USER_SHELL, sudo: $USER_SUDO)" \
    'Root password' "$([[ $ROOT_SAME_PASSWORD == yes ]] && echo 'same as user' || echo 'separate')" \
    'Desktop' "$DESKTOP$([[ $DESKTOP_APPS == yes ]] && echo ' + common apps')" \
    'Graphics' "${GPU_DRIVER}${GPU_PKGS[*]:+ (${GPU_PKGS[*]})}" \
    'Network' "$NETWORK, $([[ $IP_MODE == static ]] && echo "static $STATIC_IP via $STATIC_GATEWAY on $STATIC_IFACE (DNS: $STATIC_DNS)" || echo DHCP)" \
    'SSH server' "$([[ $SSH == yes ]] && echo "on, port $SSH_PORT, root login: $SSH_ROOT_LOGIN, password auth: $SSH_PASSWORD_AUTH" || echo off)" \
    'SSH keys' "$([[ -n $SSH_KEYS ]] && echo -n 'pasted key ')$([[ -n $SSH_GITHUB_USER ]] && echo -n "github:$SSH_GITHUB_USER")" \
    'Firewall / fail2ban' "$FIREWALL / $FAIL2BAN" \
    'Bluetooth / printing' "$BLUETOOTH / $PRINTING" \
    'Flatpak / multilib' "$FLATPAK / $MULTILIB" \
    'AUR helper' "$AUR_HELPER" \
    'Mirrors' "${MIRROR_COUNTRY:-worldwide}" \
    'Extra packages' "${EXTRA_PACKAGES:--}" \
    'Kernel parameters' "${KERNEL_PARAMS:--}" \
    'Optional tweaks' "$(enabled_tweaks)"
  echo
  echo "  ${C_BOLD}Partition plan:${C_RESET}"
  for l in "${LAYOUT_DESC[@]}"; do echo "    $l"; done
  if has_desktop && ((ROOT_SIZE_GIB > 0 && ROOT_SIZE_GIB < RECOMMENDED_DESKTOP_ROOT_GIB)); then
    warn "Only ${ROOT_SIZE_GIB} GiB for root; ${RECOMMENDED_DESKTOP_ROOT_GIB}+ GiB is recommended for a desktop."
  fi
  echo
  echo "  ${C_BOLD}Packages (${#CORE_PKGS[@]} core + ${#OPT_PKGS[@]} extra):${C_RESET}"
  printf '%s\n' "${CORE_PKGS[*]} ${OPT_PKGS[*]}" | fold -s -w 90 | sed 's/^/    /'
  echo "  ${C_BOLD}Services enabled:${C_RESET}"
  printf '%s\n' "${SERVICES[*]}" | fold -s -w 90 | sed 's/^/    /'
  echo
}

confirm_install() {
  local ans path
  if ((DRY_RUN)); then
    info 'Dry run finished - nothing was changed.'
    if ((!UNATTENDED)); then
      read -r -p 'Save these answers to a config file? Path (blank = no): ' path || true
      if [[ -n $path ]]; then write_config "$path"; info "Saved to $path (passwords are not saved)."; fi
    fi
    exit 0
  fi
  if ((UNATTENDED)); then
    is_yes "${CONFIRM:-no}" || die 'Unattended mode needs CONFIRM=yes in the config file before it will write to the disk.'
    warn "Unattended mode: installing to $DISK in 5 seconds (Ctrl+C to abort)..."
    sleep 5
    return 0
  fi
  while true; do
    echo "  ${C_BOLD}1)${C_RESET} Install now"
    echo "  ${C_BOLD}2)${C_RESET} Change my answers (start the questions again)"
    echo "  ${C_BOLD}3)${C_RESET} Save answers to a config file"
    echo "  ${C_BOLD}4)${C_RESET} Quit without changing anything"
    read -r -p 'Choice: ' ans || die 'Input closed.'
    case "$ans" in
      1)
        if [[ $INSTALL_MODE == erase ]]; then
          printf '%sALL DATA ON %s WILL BE DESTROYED.%s\n' "$C_RED$C_BOLD" "$DISK" "$C_RESET"
        fi
        read -r -p "Type YES (in capitals) to start: " ans || die 'Input closed.'
        [[ $ans == YES ]] && return 0
        echo 'Not confirmed.' ;;
      2) return 1 ;;
      3)
        read -r -p 'Path [/root/arch-install.conf]: ' path || true
        path=${path:-/root/arch-install.conf}
        write_config "$path" && info "Saved to $path (passwords are not saved)." ;;
      4) echo 'Nothing was changed. Bye!'; exit 0 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
#  Installation steps
# ---------------------------------------------------------------------------
prepare_live_env() {
  step 'Preparing the live environment'
  local i
  if [[ -d /run/systemd/system && -d /run/archiso ]]; then
    sub 'Waiting for the ISO keyring and mirror setup to finish...'
    for i in $(seq 1 120); do
      [[ $(systemctl is-active pacman-init.service 2>/dev/null) == @(active|failed) ]] && break
      sleep 1
    done
    for i in $(seq 1 120); do
      [[ $(systemctl is-active reflector.service 2>/dev/null) == activating ]] || break
      sleep 1
    done
  fi
  if [[ ! -s /etc/pacman.d/gnupg/pubring.gpg && ! -d /etc/pacman.d/gnupg/public-keys.d ]]; then
    sub 'Initializing the pacman keyring...'
    pacman-key --init
    pacman-key --populate archlinux
  fi

  sed -i -E 's/^#?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
  if [[ $MULTILIB == yes ]] && ! grep -q '^\[multilib\]' /etc/pacman.conf; then
    sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
  fi

  if [[ -n $MIRROR_COUNTRY ]] && command -v reflector >/dev/null; then
    sub "Ranking the fastest HTTPS mirrors in $MIRROR_COUNTRY..."
    cp /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.iso-backup
    if ! reflector --country "$MIRROR_COUNTRY" --protocol https --age 24 --latest 15 --sort rate \
         --download-timeout 5 --save /etc/pacman.d/mirrorlist 2>&1 | tail -n 3; then
      warn 'reflector failed; keeping the default mirror list.'
      cp /etc/pacman.d/mirrorlist.iso-backup /etc/pacman.d/mirrorlist
    fi
    if ! grep -q '^Server' /etc/pacman.d/mirrorlist; then
      cp /etc/pacman.d/mirrorlist.iso-backup /etc/pacman.d/mirrorlist
    fi
  fi

  sub 'Refreshing package databases and the Arch keyring...'
  pacman -Sy --noconfirm --needed archlinux-keyring
  sub 'Checking that every selected package exists...'
  validate_packages
}


partition_disk() {
  step "Partitioning $DISK"
  local sw i line script='' s sectors
  # Only deactivate swap that lives on the target disk.
  for sw in $(lsblk -nrpo NAME "$DISK"); do swapoff "$sw" 2>/dev/null || true; done

  if [[ $INSTALL_MODE == erase ]]; then
    sub 'Wiping old signatures and partition table...'
    local p
    for p in $(lsblk -nrpo NAME "$DISK" | tail -n +2); do wipefs -af "$p" >/dev/null 2>&1 || true; done
    wipefs -af "$DISK" >/dev/null
    script="label: $DISK_LABEL"$'\n'
    for i in "${!ROLES[@]}"; do
      line=''
      ((SIZES_MIB[i] > 0)) && line+="size=${SIZES_MIB[i]}MiB, "
      line+="type=$(role_type "${ROLES[i]}")"
      [[ $DISK_LABEL == gpt ]] && line+=", name=\"Arch-${ROLES[i]}\""
      [[ $DISK_LABEL == dos && ${ROLES[i]} == boot ]] && line+=', bootable'
      script+="$line"$'\n'
    done
    sfdisk --wipe always --wipe-partitions always "$DISK" <<<"$script"
  else
    s=$FREE_START
    for i in "${!ROLES[@]}"; do
      if ((SIZES_MIB[i] > 0)); then
        sectors=$((SIZES_MIB[i] * 1024 * 1024 / SECTOR_SIZE))
      else
        sectors=$((FREE_START + FREE_SECTORS - s))
      fi
      line="$(part_path "$DISK" "${NUMS[i]}") : start=$s, size=$sectors, type=$(role_type "${ROLES[i]}")"
      [[ $DISK_LABEL == gpt ]] && line+=", name=\"Arch-${ROLES[i]}\""
      script+="$line"$'\n'
      s=$((s + sectors))
    done
    sfdisk --append --wipe-partitions always "$DISK" <<<"$script"
  fi
  reload_partitions "$DISK"
  local part
  for part in "$EFI_PART" "$BIOSBOOT_PART" "$BOOT_PART" "$SWAP_PART" "$ROOT_PART"; do
    [[ -n $part ]] && wait_for_block "$part"
  done
  lsblk -o NAME,SIZE,TYPE,PARTTYPENAME "$DISK" | sed 's/^/    /'
}

format_and_mount() {
  step 'Creating filesystems'
  if [[ -n $EFI_PART ]]; then
    sub "EFI partition $EFI_PART -> FAT32"
    mkfs.fat -F 32 -n ARCHEFI "$EFI_PART" >/dev/null
  fi
  if [[ -n $BOOT_PART ]]; then
    sub "Boot partition $BOOT_PART -> ext4"
    mkfs.ext4 -q -F -L archboot "$BOOT_PART"
  fi
  if [[ $ENCRYPT == yes ]]; then
    sub "Swap partition $SWAP_PART -> encrypted with a fresh random key at every boot"
    wipefs -af "$SWAP_PART" >/dev/null
  else
    sub "Swap partition $SWAP_PART -> swap"
    mkswap -L archswap "$SWAP_PART" >/dev/null
  fi

  ROOT_DEV=$ROOT_PART
  local TRIM_LUKS_FLAGS=''
  [[ $TRIM == yes ]] && TRIM_LUKS_FLAGS='--allow-discards --persistent'
  if [[ $ENCRYPT == yes ]]; then
    # On UEFI, /boot lives inside the encrypted root, so GRUB must unlock it: GRUB only
    # supports the pbkdf2 key-derivation function. On BIOS, /boot is separate -> argon2id.
    local kdf=argon2id
    is_uefi && kdf=pbkdf2
    sub "Encrypting $ROOT_PART with LUKS2 ($kdf)..."
    printf '%s' "$LUKS_PASSWORD" | cryptsetup luksFormat --type luks2 --batch-mode --label ArchLUKS \
      --pbkdf "$kdf" --key-file=- "$ROOT_PART"
    printf '%s' "$LUKS_PASSWORD" | cryptsetup open ${TRIM_LUKS_FLAGS} --key-file=- "$ROOT_PART" "$CRYPT_NAME"
    ROOT_DEV=/dev/mapper/$CRYPT_NAME
    [[ $TRIM == yes ]] && sub 'TRIM allowed through encryption (stored in the LUKS header)'
  fi

  sub "Root $ROOT_DEV -> $FILESYSTEM"
  case "$FILESYSTEM" in
    ext4)  mkfs.ext4 -q -F -L archroot "$ROOT_DEV" ;;
    btrfs) mkfs.btrfs -q -f -L archroot "$ROOT_DEV" ;;
  esac

  step 'Mounting'
  if [[ $FILESYSTEM == btrfs ]]; then
    local sv opts='noatime,compress=zstd:1,space_cache=v2'
    mount "$ROOT_DEV" "$MNT"
    for sv in @ @home @log @pkg; do btrfs subvolume create "$MNT/$sv" >/dev/null; done
    umount "$MNT"
    mount -o "$opts,subvol=@" "$ROOT_DEV" "$MNT"
    mkdir -p "$MNT"/{home,var/log,var/cache/pacman/pkg}
    mount -o "$opts,subvol=@home" "$ROOT_DEV" "$MNT/home"
    mount -o "$opts,subvol=@log" "$ROOT_DEV" "$MNT/var/log"
    mount -o "$opts,subvol=@pkg" "$ROOT_DEV" "$MNT/var/cache/pacman/pkg"
    sub 'Btrfs subvolumes: @ (/), @home, @log (/var/log), @pkg (pacman cache)'
  else
    mount -o noatime "$ROOT_DEV" "$MNT"
  fi
  if is_uefi; then
    mkdir -p "$MNT/boot/efi"
    mount -o fmask=0077,dmask=0077 "$EFI_PART" "$MNT/boot/efi"
  else
    mkdir -p "$MNT/boot"
    mount "$BOOT_PART" "$MNT/boot"
  fi
  findmnt -R "$MNT" -o TARGET,SOURCE,FSTYPE | sed 's/^/    /'
}

install_base() {
  step "Installing packages (${#CORE_PKGS[@]} core + ${#OPT_PKGS[@]} extra) - this takes a while"
  # Written before pacstrap so mkinitcpio does not warn about a missing keymap.
  mkdir -p "$MNT/etc"
  printf 'KEYMAP=%s\n' "$KEYMAP" > "$MNT/etc/vconsole.conf"
  pacstrap -K "$MNT" "${CORE_PKGS[@]}" "${OPT_PKGS[@]}"
  stop_gpg_agents
}

# pacman's keyring setup leaves gpg-agent running inside the target, which keeps it busy.
stop_gpg_agents() {
  gpgconf --homedir "$MNT/etc/pacman.d/gnupg" --kill all 2>/dev/null || true
  [[ -x $MNT/usr/bin/gpgconf ]] && in_chroot gpgconf --homedir /etc/pacman.d/gnupg --kill all 2>/dev/null || true
  return 0
}

make_swap_and_fstab() {
  step 'Swap and fstab'
  # genfstab also lists every swap active on the live system; drop those and add ours below.
  genfstab -U "$MNT" | awk '$3 != "swap"' > "$MNT/etc/fstab"
  # Pin subvolumes by name only, so snapshot rollbacks keep working.
  [[ $FILESYSTEM == btrfs ]] && sed -i -E 's/,subvolid=[0-9]+//' "$MNT/etc/fstab"
  if [[ $ENCRYPT == yes ]]; then
    local partuuid
    partuuid=$(blkid -s PARTUUID -o value "$SWAP_PART")
    [[ -n $partuuid ]] || die "Could not read the PARTUUID of $SWAP_PART."
    printf '# Swap, re-encrypted with a random key at every boot (no hibernation)\ncryptswap PARTUUID=%s /dev/urandom swap,cipher=aes-xts-plain64,size=512,sector-size=4096\n' \
      "$partuuid" >> "$MNT/etc/crypttab"
    printf '\n# swap partition (encrypted)\n/dev/mapper/cryptswap none swap defaults 0 0\n' >> "$MNT/etc/fstab"
  else
    printf '\n# swap partition\nUUID=%s none swap defaults 0 0\n' "$(blkid -s UUID -o value "$SWAP_PART")" >> "$MNT/etc/fstab"
  fi
  sub "Swap: $SWAP_PART (${SWAP_SIZE} GiB)"
  sed 's/^/    /' "$MNT/etc/fstab" | grep -v '^    #' | grep -v '^    $' || true
}

xkb_layout_for() {
  case "$1" in
    uk) echo gb ;;
    de-latin1*|de) echo de ;;
    fr-latin1*|fr|fr-pc) echo fr ;;
    *) echo "${1%%-*}" ;;
  esac
}

configure_system() {
  step 'Configuring the system'
  sub "Timezone $TIMEZONE, locale $LOCALE, keymap $KEYMAP, hostname $HOST_NAME"
  in_chroot ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
  # Hardware clock keeps UTC (same result as 'hwclock --systohc', without touching the RTC now).
  printf '0.0 0 0.0\n0\nUTC\n' > "$MNT/etc/adjtime"

  local l
  for l in "$LOCALE" en_US.UTF-8; do
    sed -i "s/^#\s*${l//./\\.} /${l} /" "$MNT/etc/locale.gen"
  done
  in_chroot locale-gen >/dev/null
  printf 'LANG=%s\n' "$LOCALE" > "$MNT/etc/locale.conf"
  printf 'KEYMAP=%s\n' "$KEYMAP" > "$MNT/etc/vconsole.conf"

  echo "$HOST_NAME" > "$MNT/etc/hostname"
  cat > "$MNT/etc/hosts" <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST_NAME.localdomain $HOST_NAME
EOF

  if has_desktop; then
    mkdir -p "$MNT/etc/X11/xorg.conf.d"
    cat > "$MNT/etc/X11/xorg.conf.d/00-keyboard.conf" <<EOF
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "$(xkb_layout_for "$KEYMAP")"
EndSection
EOF
  fi

  local pc=$MNT/etc/pacman.conf
  if [[ $PACMAN_TWEAKS == yes ]]; then
    sub 'Tuning pacman (colors, parallel downloads)'
    sed -i -E 's/^#Color/Color/; s/^#?ParallelDownloads.*/ParallelDownloads = 10/; s/^#VerbosePkgLists/VerbosePkgLists/' "$pc"
    grep -q '^ILoveCandy' "$pc" || sed -i '/^Color/a ILoveCandy' "$pc"
  fi
  if [[ $MULTILIB == yes ]]; then
    sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' "$pc"
    sub 'multilib repository enabled'
  fi

  [[ $MIRROR_REFRESH == yes ]] || return 0
  mkdir -p "$MNT/etc/xdg/reflector"
  {
    echo '# Used by reflector.timer to refresh the mirror list weekly'
    echo '--save /etc/pacman.d/mirrorlist'
    echo '--protocol https'
    [[ -n $MIRROR_COUNTRY ]] && echo "--country $MIRROR_COUNTRY"
    echo '--latest 10'
    echo '--sort rate'
  } > "$MNT/etc/xdg/reflector/reflector.conf"
}

configure_initramfs() {
  step 'Building the initramfs'
  local conf=$MNT/etc/mkinitcpio.conf hooks
  hooks=$(grep -E '^HOOKS=' "$conf")
  if [[ $REMOVABLE == yes ]]; then
    # Keep every driver in the initramfs so the drive boots on other hardware.
    sed -i -E '/^HOOKS=/ s/ autodetect//' "$conf"
    hooks=$(grep -E '^HOOKS=' "$conf")
    sub 'Portable install: autodetect hook removed so all storage drivers are included'
  fi
  if [[ $ENCRYPT == yes ]]; then
    if [[ $hooks =~ [\(\ ]systemd[\ \)] ]]; then
      [[ $hooks == *sd-encrypt* ]] || sed -i -E '/^HOOKS=/ s/ filesystems/ sd-encrypt filesystems/' "$conf"
    else
      [[ $hooks == *" encrypt "* ]] || sed -i -E '/^HOOKS=/ s/ filesystems/ encrypt filesystems/' "$conf"
    fi
    sub "Added the encryption hook: $(grep -E '^HOOKS=' "$conf")"
    if is_uefi; then
      # GRUB asks for the passphrase to read /boot; a key file inside the (encrypted)
      # initramfs then unlocks root again so you only type it once.
      local key=/etc/cryptsetup-keys.d/$CRYPT_NAME.key
      install -d -m 700 "$MNT/etc/cryptsetup-keys.d"
      dd if=/dev/urandom of="$MNT$key" bs=512 count=4 status=none
      chmod 600 "$MNT$key"
      printf '%s' "$LUKS_PASSWORD" | cryptsetup luksAddKey --batch-mode --pbkdf pbkdf2 --key-file=- "$ROOT_PART" "$MNT$key"
      sed -i -E "s|^FILES=\(\)|FILES=($key)|; s|^FILES=\((.+)\)|FILES=(\1 $key)|" "$conf"
      grep -q "^FILES=.*$key" "$conf" || echo "FILES=($key)" >> "$conf"
      sub 'Key file added to the initramfs so the passphrase is asked only once (by GRUB)'
    fi
  elif [[ ! $hooks =~ [\(\ ]systemd[\ \)] && $hooks != *" resume "* ]]; then
    sed -i -E '/^HOOKS=/ s/ filesystems/ resume filesystems/' "$conf"
  fi
  in_chroot mkinitcpio -P
  chmod 600 "$MNT"/boot/initramfs-*.img
}

configure_users() {
  step 'Creating users'
  local groups=wheel shell_path=/bin/bash
  case "$USER_SHELL" in
    zsh)  shell_path=/usr/bin/zsh ;;
    fish) shell_path=/usr/bin/fish ;;
  esac
  [[ $USER_SUDO == none ]] && groups=''
  in_chroot useradd -m ${groups:+-G "$groups"} -s "$shell_path" "$USER_NAME"
  printf '%s:%s\n' "$USER_NAME" "$USER_PASSWORD" | in_chroot chpasswd
  printf 'root:%s\n' "$ROOT_PASSWORD" | in_chroot chpasswd
  sub "User $USER_NAME created (shell $shell_path)"

  if [[ $USER_SUDO != none ]]; then
    local rule='%wheel ALL=(ALL:ALL) ALL'
    [[ $USER_SUDO == nopasswd ]] && rule='%wheel ALL=(ALL:ALL) NOPASSWD: ALL'
    printf '# Created by Simple Arch Installer\n%s\n' "$rule" > "$MNT/etc/sudoers.d/10-wheel"
    chmod 440 "$MNT/etc/sudoers.d/10-wheel"
    in_chroot visudo -cf /etc/sudoers.d/10-wheel >/dev/null
    sub "sudo enabled for the wheel group ($USER_SUDO)"
  fi

  if [[ $USER_SHELL == zsh ]]; then
    cat > "$MNT/home/$USER_NAME/.zshrc.local" <<'EOF'
# Loaded by grml-zsh-config
[[ -r /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh ]] && source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh
[[ -r /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]] && source /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh
EOF
    in_chroot chown "$USER_NAME:$USER_NAME" "/home/$USER_NAME/.zshrc.local"
  fi
  has_desktop && in_chroot sudo -u "$USER_NAME" xdg-user-dirs-update >/dev/null 2>&1 || true
}

configure_network() {
  step 'Configuring the network'
  if [[ $NETWORK == networkd ]]; then
    mkdir -p "$MNT/etc/systemd/network"
    cat > "$MNT/etc/systemd/network/20-wired.network" <<'EOF'
[Match]
Name=en* eth*

[Link]
RequiredForOnline=routable

[Network]
DHCP=yes
MulticastDNS=yes

[DHCPv4]
RouteMetric=100
EOF
    cat > "$MNT/etc/systemd/network/25-wireless.network" <<'EOF'
[Match]
Name=wl*

[Link]
RequiredForOnline=routable

[Network]
DHCP=yes
IgnoreCarrierLoss=3s

[DHCPv4]
RouteMetric=600
EOF
    sub 'systemd-networkd: DHCP on wired and Wi-Fi, iwd for Wi-Fi, systemd-resolved for DNS'
  else
    sub 'NetworkManager enabled (use nmtui or nmcli to connect)'
  fi

  # Carry Wi-Fi networks you connected to in the live ISO over to the new system.
  [[ $COPY_WIFI == yes ]] || return 0
  local f ssid pass n=0
  for f in /var/lib/iwd/*.psk; do
    ssid=$(basename "$f" .psk)
    if [[ $NETWORK == networkd ]]; then
      mkdir -p "$MNT/var/lib/iwd"
      cp "$f" "$MNT/var/lib/iwd/"
      chmod 600 "$MNT/var/lib/iwd/$(basename "$f")"
      n=$((n + 1))
    else
      [[ $ssid == =* ]] && continue   # hex-encoded SSIDs are skipped
      pass=$(sed -n 's/^Passphrase=//p' "$f")
      [[ -n $pass ]] || continue
      mkdir -p "$MNT/etc/NetworkManager/system-connections"
      cat > "$MNT/etc/NetworkManager/system-connections/$ssid.nmconnection" <<EOF
[connection]
id=$ssid
type=wifi

[wifi]
mode=infrastructure
ssid=$ssid

[wifi-security]
key-mgmt=wpa-psk
psk=$pass

[ipv4]
method=auto

[ipv6]
method=auto
EOF
      chmod 600 "$MNT/etc/NetworkManager/system-connections/$ssid.nmconnection"
      n=$((n + 1))
    fi
  done
  ((n > 0)) && sub "Copied $n Wi-Fi network(s) from the live ISO"
  configure_static_ip
  return 0
}

configure_static_ip() {
  [[ $IP_MODE == static ]] || return 0
  local d dns_nm='' dns_nd=''
  for d in ${STATIC_DNS//,/ }; do dns_nm+="$d;"; dns_nd+="DNS=$d"$'\n'; done
  if [[ $NETWORK == networkd ]]; then
    # 10- sorts before the generic 20-wired.network, so this file wins for that interface.
    cat > "$MNT/etc/systemd/network/10-static-$STATIC_IFACE.network" <<EOF
[Match]
Name=$STATIC_IFACE

[Link]
RequiredForOnline=routable

[Network]
Address=$STATIC_IP
Gateway=$STATIC_GATEWAY
${dns_nd}IPv6AcceptRA=yes
EOF
  else
    mkdir -p "$MNT/etc/NetworkManager/system-connections"
    local f=$MNT/etc/NetworkManager/system-connections/static-$STATIC_IFACE.nmconnection
    cat > "$f" <<EOF
[connection]
id=static-$STATIC_IFACE
type=ethernet
interface-name=$STATIC_IFACE
autoconnect=true
autoconnect-priority=100

[ipv4]
method=manual
address1=$STATIC_IP,$STATIC_GATEWAY
dns=$dns_nm
ignore-auto-dns=true

[ipv6]
method=auto
EOF
    chmod 600 "$f"
  fi
  sub "Static IP $STATIC_IP on $STATIC_IFACE (gateway $STATIC_GATEWAY, DNS $STATIC_DNS)"
}

fetch_github_keys() {
  curl -fsS --max-time 15 "https://github.com/$SSH_GITHUB_USER.keys"
}

configure_ssh() {
  [[ $SSH == yes ]] || return 0
  step 'Configuring the SSH server'
  local cfg=$MNT/etc/ssh/sshd_config root_login authkeys=''
  case "$SSH_ROOT_LOGIN" in
    yes)  root_login=yes ;;
    keys) root_login=prohibit-password ;;
    *)    root_login=no ;;
  esac
  if ! grep -qE '^Include /etc/ssh/sshd_config.d/\*\.conf' "$cfg"; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$cfg"
  fi
  mkdir -p "$MNT/etc/ssh/sshd_config.d"
  cat > "$MNT/etc/ssh/sshd_config.d/10-installer.conf" <<EOF
# Created by Simple Arch Installer
Port $SSH_PORT
PermitRootLogin $root_login
PasswordAuthentication $SSH_PASSWORD_AUTH
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 4
LoginGraceTime 30
X11Forwarding no
EOF

  [[ -n $SSH_KEYS ]] && authkeys+="$SSH_KEYS"$'\n'
  if [[ -n $SSH_GITHUB_USER ]]; then
    local gh
    if gh=$(fetch_github_keys) && [[ -n $gh ]]; then
      authkeys+="$gh"$'\n'
      sub "Imported $(grep -c . <<<"$gh") key(s) from github.com/$SSH_GITHUB_USER"
    else
      warn "Could not fetch SSH keys for GitHub user '$SSH_GITHUB_USER'."
      WARNINGS+=("GitHub SSH keys for '$SSH_GITHUB_USER' could not be imported")
    fi
  fi
  if [[ -n $authkeys ]]; then
    install -d -m 700 -o 0 -g 0 "$MNT/root/.ssh"
    install -d -m 700 "$MNT/home/$USER_NAME/.ssh"
    printf '%s' "$authkeys" > "$MNT/home/$USER_NAME/.ssh/authorized_keys"
    chmod 600 "$MNT/home/$USER_NAME/.ssh/authorized_keys"
    in_chroot chown -R "$USER_NAME:$USER_NAME" "/home/$USER_NAME/.ssh"
    if [[ $SSH_ROOT_LOGIN != no ]]; then
      printf '%s' "$authkeys" > "$MNT/root/.ssh/authorized_keys"
      chmod 600 "$MNT/root/.ssh/authorized_keys"
    fi
    sub "Authorized keys installed for $USER_NAME$([[ $SSH_ROOT_LOGIN != no ]] && echo ' and root')"
  fi

  in_chroot ssh-keygen -A >/dev/null
  in_chroot sshd -t
  sub "sshd: port $SSH_PORT, PermitRootLogin $root_login, PasswordAuthentication $SSH_PASSWORD_AUTH"
}

configure_firewall() {
  [[ $FIREWALL == yes ]] || return 0
  if [[ $SSH == yes && $SSH_PORT != 22 ]]; then
    in_chroot firewall-offline-cmd --remove-service=ssh >/dev/null
    in_chroot firewall-offline-cmd --add-port="$SSH_PORT/tcp" >/dev/null
  elif [[ $SSH != yes ]]; then
    in_chroot firewall-offline-cmd --remove-service=ssh >/dev/null
  fi
  sub "firewalld enabled (allowed in: $([[ $SSH == yes ]] && echo "SSH on port $SSH_PORT, ")DHCPv6 client)"
}

configure_fail2ban() {
  [[ $FAIL2BAN == yes ]] || return 0
  mkdir -p "$MNT/etc/fail2ban/jail.d"
  cat > "$MNT/etc/fail2ban/jail.d/sshd.local" <<EOF
# Created by Simple Arch Installer
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
banaction = nftables-multiport
banaction_allports = nftables-allports

[sshd]
enabled = true
port    = $SSH_PORT
backend = systemd
EOF
  sub 'fail2ban: 5 failed SSH logins in 10 minutes -> banned for 1 hour'
}

configure_snapper() {
  [[ $SNAPPER == yes ]] || return 0
  in_chroot snapper --no-dbus -c root create-config /
  sed -i -E \
    -e 's/^TIMELINE_LIMIT_HOURLY=.*/TIMELINE_LIMIT_HOURLY="5"/' \
    -e 's/^TIMELINE_LIMIT_DAILY=.*/TIMELINE_LIMIT_DAILY="7"/' \
    -e 's/^TIMELINE_LIMIT_WEEKLY=.*/TIMELINE_LIMIT_WEEKLY="2"/' \
    -e 's/^TIMELINE_LIMIT_MONTHLY=.*/TIMELINE_LIMIT_MONTHLY="1"/' \
    -e 's/^TIMELINE_LIMIT_YEARLY=.*/TIMELINE_LIMIT_YEARLY="0"/' \
    -e "s/^ALLOW_GROUPS=.*/ALLOW_GROUPS=\"wheel\"/" \
    "$MNT/etc/snapper/configs/root"
  in_chroot snapper --no-dbus -c root create --description 'Fresh install' >/dev/null
  sub 'snapper: hourly/daily timeline snapshots + automatic snapshots around every pacman transaction'
}

enable_services() {
  step 'Enabling services'
  local s ok=() failed=()
  for s in "${SERVICES[@]}"; do
    if in_chroot systemctl enable "$s" >/dev/null 2>&1; then ok+=("$s"); else failed+=("$s"); fi
  done
  sub "Enabled: ${ok[*]}"
  if ((${#failed[@]})); then
    warn "Could not enable: ${failed[*]}"
    WARNINGS+=("Services not enabled: ${failed[*]}")
  fi
  # NetworkManager's wait-online slows boot for no benefit on desktops.
  [[ $NETWORK == networkmanager ]] && has_desktop && in_chroot systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1 || true
  return 0
}


# Extra parameters for GRUB_CMDLINE_LINUX (grub-mkconfig adds root= and btrfs subvol itself).
kernel_cmdline_root() {
  local luks_uuid params='' key=/etc/cryptsetup-keys.d/$CRYPT_NAME.key
  if [[ $ENCRYPT == yes ]]; then
    luks_uuid=$(blkid -s UUID -o value "$ROOT_PART")
    if grep -qE '^HOOKS=.*sd-encrypt' "$MNT/etc/mkinitcpio.conf"; then
      params="rd.luks.name=$luks_uuid=$CRYPT_NAME"
      is_uefi && params+=" rd.luks.key=$luks_uuid=$key"
    else
      params="cryptdevice=UUID=$luks_uuid:$CRYPT_NAME$([[ $TRIM == yes ]] && echo ':allow-discards' || true)"
      is_uefi && params+=" cryptkey=rootfs:$key"
    fi
    params+=" root=/dev/mapper/$CRYPT_NAME"
  else
    # Lets the kernel resume from hibernation in the swap partition.
    params="resume=UUID=$(blkid -s UUID -o value "$SWAP_PART")"
  fi
  echo "$params"
}

write_other_esp_entries() {
  local outf=$MNT/etc/grub.d/25_other_esp esp uuid mp file rel label dir key n=0
  local -A seen=()
  {
    echo '#!/bin/sh'
    echo '# Generated by Simple Arch Installer: bootloaders found on other EFI partitions'
    echo 'exec tail -n +4 "$0"'
  } > "$outf"
  while read -r esp; do
    [[ -b $esp && $esp != "$EFI_PART" ]] || continue
    uuid=$(blkid -s UUID -o value "$esp" 2>/dev/null || true)
    [[ -n $uuid ]] || continue
    mp=$(mktemp -d /tmp/esp-probe.XXXXXX)
    if ! mount -o ro "$esp" "$mp" 2>/dev/null; then rmdir "$mp"; continue; fi
    while IFS= read -r -d '' file; do
      rel=${file#"$mp"}
      label=''
      case "${rel,,}" in
        /efi/microsoft/boot/bootmgfw.efi) label='Windows Boot Manager' ;;
        /efi/*/shimx64.efi)        dir=$(basename "$(dirname "$rel")"); label="${dir^} (shim)" ;;
        /efi/*/grubx64.efi)        dir=$(basename "$(dirname "$rel")"); label="${dir^} (GRUB)" ;;
        /efi/*/systemd-bootx64.efi) dir=$(basename "$(dirname "$rel")"); label="${dir^} (systemd-boot)" ;;
        *) continue ;;
      esac
      key="$uuid:${rel,,}"
      [[ -n ${seen[$key]+x} ]] && continue
      seen[$key]=1
      n=$((n + 1))
      cat >> "$outf" <<EOF
menuentry '$label [$esp]' --class os {
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --fs-uuid --set=root $uuid
    chainloader $rel
}
EOF
    done < <(find "$mp/EFI" -maxdepth 3 -type f -iname '*.efi' -print0 2>/dev/null)
    umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    rmdir "$mp" 2>/dev/null || true
  done < <(lsblk -nrpo NAME,FSTYPE,TYPE | awk '$2 == "vfat" && $3 == "part" {print $1}')
  chmod 755 "$outf"
  ((n > 0)) && sub "Added $n boot entr$( ((n == 1)) && echo y || echo ies) from other EFI partitions"
  return 0
}


install_bootloader() {
  step "Installing the bootloader (GRUB, ${BOOT_MODE^^})"
  local extra='' g=$MNT/etc/default/grub
  [[ $QUIET_BOOT == yes ]] && extra='loglevel=3 quiet'
  [[ -n $KERNEL_PARAMS ]] && extra+=" $KERNEL_PARAMS"
  extra=${extra# }

  set_conf "$g" GRUB_TIMEOUT 5
  set_conf "$g" GRUB_CMDLINE_LINUX_DEFAULT "$extra"
  set_conf "$g" GRUB_CMDLINE_LINUX "$(kernel_cmdline_root)"
  if [[ $ENCRYPT == yes ]] && is_uefi; then
    set_conf "$g" GRUB_ENABLE_CRYPTODISK y
    sub 'GRUB will ask for the disk passphrase (unlocking takes a few seconds)'
  fi
  [[ $OS_PROBER == yes ]] && set_conf "$g" GRUB_DISABLE_OS_PROBER false

  if is_uefi && [[ $REMOVABLE == yes ]]; then
    in_chroot grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --no-nvram --recheck
  elif is_uefi; then
    in_chroot grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$BOOTLOADER_ID" --recheck
    if [[ $UEFI_FALLBACK == yes ]]; then
      # Fallback path, for firmware that forgets its boot entries.
      in_chroot grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --recheck
    fi
    if [[ $INSTALL_MODE == free && $OS_PROBER == yes ]]; then
      write_other_esp_entries
    fi
  else
    in_chroot grub-install --target=i386-pc --recheck "$DISK"
  fi
  in_chroot grub-mkconfig -o /boot/grub/grub.cfg
}

install_aur_helper() {
  [[ $AUR_HELPER != none ]] || return 0
  step "Installing the AUR helper ($AUR_HELPER)"
  local pkg="$AUR_HELPER-bin" tmp_rule=$MNT/etc/sudoers.d/99-installer-tmp
  printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$USER_NAME" > "$tmp_rule"
  chmod 440 "$tmp_rule"
  local rc=0
  in_chroot sudo -u "$USER_NAME" -H bash -c "set -e; d=\$(mktemp -d); cd \"\$d\"; git clone --depth 1 https://aur.archlinux.org/$pkg.git; cd $pkg; makepkg -si --noconfirm; cd /; rm -rf \"\$d\"" || rc=$?
  rm -f "$tmp_rule"
  return "$rc"
}

finish_install() {
  step 'Finishing up'
  local logdir=$MNT/var/log/arch-install
  mkdir -p "$logdir"
  write_config "$logdir/install.conf"
  chmod 600 "$logdir/install.conf"

  if [[ $SSH == yes ]]; then
    HOST_KEYS=$(for f in "$MNT"/etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done 2>/dev/null || true)
  fi

  sync
  cp "$LOG_FILE" "$logdir/install.log" 2>/dev/null || true
  chmod 600 "$logdir/install.log" 2>/dev/null || true

  # Must happen after the last arch-chroot call (arch-chroot bind-mounts resolv.conf).
  if [[ $NETWORK == networkd ]]; then
    ln -sf /run/systemd/resolve/stub-resolv.conf "$MNT/etc/resolv.conf"
  fi

  sub 'Unmounting...'
  stop_gpg_agents
  sync
  if ! umount -R "$MNT" 2>/dev/null; then
    sleep 2
    if ! umount -R "$MNT" 2>/dev/null; then
      warn "Something still uses $MNT; detaching it lazily (it is released when the process exits)."
      umount -Rl "$MNT"
    fi
  fi
  [[ $ENCRYPT == yes ]] && cryptsetup close "$CRYPT_NAME"
  INSTALL_DONE=1
}

final_report() {
  local mins=$(((SECONDS - START_TIME) / 60)) w
  section 'Done!'
  printf '%sArch Linux was installed on %s in %d minute(s).%s\n\n' "$C_GREEN$C_BOLD" "$DISK" "$mins" "$C_RESET"
  echo "  Log in as:      $USER_NAME  (root password: $([[ $ROOT_SAME_PASSWORD == yes ]] && echo 'same as user' || echo 'the one you chose'))"
  has_desktop && echo "  Desktop:        $DESKTOP starts at boot"
  [[ $ENCRYPT == yes ]] && echo '  Encryption:     enter your disk passphrase at boot'
  if [[ $SSH == yes ]]; then
    echo "  SSH:            ssh $([[ $SSH_PORT != 22 ]] && echo "-p $SSH_PORT ")$USER_NAME@$HOST_NAME   $([[ $IP_MODE == static ]] && echo "  or  ssh $([[ $SSH_PORT != 22 ]] && echo "-p $SSH_PORT ")$USER_NAME@${STATIC_IP%/*}" || echo '  (or use the IP address)')"
    [[ $SSH_ROOT_LOGIN == yes ]] && echo "                  ssh $([[ $SSH_PORT != 22 ]] && echo "-p $SSH_PORT ")root@$HOST_NAME   (root login allowed)"
    [[ $SSH_ROOT_LOGIN == keys ]] && echo '                  root may log in with an SSH key'
    if [[ -n ${HOST_KEYS-} ]]; then
      echo '  SSH host key fingerprints (compare on first connect):'
      while IFS= read -r w; do echo "                  $w"; done <<<"$HOST_KEYS"
    fi
  fi
  [[ $SNAPPER == yes ]] && echo "  Snapshots:      'sudo snapper list'$([[ $BOOTLOADER == grub ]] && echo '; they also appear in the GRUB menu')"
  [[ $AUR_HELPER != none ]] && echo "  AUR:            $AUR_HELPER -S <package>"
  echo "  Install log:    /var/log/arch-install/ on the new system (and $LOG_FILE)"
  if ((${#WARNINGS[@]})); then
    echo
    warn 'Some optional parts did not go as planned:'
    for w in "${WARNINGS[@]}"; do echo "    - $w"; done
  fi
  echo
}

after_install() {
  local choice=${AFTER_INSTALL-}
  if [[ -z $choice ]]; then
    ask_choice AFTER_INSTALL 'What now?' reboot \
      reboot   'Reboot into the new system (remove the install media)' \
      poweroff 'Power off' \
      none     'Stay in the live environment'
    choice=$AFTER_INSTALL
  fi
  case "$choice" in
    reboot)   info 'Rebooting in 5 seconds...'; sleep 5; reboot ;;
    poweroff) info 'Powering off in 5 seconds...'; sleep 5; poweroff ;;
    *)        info 'Staying in the live environment. Type "reboot" when ready.' ;;
  esac
}

run_install() {
  INSTALL_STARTED=1
  : > "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  info "Logging to $LOG_FILE"
  STEP_TOTAL=14
  [[ $AUR_HELPER != none ]] && STEP_TOTAL=$((STEP_TOTAL + 1))
  [[ $SSH == yes ]] && STEP_TOTAL=$((STEP_TOTAL + 1))

  prepare_live_env
  partition_disk
  format_and_mount
  install_base
  make_swap_and_fstab
  configure_system
  configure_initramfs
  configure_users
  configure_network
  configure_ssh
  step 'Security and snapshots'
  optional 'Firewall setup' configure_firewall
  optional 'fail2ban setup' configure_fail2ban
  optional 'Snapper setup' configure_snapper
  [[ $FIREWALL == no && $FAIL2BAN == no && $SNAPPER == no ]] && sub 'Nothing to do'
  enable_services
  install_bootloader
  if [[ $AUR_HELPER != none ]]; then optional "AUR helper ($AUR_HELPER)" install_aur_helper; fi
  finish_install
  final_report
}

main() {
  parse_args "$@"
  load_config
  clear 2>/dev/null || true
  banner
  preflight
  while true; do
    ask_questions
    if [[ $EUID -eq 0 || $DRY_RUN -eq 1 ]]; then show_summary; fi
    if confirm_install; then break; fi
    reset_answers
  done
  run_install
  after_install
}

main "$@"
