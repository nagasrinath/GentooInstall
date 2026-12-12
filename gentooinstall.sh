#!/usr/bin/env bash
#
# gentooinstall.sh - guided Gentoo Linux installer for amd64
#
# Installs Gentoo with KDE Plasma, GNOME, XFCE or console only, on OpenRC or
# systemd, from any Linux live environment. Every setting is shown in a menu
# and can be changed before anything is written to disk. Settings can be saved
# and replayed without questions, and an installation that stops can be
# resumed where it stopped.
#
#   ./gentooinstall.sh                  guided installation
#   ./gentooinstall.sh --config FILE    start from saved settings
#   ./gentooinstall.sh --resume         continue an installation that stopped
#   ./gentooinstall.sh --help           all options
#
# https://github.com/Alexdaz/GentooInstall

# bash 4.4+ is needed (associative arrays, namerefs, ${var,,}).
if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  echo "gentooinstall needs bash 4.4 or newer." >&2
  exit 1
fi

set -Eeuo pipefail
umask 022

readonly VERSION="0.3.0"
readonly TARGET="/mnt/gentoo"
readonly STATE_DIR="/var/lib/gentooinstall" # inside the installed system
readonly STAGE3_BASE="https://distfiles.gentoo.org/releases/amd64/autobuilds"
readonly BINHOST_BASE="https://distfiles.gentoo.org/releases/amd64/binpackages/23.0"
readonly PROFILE_BASE="default/linux/amd64/23.0"
readonly GENTOO_KEYS_URL="https://qa-reports.gentoo.org/output/service-keys.gpg"
readonly BTRFS_OPTS="compress=zstd,noatime"
# Btrfs subvolume:mount point
readonly -a BTRFS_SUBVOLS=("@:/" "@home:/home" "@var:/var" "@tmp:/tmp" "@snapshots:/.snapshots")

# Settings stored in a configuration file
readonly -a CONFIG_KEYS=(DISK BOOT_MODE FILESYSTEM SWAP_GB DESKTOP INIT GPU BINPKG
  HOSTNAME USERNAME TIMEZONE KEYMAP LOCALE EXTRA_PACKAGES)
readonly -a SECRET_KEYS=(ROOT_PASSWORD_HASH USER_PASSWORD_HASH)
readonly -a LAYOUT_KEYS=(PART_EFI PART_SWAP PART_ROOT EFI_UUID SWAP_UUID ROOT_UUID)
readonly -a MENU_ITEMS=(DISK BOOT_MODE FILESYSTEM SWAP_GB DESKTOP INIT GPU BINPKG
  HOSTNAME USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH TIMEZONE KEYMAP LOCALE EXTRA_PACKAGES)

# --noreplace: a step repeated by --resume skips packages that are already installed
readonly -a EMERGE_OPTS=(--ask=n --quiet-build=y --backtrack=300 --noreplace
  --autounmask=y --autounmask-write=y --autounmask-continue=y)

declare -A CFG=() LAYOUT=()
declare -a DE_REQUIRED=() DE_OPTIONAL=() VERIFY_FAILED=()
DE_NAME="" DM=""

OPT_CONFIG="" OPT_DESKTOP="" OPT_INIT=""
OPT_UNATTENDED=0 OPT_DRY_RUN=0 OPT_RESUME=0 OPT_IN_CHROOT=0
RESUMABLE=0    # 1 once the disk holds an installation that --resume can continue
ROOT_PREFIX="" # "$TARGET" on the live system, "" inside the chroot
LOG_FILE="" WARN_FILE=""
SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || true)
SCRIPT_CMD=$0

if [[ -z ${GI_COLOR:-} ]]; then
  if [[ -t 1 ]]; then GI_COLOR=1; else GI_COLOR=0; fi
fi
if [[ $GI_COLOR == 1 ]]; then
  C_BOLD=$'\e[1m' C_RED=$'\e[1;31m' C_GREEN=$'\e[1;32m' C_YELLOW=$'\e[1;33m' C_CYAN=$'\e[36m' C_RESET=$'\e[0m'
else
  C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_RESET=""
fi

# ---------------------------------------------------------------------------
# Output, errors and small helpers
# ---------------------------------------------------------------------------

section() { printf '\n%s==> %s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
info() { printf '  %s->%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
warn() {
  printf '%sWARNING:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
  if [[ -n $WARN_FILE ]]; then printf '%s\n' "$*" >>"$WARN_FILE"; fi
}
die() {
  printf '%sERROR:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
  exit 1
}

on_err() {
  printf '%sERROR:%s "%s" failed with exit code %s (line %s)\n' \
    "$C_RED" "$C_RESET" "$3" "$1" "$2" >&2
}

on_exit() {
  local rc=$?
  if ((rc == 0 || OPT_IN_CHROOT)); then return 0; fi
  if ((RESUMABLE)); then
    printf '\n%sThe installation stopped before it finished.%s\n' "$C_RED" "$C_RESET" >&2
    if [[ -n $LOG_FILE ]]; then printf 'Full log: %s\n' "$LOG_FILE" >&2; fi
    printf 'Fix the problem shown above, then continue where it stopped with:\n  %s --resume\n' \
      "$SCRIPT_CMD" >&2
  fi
}

trap 'on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap on_exit EXIT
trap 'exit 130' INT TERM

have() { command -v "$1" >/dev/null 2>&1; }
have_glob() { compgen -G "$1" >/dev/null; }

is_one_of() {
  local value=$1 item
  shift
  for item in "$@"; do
    if [[ $value == "$item" ]]; then return 0; fi
  done
  return 1
}

# retry TRIES COMMAND... - for downloads; progress messages go to stderr
retry() {
  local tries=$1 i
  shift
  for ((i = 1; i <= tries; i++)); do
    if "$@"; then return 0; fi
    if ((i < tries)); then
      printf '  -> attempt %d of %d failed, retrying in 10 seconds...\n' "$i" "$tries" >&2
      sleep 10
    fi
  done
  return 1
}

ram_gib() { awk '/^MemTotal:/ { printf "%d\n", $2 / 1048576 + 0.5 }' /proc/meminfo; }
human_size() { awk -v b="$1" 'BEGIN { printf "%.1f GiB", b / 1073741824 }'; }

# part_path DISK N - /dev/sda + 2 = /dev/sda2, /dev/nvme0n1 + 2 = /dev/nvme0n1p2
part_path() {
  if [[ $1 =~ [0-9]$ ]]; then echo "${1}p$2"; else echo "$1$2"; fi
}

# write_kv FILE ARRAY KEY... / read_kv FILE ARRAY KEY...
# KEY='value' lines. Files are parsed, never sourced, and unknown keys are rejected.
write_kv() {
  local file=$1 key
  local -n __src=$2
  shift 2
  (
    umask 077
    for key in "$@"; do printf "%s='%s'\n" "$key" "${__src[$key]-}"; done >>"$file"
  )
}

read_kv() {
  local file=$1 line key value n=0
  local -n __dst=$2
  shift 2
  local allowed=" $* " re_kv='^([A-Z_]+)=(.*)$' re_sq="^'(.*)'$" re_dq='^"(.*)"$'
  [[ -r $file ]] || die "Cannot read $file"
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [[ $line =~ ^[[:space:]]*(#.*)?$ ]]; then continue; fi
    if [[ ! $line =~ $re_kv ]]; then die "$file line $n: expected KEY=value"; fi
    key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
    if [[ $value =~ $re_sq || $value =~ $re_dq ]]; then value=${BASH_REMATCH[1]}; fi
    if [[ $allowed != *" $key "* ]]; then die "$file line $n: unknown setting $key"; fi
    __dst[$key]=$value
  done <"$file"
}

save_config() { # save_config FILE INCLUDE_PASSWORD_HASHES(0|1)
  local file=$1 with_secrets=${2:-0}
  local -a keys=("${CONFIG_KEYS[@]}")
  if ((with_secrets)); then keys+=("${SECRET_KEYS[@]}"); fi
  mkdir -p -- "$(dirname -- "$file")"
  (
    umask 077
    {
      printf '# gentooinstall %s settings, saved %s\n' "$VERSION" "$(date -u '+%Y-%m-%d %H:%M UTC')"
      printf '# Use with: gentooinstall.sh --config %s\n' "$file"
    } >"$file"
  )
  chmod 600 -- "$file"
  write_kv "$file" CFG "${keys[@]}"
}

default_config_path() {
  if [[ $EUID -eq 0 ]]; then echo /root/gentooinstall.conf; else echo "$PWD/gentooinstall.conf"; fi
}

# ---------------------------------------------------------------------------
# Interactive input
# ---------------------------------------------------------------------------

ask() { # ask VAR "Question" [default]
  local -n __out=$1
  local __q=$2 __def=${3-} __reply
  if [[ -n $__def ]]; then __q+=" [$__def]"; fi
  read -r -p "$__q: " __reply || die "No input (end of file)."
  __out=${__reply:-$__def}
}

confirm() { # confirm "Question" DEFAULT(y|n)
  local __q=$1 __def=${2:-n} __reply __hint="[y/N]"
  if [[ $__def == y ]]; then __hint="[Y/n]"; fi
  read -r -p "$__q $__hint: " __reply || die "No input (end of file)."
  __reply=${__reply,,}
  __reply=${__reply:-$__def}
  [[ $__reply == y || $__reply == yes ]]
}

choose() { # choose VAR "Title" value:Description...
  local -n __choice=$1
  local __title=$2 __item __i __reply __mark
  shift 2
  local -a __values=() __labels=()
  for __item in "$@"; do
    __values+=("${__item%%:*}")
    __labels+=("${__item#*:}")
  done
  printf '\n%s\n' "$__title"
  for __i in "${!__values[@]}"; do
    __mark=" "
    if [[ ${__values[__i]} == "${__choice}" ]]; then __mark="*"; fi
    printf '  %s %d) %s\n' "$__mark" $((__i + 1)) "${__labels[__i]}"
  done
  while true; do
    read -r -p "Choice [1-${#__values[@]}, Enter keeps the current one]: " __reply || die "No input (end of file)."
    if [[ -z $__reply ]]; then return 0; fi
    if [[ $__reply =~ ^[0-9]+$ ]] && ((__reply >= 1 && __reply <= ${#__values[@]})); then
      __choice=${__values[__reply - 1]}
      return 0
    fi
    echo "Enter one of the numbers above."
  done
}

ask_password() { # ask_password VAR WHO - stores a SHA-512 crypt hash, never the password
  local -n __hash=$1
  local __who=$2 __p1 __p2
  while true; do
    read -r -s -p "New password for $__who: " __p1 || die "No input (end of file)."
    echo
    if [[ -z $__p1 ]]; then
      echo "The password cannot be empty."
      continue
    fi
    read -r -s -p "Repeat the password: " __p2 || die "No input (end of file)."
    echo
    if [[ $__p1 != "$__p2" ]]; then
      echo "The passwords do not match, try again."
      continue
    fi
    break
  done
  __hash=$(printf '%s\n' "$__p1" | openssl passwd -6 -stdin) || die "Could not hash the password with openssl."
}

# ---------------------------------------------------------------------------
# Hardware detection and defaults
# ---------------------------------------------------------------------------

detect_boot_mode() {
  if [[ -d /sys/firmware/efi ]]; then echo uefi; else echo bios; fi
}

# Prefers AMD, then Intel, then NVIDIA (the NVIDIA path is untested), so hybrid
# laptops get the GPU that works without the proprietary driver.
detect_gpu() {
  local dev vendor amd=0 intel=0 nvidia=0
  for dev in /sys/bus/pci/devices/*; do
    [[ -r $dev/class && -r $dev/vendor ]] || continue
    [[ $(<"$dev/class") == 0x03* ]] || continue
    vendor=$(<"$dev/vendor")
    case $vendor in
      0x1002) amd=1 ;;
      0x8086) intel=1 ;;
      0x10de) nvidia=1 ;;
    esac
  done
  if ((amd)); then
    echo amd
  elif ((intel)); then
    echo intel
  elif ((nvidia)); then
    echo nvidia
  else
    echo other
  fi
}

detect_timezone() {
  local tz=""
  if [[ -L /etc/localtime ]]; then
    tz=$(readlink -f /etc/localtime)
    tz=${tz#*/zoneinfo/}
  fi
  if [[ -z $tz || $tz == /* || $tz == posix/* || $tz == right/* ]]; then tz=UTC; fi
  echo "$tz"
}

default_swap_gib() {
  local ram
  ram=$(ram_gib)
  if ((ram > 8)); then echo 8; elif ((ram < 2)); then echo 2; else echo "$ram"; fi
}

# One build job per 2 GiB of RAM, at most one per CPU thread: compiling Qt,
# LLVM or Firefox with more jobs than that runs out of memory.
build_jobs() {
  local cpus ram jobs
  cpus=$(nproc)
  ram=$(ram_gib)
  jobs=$((ram / 2))
  if ((jobs < 1)); then jobs=1; fi
  if ((jobs > cpus)); then jobs=$cpus; fi
  echo "$jobs"
}

set_defaults() {
  CFG=(
    [DISK]=""
    [BOOT_MODE]=$(detect_boot_mode)
    [FILESYSTEM]=ext4
    [SWAP_GB]=$(default_swap_gib)
    [DESKTOP]=kde
    [INIT]=openrc
    [GPU]=$(detect_gpu)
    [BINPKG]=yes
    [HOSTNAME]=gentoo
    [USERNAME]=""
    [TIMEZONE]=$(detect_timezone)
    [KEYMAP]=us
    [LOCALE]=en_US.UTF-8
    [EXTRA_PACKAGES]=""
    [ROOT_PASSWORD_HASH]=""
    [USER_PASSWORD_HASH]=""
  )
}

# Lower-case the choices and accept the values the old per-desktop scripts used.
normalize_config() {
  local key
  for key in BOOT_MODE FILESYSTEM DESKTOP INIT GPU BINPKG; do CFG[$key]=${CFG[$key],,}; done
  case ${CFG[GPU]} in
    amdgpu | radeon | radeonsi) CFG[GPU]=amd ;;
    modesetting | virtual | vm | "") CFG[GPU]=other ;;
  esac
  case ${CFG[BINPKG]} in
    y | true | 1) CFG[BINPKG]=yes ;;
    n | false | 0) CFG[BINPKG]=no ;;
  esac
  case ${CFG[DESKTOP]} in
    plasma) CFG[DESKTOP]=kde ;;
    none | server | minimal) CFG[DESKTOP]=console ;;
  esac
  if [[ ${CFG[SWAP_GB]} =~ ^[0-9]+$ ]]; then CFG[SWAP_GB]=$((10#${CFG[SWAP_GB]})); fi
}

min_root_gib() {
  if [[ ${CFG[DESKTOP]} == console ]]; then echo 20; else echo 40; fi
}

desktop_label() {
  case $1 in
    kde) echo "KDE Plasma" ;;
    gnome) echo "GNOME" ;;
    xfce) echo "XFCE" ;;
    console) echo "Console only" ;;
    *) echo "$1" ;;
  esac
}

# ---------------------------------------------------------------------------
# Disks
# ---------------------------------------------------------------------------

disk_summary() {
  local size model
  size=$(lsblk -dnbo SIZE "$1" 2>/dev/null || echo 0)
  model=$(lsblk -dno MODEL "$1" 2>/dev/null || true)
  model=${model%"${model##*[![:space:]]}"}
  printf '%s%s' "$(human_size "$size")" "${model:+, $model}"
}

# True if a partition of the disk is mounted somewhere other than our target
# (swap and leftovers from an earlier attempt on $TARGET are released later).
disk_in_use() {
  local name mp
  while read -r name mp; do
    if [[ -z $mp || $mp == "[SWAP]" || $mp == "$TARGET" || $mp == "$TARGET"/* ]]; then continue; fi
    return 0
  done < <(lsblk -nrpo NAME,MOUNTPOINT "$1" 2>/dev/null || true)
  return 1
}

select_disk() {
  local name type ro size model note reply i
  local -a values=() labels=()
  while read -r name type ro size model; do
    case $type in disk | loop) ;; *) continue ;; esac
    if [[ $ro != 0 || $size == 0 || $name == /dev/zram* || $name == /dev/ram* ]]; then continue; fi
    note=""
    if disk_in_use "$name"; then note="  [in use]"; fi
    values+=("$name")
    labels+=("$(printf '%-16s %11s  %s%s' "$name" "$(human_size "$size")" "${model:-}" "$note")")
  done < <(lsblk -dnpb -o NAME,TYPE,RO,SIZE,MODEL)
  if ((${#values[@]} == 0)); then
    echo "No disks found."
    return 0
  fi
  printf '\nDisk to install to (everything on it will be erased):\n'
  for i in "${!values[@]}"; do printf '  %d) %s\n' $((i + 1)) "${labels[i]}"; done
  while true; do
    read -r -p "Choice [1-${#values[@]}, Enter keeps the current one]: " reply || die "No input (end of file)."
    if [[ -z $reply ]]; then return 0; fi
    if [[ $reply =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= ${#values[@]})); then
      CFG[DISK]=${values[reply - 1]}
      return 0
    fi
    echo "Enter one of the numbers above."
  done
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

valid_hash() {
  local re='^\$[0-9a-z]+\$[^:[:space:]]+$'
  [[ $1 =~ $re ]]
}

# Problems that block the installation, one per line.
config_problems() {
  local -a p=()
  local disk=${CFG[DISK]} swap=${CFG[SWAP_GB]} tz=${CFG[TIMEZONE]} item
  local re_host='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
  local re_user='^[a-z_][a-z0-9_-]{0,31}$'
  local re_tz='^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$'
  local re_keymap='^[A-Za-z0-9_.-]+$'
  local re_locale='^[A-Za-z0-9_@.-]+$'
  local re_atom='^[A-Za-z0-9<>=~@][A-Za-z0-9@<>=~*/:._+-]*$'

  if [[ -z $disk ]]; then
    p+=("Choose the disk to install to")
  elif [[ ! -b $disk ]]; then
    p+=("$disk is not a disk")
  elif disk_in_use "$disk"; then
    p+=("$disk has mounted partitions; unmount them first")
  fi
  if ! is_one_of "${CFG[BOOT_MODE]}" uefi bios; then p+=("Boot mode must be uefi or bios"); fi
  if ! is_one_of "${CFG[FILESYSTEM]}" ext4 btrfs; then p+=("File system must be ext4 or btrfs"); fi
  if [[ ! $swap =~ ^[0-9]{1,4}$ ]]; then p+=("Swap size must be a whole number of GiB (0 for none)"); fi
  if ! is_one_of "${CFG[DESKTOP]}" kde gnome xfce console; then p+=("Desktop must be kde, gnome, xfce or console"); fi
  if ! is_one_of "${CFG[INIT]}" openrc systemd; then p+=("Init system must be openrc or systemd"); fi
  if ! is_one_of "${CFG[GPU]}" amd intel nvidia other; then p+=("Graphics must be amd, intel, nvidia or other"); fi
  if ! is_one_of "${CFG[BINPKG]}" yes no; then p+=("Binary packages must be yes or no"); fi
  if [[ ! ${CFG[HOSTNAME]} =~ $re_host ]]; then p+=("Host name may only use letters, digits and '-' (up to 63)"); fi
  if [[ -z ${CFG[USERNAME]} ]]; then
    p+=("Set a user name")
  elif [[ ! ${CFG[USERNAME]} =~ $re_user || ${CFG[USERNAME]} == root ]]; then
    p+=("User name must be lowercase letters, digits, '_' or '-', and not root")
  fi
  if [[ -z ${CFG[ROOT_PASSWORD_HASH]} ]]; then
    p+=("Set the root password")
  elif ! valid_hash "${CFG[ROOT_PASSWORD_HASH]}"; then
    p+=("ROOT_PASSWORD_HASH is not a valid password hash")
  fi
  if [[ -z ${CFG[USER_PASSWORD_HASH]} ]]; then
    p+=("Set the user's password")
  elif ! valid_hash "${CFG[USER_PASSWORD_HASH]}"; then
    p+=("USER_PASSWORD_HASH is not a valid password hash")
  fi
  if [[ ! $tz =~ $re_tz ]]; then
    p+=("Time zone '$tz' is not valid")
  elif [[ -d /usr/share/zoneinfo && ! -f /usr/share/zoneinfo/$tz ]]; then
    p+=("Unknown time zone '$tz'")
  fi
  if [[ ! ${CFG[KEYMAP]} =~ $re_keymap ]]; then p+=("Keyboard layout '${CFG[KEYMAP]}' is not valid"); fi
  if [[ ! ${CFG[LOCALE]} =~ $re_locale || ${CFG[LOCALE]} != *UTF-8* ]]; then
    p+=("Locale must be a UTF-8 locale such as en_US.UTF-8")
  fi
  local -a extra=()
  read -ra extra <<<"${CFG[EXTRA_PACKAGES]}"
  for item in "${extra[@]}"; do
    if [[ ! $item =~ $re_atom ]]; then p+=("'$item' is not a package name"); fi
  done

  if [[ -b $disk && $swap =~ ^[0-9]{1,4}$ ]]; then
    local disk_mib need_mib efi_mib=1 min_root
    min_root=$(min_root_gib)
    disk_mib=$(($(lsblk -dnbo SIZE "$disk") / 1048576))
    if [[ ${CFG[BOOT_MODE]} == uefi ]]; then efi_mib=1025; fi
    need_mib=$((efi_mib + swap * 1024 + min_root * 1024))
    if ((disk_mib < need_mib)); then
      p+=("$disk is too small: $(desktop_label "${CFG[DESKTOP]}") needs a ${min_root} GiB root partition plus ${swap} GiB swap")
    fi
  fi
  if ((${#p[@]})); then printf '%s\n' "${p[@]}"; fi
}

# Things worth knowing that do not block the installation.
config_notes() {
  local detected
  detected=$(detect_boot_mode)
  if [[ ${CFG[BOOT_MODE]} != "$detected" ]]; then
    echo "This computer started in ${detected^^} mode but ${CFG[BOOT_MODE]^^} is selected: set the firmware to boot this disk in ${CFG[BOOT_MODE]^^} mode."
  fi
  if [[ ${CFG[GPU]} == nvidia ]]; then echo "NVIDIA support has not been tested yet."; fi
  if [[ ${CFG[BINPKG]} == no ]]; then echo "Compiling everything from source can take many hours."; fi
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------

menu_label() {
  case $1 in
    DISK) echo "Disk" ;;
    BOOT_MODE) echo "Boot mode" ;;
    FILESYSTEM) echo "File system" ;;
    SWAP_GB) echo "Swap" ;;
    DESKTOP) echo "Desktop" ;;
    INIT) echo "Init system" ;;
    GPU) echo "Graphics" ;;
    BINPKG) echo "Binary packages" ;;
    HOSTNAME) echo "Host name" ;;
    USERNAME) echo "User name" ;;
    ROOT_PASSWORD_HASH) echo "Root password" ;;
    USER_PASSWORD_HASH) echo "User password" ;;
    TIMEZONE) echo "Time zone" ;;
    KEYMAP) echo "Keyboard" ;;
    LOCALE) echo "Locale" ;;
    EXTRA_PACKAGES) echo "Extra packages" ;;
  esac
}

menu_value() {
  local key=$1 v=${CFG[$1]-}
  case $key in
    DISK)
      if [[ -z $v ]]; then
        echo "(not chosen)"
      elif [[ -b $v ]]; then
        echo "$v ($(disk_summary "$v"))"
      else
        echo "$v (not found)"
      fi
      ;;
    BOOT_MODE)
      if [[ $v == "$(detect_boot_mode)" ]]; then echo "${v^^} (detected)"; else echo "${v^^}"; fi
      ;;
    FILESYSTEM)
      if [[ $v == btrfs ]]; then echo "Btrfs with subvolumes"; else echo "$v"; fi
      ;;
    SWAP_GB)
      if [[ $v == 0 ]]; then echo "none"; else echo "$v GiB (root gets the rest of the disk)"; fi
      ;;
    DESKTOP) desktop_label "$v" ;;
    INIT)
      if [[ $v == openrc ]]; then echo "OpenRC"; else echo "$v"; fi
      ;;
    GPU)
      if [[ $v == "$(detect_gpu)" ]]; then echo "$v (detected)"; else echo "$v"; fi
      ;;
    BINPKG)
      case $v in
        yes) echo "yes (precompiled from the Gentoo binhost)" ;;
        no) echo "no (compile everything from source)" ;;
        *) echo "$v" ;;
      esac
      ;;
    ROOT_PASSWORD_HASH | USER_PASSWORD_HASH)
      if [[ -n $v ]]; then echo "set"; else echo "(not set)"; fi
      ;;
    EXTRA_PACKAGES) echo "${v:-(none)}" ;;
    *) echo "${v:-(not set)}" ;;
  esac
}

menu_edit() {
  local key=$1 v=${CFG[$1]-}
  case $key in
    DISK) select_disk ;;
    BOOT_MODE)
      choose v "Boot mode (this computer started in $(detect_boot_mode | tr '[:lower:]' '[:upper:]') mode):" \
        "uefi:UEFI" "bios:BIOS / legacy"
      ;;
    FILESYSTEM)
      choose v "File system for the root partition:" "ext4:ext4" \
        "btrfs:Btrfs with subvolumes (@, @home, @var, @tmp, @snapshots) and zstd compression"
      ;;
    SWAP_GB) ask v "Swap partition size in GiB (0 for no swap)" "$v" ;;
    DESKTOP)
      choose v "Desktop:" "kde:KDE Plasma (SDDM)" "gnome:GNOME (GDM)" "xfce:XFCE (LightDM)" \
        "console:Console only (server, no graphical desktop, SSH enabled)"
      ;;
    INIT) choose v "Init system:" "openrc:OpenRC" "systemd:systemd" ;;
    GPU)
      choose v "Graphics (detected: $(detect_gpu)):" "amd:AMD" "intel:Intel" \
        "nvidia:NVIDIA (proprietary driver, untested)" "other:Other or virtual machine (generic drivers)"
      ;;
    BINPKG)
      choose v "Use Gentoo's precompiled binary packages?" \
        "yes:Yes - much faster; anything without a binary is still compiled" \
        "no:No - compile everything from source (can take many hours)"
      ;;
    HOSTNAME) ask v "Host name" "$v" ;;
    USERNAME) ask v "User name (lowercase)" "$v" ;;
    ROOT_PASSWORD_HASH) ask_password v "root" ;;
    USER_PASSWORD_HASH) ask_password v "${CFG[USERNAME]:-the user}" ;;
    TIMEZONE) ask v "Time zone (for example Europe/Berlin, America/New_York, UTC)" "$v" ;;
    KEYMAP) ask v "Console keyboard layout (for example us, de, fr, uk)" "$v" ;;
    LOCALE) ask v "Locale (for example en_US.UTF-8, de_DE.UTF-8)" "$v" ;;
    EXTRA_PACKAGES)
      ask v "Extra packages, separated by spaces (- for none)" "$v"
      if [[ $v == - ]]; then v=""; fi
      ;;
  esac
  if [[ $key != DISK ]]; then CFG[$key]=$v; fi
  normalize_config
}

menu_save() {
  local path with_secrets=0
  ask path "Save the settings to" "$(default_config_path)"
  if [[ -n ${CFG[ROOT_PASSWORD_HASH]}${CFG[USER_PASSWORD_HASH]} ]] &&
    confirm "Include the password hashes (needed for --unattended)?" n; then
    with_secrets=1
  fi
  save_config "$path" "$with_secrets"
  info "Saved to $path"
}

run_menu() {
  local reply problems notes i action="Install"
  if ((OPT_DRY_RUN)); then action="Show the plan and save the settings (dry run)"; fi
  while true; do
    printf '\n%sGentoo installer %s%s\n\n' "$C_BOLD" "$VERSION" "$C_RESET"
    for i in "${!MENU_ITEMS[@]}"; do
      printf '  %2d) %-16s %s\n' $((i + 1)) "$(menu_label "${MENU_ITEMS[i]}")" "$(menu_value "${MENU_ITEMS[i]}")"
    done
    printf '\n   s) Save the settings to a file\n   i) %s\n   q) Quit without changing anything\n\n' "$action"
    problems=$(config_problems)
    notes=$(config_notes)
    if [[ -n $problems ]]; then
      printf '%sTo do before installing:%s\n' "$C_YELLOW" "$C_RESET"
      sed 's/^/  - /' <<<"$problems"
    fi
    if [[ -n $notes ]]; then
      printf 'Notes:\n'
      sed 's/^/  - /' <<<"$notes"
    fi
    read -r -p "Number to change, or s / i / q: " reply || die "No input (end of file)."
    case ${reply,,} in
      q)
        echo "Nothing was changed."
        exit 0
        ;;
      s) menu_save ;;
      i)
        if [[ -z $problems ]]; then return 0; fi
        echo "Finish the items listed under 'To do' first."
        ;;
      "" | *[!0-9]*) echo "Unknown choice." ;;
      *)
        if ((reply >= 1 && reply <= ${#MENU_ITEMS[@]})); then
          menu_edit "${MENU_ITEMS[reply - 1]}"
        else
          echo "Unknown choice."
        fi
        ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# What gets installed
# ---------------------------------------------------------------------------

load_desktop_spec() {
  DE_REQUIRED=() DE_OPTIONAL=() DM=""
  DE_NAME=$(desktop_label "${CFG[DESKTOP]}")
  case ${CFG[DESKTOP]} in
    kde)
      DM=sddm
      DE_REQUIRED=(kde-plasma/plasma-meta gui-apps/sddm)
      DE_OPTIONAL=(kde-plasma/kdesu-gui kde-apps/konsole kde-apps/dolphin kde-apps/kwrite
        www-client/firefox-bin sys-block/partitionmanager)
      ;;
    gnome)
      DM=gdm
      DE_REQUIRED=(gnome-base/gnome-light gnome-base/gdm)
      DE_OPTIONAL=(x11-terms/gnome-terminal app-editors/gedit www-client/firefox-bin
        sys-apps/gnome-disk-utility gnome-extra/gnome-tweaks gnome-extra/gnome-system-monitor
        gnome-extra/gnome-calculator app-arch/file-roller media-sound/gnome-music media-gfx/eog
        gnome-extra/gnome-weather gnome-extra/gnome-calendar gnome-extra/gnome-clocks
        gnome-extra/gnome-characters gnome-extra/gnome-user-share net-misc/gnome-connections
        media-gfx/gnome-font-viewer gnome-extra/sushi gnome-extra/gnome-shell-extensions
        media-sound/pavucontrol x11-themes/adwaita-icon-theme)
      ;;
    xfce)
      DM=lightdm
      DE_REQUIRED=(xfce-base/xfce4-meta x11-misc/lightdm x11-misc/lightdm-gtk-greeter)
      DE_OPTIONAL=(x11-terms/xfce4-terminal app-editors/mousepad www-client/firefox-bin
        sys-block/gparted xfce-extra/xfce4-pulseaudio-plugin xfce-extra/xfce4-notifyd
        xfce-extra/xfce4-screenshooter xfce-extra/thunar-archive-plugin
        xfce-extra/xfce4-battery-plugin xfce-extra/xfce4-whiskermenu-plugin
        xfce-extra/xfce4-cpufreq-plugin xfce-extra/xfce4-clipman-plugin
        xfce-extra/xfce4-docklike-plugin gnome-extra/nm-applet media-sound/pavucontrol
        x11-themes/greybird app-arch/file-roller)
      ;;
    console)
      DE_REQUIRED=(app-admin/sudo net-misc/openssh)
      DE_OPTIONAL=(sys-process/btop)
      ;;
  esac
  if [[ ${CFG[DESKTOP]} != console ]]; then
    DE_REQUIRED=(x11-base/xorg-server app-admin/sudo net-misc/networkmanager "${DE_REQUIRED[@]}")
    DE_OPTIONAL+=(x11-apps/xinit)
    # OpenRC starts the display manager through the display-manager service
    if [[ ${CFG[INIT]} == openrc ]]; then DE_REQUIRED+=(gui-libs/display-manager-init); fi
  elif [[ ${CFG[INIT]} == openrc ]]; then
    DE_REQUIRED+=(net-misc/dhcpcd)
  fi
  DE_OPTIONAL+=(app-misc/fastfetch sys-process/htop)
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then DE_OPTIONAL+=(sys-fs/btrfsmaintenance); fi
}

target_profile() {
  local profile=$PROFILE_BASE
  case ${CFG[DESKTOP]} in
    kde) profile+=/desktop/plasma ;;
    # The binhost builds GNOME against desktop/gnome; source builds use desktop + USE flags
    gnome) if [[ ${CFG[BINPKG]} == yes ]]; then profile+=/desktop/gnome; else profile+=/desktop; fi ;;
    xfce) profile+=/desktop ;;
  esac
  if [[ ${CFG[INIT]} == systemd ]]; then profile+=/systemd; fi
  echo "$profile"
}

init_use() {
  if [[ ${CFG[INIT]} == systemd ]]; then echo "systemd -elogind"; else echo "elogind -systemd"; fi
}

# USE flags for make.conf. With binary packages they stay at the profile
# defaults, because Portage only uses a binary whose USE flags match.
make_use() {
  if [[ ${CFG[DESKTOP]} == console ]]; then
    local use="-dbus -X -wayland -gtk -qt -pulseaudio -alsa -gdk -opengl"
    if [[ ${CFG[INIT]} == openrc ]]; then use+=" -systemd"; fi
    echo "$use"
    return 0
  fi
  if [[ ${CFG[BINPKG]} == yes ]]; then
    # -qt6 keeps Qt off GTK desktops; the few packages it affects are compiled
    if [[ ${CFG[DESKTOP]} != kde ]]; then echo "-qt6"; fi
    return 0
  fi
  case ${CFG[DESKTOP]} in
    kde) echo "X wayland kde plasma sddm pipewire pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan qt6 qt5 $(init_use)" ;;
    gnome) echo "X wayland gnome gtk gtk3 introspection pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan -kde -plasma -qt5 -qt6 -xfce -sysprof $(init_use)" ;;
    xfce) echo "X xfce gtk gtk3 pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan -kde -plasma -qt5 -qt6 -sddm $(init_use)" ;;
  esac
}

video_cards() {
  case ${CFG[GPU]} in
    amd) echo "amdgpu radeonsi radeon" ;;
    intel) echo "intel" ;;
    nvidia) echo "nvidia" ;;
    *) echo "" ;;
  esac
}

show_plan() {
  local disk=${CFG[DISK]} n=1 swap=${CFG[SWAP_GB]} notes
  load_desktop_spec
  section "Installation plan"
  printf '  %-15s %s (%s)\n' "Disk" "$disk" "$(disk_summary "$disk")"
  printf '  %-15s %sALL DATA ON %s WILL BE ERASED%s\n' "" "$C_RED" "$disk" "$C_RESET"
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then
    printf '  %-15s %-18s %-9s %s\n' "" "$(part_path "$disk" 1)" "1 GiB" "EFI system partition (FAT32), mounted on /boot"
    n=2
  fi
  if ((swap > 0)); then
    printf '  %-15s %-18s %-9s %s\n' "" "$(part_path "$disk" "$n")" "$swap GiB" "swap"
    n=$((n + 1))
  fi
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then
    printf '  %-15s %-18s %-9s %s\n' "" "$(part_path "$disk" "$n")" "rest" "root, Btrfs (@ @home @var @tmp @snapshots)"
  else
    printf '  %-15s %-18s %-9s %s\n' "" "$(part_path "$disk" "$n")" "rest" "root, ext4"
  fi
  printf '  %-15s %s\n' "Desktop" "$DE_NAME" "Init system" "$(menu_value INIT)" \
    "Packages" "$(menu_value BINPKG)" "Profile" "$(target_profile)" \
    "Boot loader" "GRUB (${CFG[BOOT_MODE]^^})" "Kernel" "gentoo-kernel-bin" \
    "Graphics" "${CFG[GPU]}" "Host name" "${CFG[HOSTNAME]}" "User" "${CFG[USERNAME]} (sudo)" \
    "Time zone" "${CFG[TIMEZONE]}" "Keyboard" "${CFG[KEYMAP]}" "Locale" "${CFG[LOCALE]}" \
    "Extra packages" "${CFG[EXTRA_PACKAGES]:-(none)}"
  notes=$(config_notes)
  if [[ -n $notes ]]; then
    echo
    sed 's/^/  Note: /' <<<"$notes"
  fi
}

# ---------------------------------------------------------------------------
# Live-system side
# ---------------------------------------------------------------------------

host_preflight() {
  local tool
  local -a missing=()
  [[ $(uname -s) == Linux ]] || die "Run the installer from a Linux live environment."
  if ((OPT_DRY_RUN == 0)); then
    [[ $EUID -eq 0 ]] || die "Run the installer as root."
    [[ $(uname -m) == x86_64 ]] || die "This installer only supports amd64 (x86_64) computers."
    [[ -f $SCRIPT_PATH ]] || die "Save the installer to a file and run it from there (it copies itself into the new system)."
  fi
  for tool in lsblk blkid openssl awk sed grep readlink; do
    if ! have "$tool"; then missing+=("$tool"); fi
  done
  if ((${#missing[@]})); then die "Missing tools in the live environment: ${missing[*]}"; fi
}

check_install_tools() {
  local tool
  local -a need=(parted wipefs mkswap swapon swapoff mount umount mountpoint chroot curl tar xz
    sha512sum partprobe) missing=()
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then need+=(mkfs.btrfs btrfs); else need+=(mkfs.ext4); fi
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then need+=(mkfs.vfat); fi
  for tool in "${need[@]}"; do
    if ! have "$tool"; then missing+=("$tool"); fi
  done
  if ((${#missing[@]})); then
    die "Missing tools in the live environment: ${missing[*]}. Install them, or use the Gentoo minimal ISO, which has them all."
  fi
}

check_network_and_clock() {
  local headers server_date remote now skew
  section "Checking the network connection and the clock"
  if ! headers=$(curl -fsSIL --max-time 30 "$STAGE3_BASE/" 2>&1); then
    die "Cannot reach distfiles.gentoo.org. Connect to the internet and check the clock, then try again. (curl: ${headers##*$'\n'})"
  fi
  info "distfiles.gentoo.org is reachable."
  # TLS and the signatures on packages fail with a wrong clock, so fix it
  server_date=$(awk 'tolower($1) == "date:" { sub(/^[^:]*:[ \t]*/, ""); sub(/\r$/, ""); d = $0 } END { print d }' <<<"$headers")
  if [[ -z $server_date ]] || ! remote=$(date -d "$server_date" +%s 2>/dev/null); then return 0; fi
  now=$(date +%s)
  skew=$((remote > now ? remote - now : now - remote))
  if ((skew > 300)); then
    warn "The clock was off by ${skew} seconds; setting it from distfiles.gentoo.org."
    date -s "$server_date" >/dev/null
    if have hwclock; then hwclock --systohc >/dev/null 2>&1 || true; fi
  else
    info "The clock is correct."
  fi
}

notice_unfinished() {
  if [[ -r $TARGET$STATE_DIR/install.conf && ! -e $TARGET$STATE_DIR/done/complete ]]; then
    printf '\n%sAn unfinished installation is mounted on %s.%s\nTo continue it instead of starting over, quit and run: %s --resume\n' \
      "$C_YELLOW" "$TARGET" "$C_RESET" "$SCRIPT_CMD"
  fi
}

confirm_erase() {
  local reply
  printf '\n%sEverything on %s will be erased.%s\n' "$C_RED" "${CFG[DISK]}" "$C_RESET"
  ask reply "Type the disk name (${CFG[DISK]}) to start, or anything else to cancel"
  if [[ $reply != "${CFG[DISK]}" ]]; then
    echo "Cancelled. Nothing was changed."
    exit 0
  fi
}

start_logging() {
  LOG_FILE=/var/log/gentooinstall.log
  if ! { mkdir -p /var/log && touch "$LOG_FILE"; } 2>/dev/null; then LOG_FILE=/tmp/gentooinstall.log; fi
  # Screen keeps the colours, the log file gets plain text
  exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >>"$LOG_FILE")) 2>&1
  printf '\n===== gentooinstall %s, %s =====\n' "$VERSION" "$(date)"
  printf 'Log file: %s\n' "$LOG_FILE"
}

# Turn off swap and unmount leftovers of an earlier attempt on the disk.
release_disk() {
  local disk=${CFG[DISK]} name mp
  if mountpoint -q "$TARGET"; then
    info "Unmounting $TARGET (left over from an earlier attempt)"
    umount -R "$TARGET" 2>/dev/null || umount -Rl "$TARGET"
  fi
  while read -r name mp; do
    if [[ $mp == "[SWAP]" ]]; then
      info "Turning off swap on $name"
      swapoff "$name"
    elif [[ -n $mp ]]; then
      die "$name is mounted on $mp. Unmount it and try again."
    fi
  done < <(lsblk -nrpo NAME,MOUNTPOINT "$disk")
}

wait_for_block() {
  local dev=$1 i
  for ((i = 0; i < 40; i++)); do
    if [[ -b $dev ]]; then return 0; fi
    sleep 0.25
  done
  die "$dev did not appear after partitioning."
}

partition_disk() {
  local disk=${CFG[DISK]} swap_mib=$((${CFG[SWAP_GB]} * 1024)) start n=1 table name_swap name_root part
  info "Wiping the old partition table and file system signatures"
  wipefs --all --force "$disk" >/dev/null
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then
    table=gpt name_swap=SWAP name_root=ROOT
    parted -s -a optimal "$disk" mklabel gpt
    parted -s -a optimal "$disk" mkpart EFI fat32 1MiB 1025MiB
    parted -s "$disk" set 1 esp on
    LAYOUT[PART_EFI]=$(part_path "$disk" 1)
    n=2 start=1025
  else
    table=msdos name_swap=primary name_root=primary
    parted -s -a optimal "$disk" mklabel msdos
    LAYOUT[PART_EFI]=""
    start=1
  fi
  if ((swap_mib > 0)); then
    parted -s -a optimal "$disk" mkpart "$name_swap" linux-swap "${start}MiB" "$((start + swap_mib))MiB"
    LAYOUT[PART_SWAP]=$(part_path "$disk" "$n")
    n=$((n + 1)) start=$((start + swap_mib))
  else
    LAYOUT[PART_SWAP]=""
  fi
  parted -s -a optimal "$disk" mkpart "$name_root" "${CFG[FILESYSTEM]}" "${start}MiB" 100%
  LAYOUT[PART_ROOT]=$(part_path "$disk" "$n")
  if [[ $table == msdos ]]; then parted -s "$disk" set "$n" boot on; fi

  partprobe "$disk" 2>/dev/null || true
  if have udevadm; then udevadm settle --timeout=15 2>/dev/null || true; fi
  for part in "${LAYOUT[PART_EFI]}" "${LAYOUT[PART_SWAP]}" "${LAYOUT[PART_ROOT]}"; do
    if [[ -n $part ]]; then wait_for_block "$part"; fi
  done
  parted -s "$disk" unit GiB print
}

format_partitions() {
  local part entry tmp
  for part in "${LAYOUT[PART_EFI]}" "${LAYOUT[PART_SWAP]}" "${LAYOUT[PART_ROOT]}"; do
    if [[ -n $part ]]; then wipefs --all --force "$part" >/dev/null; fi
  done
  if [[ -n ${LAYOUT[PART_EFI]} ]]; then
    info "${LAYOUT[PART_EFI]}: FAT32 (EFI)"
    mkfs.vfat -F 32 -n EFI "${LAYOUT[PART_EFI]}" >/dev/null
  fi
  if [[ -n ${LAYOUT[PART_SWAP]} ]]; then
    info "${LAYOUT[PART_SWAP]}: swap"
    mkswap -L gentoo-swap "${LAYOUT[PART_SWAP]}" >/dev/null
  fi
  info "${LAYOUT[PART_ROOT]}: ${CFG[FILESYSTEM]}"
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then
    mkfs.btrfs -f -q -L gentoo-root "${LAYOUT[PART_ROOT]}"
    tmp=$(mktemp -d)
    mount "${LAYOUT[PART_ROOT]}" "$tmp"
    for entry in "${BTRFS_SUBVOLS[@]}"; do
      btrfs subvolume create "$tmp/${entry%%:*}" >/dev/null
    done
    umount "$tmp"
    rmdir "$tmp"
  else
    mkfs.ext4 -F -q -L gentoo-root "${LAYOUT[PART_ROOT]}"
  fi
}

mount_root() {
  mkdir -p "$TARGET"
  if mountpoint -q "$TARGET"; then return 0; fi
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then
    mount -o "subvol=@,$BTRFS_OPTS" "${LAYOUT[PART_ROOT]}" "$TARGET"
  else
    mount "${LAYOUT[PART_ROOT]}" "$TARGET"
  fi
}

mount_rest() {
  local entry sub mp
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then
    for entry in "${BTRFS_SUBVOLS[@]}"; do
      sub=${entry%%:*} mp=${entry#*:}
      if [[ $mp == / ]]; then continue; fi
      mkdir -p "$TARGET$mp"
      if ! mountpoint -q "$TARGET$mp"; then
        mount -o "subvol=$sub,$BTRFS_OPTS" "${LAYOUT[PART_ROOT]}" "$TARGET$mp"
      fi
    done
  fi
  if [[ -n ${LAYOUT[PART_EFI]} ]]; then
    mkdir -p "$TARGET/boot"
    if ! mountpoint -q "$TARGET/boot"; then mount "${LAYOUT[PART_EFI]}" "$TARGET/boot"; fi
  fi
  # Swap helps the larger builds; it may already be on
  if [[ -n ${LAYOUT[PART_SWAP]} ]]; then swapon "${LAYOUT[PART_SWAP]}" 2>/dev/null || true; fi
}

uuid_of() {
  local uuid
  uuid=$(blkid -s UUID -o value "$1" 2>/dev/null || true)
  [[ -n $uuid ]] || die "Could not read the UUID of $1."
  echo "$uuid"
}

# Save everything --resume and the chroot side need inside the new system.
record_layout() {
  local state=$TARGET$STATE_DIR
  LAYOUT[ROOT_UUID]=$(uuid_of "${LAYOUT[PART_ROOT]}")
  LAYOUT[EFI_UUID]="" LAYOUT[SWAP_UUID]=""
  if [[ -n ${LAYOUT[PART_EFI]} ]]; then LAYOUT[EFI_UUID]=$(uuid_of "${LAYOUT[PART_EFI]}"); fi
  if [[ -n ${LAYOUT[PART_SWAP]} ]]; then LAYOUT[SWAP_UUID]=$(uuid_of "${LAYOUT[PART_SWAP]}"); fi
  mkdir -p "$state/done"
  chmod 700 "$state"
  save_config "$state/install.conf" 1
  : >"$state/layout.conf"
  write_kv "$state/layout.conf" LAYOUT "${LAYOUT_KEYS[@]}"
  RESUMABLE=1
}

load_state() { # load_state PREFIX
  read_kv "$1$STATE_DIR/install.conf" CFG "${CONFIG_KEYS[@]}" "${SECRET_KEYS[@]}"
  read_kv "$1$STATE_DIR/layout.conf" LAYOUT "${LAYOUT_KEYS[@]}"
}

# step NAME "Description" FUNCTION - runs FUNCTION unless an earlier run finished it
step() {
  local name=$1 desc=$2 fn=$3
  local marker=$ROOT_PREFIX$STATE_DIR/done/$name
  section "$desc"
  if [[ -e $marker ]]; then
    info "Already done in an earlier run, skipping."
    return 0
  fi
  "$fn"
  touch "$marker"
}

import_gentoo_keys() { # import_gentoo_keys GNUPGHOME
  local home=$1 keyfile=/usr/share/openpgp-keys/gentoo-release.asc
  if [[ -r $keyfile ]] && GNUPGHOME=$home gpg --batch --quiet --import "$keyfile" 2>/dev/null; then
    return 0
  fi
  if GNUPGHOME=$home gpg --batch --quiet --auto-key-locate=clear,nodefault,wkd \
    --locate-keys releng@gentoo.org >/dev/null 2>&1; then
    return 0
  fi
  curl -fsSL --max-time 60 "$GENTOO_KEYS_URL" 2>/dev/null | GNUPGHOME=$home gpg --batch --quiet --import 2>/dev/null
}

verify_stage3_signature() {
  local tarball=$1 url=$2 home status
  if ! have gpg; then
    warn "gpg is not installed, so the stage3 signature was not checked (its checksum was)."
    return 0
  fi
  home=$(mktemp -d)
  if ! import_gentoo_keys "$home"; then
    rm -rf -- "$home"
    warn "Could not get the Gentoo release keys, so the stage3 signature was not checked (its checksum was)."
    return 0
  fi
  if curl -fsSL -o "$tarball.asc" "$url.asc"; then
    status=$(GNUPGHOME=$home gpg --batch --status-fd 1 --verify "$tarball.asc" "$tarball" 2>/dev/null || true)
  else
    status=$(GNUPGHOME=$home gpg --batch --status-fd 1 --verify "$tarball.DIGESTS" 2>/dev/null || true)
  fi
  rm -rf -- "$home"
  if grep -q '^\[GNUPG:\] VALIDSIG' <<<"$status"; then
    info "Signed by Gentoo Release Engineering."
  elif grep -q '^\[GNUPG:\] BADSIG' <<<"$status"; then
    die "The stage3 signature is INVALID. Do not use this download."
  else
    warn "The stage3 signature could not be checked (its checksum was)."
  fi
}

install_stage3() {
  local flavour=${CFG[INIT]} dir list name tarball expected actual
  dir=$STAGE3_BASE/current-stage3-amd64-$flavour
  list=$(retry 3 curl -fsSL "$dir/latest-stage3-amd64-$flavour.txt") ||
    die "Could not get the list of stage3 archives from $dir"
  name=$(awk -v f="$flavour" '$1 ~ ("^stage3-amd64-" f "-[0-9]+T[0-9]+Z\\.tar\\.xz$") { print $1 }' <<<"$list")
  name=${name%%$'\n'*}
  [[ -n $name ]] || die "No stage3 archive is listed in $dir/latest-stage3-amd64-$flavour.txt"
  info "Stage3: $name"
  tarball=$TARGET/$name
  rm -f -- "$tarball" "$tarball.DIGESTS" "$tarball.asc"
  # A progress bar on a terminal; in unattended logs it would be one huge line
  local -a progress=(--progress-bar)
  if [[ $GI_COLOR != 1 ]]; then progress=(--silent --show-error); fi
  retry 3 curl -fL "${progress[@]}" -o "$tarball" "$dir/$name" || die "Could not download $name"
  retry 3 curl -fsSL -o "$tarball.DIGESTS" "$dir/$name.DIGESTS" || die "Could not download $name.DIGESTS"

  expected=$(awk -v f="$name" '/^# SHA512 HASH/ { want = 1; next } /^#/ { want = 0 } want && $2 == f { print $1 }' "$tarball.DIGESTS")
  expected=${expected%%$'\n'*}
  [[ $expected =~ ^[0-9a-f]{128}$ ]] || die "No SHA512 checksum for $name in its DIGESTS file."
  actual=$(sha512sum -- "$tarball")
  actual=${actual%% *}
  [[ $actual == "$expected" ]] || die "The stage3 checksum does not match, so the download is damaged. Run the installer again."
  info "SHA512 checksum matches."
  verify_stage3_signature "$tarball" "$dir/$name"

  info "Unpacking..."
  tar xpf "$tarball" -C "$TARGET" --xattrs-include='*.*' --numeric-owner
  rm -f -- "$tarball" "$tarball.DIGESTS" "$tarball.asc"
}

prepare_chroot() {
  section "Preparing the new system for chroot"
  [[ -e /etc/resolv.conf ]] || die "The live environment has no /etc/resolv.conf, so the new system would have no DNS."
  cp --dereference --remove-destination /etc/resolv.conf "$TARGET/etc/resolv.conf"
  if ! mountpoint -q "$TARGET/proc"; then mount --types proc /proc "$TARGET/proc"; fi
  if ! mountpoint -q "$TARGET/sys"; then
    mount --rbind /sys "$TARGET/sys"
    mount --make-rslave "$TARGET/sys"
  fi
  if ! mountpoint -q "$TARGET/dev"; then
    mount --rbind /dev "$TARGET/dev"
    mount --make-rslave "$TARGET/dev"
  fi
  if ! mountpoint -q "$TARGET/run"; then
    mount --bind /run "$TARGET/run"
    mount --make-slave "$TARGET/run"
  fi
  # Some non-Gentoo live systems make /dev/shm a symlink, which breaks builds
  if [[ -L /dev/shm ]]; then
    rm /dev/shm
    mkdir /dev/shm
    mount --types tmpfs --options nosuid,nodev,noexec shm /dev/shm
    chmod 1777 /dev/shm
  fi
  install -m 0755 "$SCRIPT_PATH" "$TARGET$STATE_DIR/gentooinstall.sh"
  info "Ready."
}

run_chroot() {
  section "Continuing inside the new system"
  if ! chroot "$TARGET" /usr/bin/env -i HOME=/root TERM="${TERM:-linux}" GI_COLOR="$GI_COLOR" \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash "$STATE_DIR/gentooinstall.sh" --in-chroot; then
    die "The installation stopped inside the new system (the reason is shown above)."
  fi
}

unmount_target() {
  sync
  umount -R "$TARGET" 2>/dev/null || umount -Rl "$TARGET"
  if [[ -n ${LAYOUT[PART_SWAP]} ]]; then swapoff "${LAYOUT[PART_SWAP]}" 2>/dev/null || true; fi
}

finish_install() {
  local state=$TARGET$STATE_DIR
  section "Finishing"
  save_config "$state/install.conf" 0 # drops the password hashes
  rm -f -- "$state/gentooinstall.sh"
  touch "$state/done/complete"
  RESUMABLE=0
  if [[ -n $LOG_FILE && -f $LOG_FILE ]]; then
    cp -- "$LOG_FILE" "$TARGET/var/log/gentooinstall.log" || warn "Could not copy the log into the new system."
  fi
  if [[ -s $state/warnings ]]; then
    printf '\n%sWorth a look:%s\n' "$C_YELLOW" "$C_RESET"
    sed 's/^/  - /' "$state/warnings"
  fi
  printf '\n%sGentoo is installed:%s %s on %s, %s.\n' "$C_GREEN" "$C_RESET" \
    "$DE_NAME" "$(menu_value INIT)" "${CFG[DISK]}"
  printf 'Log in as %s. The log of this installation is in /var/log/gentooinstall.log.\n' "${CFG[USERNAME]}"
  if ((OPT_UNATTENDED == 0)) && confirm "Unmount $TARGET now?" y; then
    unmount_target
    echo "Done. Remove the installation medium and reboot."
  else
    printf 'When you are ready:\n  umount -R %s\n  reboot\n' "$TARGET"
  fi
}

continue_install() {
  WARN_FILE=$TARGET$STATE_DIR/warnings
  load_desktop_spec
  step stage3 "Downloading and checking the stage3 archive" install_stage3
  prepare_chroot
  run_chroot
  finish_install
}

fresh_install() {
  section "Partitioning ${CFG[DISK]}"
  release_disk
  partition_disk
  section "Creating file systems"
  format_partitions
  section "Mounting the new system on $TARGET"
  mount_root
  mount_rest
  record_layout
  info "Done."
  continue_install
}

# Find the installation on the disk again (for example after the live system
# was restarted) and mount it.
mount_for_resume() {
  local disk=${CFG[DISK]} root="" part fstype
  if [[ -z $disk ]]; then
    if ((OPT_UNATTENDED)); then die "--resume needs --config FILE (or the installation still mounted on $TARGET)."; fi
    select_disk
    disk=${CFG[DISK]}
    [[ -n $disk ]] || die "No disk chosen."
  fi
  # blkid probes the partitions itself; lsblk's LABEL column needs udev
  while read -r part; do
    if [[ $(blkid -s LABEL -o value "$part" 2>/dev/null || true) == gentoo-root ]]; then
      root=$part
      break
    fi
  done < <(lsblk -nrpo NAME "$disk")
  [[ -n $root ]] || die "No partition labelled gentoo-root on $disk, so there is nothing to resume."
  fstype=$(blkid -s TYPE -o value "$root")
  mkdir -p "$TARGET"
  if [[ $fstype == btrfs ]]; then
    mount -o "subvol=@,$BTRFS_OPTS" "$root" "$TARGET"
    mkdir -p "$TARGET/var"
    mount -o "subvol=@var,$BTRFS_OPTS" "$root" "$TARGET/var"
  else
    mount "$root" "$TARGET"
  fi
}

resume_install() {
  local key
  section "Resuming an unfinished installation"
  if [[ ! -r $TARGET$STATE_DIR/install.conf ]]; then mount_for_resume; fi
  [[ -r $TARGET$STATE_DIR/install.conf ]] || die "No unfinished installation found."
  load_state "$TARGET"
  normalize_config
  mount_rest
  if [[ -e $TARGET$STATE_DIR/done/complete ]]; then
    info "This installation already finished. Nothing to do."
    return 0
  fi
  for key in "${SECRET_KEYS[@]}"; do
    [[ -n ${CFG[$key]} ]] || die "The saved settings have no $key; this installation cannot be resumed."
  done
  info "Installing $(desktop_label "${CFG[DESKTOP]}") on ${CFG[DISK]}"
  check_install_tools
  start_logging
  check_network_and_clock
  ROOT_PREFIX=$TARGET
  RESUMABLE=1
  continue_install
}

# ---------------------------------------------------------------------------
# Inside the new system (chroot)
# ---------------------------------------------------------------------------

reload_env() {
  env-update >/dev/null 2>&1 || true
  trap - ERR
  set +eu
  # shellcheck disable=SC1091
  source /etc/profile >/dev/null 2>&1
  set -eu
  trap 'on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR
}

# Packages get moved in the Gentoo tree (x11-misc/sddm became gui-apps/sddm),
# so follow the repository's move records to keep the package lists working.
current_atom() {
  local atom=$1 new i
  for ((i = 0; i < 5; i++)); do
    if [[ ! $atom =~ ^[a-z0-9-]+/[A-Za-z0-9+_-]+$ ]]; then break; fi
    new=$(awk -v a="$atom" '$1 == "move" && $2 == a { n = $3 } END { print n }' \
      /var/db/repos/gentoo/profiles/updates/* 2>/dev/null || true)
    if [[ -z $new || $new == "$atom" ]]; then break; fi
    info "$atom is now called $new" >&2
    atom=$new
  done
  printf '%s\n' "$atom"
}

map_atoms() { # map_atoms ARRAY ARG... - options and sets are kept as they are
  local -n __mapped=$1
  local arg
  shift
  __mapped=()
  for arg in "$@"; do
    if [[ $arg == -* || $arg == @* ]]; then __mapped+=("$arg"); else __mapped+=("$(current_atom "$arg")"); fi
  done
}

emerge_req() {
  local -a atoms
  map_atoms atoms "$@"
  info "emerge ${atoms[*]}"
  if ! emerge "${EMERGE_OPTS[@]}" "${atoms[@]}"; then
    die "Could not install: ${atoms[*]} (the emerge output above shows why)"
  fi
}

# Optional packages never stop the installation; failures are listed at the end.
emerge_opt() {
  local atom installed
  local -a atoms
  map_atoms atoms "$@"
  info "emerge ${atoms[*]} (optional)"
  if emerge "${EMERGE_OPTS[@]}" --keep-going=y "${atoms[@]}"; then return 0; fi
  for atom in "${atoms[@]}"; do
    installed=$(portageq match / "$atom" 2>/dev/null || true)
    if [[ -n $installed ]]; then continue; fi
    if ! emerge "${EMERGE_OPTS[@]}" "$atom"; then warn "Optional package not installed: $atom"; fi
  done
}

set_conf() { # set_conf FILE KEY VALUE - KEY="VALUE" lines in OpenRC conf.d files
  local file=$1 key=$2 value=$3
  if [[ -f $file ]] && grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=\"${value}\"|" "$file"
  else
    printf '%s="%s"\n' "$key" "$value" >>"$file"
  fi
}

chroot_settings() {
  local tz=${CFG[TIMEZONE]} keymap=${CFG[KEYMAP]} host=${CFG[HOSTNAME]} locale=${CFG[LOCALE]} short
  if [[ ! -f /usr/share/zoneinfo/$tz ]]; then
    warn "Unknown time zone '$tz', using UTC instead."
    tz=UTC
  fi
  ln -sf "../usr/share/zoneinfo/$tz" /etc/localtime
  info "Time zone: $tz"

  echo "$host" >/etc/hostname
  if [[ -f /etc/conf.d/hostname ]]; then set_conf /etc/conf.d/hostname hostname "$host"; fi
  cat >/etc/hosts <<EOF
127.0.0.1   localhost
127.0.1.1   $host
::1         localhost
EOF
  info "Host name: $host"

  if [[ ${CFG[INIT]} == systemd ]]; then
    printf 'KEYMAP=%s\n' "$keymap" >/etc/vconsole.conf
  else
    set_conf /etc/conf.d/keymaps keymap "$keymap"
    set_conf /etc/conf.d/hwclock clock UTC
  fi
  info "Keyboard: $keymap"

  if [[ $locale != C.UTF-8 ]] && ! grep -qxF "$locale UTF-8" /usr/share/i18n/SUPPORTED; then
    warn "Locale $locale is not available; using en_US.UTF-8 instead."
    locale=en_US.UTF-8
  fi
  {
    if [[ $locale != C.UTF-8 ]]; then echo "$locale UTF-8"; fi
    echo "C.UTF-8 UTF-8"
  } >/etc/locale.gen
  locale-gen
  short=${locale%.UTF-8}.utf8
  if ! eselect locale set "$short" >/dev/null 2>&1 && ! eselect locale set "$locale" >/dev/null 2>&1; then
    warn "eselect could not select the locale $locale."
  fi
  if [[ ${CFG[INIT]} == systemd ]]; then printf 'LANG="%s"\n' "$locale" >/etc/locale.conf; fi
  reload_env
}

chroot_sync() {
  # emerge-webrsync downloads a GPG-verified snapshot of the repository
  retry 3 emerge-webrsync || die "Could not download the Gentoo package repository."
  eselect news read --quiet all >/dev/null 2>&1 || true
}

write_make_conf() {
  local cpus jobs use video
  cpus=$(nproc)
  jobs=$(build_jobs)
  use=$(make_use)
  cat >/etc/portage/make.conf <<EOF
# Written by gentooinstall ${VERSION}. See make.conf(5).
COMMON_FLAGS="-O2 -pipe -march=native"
CFLAGS="\${COMMON_FLAGS}"
CXXFLAGS="\${COMMON_FLAGS}"
FCFLAGS="\${COMMON_FLAGS}"
FFLAGS="\${COMMON_FLAGS}"
RUSTFLAGS="-C target-cpu=native"
CHOST="x86_64-pc-linux-gnu"
# One job per 2 GiB of RAM, at most one per CPU thread
MAKEOPTS="-j${jobs} -l${cpus}"
ACCEPT_LICENSE="*"
LINGUAS="en"
LC_MESSAGES=C.utf8
EOF
  {
    if [[ -n $use ]]; then echo "USE=\"$use\""; fi
    if [[ ${CFG[BINPKG]} == yes ]]; then
      echo 'FEATURES="parallel-install getbinpkg binpkg-request-signature"'
    else
      echo 'FEATURES="parallel-install"'
      if [[ ${CFG[DESKTOP]} != console ]]; then
        video=$(video_cards)
        if [[ -n $video ]]; then echo "VIDEO_CARDS=\"$video\""; fi
        echo 'INPUT_DEVICES="libinput synaptics evdev"'
      fi
    fi
  } >>/etc/portage/make.conf
  info "make.conf: ${jobs} build jobs${use:+, USE=\"$use\"}"
}

setup_binhost() {
  local arch=x86-64
  if grep -q 'x86-64-v3 (supported' <<<"$(/lib64/ld-linux-x86-64.so.2 --help 2>/dev/null || true)"; then
    arch=x86-64-v3
  fi
  mkdir -p /etc/portage/binrepos.conf
  rm -f /etc/portage/binrepos.conf/gentoobinhost.conf # name used by older stage3 archives
  cat >/etc/portage/binrepos.conf/gentoo.conf <<EOF
[gentoo]
priority = 1
sync-uri = ${BINHOST_BASE}/${arch}
location = /var/cache/binhost/gentoo
verify-signature = true
EOF
  # Keyring that verifies the binary package signatures
  if retry 2 getuto; then
    info "Binary packages enabled ($arch)."
  else
    warn "getuto could not set up the binary package keyring, so everything is compiled from source."
    sed -i 's/ getbinpkg binpkg-request-signature//' /etc/portage/make.conf
  fi
}

write_package_files() {
  local dir=/etc/portage
  mkdir -p "$dir/package.use" "$dir/package.accept_keywords"
  # Portage's automatic changes go here instead of into the files below
  touch "$dir/package.use/zz-autounmask" "$dir/package.accept_keywords/zz-autounmask"
  cat >"$dir/package.use/installkernel" <<'EOF'
# Build the initramfs with dracut and add new kernels to the GRUB menu
sys-kernel/installkernel dracut grub
EOF
  case ${CFG[DESKTOP]} in
    kde)
      cat >"$dir/package.use/kde" <<'EOF'
kde-frameworks/kio -kwallet
kde-frameworks/kwallet-runtime -keyring -legacy-kwallet
kde-frameworks/kwallet -keyring -legacy-kwallet
dev-qt/qtbase sql sqlite
EOF
      # Only on OpenRC: on systemd these would fight the profile and force Qt
      # to be compiled instead of using the binary packages
      if [[ ${CFG[INIT]} == openrc ]]; then
        cat >>"$dir/package.use/kde" <<'EOF'
dev-qt/qtbase -systemd
dev-qt/qtdeclarative -systemd
dev-qt/qttools -systemd
dev-qt/qt5compat -systemd
EOF
      fi
      ;;
    gnome)
      cat >"$dir/package.use/gnome" <<'EOF'
gnome-base/gnome -games -extras
gnome-base/gnome-shell -bluetooth
gnome-base/gdm wayland
gnome-base/nautilus previewer sendto
EOF
      ;;
    xfce)
      cat >"$dir/package.use/xfce" <<'EOF'
xfce-base/xfce4-meta -minimal
xfce-base/thunar udisks
x11-misc/lightdm -qt5 gtk
EOF
      ;;
  esac
  if [[ ${CFG[BINPKG]} == no && ${CFG[DESKTOP]} != console ]]; then
    # Build-time dependency cycles only matter when compiling
    cat >"$dir/package.use/dep-cycles" <<'EOF'
media-libs/tiff -webp
media-libs/libwebp -tiff
dev-python/pillow -truetype
EOF
    # The binhost only carries stable packages, so testing keywords are only
    # used when compiling
    case ${CFG[DESKTOP]} in
      kde) printf '%s\n' "dev-qt/* ~amd64" "kde-frameworks/* ~amd64" "kde-plasma/* ~amd64" ;;
      gnome) printf '%s\n' "gnome-base/* ~amd64" "gnome-extra/* ~amd64" ;;
      xfce) printf '%s\n' "xfce-base/* ~amd64" "xfce-extra/* ~amd64" ;;
    esac >"$dir/package.accept_keywords/desktop"
  fi
}

chroot_portage() {
  local profile
  profile=$(target_profile)
  info "Profile: $profile"
  if ! eselect profile set "$profile"; then
    eselect profile list | grep -F '23.0' || true
    die "The profile $profile is not available."
  fi
  write_make_conf
  if [[ ${CFG[BINPKG]} == yes ]]; then setup_binhost; fi
  write_package_files
  reload_env
}

chroot_fstab() {
  local entry sub mp pass
  {
    echo "# Written by gentooinstall. See fstab(5)."
    echo "# <fs>  <mount point>  <type>  <options>  <dump>  <pass>"
    if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then
      for entry in "${BTRFS_SUBVOLS[@]}"; do
        sub=${entry%%:*} mp=${entry#*:} pass=2
        if [[ $mp == / ]]; then pass=1; fi
        printf 'UUID=%s  %-12s btrfs  subvol=%s,%s  0 %s\n' "${LAYOUT[ROOT_UUID]}" "$mp" "$sub" "$BTRFS_OPTS" "$pass"
      done
    else
      printf 'UUID=%s  %-12s ext4   defaults,noatime  0 1\n' "${LAYOUT[ROOT_UUID]}" /
    fi
    if [[ -n ${LAYOUT[EFI_UUID]} ]]; then
      printf 'UUID=%s  %-12s vfat   defaults,noatime  0 2\n' "${LAYOUT[EFI_UUID]}" /boot
    fi
    if [[ -n ${LAYOUT[SWAP_UUID]} ]]; then
      printf 'UUID=%s  %-12s swap   sw  0 0\n' "${LAYOUT[SWAP_UUID]}" none
    fi
  } >/etc/fstab
  cat /etc/fstab
}

chroot_bootloader() {
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then
    emerge_req sys-boot/grub sys-boot/efibootmgr
    if [[ -d /sys/firmware/efi ]] && ! mountpoint -q /sys/firmware/efi/efivars; then
      mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
    fi
    if ! grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Gentoo; then
      warn "Could not add a Gentoo entry to the firmware boot menu; the computer will use the fallback loader instead."
    fi
    # Fallback loader (EFI/BOOT/BOOTX64.EFI) for firmware that forgets or ignores boot entries
    grub-install --target=x86_64-efi --efi-directory=/boot --removable
  else
    emerge_req sys-boot/grub
    grub-install --target=i386-pc "${CFG[DISK]}"
  fi
}

# Prints the newest kernel image in /boot. installkernel names it
# vmlinuz-<version>, but kernel-<version> when it goes through systemd's
# kernel-install (USE=systemd, the default on systemd profiles).
kernel_image() {
  local file found=""
  for file in /boot/vmlinuz-* /boot/kernel-*; do
    if [[ -f $file && (-z $found || $file -nt $found) ]]; then found=$file; fi
  done
  if [[ -z $found ]]; then return 1; fi
  echo "$found"
}

chroot_kernel() {
  local -a pkgs=(sys-kernel/linux-firmware)
  # Installed before the kernel so that dracut puts them in the initramfs
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then pkgs+=(sys-fs/btrfs-progs); fi
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then pkgs+=(sys-fs/dosfstools); fi
  emerge_req "${pkgs[@]}"
  if grep -q GenuineIntel /proc/cpuinfo; then emerge_opt sys-firmware/intel-microcode; fi
  emerge_req sys-kernel/gentoo-kernel-bin
  # An interrupted or failed earlier run can leave the package installed but the
  # kernel not copied to /boot; emerge --config deploys it again.
  if ! kernel_image >/dev/null || ! have_glob '/boot/initramfs-*'; then
    info "The kernel is not in /boot yet; deploying it again"
    if ! emerge --ask=n --config sys-kernel/gentoo-kernel-bin; then
      warn "emerge --config sys-kernel/gentoo-kernel-bin failed."
    fi
  fi
  kernel_image >/dev/null || die "No kernel in /boot after installing gentoo-kernel-bin."
  have_glob '/boot/initramfs-*' || die "No initramfs in /boot after installing gentoo-kernel-bin."
  info "Kernel: $(kernel_image)"
}

chroot_grub_config() {
  local cfg=/boot/grub/grub.cfg uuid=${LAYOUT[ROOT_UUID]}
  local -a add=()
  grub-mkconfig -o "$cfg"
  if ! grep -q "root=UUID=$uuid" "$cfg"; then add+=("root=UUID=$uuid"); fi
  if [[ ${CFG[FILESYSTEM]} == btrfs ]] && ! grep -q 'rootflags=subvol=@' "$cfg"; then
    add+=("rootflags=subvol=@")
  fi
  if ((${#add[@]})); then
    info "Adding ${add[*]} to the kernel command line"
    # shellcheck disable=SC2016 # ${GRUB_CMDLINE_LINUX} is expanded by grub-mkconfig
    printf '\n# Added by gentooinstall\nGRUB_CMDLINE_LINUX="${GRUB_CMDLINE_LINUX} %s"\n' "${add[*]}" >>/etc/default/grub
    grub-mkconfig -o "$cfg"
    grep -q "root=UUID=$uuid" "$cfg" || die "The GRUB menu does not boot the new root file system (root=UUID=$uuid)."
  fi
  grep -Eq '^[[:space:]]*linux[[:space:]]+[^[:space:]]*/(vmlinuz|kernel)-' "$cfg" ||
    die "The GRUB menu has no kernel entry."
  info "GRUB menu written to $cfg"
}

chroot_world() {
  emerge_req --update --deep --newuse @world
}

configure_display_manager() {
  local conf=/etc/conf.d/display-manager
  if [[ -z $DM ]]; then return 0; fi
  if [[ ${CFG[INIT]} == openrc ]]; then
    if [[ ! -f $conf ]]; then echo 'CHECKVT=7' >"$conf"; fi
    set_conf "$conf" DISPLAYMANAGER "$DM"
    info "Display manager: $DM ($conf)"
  fi
  if [[ $DM == lightdm ]]; then
    mkdir -p /etc/lightdm/lightdm.conf.d
    printf '[Seat:*]\ngreeter-session=lightdm-gtk-greeter\n' >/etc/lightdm/lightdm.conf.d/50-gentooinstall.conf
  fi
}

install_nvidia() {
  if ! emerge "${EMERGE_OPTS[@]}" x11-drivers/nvidia-drivers; then
    warn "nvidia-drivers could not be installed; the open-source nouveau driver is used instead."
    return 0
  fi
  mkdir -p /etc/modprobe.d /etc/X11/xorg.conf.d
  printf 'blacklist nouveau\noptions nouveau modeset=0\n' >/etc/modprobe.d/blacklist-nouveau.conf
  cat >/etc/X11/xorg.conf.d/10-nvidia.conf <<'EOF'
Section "Device"
  Identifier "Nvidia Card"
  Driver "nvidia"
EndSection
EOF
  info "NVIDIA driver installed and nouveau disabled."
}

chroot_desktop() {
  emerge_req "${DE_REQUIRED[@]}"
  configure_display_manager
  if [[ ${CFG[GPU]} == nvidia && ${CFG[DESKTOP]} != console ]]; then install_nvidia; fi
  emerge_opt "${DE_OPTIONAL[@]}"
}

chroot_extras() {
  local -a extra=()
  read -ra extra <<<"${CFG[EXTRA_PACKAGES]}"
  if ((${#extra[@]} == 0)); then
    info "None chosen."
    return 0
  fi
  emerge_opt "${extra[@]}"
}

openrc_enable() { # openrc_enable SERVICE RUNLEVEL
  [[ -e /etc/init.d/$1 ]] || die "The $1 service is missing (/etc/init.d/$1)."
  if [[ ! -e /etc/runlevels/$2/$1 ]]; then rc-update add "$1" "$2"; fi
  info "$1 starts in the $2 runlevel."
}

services_openrc() {
  if [[ ${CFG[DESKTOP]} == console ]]; then
    openrc_enable dhcpcd default
    openrc_enable sshd default
    return 0
  fi
  if [[ -e /etc/init.d/dbus ]]; then openrc_enable dbus default; fi
  if [[ -e /etc/init.d/elogind ]]; then openrc_enable elogind boot; fi
  openrc_enable NetworkManager default
  openrc_enable display-manager default
}

services_systemd() {
  local unit
  local -a user_units=()
  systemd-machine-id-setup
  systemctl preset-all --preset-mode=enable-only
  if [[ ${CFG[DESKTOP]} == console ]]; then
    mkdir -p /etc/systemd/network
    cat >/etc/systemd/network/20-wired.network <<'EOF'
# Every wired interface gets an address by DHCP
[Match]
Name=en* eth*

[Network]
DHCP=yes
EOF
    systemctl enable systemd-networkd.service systemd-resolved.service sshd.service
    systemctl set-default multi-user.target
    return 0
  fi
  # NetworkManager manages the network; networkd would only delay booting
  systemctl disable systemd-networkd.service systemd-networkd.socket \
    systemd-networkd-wait-online.service >/dev/null 2>&1 || true
  systemctl enable NetworkManager.service "$DM.service"
  systemctl set-default graphical.target
  for unit in pipewire.socket pipewire-pulse.socket wireplumber.service; do
    if [[ -e /usr/lib/systemd/user/$unit ]]; then user_units+=("$unit"); fi
  done
  if ((${#user_units[@]})); then systemctl --global enable "${user_units[@]}"; fi
}

chroot_services() {
  if [[ ${CFG[INIT]} == systemd ]]; then services_systemd; else services_openrc; fi
}

chroot_users() {
  local user=${CFG[USERNAME]} group list
  local -a wanted=(wheel plugdev network) groups=()
  if [[ ${CFG[DESKTOP]} != console ]]; then wanted+=(video audio lp); fi
  for group in plugdev network; do
    if ! getent group "$group" >/dev/null; then groupadd "$group"; fi
  done
  for group in "${wanted[@]}"; do
    if getent group "$group" >/dev/null; then groups+=("$group"); fi
  done
  list=$(
    IFS=,
    echo "${groups[*]}"
  )
  if id -u "$user" >/dev/null 2>&1; then
    usermod -aG "$list" "$user"
  else
    useradd -m -G "$list" -s /bin/bash "$user"
  fi
  printf 'root:%s\n%s:%s\n' "${CFG[ROOT_PASSWORD_HASH]}" "$user" "${CFG[USER_PASSWORD_HASH]}" | chpasswd -e
  info "User $user created (groups: $list)."
  # Members of wheel may use sudo with their password
  mkdir -p /etc/sudoers.d
  echo '%wheel ALL=(ALL:ALL) ALL' >/etc/sudoers.d/10-wheel
  chmod 0440 /etc/sudoers.d/10-wheel
  if have visudo && ! visudo -cqf /etc/sudoers.d/10-wheel; then
    rm -f /etc/sudoers.d/10-wheel
    die "The sudo rule for wheel is invalid."
  fi
}

# Always runs last, also after --resume, because prepare_chroot copies the live
# resolv.conf over the link.
chroot_finalize() {
  if [[ ${CFG[INIT]} == systemd && ${CFG[DESKTOP]} == console ]]; then
    ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  fi
}

verify() { # verify "Description" COMMAND...
  local desc=$1
  shift
  if "$@" >/dev/null 2>&1; then
    printf '  %sOK%s    %s\n' "$C_GREEN" "$C_RESET" "$desc"
  else
    printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RESET" "$desc"
    VERIFY_FAILED+=("$desc")
  fi
}

init_is_systemd() { [[ $(readlink -f /sbin/init) == */systemd ]]; }

password_is_set() {
  local field
  field=$(getent shadow "$1" | cut -d: -f2)
  [[ -n $field && $field != '!'* && $field != '*'* ]]
}

service_enabled() {
  if [[ ${CFG[INIT]} == systemd ]]; then
    systemctl is-enabled --quiet "$1"
  else
    have_glob "/etc/runlevels/*/$1"
  fi
}

chroot_verify() {
  local uuid=${LAYOUT[ROOT_UUID]} svc
  local -a services=()
  section "Checking the installed system"
  VERIFY_FAILED=()
  verify "Kernel in /boot" kernel_image
  verify "Initramfs in /boot" have_glob '/boot/initramfs-*'
  verify "GRUB menu boots root=UUID=$uuid" grep -q "root=UUID=$uuid" /boot/grub/grub.cfg
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then
    verify "Fallback EFI loader" test -f /boot/EFI/BOOT/BOOTX64.EFI
  fi
  verify "/etc/fstab mounts the root file system" grep -Eq "^UUID=${uuid}[[:space:]]+/[[:space:]]" /etc/fstab
  verify "/sbin/init exists" test -e /sbin/init
  if [[ ${CFG[INIT]} == systemd ]]; then verify "/sbin/init is systemd" init_is_systemd; fi
  verify "User ${CFG[USERNAME]} exists" id -u "${CFG[USERNAME]}"
  verify "Root password is set" password_is_set root
  verify "Password for ${CFG[USERNAME]} is set" password_is_set "${CFG[USERNAME]}"
  case ${CFG[INIT]}:${CFG[DESKTOP]} in
    openrc:console) services=(dhcpcd sshd) ;;
    openrc:*) services=(NetworkManager display-manager) ;;
    systemd:console) services=(systemd-networkd sshd) ;;
    systemd:*) services=(NetworkManager "$DM") ;;
  esac
  for svc in "${services[@]}"; do verify "$svc starts at boot" service_enabled "$svc"; done
  if ((${#VERIFY_FAILED[@]})); then
    die "${#VERIFY_FAILED[@]} check(s) failed: $(
      IFS=';'
      echo "${VERIFY_FAILED[*]}"
    )"
  fi
}

chroot_main() {
  ROOT_PREFIX=""
  [[ -r $STATE_DIR/install.conf ]] || die "$STATE_DIR/install.conf is missing; run the installer from the live system."
  load_state ""
  WARN_FILE=$STATE_DIR/warnings
  load_desktop_spec
  reload_env
  step settings "Time zone, host name, keyboard and locale" chroot_settings
  step sync "Downloading the Gentoo package repository" chroot_sync
  step portage "Profile and Portage settings" chroot_portage
  step fstab "Writing /etc/fstab" chroot_fstab
  step bootloader "Installing the GRUB boot loader" chroot_bootloader
  step kernel "Installing the kernel, firmware and initramfs" chroot_kernel
  step grubcfg "Writing the GRUB menu" chroot_grub_config
  step world "Updating the base system (@world)" chroot_world
  step desktop "Installing $DE_NAME" chroot_desktop
  step extras "Installing extra packages" chroot_extras
  step services "Enabling services" chroot_services
  step users "Creating the user and setting passwords" chroot_users
  chroot_finalize
  chroot_verify
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

usage() {
  cat <<EOF
Usage: ${0##*/} [options]

Installs Gentoo Linux (amd64) with KDE Plasma, GNOME, XFCE or console only,
on OpenRC or systemd. Run it as root from a Linux live environment. Every
setting is shown in a menu before anything is written to disk.

Options:
  -c, --config FILE   Start from settings saved earlier (menu option "s" or --dry-run)
      --desktop NAME  Preselect the desktop: kde, gnome, xfce or console
      --init NAME     Preselect the init system: openrc or systemd
      --unattended    Install without any questions. FILE must contain every
                      setting, including the password hashes. ERASES THE DISK
                      WITHOUT ASKING.
      --dry-run       Go through the settings, show the plan and save the
                      settings, without changing anything
      --resume        Continue an installation that stopped, after fixing the
                      cause. Finished steps are skipped.
  -h, --help          Show this help
  -V, --version       Show the version

The log is written to /var/log/gentooinstall.log and copied into the new system.
EOF
}

parse_args() {
  while (($#)); do
    case $1 in
      -c | --config)
        (($# >= 2)) || die "$1 needs a file name."
        OPT_CONFIG=$2
        shift
        ;;
      --desktop)
        (($# >= 2)) || die "$1 needs a value."
        OPT_DESKTOP=$2
        shift
        ;;
      --init)
        (($# >= 2)) || die "$1 needs a value."
        OPT_INIT=$2
        shift
        ;;
      --unattended) OPT_UNATTENDED=1 ;;
      --dry-run) OPT_DRY_RUN=1 ;;
      --resume) OPT_RESUME=1 ;;
      --in-chroot) OPT_IN_CHROOT=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      -V | --version)
        echo "gentooinstall $VERSION"
        exit 0
        ;;
      *) die "Unknown option: $1 (see --help)" ;;
    esac
    shift
  done
}

main() {
  local problems path
  parse_args "$@"
  if ((OPT_IN_CHROOT)); then
    chroot_main
    return 0
  fi

  host_preflight
  set_defaults
  if [[ -n $OPT_CONFIG ]]; then read_kv "$OPT_CONFIG" CFG "${CONFIG_KEYS[@]}" "${SECRET_KEYS[@]}"; fi
  if [[ -n $OPT_DESKTOP ]]; then CFG[DESKTOP]=$OPT_DESKTOP; fi
  if [[ -n $OPT_INIT ]]; then CFG[INIT]=$OPT_INIT; fi
  normalize_config

  if ((OPT_RESUME)); then
    resume_install
    return 0
  fi
  if ((OPT_DRY_RUN == 0)); then check_network_and_clock; fi
  notice_unfinished

  if ((OPT_UNATTENDED)); then
    problems=$(config_problems)
    if [[ -n $problems ]]; then
      sed 's/^/  - /' <<<"$problems" >&2
      die "The settings are incomplete (see above)."
    fi
  else
    run_menu
  fi
  show_plan

  if ((OPT_DRY_RUN)); then
    path=$(default_config_path)
    save_config "$path" 1
    printf '\nDry run: nothing was changed. Settings (with password hashes) saved to %s\n' "$path"
    printf 'Install with: %s --config %s\n' "$SCRIPT_CMD" "$path"
    return 0
  fi
  if ((OPT_UNATTENDED == 0)); then confirm_erase; fi

  start_logging
  check_install_tools
  ROOT_PREFIX=$TARGET
  fresh_install
}

# Sourcing the file (for tests) only defines the functions
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
