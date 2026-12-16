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
readonly -a CONFIG_KEYS=(DISK BOOT_MODE FILESYSTEM SWAP SWAP_GB DESKTOP INIT GPU BINPKG
  HOSTNAME NETWORK NET_COPY BLUETOOTH USERNAME TIMEZONE KEYMAP LOCALE APPS EXTRA_PACKAGES)
readonly -a SECRET_KEYS=(ROOT_PASSWORD_HASH USER_PASSWORD_HASH)
readonly -a LAYOUT_KEYS=(PART_EFI PART_SWAP PART_ROOT EFI_UUID SWAP_UUID ROOT_UUID)
readonly -a MENU_ITEMS=(DISK BOOT_MODE FILESYSTEM SWAP DESKTOP INIT GPU BINPKG
  HOSTNAME NETWORK BLUETOOTH USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH TIMEZONE KEYMAP LOCALE
  APPS EXTRA_PACKAGES)

# --noreplace: a step repeated by --resume skips packages that are already installed
# Rules for the settings that are typed in
readonly RE_HOST='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
readonly RE_USER='^[a-z_][a-z0-9_-]{0,31}$'
readonly RE_TZ='^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$'
readonly RE_KEYMAP='^[A-Za-z0-9_.-]+$'
readonly RE_LOCALE='^[A-Za-z0-9_@.-]+$'
readonly RE_ATOM='^[A-Za-z0-9<>=~@][A-Za-z0-9@<>=~*/:._+-]*$'

readonly -a EMERGE_OPTS=(--ask=n --quiet-build=y --backtrack=300 --noreplace
  --autounmask=y --autounmask-write=y --autounmask-continue=y)

declare -A CFG=() LAYOUT=()
declare -a READ_KEYS=() # the settings the last file read by read_kv had
declare -a DE_REQUIRED=() DE_OPTIONAL=() VERIFY_FAILED=()
DE_NAME="" DM=""

OPT_CONFIG="" OPT_DESKTOP="" OPT_INIT=""
OPT_UNATTENDED=0 OPT_DRY_RUN=0 OPT_RESUME=0 OPT_IN_CHROOT=0 OPT_PLAIN=0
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
  LAST_ERROR=$*
  printf '%sERROR:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
  exit 1
}

on_err() {
  printf '%sERROR:%s "%s" failed with exit code %s (line %s)\n' \
    "$C_RED" "$C_RESET" "$3" "$1" "$2" >&2
}

on_exit() {
  local rc=$?
  if ((OPT_IN_CHROOT)); then return 0; fi
  progress_stop
  if ((rc != 0 && TUI_ACTIVE && RESUMABLE)); then tui_error_screen "$rc"; fi
  tui_stop
  if ((rc == 0)); then return 0; fi
  {
    # The full-screen interface hid the error or sent it only to the log
    if ((TUI_USED)); then
      if ((rc == 130)); then echo "The installation was stopped."; else last_errors; fi
    fi
    if ((RESUMABLE)); then
      printf '\n%sThe installation stopped before it finished.%s\n' "$C_RED" "$C_RESET"
      if [[ -n $LOG_FILE ]]; then printf 'Full log: %s\n' "$LOG_FILE"; fi
      printf 'Fix the problem shown above, then continue where it stopped with:\n  %s --resume\n' "$SCRIPT_CMD"
    fi
  } | if ((TUI_USED)); then tee /dev/tty >&2; else cat >&2; fi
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
  READ_KEYS=()
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    if [[ $line =~ ^[[:space:]]*(#.*)?$ ]]; then continue; fi
    if [[ ! $line =~ $re_kv ]]; then die "$file line $n: expected KEY=value"; fi
    key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
    if [[ $value =~ $re_sq || $value =~ $re_dq ]]; then value=${BASH_REMATCH[1]}; fi
    if [[ $allowed != *" $key "* ]]; then die "$file line $n: unknown setting $key"; fi
    __dst[$key]=$value
    READ_KEYS+=("$key")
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
# laptops get the GPU that works without the proprietary driver. The result is
# kept in DETECTED_GPU, because the settings screen asks for it on every redraw.
DETECTED_GPU=""
detect_gpu() {
  if [[ -n $DETECTED_GPU ]]; then
    echo "$DETECTED_GPU"
    return 0
  fi
  probe_gpu
}

probe_gpu() {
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

# Swap is "zram" (compressed swap in RAM, the default on Fedora and in
# archinstall), "partition", "zram+partition" (zram is used first) or "none".
swap_has_zram() { [[ ${CFG[SWAP]} == zram || ${CFG[SWAP]} == zram+partition ]]; }
swap_has_partition() { [[ ${CFG[SWAP]} == partition || ${CFG[SWAP]} == zram+partition ]]; }

# Size of the swap partition in GiB, 0 when there is none
swap_partition_gib() {
  if swap_has_partition && [[ ${CFG[SWAP_GB]} =~ ^[0-9]+$ ]]; then
    echo "${CFG[SWAP_GB]}"
  else
    echo 0
  fi
}

swap_text() { # short, for the settings screen
  case ${CFG[SWAP]} in
    zram) echo "zram (compressed RAM)" ;;
    partition) echo "${CFG[SWAP_GB]} GiB partition" ;;
    zram+partition) echo "zram + ${CFG[SWAP_GB]} GiB partition" ;;
    none) echo "none" ;;
    *) echo "${CFG[SWAP]}" ;;
  esac
}

# Network is "networkmanager" (wired and Wi-Fi, changed later with nmtui or the
# desktop's settings), "dhcp" (wired DHCP with dhcpcd or systemd-networkd) or
# "none". With NET_COPY=yes the live system's NetworkManager connections are
# copied, so the Wi-Fi joined for the installation works on the first boot.
LIVE_NM_DIR=${GI_LIVE_NM_DIR:-/etc/NetworkManager/system-connections}

# live_connections ARRAY - the live system's saved NetworkManager connections,
# as "FILE<tab>NAME"; loopback connections are left out
live_connections() {
  local -n __lc=$1
  local file id type
  __lc=()
  for file in "$LIVE_NM_DIR"/*; do
    if [[ ! -f $file || ! -r $file ]] || ! grep -q '^\[connection\]' "$file"; then continue; fi
    id=$(awk -F= '$1 == "id" { print substr($0, 4); exit }' "$file")
    type=$(awk -F= '$1 == "type" { print $2; exit }' "$file")
    if [[ $type == loopback ]]; then continue; fi
    __lc+=("$file"$'\t'"${id:-${file##*/}}")
  done
}

# Names of the connections that will be copied, joined with ", "
live_connection_names() {
  local entry names=""
  local -a conns=()
  live_connections conns
  for entry in "${conns[@]}"; do names+="${names:+, }${entry#*$'\t'}"; done
  echo "$names"
}

net_text() { # short, for the settings screen
  local -a conns=()
  case ${CFG[NETWORK]} in
    networkmanager)
      if [[ ${CFG[NET_COPY]} == yes ]]; then live_connections conns; fi
      if ((${#conns[@]})); then echo "NetworkManager + ${#conns[@]} saved"; else echo "NetworkManager"; fi
      ;;
    dhcp) echo "DHCP, wired only" ;;
    none) echo "none" ;;
    *) echo "${CFG[NETWORK]}" ;;
  esac
}

net_plan() { # long, for the plan
  local names
  case ${CFG[NETWORK]} in
    networkmanager)
      names=""
      if [[ ${CFG[NET_COPY]} == yes ]]; then names=$(live_connection_names); fi
      if [[ -n $names ]]; then
        echo "NetworkManager, with this live system's saved connections: $names"
      else
        echo "NetworkManager"
      fi
      ;;
    dhcp)
      if [[ ${CFG[INIT]} == systemd ]]; then
        echo "DHCP on wired interfaces (systemd-networkd)"
      else
        echo "DHCP on wired interfaces (dhcpcd)"
      fi
      ;;
    *) echo "none: set it up yourself after the first boot" ;;
  esac
}

# Bluetooth is on by default when this computer has an adapter
bluetooth_default() {
  if compgen -G '/sys/class/bluetooth/hci*' >/dev/null; then echo yes; else echo no; fi
}

# Apps for the Apps setting, one per line:
#   id|name|package|repository|needs a desktop (1/0)|packages accepted in testing (~amd64)|
#   packages unmasked in their overlay|service to enable
# A repository other than gentoo is added only when one of its apps is ticked.
# The unofficial overlays (and ::kde, which carries newer KDE than Gentoo's
# stable one) are masked except for the packages listed, so they never replace
# Gentoo's own packages. Binary packages are used where they exist.
readonly -a APP_CATALOGUE=(
  "firefox|Firefox|www-client/firefox-bin|gentoo|1|||"
  "chrome|Google Chrome|www-client/google-chrome|gentoo|1|||"
  "brave-origin|Brave Origin|www-client/brave-origin-bin|Miezhiko|1|www-client/brave-origin-bin|www-client/brave-origin-bin|"
  "ladybird|Ladybird|www-client/ladybird-bin|bentoo|1|www-client/ladybird-bin|www-client/ladybird-bin|"
  "ghostty|Ghostty|gui-terms/ghostty|gentoo|1|||"
  "kwi|Kwi (KDE terminal)|gui-terms/kwi|kde|1|gui-terms/kwi dev-libs/libghostty-vt|gui-terms/kwi|"
  "claude-code|Claude Code|dev-util/claude-code|gentoo|0|||"
  "opencode|opencode|dev-util/opencode-bin|guru|0|dev-util/opencode-bin||"
  "grok|Grok|app-misc/grok-bot-bin|bentoo|1|app-misc/grok-bot-bin|app-misc/grok-bot-bin|"
  "obsidian|Obsidian|app-office/obsidian|guru|1|app-office/obsidian||"
  "1password|1Password|gui-apps/1password|guru|1|gui-apps/1password app-misc/1password-cli acct-group/onepassword acct-group/onepassword-mcp||"
  "telegram|Telegram|net-im/telegram-desktop-bin|gentoo|1|net-im/telegram-desktop-bin||"
  "discord|Discord|net-im/discord|gentoo|1|||"
  "spotify|Spotify|media-sound/spotify|gentoo|1|||"
  "transmission|Transmission|net-p2p/transmission|gentoo|1|||"
  "obs|OBS Studio|media-video/obs-studio|gentoo|1|||"
  "windscribe|Windscribe|net-vpn/windscribe-bin|vitaly-zdanevich-overlay|1|net-vpn/windscribe-bin acct-group/windscribe acct-user/windscribe|net-vpn/windscribe-bin acct-group/windscribe acct-user/windscribe|windscribe-helper"
)
readonly -a MASKED_REPOS=(kde bentoo Miezhiko vitaly-zdanevich-overlay)

app_field() { # app_field ID FIELD(1-8) - fails for an unknown app
  local entry
  local -a f=()
  for entry in "${APP_CATALOGUE[@]}"; do
    if [[ ${entry%%|*} == "$1" ]]; then
      IFS='|' read -r -a f <<<"$entry"
      echo "${f[$2 - 1]:-}"
      return 0
    fi
  done
  return 1
}

app_source() { # where an app comes from, for the picker and the plan
  case $(app_field "$1" 4) in
    gentoo) echo "Gentoo" ;;
    guru) echo "GURU (community)" ;;
    kde) echo "Gentoo KDE overlay" ;;
    *) echo "third-party overlay $(app_field "$1" 4)" ;;
  esac
}

apps_text() { # the ticked apps' names
  local id names=""
  local -a ids=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do names+="${names:+, }$(app_field "$id" 2 || echo "$id")"; done
  echo "${names:-none}"
}

# Unticks the apps that need a desktop (for a console install)
# apps_short WIDTH - as many names as fit, then "+N more"
apps_short() {
  local width=$1 id k s n
  local -a ids=() names=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do names+=("$(app_field "$id" 2 || echo "$id")"); done
  n=${#names[@]}
  if ((n == 0)); then
    echo none
    return 0
  fi
  for ((k = n; k >= 1; k--)); do
    printf -v s '%s, ' "${names[@]:0:k}"
    s=${s%, }
    if ((k < n)); then s+=" +$((n - k)) more"; fi
    if ((${#s} <= width || k == 1)); then break; fi
  done
  echo "$s"
}

apps_drop_desktop_only() {
  local id kept=""
  local -a ids=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do
    if [[ $(app_field "$id" 5 || true) != 1 ]]; then kept+="${kept:+ }$id"; fi
  done
  CFG[APPS]=$kept
}

# The catalogue as value:label entries for the pickers
app_options() {
  local -n __ao=$1
  local entry id name
  __ao=()
  for entry in "${APP_CATALOGUE[@]}"; do
    id=${entry%%|*}
    if [[ ${CFG[DESKTOP]} == console && $(app_field "$id" 5) == 1 ]]; then continue; fi
    name=$(app_field "$id" 2)
    __ao+=("$id:$(printf '%-20s %s' "$name" "$(app_source "$id")")")
  done
}

# Settings files saved by older versions lack the newer settings. Give those the
# values that match how the older versions installed. (Files that only set a few
# settings, such as an apps list, keep the defaults.)
legacy_settings() { # legacy_settings KEY_FOUND_IN_THE_FILE...
  local found=" $* "
  if [[ $found != *" SWAP "* ]]; then
    if [[ ${CFG[SWAP_GB]} =~ ^[0-9]+$ ]] && ((10#${CFG[SWAP_GB]} > 0)); then CFG[SWAP]=partition; else CFG[SWAP]=none; fi
  fi
  if [[ $found != *" NETWORK "* ]]; then
    if [[ ${CFG[DESKTOP]} == console ]]; then CFG[NETWORK]=dhcp; else CFG[NETWORK]=networkmanager; fi
  fi
  if [[ $found != *" NET_COPY "* ]]; then CFG[NET_COPY]=no; fi
  if [[ $found != *" BLUETOOTH "* ]]; then CFG[BLUETOOTH]=no; fi
  if [[ $found != *" APPS "* ]]; then
    if [[ ${CFG[DESKTOP]} == console ]]; then CFG[APPS]=""; else CFG[APPS]=firefox; fi
  fi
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

# This processor's CPU_FLAGS_X86 (what app-portage/cpuid2cpuflags prints),
# from the kernel's names for its features.
cpu_flags_x86() {
  local desc=/var/db/repos/gentoo/profiles/desc/cpu_flags_x86.desc
  awk -v desc="$desc" '
    BEGIN {
      while ((getline line < desc) > 0) if (line ~ /^[a-z0-9_]+ - /) { split(line, f, " "); known[f[1]] = 1; n++ }
      if (!n) {
        split("3dnow 3dnowext aes amx_bf16 amx_int8 amx_tile avx avx2 avx512f avx512dq avx512cd avx512bw avx512vl avx512ifma " \
          "avx512vbmi avx512_bf16 avx512_bitalg avx512_fp16 avx512_vbmi2 avx512_vnni avx512_vp2intersect " \
          "avx512_vpopcntdq avx_vnni bmi1 bmi2 f16c fma3 fma4 mmx mmxext padlock pclmul popcnt rdrand " \
          "sha sse sse2 sse3 sse4_1 sse4_2 sse4a ssse3 vpclmulqdq xop", l, " ")
        for (i in l) known[l[i]] = 1
      }
      ren["pni"] = "sse3"; ren["fma"] = "fma3"; ren["pclmulqdq"] = "pclmul"; ren["sha_ni"] = "sha"
    }
    /^flags[ \t]*:/ {
      for (i = 3; i <= NF; i++) { x = ($i in ren) ? ren[$i] : $i; if (x in known) have[x] = 1 }
      if ("sse" in have && "mmxext" in known) have["mmxext"] = 1
      exit
    }
    END { for (x in have) print x }' /proc/cpuinfo | sort | tr '\n' ' ' | sed 's/ $//'
}

set_defaults() {
  DETECTED_GPU=$(probe_gpu)
  CFG=(
    [DISK]=""
    [BOOT_MODE]=$(detect_boot_mode)
    [FILESYSTEM]=ext4
    [SWAP]=zram
    [SWAP_GB]=$(default_swap_gib)
    [DESKTOP]=kde
    [INIT]=openrc
    [GPU]=$(detect_gpu)
    [BINPKG]=yes
    [HOSTNAME]=gentoo
    [NETWORK]=networkmanager
    [NET_COPY]=yes
    [BLUETOOTH]=$(bluetooth_default)
    [APPS]=firefox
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
  case ${CFG[SWAP]:-} in
    # Settings saved before there was a choice only had a partition size
    "") if [[ ${CFG[SWAP_GB]} =~ ^[0-9]+$ ]] && ((CFG[SWAP_GB] > 0)); then CFG[SWAP]=partition; else CFG[SWAP]=none; fi ;;
    both | zram,partition | partition+zram) CFG[SWAP]="zram+partition" ;;
    disk) CFG[SWAP]=partition ;;
    no | off | 0) CFG[SWAP]=none ;;
    *) CFG[SWAP]=${CFG[SWAP],,} ;;
  esac
  case ${CFG[NETWORK]:-} in
    # Before there was a choice: console installs used DHCP, desktops NetworkManager
    "") if [[ ${CFG[DESKTOP]} == console ]]; then CFG[NETWORK]=dhcp; else CFG[NETWORK]=networkmanager; fi ;;
    nm | network-manager | networkmanager | NetworkManager) CFG[NETWORK]=networkmanager ;;
    dhcpcd | networkd | systemd-networkd) CFG[NETWORK]=dhcp ;;
    *) CFG[NETWORK]=${CFG[NETWORK],,} ;;
  esac
  case ${CFG[NET_COPY]:-} in
    "" | n | no | false | 0) CFG[NET_COPY]=no ;;
    y | yes | true | 1) CFG[NET_COPY]=yes ;;
  esac
  case ${CFG[BLUETOOTH]:-} in
    "" | n | no | false | 0 | off) CFG[BLUETOOTH]=no ;;
    y | yes | true | 1 | on) CFG[BLUETOOTH]=yes ;;
  esac
  local -a apps=()
  read -ra apps <<<"${CFG[APPS],,}"
  CFG[APPS]="${apps[*]}"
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

# Fills DISK_VALUES and DISK_LABELS with the disks one can install to.
list_disks() {
  local name type ro size model note
  DISK_VALUES=() DISK_LABELS=()
  while read -r name type ro size model; do
    case $type in disk | loop) ;; *) continue ;; esac
    if [[ $ro != 0 || $size == 0 || $name == /dev/zram* || $name == /dev/ram* ]]; then continue; fi
    note=""
    if disk_in_use "$name"; then note="  [in use]"; fi
    DISK_VALUES+=("$name")
    DISK_LABELS+=("$(printf '%-16s %11s  %s%s' "$name" "$(human_size "$size")" "${model:-}" "$note")")
  done < <(lsblk -dnpb -o NAME,TYPE,RO,SIZE,MODEL)
}

select_disk() {
  local reply i
  list_disks
  if ((${#DISK_VALUES[@]} == 0)); then
    echo "No disks found."
    return 0
  fi
  printf '\nDisk to install to (everything on it will be erased):\n'
  for i in "${!DISK_VALUES[@]}"; do printf '  %d) %s\n' $((i + 1)) "${DISK_LABELS[i]}"; done
  while true; do
    read -r -p "Choice [1-${#DISK_VALUES[@]}, Enter keeps the current one]: " reply || die "No input (end of file)."
    if [[ -z $reply ]]; then return 0; fi
    if [[ $reply =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= ${#DISK_VALUES[@]})); then
      CFG[DISK]=${DISK_VALUES[reply - 1]}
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

# The problem with one typed-in setting, if any (no output when it is fine).
# Used for the whole configuration and by the full-screen editor on Enter.
field_problem() {
  local key=$1 value=$2 item
  local -a items=()
  case $key in
    SWAP_GB)
      if [[ ! $value =~ ^[0-9]{1,4}$ ]]; then echo "Swap size must be a whole number of GiB (0 for none)"; fi
      ;;
    HOSTNAME)
      if [[ ! $value =~ $RE_HOST ]]; then echo "Host name may only use letters, digits and '-' (up to 63)"; fi
      ;;
    USERNAME)
      if [[ -z $value ]]; then
        echo "Set a user name"
      elif [[ ! $value =~ $RE_USER || $value == root ]]; then
        echo "User name must be lowercase letters, digits, '_' or '-', and not root"
      fi
      ;;
    TIMEZONE)
      if [[ ! $value =~ $RE_TZ ]]; then
        echo "Time zone '$value' is not valid"
      elif [[ -d /usr/share/zoneinfo && ! -f /usr/share/zoneinfo/$value ]]; then
        echo "Unknown time zone '$value'"
      fi
      ;;
    KEYMAP)
      if [[ ! $value =~ $RE_KEYMAP ]]; then echo "Keyboard layout '$value' is not valid"; fi
      ;;
    LOCALE)
      if [[ ! $value =~ $RE_LOCALE || $value != *UTF-8* ]]; then
        echo "Locale must be a UTF-8 locale such as en_US.UTF-8"
      fi
      ;;
    EXTRA_PACKAGES)
      read -ra items <<<"$value"
      for item in "${items[@]}"; do
        if [[ ! $item =~ $RE_ATOM ]]; then echo "'$item' is not a package name"; fi
      done
      ;;
  esac
}

# Problems that block the installation, one per line.
config_problems() {
  local -a p=()
  local disk=${CFG[DISK]} swap key line

  if [[ -z $disk ]]; then
    p+=("Choose the disk to install to")
  elif [[ ! -b $disk ]]; then
    p+=("$disk is not a disk")
  elif disk_in_use "$disk"; then
    p+=("$disk has mounted partitions; unmount them first")
  fi
  if ! is_one_of "${CFG[BOOT_MODE]}" uefi bios; then p+=("Boot mode must be uefi or bios"); fi
  if ! is_one_of "${CFG[FILESYSTEM]}" ext4 btrfs; then p+=("File system must be ext4 or btrfs"); fi
  if ! is_one_of "${CFG[SWAP]}" zram partition zram+partition none; then
    p+=("Swap must be zram, partition, zram+partition or none")
  elif swap_has_partition; then
    while IFS= read -r line; do
      if [[ -n $line ]]; then p+=("$line"); fi
    done < <(field_problem SWAP_GB "${CFG[SWAP_GB]}")
    if [[ ${CFG[SWAP_GB]} == 0 ]]; then p+=("The swap partition needs a size of at least 1 GiB"); fi
  fi
  if ! is_one_of "${CFG[NETWORK]}" networkmanager dhcp none; then
    p+=("Network must be networkmanager, dhcp or none")
  fi
  if ! is_one_of "${CFG[NET_COPY]}" yes no; then p+=("NET_COPY must be yes or no"); fi
  if ! is_one_of "${CFG[BLUETOOTH]}" yes no; then p+=("Bluetooth must be yes or no"); fi
  local -a apps=()
  read -ra apps <<<"${CFG[APPS]}"
  for key in "${apps[@]}"; do
    if ! app_field "$key" 1 >/dev/null; then
      p+=("Unknown app '$key'")
    elif [[ ${CFG[DESKTOP]} == console && $(app_field "$key" 5) == 1 ]]; then
      p+=("$(app_field "$key" 2) needs a desktop")
    fi
  done
  if ! is_one_of "${CFG[DESKTOP]}" kde gnome xfce console; then p+=("Desktop must be kde, gnome, xfce or console"); fi
  if ! is_one_of "${CFG[INIT]}" openrc systemd; then p+=("Init system must be openrc or systemd"); fi
  if ! is_one_of "${CFG[GPU]}" amd intel nvidia other; then p+=("Graphics must be amd, intel, nvidia or other"); fi
  if ! is_one_of "${CFG[BINPKG]}" yes no; then p+=("Binary packages must be yes or no"); fi
  for key in HOSTNAME USERNAME TIMEZONE KEYMAP LOCALE EXTRA_PACKAGES; do
    while IFS= read -r line; do
      if [[ -n $line ]]; then p+=("$line"); fi
    done < <(field_problem "$key" "${CFG[$key]}")
  done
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

  swap=$(swap_partition_gib)
  if [[ -b $disk && $swap =~ ^[0-9]{1,4}$ ]]; then
    local disk_mib need_mib efi_mib=1 min_root
    min_root=$(min_root_gib)
    disk_mib=$(($(lsblk -dnbo SIZE "$disk") / 1048576))
    if [[ ${CFG[BOOT_MODE]} == uefi ]]; then efi_mib=1025; fi
    need_mib=$((efi_mib + swap * 1024 + min_root * 1024))
    if ((disk_mib < need_mib)); then
      if ((swap > 0)); then
        p+=("$disk is too small: $(desktop_label "${CFG[DESKTOP]}") needs a ${min_root} GiB root partition plus ${swap} GiB swap")
      else
        p+=("$disk is too small: $(desktop_label "${CFG[DESKTOP]}") needs a ${min_root} GiB root partition")
      fi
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
  if [[ ${CFG[NETWORK]} == none ]]; then echo "No network is set up: configure it yourself after the first boot."; fi
  if [[ " ${CFG[APPS]} " == *" claude-code "* ]] && ! grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
    echo "Claude Code needs a processor with AVX2, which this one lacks, so it will not be installed."
  fi
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------

menu_label() {
  case $1 in
    DISK) echo "Disk" ;;
    BOOT_MODE) echo "Boot mode" ;;
    FILESYSTEM) echo "File system" ;;
    SWAP) echo "Swap" ;;
    SWAP_GB) echo "Swap partition" ;;
    DESKTOP) echo "Desktop" ;;
    INIT) echo "Init system" ;;
    GPU) echo "Graphics" ;;
    BINPKG) echo "Binary packages" ;;
    HOSTNAME) echo "Host name" ;;
    NETWORK) echo "Network" ;;
    BLUETOOTH) echo "Bluetooth" ;;
    APPS) echo "Apps" ;;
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
    SWAP) swap_text ;;
    NETWORK) net_text ;;
    BLUETOOTH)
      if [[ $v == yes ]]; then echo "yes"; else echo "no"; fi
      ;;
    APPS) apps_text ;;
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
    SWAP)
      choose v "Swap:" \
        "zram:zram: compressed swap in RAM, like Fedora and Arch (as large as the RAM, at most 8 GiB)" \
        "partition:A swap partition on the disk" \
        "zram+partition:zram, plus a swap partition (for hibernation, or little RAM)" \
        "none:No swap"
      CFG[SWAP]=$v
      if swap_has_partition; then
        local size=${CFG[SWAP_GB]}
        if [[ $size == 0 ]]; then size=$(default_swap_gib); fi
        ask size "Swap partition size in GiB" "$size"
        CFG[SWAP_GB]=$size
      fi
      ;;
    DESKTOP)
      choose v "Desktop:" "kde:KDE Plasma (SDDM)" "gnome:GNOME (GDM)" "xfce:XFCE (LightDM)" \
        "console:Console only (server, no graphical desktop, SSH enabled)"
      CFG[DESKTOP]=$v
      if [[ $v == console ]]; then apps_drop_desktop_only; fi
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
    NETWORK)
      v=$(net_choice)
      local -a opts=()
      net_options opts
      choose v "Network:" "${opts[@]}"
      net_apply_choice "$v"
      v=${CFG[NETWORK]}
      ;;
    BLUETOOTH)
      choose v "Bluetooth:" "yes:Yes - Bluetooth adapters, the desktop's Bluetooth settings and audio" "no:No"
      ;;
    APPS)
      choose_apps
      v=${CFG[APPS]}
      ;;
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

# Plain prompt for the Apps setting: numbers tick or untick apps
choose_apps() {
  local reply n i id
  local -a opts=() ids=() picked=() nums=()
  local -A on=()
  app_options opts
  read -ra picked <<<"${CFG[APPS]}"
  for id in "${picked[@]}"; do on[$id]=1; done
  while true; do
    printf '\nApps (ticked ones are installed):\n'
    ids=()
    for i in "${!opts[@]}"; do
      id=${opts[i]%%:*}
      ids+=("$id")
      printf '  %2d) [%s] %s\n' $((i + 1)) "$([[ -n ${on[$id]:-} ]] && echo x || echo ' ')" "${opts[i]#*:}"
    done
    read -r -p "Numbers to tick or untick, separated by spaces (Enter when done): " reply || die "No input (end of file)."
    if [[ -z $reply ]]; then break; fi
    read -ra nums <<<"$reply"
    for n in "${nums[@]}"; do
      if [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#ids[@]})); then
        id=${ids[n - 1]}
        if [[ -n ${on[$id]:-} ]]; then unset "on[$id]"; else on[$id]=1; fi
      fi
    done
  done
  picked=()
  for id in "${ids[@]}"; do
    if [[ -n ${on[$id]:-} ]]; then picked+=("$id"); fi
  done
  CFG[APPS]="${picked[*]}"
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
# Full-screen interface
#
# Plain bash and terminal escape codes, so it works on any live system without
# dialog, curses or anything else to install. It is used on terminals of at
# least 80x24; --plain (or no terminal) keeps the line-based prompts above,
# which also suit screen readers. Everything is drawn into $TB and written to
# the terminal in one go; keys are read from /dev/tty, so the installation's
# output can go to the log while the progress screen is shown.
# ---------------------------------------------------------------------------

UI=plain
TUI_ACTIVE=0 TUI_USED=0 TUI_ROWS=24 TUI_COLS=80 TUI_POS=0 TUI_STTY="" TUI_RESIZED=0 TUI_CHOICE=0
TUI_SIZE_OK=0 TB="" TUI_BG="" TUI_BG_FRAME="" TUI_BG_SIZE="" TB_KIND="" TB_SHOWN="" TB_SHOWN_SIZE=""
PROGRESS_PID="" INSTALL_START=0 LOG_START=0 LAST_ERROR="" UNFINISHED=0
declare -a DISK_VALUES=() DISK_LABELS=() PROG_TITLES=() PROG_LABELS=() PROG_DUR=()
PROG_T0=0
# The settings screen's rows, problems and notes (see tui_cache)
TUI_CACHE_OK=0 TUI_CACHE_LW="" TUI_PROBLEMS="" TUI_NOTES="" TUI_TODO=0
declare -a TUI_DISK_LINES=()
declare -A TUI_ROW_LABEL=() TUI_ROW_VALUE=() TUI_NOW=() TUI_ATTN=() TUI_HELP=()
readonly T_RESET=$'\e[0m' T_BOLD=$'\e[1m' T_DIM=$'\e[2m' T_REV=$'\e[7m' T_ACCENT=$'\e[35m' \
  T_RED=$'\e[31m' T_GREEN=$'\e[32m' T_YELLOW=$'\e[33m' T_BAR=$'\e[1;37;45m' \
  T_BAR_RED=$'\e[1;37;41m'

# Whether the full-screen interface can be used here.
tui_possible() {
  local rows=0 cols=0
  if [[ ! -t 0 || ! -t 1 || -z ${TERM:-} || $TERM == dumb ]]; then return 1; fi
  read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "0 0")
  if ((rows >= 24 && cols >= 80)); then return 0; fi
  return 1
}

# Box and marker characters: Unicode on UTF-8 terminals (the Linux console's
# font lacks a few, so it gets its own set), ASCII otherwise.
tui_glyphs() {
  if [[ $(locale charmap 2>/dev/null || true) != UTF-8 ]]; then
    G_H=- G_V='|' G_TL=+ G_TR=+ G_BL=+ G_BR=+ G_SEL='>' G_OK='*' G_NOW='>' G_TODO='-'
    G_FULL='#' G_EMPTY='.' G_DOT='*' G_ELL='~' G_UPDOWN='Up/Down' G_LR='Left/Right'
  elif [[ $TERM == linux ]]; then
    G_H=─ G_V=│ G_TL=┌ G_TR=┐ G_BL=└ G_BR=┘ G_SEL=► G_OK=√ G_NOW=• G_TODO=○
    G_FULL=█ G_EMPTY=░ G_DOT=• G_ELL='~' G_UPDOWN=↑↓ G_LR=←→
  else
    G_H=─ G_V=│ G_TL=┌ G_TR=┐ G_BL=└ G_BR=┘ G_SEL=▶ G_OK=✔ G_NOW=● G_TODO=○
    G_FULL=█ G_EMPTY=░ G_DOT=• G_ELL=… G_UPDOWN=↑↓ G_LR=←→
  fi
}

# tui_size [force] - asks the terminal only after it was resized (SIGWINCH)
tui_size() {
  local rows=0 cols=0
  if ((TUI_SIZE_OK)) && [[ ${1:-} != force ]]; then return 0; fi
  read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "0 0")
  if ((rows > 0 && cols > 0)); then TUI_ROWS=$rows TUI_COLS=$cols TUI_SIZE_OK=1; fi
}

tui_start() {
  if ((TUI_ACTIVE)); then return 0; fi
  TUI_USED=1
  tui_glyphs
  TUI_STTY=$(stty -g </dev/tty 2>/dev/null || true)
  stty -echo </dev/tty 2>/dev/null || true # keys pressed while busy are not echoed
  printf '\e[?1049h\e[?25l\e[?7l\e[H\e[2J' >/dev/tty
  TB_SHOWN=""
  TUI_ACTIVE=1
  trap 'TUI_RESIZED=1 TUI_SIZE_OK=0' WINCH
  tui_size force
}

tui_stop() {
  if ((TUI_ACTIVE == 0)); then return 0; fi
  TUI_ACTIVE=0
  # The Linux console has no alternate screen, so clear it instead
  if [[ $TERM == linux ]]; then printf '\e[0m\e[H\e[2J' >/dev/tty; fi
  printf '\e[0m\e[?7h\e[?25h\e[?1049l' >/dev/tty
  if [[ -n $TUI_STTY ]]; then stty "$TUI_STTY" </dev/tty 2>/dev/null || true; fi
}

# Throws away keys pressed while the installer was busy.
tui_drain() {
  while IFS= read -rsn1 -t 0.01 _ </dev/tty 2>/dev/null; do :; done
}

# tui_key VAR - waits for a key. Special keys are named UP DOWN LEFT RIGHT HOME
# END PGUP PGDN DELETE ENTER ESC BACKSPACE TAB CTRL_U RESIZE; others are
# returned as the character typed.
tui_key() {
  local -n __key=$1
  local c="" rest="" more=""
  TUI_RESIZED=0
  if ! IFS= read -rsn1 c </dev/tty; then
    if ((TUI_RESIZED)); then
      __key=RESIZE
      return 0
    fi
    die "No input from the terminal."
  fi
  case $c in
    $'\e')
      IFS= read -rsn1 -t 0.05 rest </dev/tty || true
      if [[ $rest != '[' && $rest != O ]]; then
        __key=ESC
        return 0
      fi
      while IFS= read -rsn1 -t 0.05 c </dev/tty; do
        more+=$c
        if [[ $c == [A-Za-z~] ]]; then break; fi
      done
      case $rest$more in
        '[A' | OA) __key=UP ;;
        '[B' | OB) __key=DOWN ;;
        '[C' | OC) __key=RIGHT ;;
        '[D' | OD) __key=LEFT ;;
        '[H' | OH | '[1~' | '[7~') __key=HOME ;;
        '[F' | OF | '[4~' | '[8~') __key=END ;;
        '[5~') __key=PGUP ;;
        '[6~') __key=PGDN ;;
        '[3~') __key=DELETE ;;
        *) __key=UNKNOWN ;;
      esac
      ;;
    '') __key=ENTER ;;
    $'\x7f' | $'\b') __key=BACKSPACE ;;
    $'\t') __key=TAB ;;
    $'\x15') __key=CTRL_U ;;
    *) __key=$c ;;
  esac
}

# tb_reset [KIND] - starts a frame of KIND (default: the screen behind the
# dialogs, or "dialog" without one). Every screen paints all of its cells, so
# a frame is drawn over the last one; the screen is cleared only when another
# kind of screen is shown or the size changed. Clearing on every key flickers.
tb_reset() {
  TB=$'\e[0m'
  TB_KIND=${1:-${TUI_BG:-dialog}}
}
tb_at() { TB+=$'\e['"$1;$2H$3"; } # tb_at ROW COL TEXT
# tb_flush [force] - while keys are waiting, they are handled first and the
# screen is drawn once they run out, so held arrow keys and fast typing never
# queue up behind redraws ("force" draws anyway: the progress screen reads no
# keys). The frame is one synchronized update on terminals that support it.
tb_flush() {
  local clear=""
  if [[ ${1:-} != force ]] && read -r -t 0 </dev/tty 2>/dev/null; then return 0; fi
  if [[ $TB_KIND == dialog || $TB_KIND != "$TB_SHOWN" || $TB_SHOWN_SIZE != "$TUI_ROWS:$TUI_COLS" ]]; then
    clear=$'\e[2J'
  fi
  printf '\e[?2026h%s%s\e[?2026l' "$clear" "$TB" >/dev/tty
  TB_SHOWN=$TB_KIND TB_SHOWN_SIZE=$TUI_ROWS:$TUI_COLS
}

# fit VAR TEXT WIDTH - TEXT cut or padded to exactly WIDTH characters
fit() {
  local -n __fit=$1
  local text=$2 width=$3
  if ((width <= 0)); then
    __fit=""
    return 0
  fi
  if ((${#text} > width)); then text=${text:0:width-1}$G_ELL; fi
  printf -v __fit '%s%*s' "$text" $((width - ${#text})) ''
}

# wrap ARRAY TEXT WIDTH - word-wraps TEXT; newlines in TEXT start new lines
wrap() {
  local -n __lines=$1
  local text=$2 width=$3 para line word
  local -a words=()
  __lines=()
  while IFS= read -r para || [[ -n $para ]]; do
    read -ra words <<<"$para"
    line=""
    for word in "${words[@]}"; do
      while ((${#word} > width)); do
        if [[ -n $line ]]; then
          __lines+=("$line")
          line=""
        fi
        __lines+=("${word:0:width}")
        word=${word:width}
      done
      if [[ -z $line ]]; then
        line=$word
      elif ((${#line} + 1 + ${#word} <= width)); then
        line+=" $word"
      else
        __lines+=("$line")
        line=$word
      fi
    done
    __lines+=("$line")
  done <<<"$text"
}

# tb_box ROW COL HEIGHT WIDTH [TITLE] [COLOR]
tb_box() {
  local r=$1 c=$2 h=$3 w=$4 title=${5:-} color=${6:-} line inner i t=""
  printf -v line '%*s' $((w - 2)) ''
  inner=$line
  line=${line// /$G_H}
  if [[ -n $title ]]; then
    t=" $title "
    if ((${#t} > w - 4)); then t=${t:0:w-4}; fi
    tb_at "$r" "$c" "$color$G_TL$G_H$T_RESET$T_BOLD$t$T_RESET$color${line:${#t}+1}$G_TR$T_RESET"
  else
    tb_at "$r" "$c" "$color$G_TL$line$G_TR$T_RESET"
  fi
  for ((i = 1; i < h - 1; i++)); do
    tb_at $((r + i)) "$c" "$color$G_V$T_RESET$inner$color$G_V$T_RESET"
  done
  tb_at $((r + h - 1)) "$c" "$color$G_BL$line$G_BR$T_RESET"
}

# A full-width bar on row ROW: TEXT on the left, RIGHT on the right
tb_bar() { # tb_bar ROW COLOR TEXT [RIGHT]
  local left right=${4:-}
  fit left "$3" $((TUI_COLS - ${#right}))
  tb_at "$1" 1 "$2$left$right$T_RESET"
}

# Draws the screen behind a dialog. It is drawn once and reused while the
# dialog is open, so typing in a dialog stays quick.
tui_background() {
  local frame
  tb_reset
  if [[ -z $TUI_BG ]]; then return 0; fi
  if [[ -z $TUI_BG_FRAME || $TUI_BG_SIZE != "$TUI_ROWS:$TUI_COLS" ]]; then
    frame=$TB
    TB=""
    "$TUI_BG"
    TUI_BG_FRAME=$TB TUI_BG_SIZE="$TUI_ROWS:$TUI_COLS"
    TB=$frame
  fi
  TB+=$TUI_BG_FRAME
}

# Centre a dialog of HEIGHT x WIDTH; sets DR and DC to its top left corner and
# blanks a one-column margin so the screen behind it does not touch its frame.
tui_centre() {
  local i
  DR=$(((TUI_ROWS - $1) / 2 + 1))
  DC=$(((TUI_COLS - $2) / 2 + 1))
  for ((i = 0; i < $1; i++)); do
    if ((DC > 1)); then tb_at $((DR + i)) $((DC - 1)) " "; fi
    if ((DC + $2 <= TUI_COLS)); then tb_at $((DR + i)) $((DC + $2)) " "; fi
  done
}

# tui_dialog TITLE TEXT COLOR DEFAULT BUTTON... - message with buttons. Sets
# TUI_CHOICE to the index of the button chosen, -1 for Esc.
tui_dialog() {
  local title=$1 text=$2 color=$3 sel=$4 key w h i row line label buttons pad maxh
  shift 4
  local -a names=("$@") help=()
  while true; do
    tui_size
    w=$((TUI_COLS - 6))
    if ((w > 74)); then w=74; fi
    wrap help "$text" $((w - 4))
    maxh=$((TUI_ROWS - 7))
    if ((${#help[@]} > maxh)); then help=("${help[@]:0:maxh}"); fi
    h=$((${#help[@]} + 6))
    tui_background
    tui_centre "$h" "$w"
    tb_box "$DR" "$DC" "$h" "$w" "$title" "$color"
    row=$((DR + 1))
    for line in "${help[@]}"; do
      tb_at "$row" $((DC + 2)) "$line"
      row=$((row + 1))
    done
    buttons="" pad=0
    for i in "${!names[@]}"; do
      label="[ ${names[i]} ]"
      pad=$((pad + ${#label} + 3))
      if ((i == sel)); then buttons+="$T_REV$label$T_RESET   "; else buttons+="$label   "; fi
    done
    tb_at $((DR + h - 3)) $((DC + (w - pad + 3) / 2)) "$buttons"
    tb_at $((DR + h - 2)) $((DC + 2)) "$T_DIM$G_LR choose   Enter confirm   Esc cancel$T_RESET"
    tb_flush
    tui_key key
    case $key in
      LEFT | h) sel=$(((sel - 1 + ${#names[@]}) % ${#names[@]})) ;;
      RIGHT | l | TAB) sel=$(((sel + 1) % ${#names[@]})) ;;
      ENTER | ' ')
        TUI_CHOICE=$sel
        return 0
        ;;
      ESC)
        TUI_CHOICE=-1
        return 0
        ;;
      *)
        for i in "${!names[@]}"; do
          if ((${#key} == 1)) && [[ ${names[i]:0:1} == "${key^^}" || ${names[i]:0:1} == "${key,,}" ]]; then
            TUI_CHOICE=$i
            return 0
          fi
        done
        ;;
    esac
  done
}

tui_message() { # tui_message TITLE TEXT [COLOR]
  tui_dialog "$1" "$2" "${3:-$T_ACCENT}" 0 OK
}

tui_confirm() { # tui_confirm TITLE TEXT YES NO [DEFAULT(yes|no)] - true for YES
  local sel=0
  if [[ ${5:-yes} == no ]]; then sel=1; fi
  tui_dialog "$1" "$2" "$T_ACCENT" "$sel" "$3" "$4"
  if ((TUI_CHOICE == 0)); then return 0; fi
  return 1
}

# tui_select VAR TITLE TEXT value:label... - list picker. Lists of more than
# eight entries can be searched by typing. Returns 1 when cancelled.
tui_select() {
  local -n __sel=$1
  local title=$2 text=$3 item key filter="" cur=-1 pos top=0 i n w h list_h hn search=0 row line mark idx vi
  shift 3
  local -a values=() labels=() shown=() help=()
  for item in "$@"; do
    values+=("${item%%:*}")
    labels+=("${item#*:}")
  done
  if ((${#values[@]} > 8)); then search=1; fi
  for i in "${!values[@]}"; do
    if [[ ${values[i]} == "$__sel" ]]; then cur=$i; fi
  done
  while true; do
    shown=()
    for i in "${!values[@]}"; do
      if [[ -z $filter || ${labels[i],,} == *"${filter,,}"* ]]; then shown+=("$i"); fi
    done
    n=${#shown[@]} pos=0
    for i in "${!shown[@]}"; do
      if ((shown[i] == cur)); then pos=$i; fi
    done
    if ((n > 0)); then cur=${shown[pos]}; fi

    tui_size
    w=$((TUI_COLS - 6))
    if ((w > 78)); then w=78; fi
    wrap help "$text" $((w - 4))
    hn=${#help[@]}
    list_h=$((TUI_ROWS - 6 - hn - (hn > 0) - search * 2))
    if ((list_h > n)); then list_h=$n; fi
    if ((list_h < 1)); then list_h=1; fi
    h=$((4 + hn + (hn > 0) + search * 2 + list_h))
    if ((pos < top)); then top=$pos; fi
    if ((pos >= top + list_h)); then top=$((pos - list_h + 1)); fi
    if ((top > n - list_h)); then top=$((n - list_h)); fi
    if ((top < 0)); then top=0; fi

    tui_background
    tui_centre "$h" "$w"
    tb_box "$DR" "$DC" "$h" "$w" "$title" "$T_ACCENT"
    row=$((DR + 1))
    for line in "${help[@]}"; do
      tb_at "$row" $((DC + 2)) "$line"
      row=$((row + 1))
    done
    if ((hn)); then row=$((row + 1)); fi
    if ((search)); then
      fit line "Search: $filter" $((w - 4))
      tb_at "$row" $((DC + 2)) "$T_BOLD$line$T_RESET"
      row=$((row + 2))
    fi
    for ((i = 0; i < list_h; i++)); do
      idx=$((top + i))
      if ((idx < n)); then
        vi=${shown[idx]}
        mark="  "
        if [[ ${values[vi]} == "$__sel" ]]; then mark="$G_DOT "; fi
        if ((idx == pos)); then
          fit line "$G_SEL $mark${labels[vi]}" $((w - 4))
          tb_at $((row + i)) $((DC + 2)) "$T_REV$line$T_RESET"
        else
          fit line "  $mark${labels[vi]}" $((w - 4))
          tb_at $((row + i)) $((DC + 2)) "$line"
        fi
      elif ((n == 0 && i == 0)); then
        tb_at $((row + i)) $((DC + 2)) "${T_YELLOW}No match for '$filter'$T_RESET"
      fi
    done
    line="$G_UPDOWN move   Enter choose   Esc cancel"
    if ((search)); then line+="   type to search"; fi
    tb_at $((DR + h - 2)) $((DC + 2)) "$T_DIM$line$T_RESET"
    tb_flush

    tui_key key
    case $key in
      UP) if ((pos > 0)); then cur=${shown[pos - 1]}; fi ;;
      DOWN) if ((pos < n - 1)); then cur=${shown[pos + 1]}; fi ;;
      PGUP) if ((n)); then cur=${shown[pos > list_h ? pos - list_h : 0]}; fi ;;
      PGDN) if ((n)); then cur=${shown[pos + list_h < n ? pos + list_h : n - 1]}; fi ;;
      HOME) if ((n)); then cur=${shown[0]}; fi ;;
      END) if ((n)); then cur=${shown[n - 1]}; fi ;;
      ENTER)
        if ((n)); then
          __sel=${values[cur]}
          return 0
        fi
        ;;
      ESC)
        if [[ -z $filter ]]; then return 1; fi
        filter=""
        ;;
      BACKSPACE) filter=${filter%?} ;;
      CTRL_U) filter="" ;;
      RESIZE | LEFT | RIGHT | TAB | DELETE | UNKNOWN) ;;
      *)
        if ((search)) && ((${#key} == 1)); then
          filter+=$key
        elif [[ $key == k ]] && ((pos > 0)); then
          cur=${shown[pos - 1]}
        elif [[ $key == j ]] && ((pos < n - 1)); then
          cur=${shown[pos + 1]}
        elif [[ $key == q ]]; then
          return 1
        fi
        ;;
    esac
  done
}

# tui_checklist VAR TITLE TEXT value:label... - tick any number of entries with
# Space; Enter keeps the ticks, Esc cancels. VAR holds the ticked values
# separated by spaces, in list order. Long lists can be searched by typing.
tui_checklist() {
  local -n __ticks=$1
  local title=$2 text=$3 item key filter="" cur=0 pos top=0 i n w h list_h hn search=0 row line idx vi mark
  shift 3
  local -a values=() labels=() shown=() help=() picked=()
  local -A on=()
  for item in "$@"; do
    values+=("${item%%:*}")
    labels+=("${item#*:}")
  done
  read -ra picked <<<"$__ticks"
  for item in "${picked[@]}"; do on[$item]=1; done
  if ((${#values[@]} > 8)); then search=1; fi
  while true; do
    shown=()
    for i in "${!values[@]}"; do
      if [[ -z $filter || ${labels[i],,} == *"${filter,,}"* ]]; then shown+=("$i"); fi
    done
    n=${#shown[@]} pos=0
    for i in "${!shown[@]}"; do
      if ((shown[i] == cur)); then pos=$i; fi
    done
    if ((n > 0)); then cur=${shown[pos]}; fi

    tui_size
    w=$((TUI_COLS - 6))
    if ((w > 78)); then w=78; fi
    wrap help "$text" $((w - 4))
    hn=${#help[@]}
    list_h=$((TUI_ROWS - 6 - hn - (hn > 0) - search * 2))
    if ((list_h > n)); then list_h=$n; fi
    if ((list_h < 1)); then list_h=1; fi
    h=$((4 + hn + (hn > 0) + search * 2 + list_h))
    if ((pos < top)); then top=$pos; fi
    if ((pos >= top + list_h)); then top=$((pos - list_h + 1)); fi
    if ((top > n - list_h)); then top=$((n - list_h)); fi
    if ((top < 0)); then top=0; fi

    tui_background
    tui_centre "$h" "$w"
    tb_box "$DR" "$DC" "$h" "$w" "$title (${#on[@]} ticked)" "$T_ACCENT"
    row=$((DR + 1))
    for line in "${help[@]}"; do
      tb_at "$row" $((DC + 2)) "$line"
      row=$((row + 1))
    done
    if ((hn)); then row=$((row + 1)); fi
    if ((search)); then
      fit line "Search: $filter" $((w - 4))
      tb_at "$row" $((DC + 2)) "$T_BOLD$line$T_RESET"
      row=$((row + 2))
    fi
    for ((i = 0; i < list_h; i++)); do
      idx=$((top + i))
      if ((idx < n)); then
        vi=${shown[idx]}
        mark="[ ]"
        if [[ -n ${on[${values[vi]}]:-} ]]; then mark="[x]"; fi
        if ((idx == pos)); then
          fit line "$G_SEL $mark ${labels[vi]}" $((w - 4))
          tb_at $((row + i)) $((DC + 2)) "$T_REV$line$T_RESET"
        else
          fit line "  $mark ${labels[vi]}" $((w - 4))
          tb_at $((row + i)) $((DC + 2)) "$line"
        fi
      elif ((n == 0 && i == 0)); then
        tb_at $((row + i)) $((DC + 2)) "${T_YELLOW}No match for '$filter'$T_RESET"
      fi
    done
    line="$G_UPDOWN move   Space tick   Enter done   Esc cancel"
    if ((search)); then line+="   type to search"; fi
    tb_at $((DR + h - 2)) $((DC + 2)) "$T_DIM$line$T_RESET"
    tb_flush

    tui_key key
    case $key in
      UP) if ((pos > 0)); then cur=${shown[pos - 1]}; fi ;;
      DOWN) if ((pos < n - 1)); then cur=${shown[pos + 1]}; fi ;;
      PGUP) if ((n)); then cur=${shown[pos > list_h ? pos - list_h : 0]}; fi ;;
      PGDN) if ((n)); then cur=${shown[pos + list_h < n ? pos + list_h : n - 1]}; fi ;;
      HOME) if ((n)); then cur=${shown[0]}; fi ;;
      END) if ((n)); then cur=${shown[n - 1]}; fi ;;
      ' ')
        if ((n)); then
          if [[ -n ${on[${values[cur]}]:-} ]]; then unset "on[${values[cur]}]"; else on[${values[cur]}]=1; fi
        fi
        ;;
      ENTER)
        picked=()
        for item in "${values[@]}"; do
          if [[ -n ${on[$item]:-} ]]; then picked+=("$item"); fi
        done
        __ticks="${picked[*]}"
        return 0
        ;;
      ESC)
        if [[ -z $filter ]]; then return 1; fi
        filter=""
        ;;
      BACKSPACE) filter=${filter%?} ;;
      CTRL_U) filter="" ;;
      RESIZE | LEFT | RIGHT | TAB | DELETE | UNKNOWN) ;;
      *)
        if ((search)) && ((${#key} == 1)) && [[ $key == [[:print:]] ]]; then filter+=$key; fi
        ;;
    esac
  done
}

# tui_input VAR TITLE TEXT [MASK] [SETTING] [ERROR] - one-line text field. On
# Enter the value is checked with field_problem SETTING. Returns 1 for Esc.
tui_input() {
  local -n __in=$1
  local title=$2 text=$3 mask=${4:-0} setting=${5:-} error=${6:-} value=$__in key w h fw row line shown maxh
  local -a help=() err=()
  while true; do
    tui_size
    w=$((TUI_COLS - 6))
    if ((w > 78)); then w=78; fi
    wrap help "$text" $((w - 4))
    err=()
    if [[ -n $error ]]; then wrap err "$error" $((w - 4)); fi
    maxh=$((TUI_ROWS - 8 - ${#err[@]}))
    if ((${#help[@]} > maxh)); then help=("${help[@]:0:maxh}"); fi
    h=$((${#help[@]} + ${#err[@]} + 6))
    tui_background
    tui_centre "$h" "$w"
    tb_box "$DR" "$DC" "$h" "$w" "$title" "$T_ACCENT"
    row=$((DR + 1))
    for line in "${help[@]}"; do
      tb_at "$row" $((DC + 2)) "$line"
      row=$((row + 1))
    done
    fw=$((w - 6))
    shown=$value
    if ((mask)); then shown=${value//?/$G_DOT}; fi
    if ((${#shown} > fw - 1)); then shown=${shown:${#shown}-fw+1}; fi
    fit line "${shown}_" "$fw"
    tb_at $((row + 1)) $((DC + 2)) "$T_ACCENT$G_SEL$T_RESET $T_REV$line$T_RESET"
    row=$((row + 3))
    for line in "${err[@]}"; do
      tb_at "$row" $((DC + 2)) "$T_RED$line$T_RESET"
      row=$((row + 1))
    done
    tb_at $((DR + h - 2)) $((DC + 2)) "${T_DIM}Enter accept   Esc cancel   Ctrl-U clear$T_RESET"
    tb_flush

    tui_key key
    case $key in
      ENTER)
        error=""
        if [[ -n $setting ]]; then
          error=$(field_problem "$setting" "$value")
          error=${error%%$'\n'*}
        fi
        if [[ -z $error ]]; then
          __in=$value
          return 0
        fi
        ;;
      ESC) return 1 ;;
      BACKSPACE) value=${value%?} error="" ;;
      CTRL_U) value="" error="" ;;
      UP | DOWN | LEFT | RIGHT | HOME | END | PGUP | PGDN | DELETE | TAB | RESIZE | UNKNOWN) ;;
      *)
        if ((${#key} == 1)) && [[ $key == [[:print:]] ]]; then
          value+=$key
          error=""
        fi
        ;;
    esac
  done
}

# tui_password VAR WHO - asks twice and stores the SHA-512 crypt hash
tui_password() {
  local -n __pw=$1
  local who=$2 p1 p2 error=""
  while true; do
    p1=""
    tui_input p1 "Password for $who" "New password for $who. Only a hash of it is kept." 1 "" "$error" || return 1
    if [[ -z $p1 ]]; then
      error="The password cannot be empty."
      continue
    fi
    p2=""
    tui_input p2 "Password for $who" "Type the same password again." 1 || return 1
    if [[ $p1 == "$p2" ]]; then break; fi
    error="The two passwords did not match. Try again."
  done
  __pw=$(printf '%s\n' "$p1" | openssl passwd -6 -stdin) || die "Could not hash the password with openssl."
}

# Lists for the pickers, from the live system (all return "value:label")
list_timezones() {
  local -n __tz=$1
  local f re='^[A-Z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$'
  __tz=()
  if [[ ! -d /usr/share/zoneinfo ]]; then return 0; fi
  while IFS= read -r f; do
    f=${f#/usr/share/zoneinfo/}
    if [[ $f =~ $re && $f != SECURITY && $f != Factory ]]; then __tz+=("$f:$f"); fi
  done < <(find /usr/share/zoneinfo -type f ! -path '*/posix/*' ! -path '*/right/*' 2>/dev/null | sort)
}

list_keymaps() {
  local -n __km=$1
  local dir f name
  local -A seen=()
  __km=()
  for dir in /usr/share/keymaps /usr/share/kbd/keymaps /lib/kbd/keymaps; do
    if [[ ! -d $dir ]]; then continue; fi
    while IFS= read -r f; do
      name=${f##*/}
      name=${name%.gz}
      name=${name%.map}
      if [[ $name =~ $RE_KEYMAP && -z ${seen[$name]:-} ]]; then
        seen[$name]=1
        __km+=("$name:$name")
      fi
    done < <(find "$dir" -type f -name '*.map*' ! -path '*/include/*' 2>/dev/null | sort)
  done
}

list_locales() {
  local -n __loc=$1
  local name charset
  __loc=()
  if [[ ! -r /usr/share/i18n/SUPPORTED ]]; then return 0; fi
  while read -r name charset; do
    if [[ $charset == UTF-8 && $name == *UTF-8* ]]; then __loc+=("$name:$name"); fi
  done </usr/share/i18n/SUPPORTED
}

# The network choices: with saved connections on the live system, NetworkManager
# is offered with and without them ("nm-copy" and "networkmanager").
net_options() {
  local -n __opts=$1
  local names
  names=$(live_connection_names)
  __opts=()
  if [[ -n $names ]]; then
    __opts+=("nm-copy:NetworkManager + saved connections: $names")
  fi
  __opts+=("networkmanager:NetworkManager"
    "dhcp:Simple DHCP on wired interfaces ($([[ ${CFG[INIT]} == systemd ]] && echo systemd-networkd || echo dhcpcd))"
    "none:None, set it up yourself")
}

net_choice() { # the current setting as one of net_options' values
  if [[ ${CFG[NETWORK]} == networkmanager && ${CFG[NET_COPY]} == yes && -n $(live_connection_names) ]]; then
    echo nm-copy
  else
    echo "${CFG[NETWORK]}"
  fi
}

net_apply_choice() {
  case $1 in
    nm-copy) CFG[NETWORK]=networkmanager CFG[NET_COPY]=yes ;;
    *) CFG[NETWORK]=$1 CFG[NET_COPY]=no ;;
  esac
}

help_text() {
  case $1 in
    DISK) echo "The disk Gentoo is installed on. Everything on it is erased and it gets a new partition table." ;;
    BOOT_MODE) echo "How the computer starts the installed system. Keep the detected mode unless the disk will go into another computer." ;;
    FILESYSTEM) echo "ext4 is simple and proven. Btrfs adds zstd compression and subvolumes (@, @home, @var, @tmp, @snapshots) for snapshots." ;;
    SWAP) echo "zram is compressed swap in RAM, which Fedora and Arch use by default: as large as the RAM (at most 8 GiB), with nothing on the disk. A swap partition also allows hibernation; with both, zram is used first." ;;
    DESKTOP) echo "KDE Plasma, GNOME and XFCE come with a small set of applications to build on. Console only is a server with SSH enabled." ;;
    INIT) echo "OpenRC is Gentoo's traditional init system. systemd is what most other distributions use." ;;
    GPU) echo "Which graphics drivers to set up. The default is what was detected in this computer." ;;
    BINPKG) echo "Gentoo's signed, precompiled packages make the installation many times faster. Without them everything is compiled from source, which can take many hours." ;;
    HOSTNAME) echo "The computer's name on the network." ;;
    BLUETOOTH) echo "Bluetooth adapters with the desktop's Bluetooth settings and Bluetooth audio. On by default when this computer has an adapter." ;;
    APPS) echo "Apps to install with the system; only Firefox is ticked by default. Apps from GURU (Gentoo's community repository) and third-party overlays are marked: only the ticked packages are taken from those overlays. An app that cannot be installed is listed at the end and does not stop the installation." ;;
    NETWORK) echo "NetworkManager handles wired and Wi-Fi networks; change it later with nmtui or the desktop's network settings. It can bring along the connections saved on this live system, Wi-Fi passwords included, so the network used for the installation works on the first boot. Simple DHCP only sets up wired interfaces." ;;
    USERNAME) echo "Your everyday account. It can use sudo with its own password." ;;
    ROOT_PASSWORD_HASH) echo "Password of the administrator account, root. Only a SHA-512 hash of it is kept." ;;
    USER_PASSWORD_HASH) echo "Password of your user account. Only a SHA-512 hash of it is kept." ;;
    TIMEZONE) echo "Time zone for the clock. Type to search, for example 'berlin' or 'kolkata'." ;;
    KEYMAP) echo "Keyboard layout on the text console. Desktops have their own keyboard setting." ;;
    LOCALE) echo "Language and formats for dates, numbers and money, for example en_US.UTF-8." ;;
    EXTRA_PACKAGES) echo "More packages to install, separated by spaces, for example app-editors/vim. If one cannot be installed, the installation goes on and lists it at the end." ;;
    SAVE) echo "Save these settings to a file. With the password hashes included, the file repeats this installation without any questions: gentooinstall.sh --config FILE --unattended" ;;
    INSTALL) echo "Shows the plan, then erases the disk and installs. Every step is logged, and an installation that stops can continue where it stopped with --resume." ;;
    QUIT) echo "Leave without changing anything." ;;
  esac
}

# Value shown on the settings screen
tui_value() {
  case $1 in
    DISK) if [[ -b ${CFG[DISK]} ]]; then echo "${CFG[DISK]} ($(disk_summary "${CFG[DISK]}"))"; else menu_value DISK; fi ;;
    SWAP) swap_text ;;
    BINPKG) if [[ ${CFG[BINPKG]} == yes ]]; then echo "yes, precompiled"; else echo "no, compile everything"; fi ;;
    *) menu_value "$1" ;;
  esac
}

# Whether a setting needs attention before installing
tui_needs_attention() {
  case $1 in
    DISK)
      if [[ -z ${CFG[DISK]} || ! -b ${CFG[DISK]} ]] || disk_in_use "${CFG[DISK]}" || [[ $2 == *"too small"* ]]; then
        return 0
      fi
      ;;
    ROOT_PASSWORD_HASH | USER_PASSWORD_HASH)
      if ! valid_hash "${CFG[$1]}"; then return 0; fi
      ;;
    SWAP)
      if ! is_one_of "${CFG[SWAP]}" zram partition zram+partition none; then return 0; fi
      if swap_has_partition && [[ -n $(field_problem SWAP_GB "${CFG[SWAP_GB]}") || ${CFG[SWAP_GB]} == 0 ]]; then
        return 0
      fi
      ;;
    NETWORK)
      if ! is_one_of "${CFG[NETWORK]}" networkmanager dhcp none; then return 0; fi
      ;;
    APPS)
      if [[ $2 == *"Unknown app"* || $2 == *"needs a desktop"* ]]; then return 0; fi
      ;;
    HOSTNAME | USERNAME | TIMEZONE | KEYMAP | LOCALE | EXTRA_PACKAGES)
      if [[ -n $(field_problem "$1" "${CFG[$1]}") ]]; then return 0; fi
      ;;
  esac
  return 1
}

# tui_cache LEFT_WIDTH - works out what the settings screen shows. Moving the
# cursor only redraws; this runs again after a setting changed (TUI_CACHE_OK=0).
tui_cache() {
  local lw=$1 item part size short line
  if ((TUI_CACHE_OK)) && [[ $TUI_CACHE_LW == "$lw" ]]; then return 0; fi
  TUI_PROBLEMS=$(config_problems)
  TUI_NOTES=$(config_notes)
  TUI_TODO=0
  if [[ -n $TUI_PROBLEMS ]]; then TUI_TODO=$(wc -l <<<"$TUI_PROBLEMS"); fi
  for item in "${MENU_ITEMS[@]}"; do
    TUI_ROW_LABEL[$item]=$(menu_label "$item")
    TUI_NOW[$item]=$(tui_value "$item")
    TUI_ROW_VALUE[$item]=${TUI_NOW[$item]}
    TUI_ATTN[$item]=0
    if tui_needs_attention "$item" "$TUI_PROBLEMS"; then TUI_ATTN[$item]=1; fi
    TUI_HELP[$item]=$(help_text "$item")
  done
  TUI_HELP[INSTALL]=$(help_text INSTALL)
  TUI_ROW_VALUE[APPS]=$(apps_short $((lw - 22)))
  TUI_DISK_LINES=()
  if [[ -b ${CFG[DISK]} ]]; then
    while IFS='|' read -r part size short _; do
      printf -v line '%-10s%8s  %s' "${part#/dev/}" "$size" "$short"
      TUI_DISK_LINES+=("$line")
    done < <(disk_layout)
  fi
  TUI_CACHE_OK=1 TUI_CACHE_LW=$lw
}

tui_draw_main() {
  local lw=46 rw body inner first i idx item label value line row color
  local -a items=("${MENU_ITEMS[@]}" INSTALL) help=() todo=() bottom=()
  tui_size
  if ((TUI_COLS >= 110)); then lw=54; fi
  rw=$((TUI_COLS - lw))
  body=$((TUI_ROWS - 2)) inner=$((TUI_ROWS - 4))
  tui_cache "$lw"

  tb_bar 1 "$T_BAR" " Gentoo installer $VERSION" "Gentoo Linux, amd64 "

  # Settings on the left
  tb_box 2 1 "$body" "$lw" "Settings" "$T_ACCENT"
  first=0
  if ((TUI_POS >= inner)); then first=$((TUI_POS - inner + 1)); fi
  for ((i = 0; i < inner; i++)); do
    idx=$((first + i))
    if ((idx >= ${#items[@]})); then break; fi
    item=${items[idx]} color=""
    if [[ $item == INSTALL ]]; then
      label="Install"
      if ((TUI_TODO)); then
        value="$TUI_TODO to do first" color=$T_YELLOW
      else
        value="ready" color=$T_GREEN$T_BOLD
      fi
    else
      label=${TUI_ROW_LABEL[$item]} value=${TUI_ROW_VALUE[$item]}
      if [[ ${TUI_ATTN[$item]} == 1 ]]; then color=$T_YELLOW; fi
    fi
    fit label "$label" 15
    fit value "$value" $((lw - 22))
    if ((idx == TUI_POS)); then
      tb_at $((3 + i)) 2 "$T_REV $G_SEL $label $value $T_RESET"
    else
      tb_at $((3 + i)) 2 "   $label $color$value$T_RESET "
    fi
  done

  # Help, the current value and what is still to do on the right
  item=${items[TUI_POS]}
  if [[ $item == INSTALL ]]; then label="Install"; else label=${TUI_ROW_LABEL[$item]}; fi
  tb_box 2 $((lw + 1)) "$body" "$rw" "$label" "$T_ACCENT"
  wrap help "${TUI_HELP[$item]}" $((rw - 4))
  if [[ $item != INSTALL ]]; then
    help+=("")
    wrap bottom "Now: ${TUI_NOW[$item]}" $((rw - 4))
    help+=("${bottom[@]}")
  fi
  if [[ $item == DISK ]] && ((${#TUI_DISK_LINES[@]})); then
    help+=("" "New partitions:")
    for line in "${TUI_DISK_LINES[@]}"; do
      fit line "$line" $((rw - 4))
      help+=("$T_ACCENT$line$T_RESET")
    done
  fi
  bottom=()
  if [[ -n $TUI_PROBLEMS ]]; then
    bottom+=("${T_YELLOW}To do before installing:$T_RESET")
    while IFS= read -r line; do
      wrap todo "$G_DOT $line" $((rw - 6))
      for line in "${todo[@]}"; do bottom+=("$T_YELLOW  $line$T_RESET"); done
    done <<<"$TUI_PROBLEMS"
  else
    bottom+=("${T_GREEN}${T_BOLD}Ready to install.$T_RESET")
  fi
  if [[ -n $TUI_NOTES ]]; then
    while IFS= read -r line; do
      wrap todo "$G_DOT $line" $((rw - 6))
      for line in "${todo[@]}"; do bottom+=("$T_DIM  $line$T_RESET"); done
    done <<<"$TUI_NOTES"
  fi
  if ((${#bottom[@]} > inner - 2)); then bottom=("${bottom[@]:0:inner-2}"); fi
  row=3
  for line in "${help[@]}"; do
    if ((row >= 3 + inner - ${#bottom[@]} - 1)); then break; fi
    tb_at "$row" $((lw + 3)) "$line"
    row=$((row + 1))
  done
  row=$((3 + inner - ${#bottom[@]}))
  for line in "${bottom[@]}"; do
    tb_at "$row" $((lw + 3)) "$line"
    row=$((row + 1))
  done

  # Keys (what is still to do is on the right and in the Install row)
  tb_at "$TUI_ROWS" 2 "$T_DIM$G_UPDOWN move   Enter change   i install   s save   ? keys   q quit$T_RESET"$'\e[K'
}

# The keys, for the "?" key on the settings screen
tui_keys_help() {
  tui_message "Keys" "$G_UPDOWN, j and k     move between the settings
Home and End       first and last setting
Enter or Space     change the selected setting
i                  install (the plan is shown first)
s                  save the settings to a file
q or Esc           quit without changing anything

In lists, type to search; Esc clears the search, then goes back. In the apps list, Space ticks an app and Enter is done. Esc in any question goes back without changing anything.

An installation that stops can continue where it stopped: $SCRIPT_CMD --resume"
}

tui_pick_disk() {
  local v=${CFG[DISK]} i
  local -a opts=()
  list_disks
  if ((${#DISK_VALUES[@]} == 0)); then
    tui_message "No disks" "No disks were found to install to." "$T_YELLOW"
    return 1
  fi
  for i in "${!DISK_VALUES[@]}"; do opts+=("${DISK_VALUES[i]}:${DISK_LABELS[i]}"); done
  tui_select v "Disk" "$(help_text DISK)" "${opts[@]}" || return 1
  CFG[DISK]=$v
}

# Change one setting with the matching editor
tui_edit() {
  local key=$1 v=${CFG[$1]-}
  local -a opts=()
  case $key in
    DISK)
      tui_pick_disk || true
      return 0
      ;;
    BOOT_MODE)
      tui_select v "Boot mode" "This computer started in $(detect_boot_mode | tr '[:lower:]' '[:upper:]') mode. $(help_text BOOT_MODE)" \
        "uefi:UEFI" "bios:BIOS / legacy" || return 0
      ;;
    FILESYSTEM)
      tui_select v "File system" "$(help_text FILESYSTEM)" "ext4:ext4" \
        "btrfs:Btrfs with subvolumes and zstd compression" || return 0
      ;;
    SWAP)
      tui_select v "Swap" "$(help_text SWAP)" \
        "zram:zram: compressed swap in RAM (recommended)" \
        "partition:Swap partition on the disk" \
        "zram+partition:zram, plus a swap partition" \
        "none:No swap" || return 0
      CFG[SWAP]=$v
      if swap_has_partition; then
        local size=${CFG[SWAP_GB]}
        if [[ $size == 0 ]]; then size=$(default_swap_gib); fi
        if tui_input size "Swap partition" \
          "Size of the swap partition in GiB. The root partition gets the rest of the disk." 0 SWAP_GB; then
          CFG[SWAP_GB]=$size
        fi
      fi
      normalize_config
      return 0
      ;;
    DESKTOP)
      tui_select v "Desktop" "$(help_text DESKTOP)" "kde:KDE Plasma (SDDM)" "gnome:GNOME (GDM)" \
        "xfce:XFCE (LightDM)" "console:Console only (server, SSH enabled)" || return 0
      CFG[DESKTOP]=$v
      if [[ $v == console ]]; then apps_drop_desktop_only; fi
      ;;
    INIT) tui_select v "Init system" "$(help_text INIT)" "openrc:OpenRC" "systemd:systemd" || return 0 ;;
    GPU)
      tui_select v "Graphics" "Detected: $(detect_gpu). $(help_text GPU)" "amd:AMD" "intel:Intel" \
        "nvidia:NVIDIA (proprietary driver, untested)" "other:Other or virtual machine (generic drivers)" || return 0
      ;;
    BINPKG)
      tui_select v "Binary packages" "$(help_text BINPKG)" \
        "yes:Yes, use precompiled packages (recommended)" "no:No, compile everything from source" || return 0
      ;;
    HOSTNAME) tui_input v "Host name" "$(help_text HOSTNAME)" 0 HOSTNAME || return 0 ;;
    NETWORK)
      v=$(net_choice)
      net_options opts
      tui_select v "Network" "$(help_text NETWORK)" "${opts[@]}" || return 0
      net_apply_choice "$v"
      return 0
      ;;
    BLUETOOTH)
      tui_select v "Bluetooth" "$(help_text BLUETOOTH)" \
        "yes:Yes, set up Bluetooth" "no:No Bluetooth" || return 0
      ;;
    APPS)
      app_options opts
      tui_checklist v "Apps" "$(help_text APPS)" "${opts[@]}" || return 0
      ;;
    USERNAME) tui_input v "User name" "$(help_text USERNAME) Lowercase letters, digits, '_' and '-'." 0 USERNAME || return 0 ;;
    ROOT_PASSWORD_HASH) tui_password v root || return 0 ;;
    USER_PASSWORD_HASH) tui_password v "${CFG[USERNAME]:-the user}" || return 0 ;;
    TIMEZONE)
      list_timezones opts
      if ((${#opts[@]})); then
        tui_select v "Time zone" "$(help_text TIMEZONE)" "${opts[@]}" || return 0
      else
        tui_input v "Time zone" "For example Europe/Berlin, America/New_York or UTC." 0 TIMEZONE || return 0
      fi
      ;;
    KEYMAP)
      list_keymaps opts
      if ((${#opts[@]})); then
        tui_select v "Keyboard" "$(help_text KEYMAP) Type to search, for example 'de' or 'uk'." "${opts[@]}" || return 0
      else
        tui_input v "Keyboard" "$(help_text KEYMAP) For example us, de, fr or uk." 0 KEYMAP || return 0
      fi
      ;;
    LOCALE)
      list_locales opts
      if ((${#opts[@]})); then
        tui_select v "Locale" "$(help_text LOCALE) Type to search." "${opts[@]}" || return 0
      else
        tui_input v "Locale" "$(help_text LOCALE)" 0 LOCALE || return 0
      fi
      ;;
    EXTRA_PACKAGES) tui_input v "Extra packages" "$(help_text EXTRA_PACKAGES)" 0 EXTRA_PACKAGES || return 0 ;;
  esac
  CFG[$key]=$v
  normalize_config
}

tui_save() {
  local path with=0
  path=$(default_config_path)
  tui_input path "Save settings" "File to save the settings to. Use it later with: gentooinstall.sh --config FILE" || return 0
  if [[ -n ${CFG[ROOT_PASSWORD_HASH]}${CFG[USER_PASSWORD_HASH]} ]] &&
    tui_confirm "Save settings" "Include the password hashes? They are needed to install with --unattended. Keep the file private." \
      "Include them" "Leave them out" no; then
    with=1
  fi
  if save_config "$path" "$with" 2>/dev/null; then
    tui_message "Saved" "The settings were saved to $path."
  else
    tui_message "Not saved" "Could not write $path." "$T_RED"
  fi
}

# The plan, and for a real installation the disk name typed to confirm it.
# Returns 0 to go ahead, 1 to go back to the settings.
tui_plan_screen() {
  local plan key typed="" error="" top=0 inner i line disk=${CFG[DISK]}
  local -a lines=()
  plan=$(C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_RESET="" show_plan)
  while IFS= read -r line; do
    if [[ -n $line && $line != "==> "* ]]; then lines+=("${line:2}"); fi
  done <<<"$plan"
  while true; do
    tui_size
    inner=$((TUI_ROWS - 7))
    if ((top > ${#lines[@]} - inner)); then top=$((${#lines[@]} - inner)); fi
    if ((top < 0)); then top=0; fi
    tb_reset plan
    tb_bar 1 "$T_BAR" " Installation plan" "Esc back "
    tb_box 2 1 $((inner + 2)) "$TUI_COLS" "" "$T_ACCENT"
    for ((i = 0; i < inner && top + i < ${#lines[@]}; i++)); do
      fit line "${lines[top + i]}" $((TUI_COLS - 4))
      if [[ $line == *"WILL BE ERASED"* ]]; then line=$T_RED$T_BOLD$line$T_RESET; fi
      tb_at $((3 + i)) 3 "$line"
    done
    if ((OPT_DRY_RUN)); then
      tb_at $((TUI_ROWS - 3)) 2 "${T_BOLD}Dry run:$T_RESET nothing is changed."$'\e[K'
      fit line "Enter saves the settings to $(default_config_path)." $((TUI_COLS - 2))
      tb_at $((TUI_ROWS - 2)) 2 "$line"$'\e[K'
    else
      tb_at $((TUI_ROWS - 3)) 2 "$T_RED${T_BOLD}Everything on $disk will be erased.$T_RESET"$'\e[K'
      fit line "${typed}_" 20
      tb_at $((TUI_ROWS - 2)) 2 "Type $T_BOLD$disk$T_RESET and press Enter to start: $T_REV$line$T_RESET"$'\e[K'
      tb_at $((TUI_ROWS - 1)) 2 "$T_RED$error$T_RESET"$'\e[K'
    fi
    line="$G_UPDOWN scroll"
    if ((top > 0 && top + inner < ${#lines[@]})); then
      line+=" (more above and below)"
    elif ((top + inner < ${#lines[@]})); then
      line+=" (more below)"
    elif ((top > 0)); then
      line+=" (more above)"
    fi
    tb_at "$TUI_ROWS" 2 "$T_DIM$line   Enter start   Esc back to the settings$T_RESET"$'\e[K'
    tb_flush
    tui_key key
    case $key in
      ESC) return 1 ;;
      UP) top=$((top - 1)) ;;
      DOWN) top=$((top + 1)) ;;
      PGUP) top=$((top - inner)) ;;
      PGDN) top=$((top + inner)) ;;
      ENTER)
        if ((OPT_DRY_RUN)); then return 0; fi
        if [[ $typed == "$disk" ]]; then return 0; fi
        error="That is not $disk."
        ;;
      BACKSPACE) typed=${typed%?} error="" ;;
      CTRL_U) typed="" error="" ;;
      HOME | END | LEFT | RIGHT | TAB | DELETE | RESIZE | UNKNOWN) ;;
      *)
        if ((${#key} == 1)) && [[ $key == [[:print:]] ]] && ((OPT_DRY_RUN == 0)); then
          typed+=$key
          error=""
        fi
        ;;
    esac
  done
}

# The settings screen. Returns when the plan was confirmed.
tui_menu() {
  local key n problems
  local -a items=("${MENU_ITEMS[@]}" INSTALL)
  n=${#items[@]}
  TUI_BG=tui_draw_main
  while true; do
    tb_reset
    tui_draw_main
    tb_flush
    TUI_BG_FRAME=""
    tui_key key
    # Moving around only redraws; the rest can change settings, so the
    # screen's values are worked out again after them
    case $key in
      UP | k) TUI_POS=$(((TUI_POS - 1 + n) % n)) && continue ;;
      DOWN | j | TAB) TUI_POS=$(((TUI_POS + 1) % n)) && continue ;;
      HOME | PGUP) TUI_POS=0 && continue ;;
      END | PGDN) TUI_POS=$((n - 1)) && continue ;;
      RESIZE | UNKNOWN) continue ;;
      '?')
        tui_keys_help
        continue
        ;;
      s | S) key=SAVE ;;
      q | Q | ESC) key=QUIT ;;
      i | I) key=INSTALL ;;
      ENTER | RIGHT | l | ' ') key=${items[TUI_POS]} ;;
    esac
    case $key in
      SAVE) tui_save ;;
      QUIT)
        if tui_confirm "Quit" "Leave the installer? Nothing has been changed." "Quit" "Stay" no; then
          tui_stop
          echo "Nothing was changed."
          exit 0
        fi
        ;;
      INSTALL)
        problems=$(config_problems)
        if [[ -n $problems ]]; then
          tui_message "Not ready yet" "Finish these first:"$'\n'"$(sed "s/^/$G_DOT /" <<<"$problems")" "$T_YELLOW"
        elif tui_plan_screen; then
          TUI_BG=""
          return 0
        fi
        ;;
      DISK | BOOT_MODE | FILESYSTEM | SWAP | DESKTOP | INIT | GPU | BINPKG | HOSTNAME | NETWORK | BLUETOOTH | APPS | USERNAME | \
        ROOT_PASSWORD_HASH | USER_PASSWORD_HASH | TIMEZONE | KEYMAP | LOCALE | EXTRA_PACKAGES)
        tui_edit "$key"
        ;;
    esac
    TUI_CACHE_OK=0
  done
}

# ---------------------------------------------------------------------------
# Progress screen. A background process follows the log: the "==> " headings
# tell which step runs (see step_title), emerge's "(N of M)" lines how far a
# step that installs packages has got.
# ---------------------------------------------------------------------------

elapsed_text() { # elapsed_text SECONDS
  local s=$1
  if ((s >= 3600)); then
    printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  else
    printf '%dm %02ds' $((s / 60)) $((s % 60))
  fi
}

short_elapsed() { # short_elapsed SECONDS - at most 6 characters
  local s=$1
  if ((s >= 3600)); then
    printf '%dh%02dm' $((s / 3600)) $((s % 3600 / 60))
  elif ((s >= 60)); then
    printf '%dm%02ds' $((s / 60)) $((s % 60))
  else
    printf '%ds' "$s"
  fi
}

# progress_draw STEP FINISHED CURRENT TOTAL RUNNING PACKAGE TICK; PROG_DUR
# holds how long each step took, PROG_T0 when the current one started
progress_draw() {
  local cur=$1 finished=$2 current=$3 total=$4 running=$5 pkg=$6 tick=$7 lw=32 rw first i idx mark line row nh lh
  local title pct bar fill dur done_text
  local spin=('-' '\' '|' '/')
  local -a log=()
  tui_size force
  rw=$((TUI_COLS - lw))
  title="Installing $DE_NAME ($(menu_value INIT)) on ${CFG[DISK]}"
  tb_reset progress
  tb_bar 1 "$T_BAR" " $title" "step $((cur < 0 ? 1 : cur + 1)) of ${#PROG_LABELS[@]}   $(elapsed_text $(($(date +%s) - INSTALL_START))) "

  # Steps, with the time each took
  tb_box 2 1 $((TUI_ROWS - 3)) "$lw" "Steps" "$T_ACCENT"
  nh=$((TUI_ROWS - 5)) first=0
  if ((cur >= nh)); then first=$((cur - nh + 2)); fi
  for ((i = 0; i < nh; i++)); do
    idx=$((first + i))
    if ((idx >= ${#PROG_LABELS[@]})); then break; fi
    fit line "${PROG_LABELS[idx]}" $((lw - 13))
    dur=""
    if ((idx < cur)) && [[ -n ${PROG_DUR[idx]:-} ]]; then
      dur=$(short_elapsed "${PROG_DUR[idx]}")
    elif ((idx == cur)); then
      dur=$(short_elapsed $(($(date +%s) - PROG_T0)))
    fi
    printf -v dur '%6s' "$dur"
    if ((idx < cur)); then
      mark="$T_GREEN$G_OK$T_RESET $line $T_DIM$dur$T_RESET"
    elif ((idx == cur)); then
      mark="$T_ACCENT$T_BOLD$G_NOW $line $dur$T_RESET"
    else
      mark="$T_DIM$G_TODO $line$T_RESET"
    fi
    tb_at $((3 + i)) 3 "$mark"
  done

  # What happens now, from emerge's "(N of M)" and "Jobs: N of M complete" lines
  tb_box 2 $((lw + 1)) 7 "$rw" "Now" "$T_ACCENT"
  if ((cur >= 0)); then line=${PROG_TITLES[cur]}; else line="Starting"; fi
  fit line "$line" $((rw - 4))
  tb_at 3 $((lw + 3)) "$T_BOLD$line$T_RESET"
  if ((finished > total)); then finished=$total; fi
  if ((total > 0)); then
    pct=$((finished * 100 / total))
    fill=$(((rw - 14) * finished / total))
    printf -v bar '%*s' "$fill" ''
    printf -v line '%*s' $((rw - 14 - fill)) ''
    bar=${bar// /$G_FULL}${line// /$G_EMPTY}
    if ((running > 1)); then
      done_text="$finished of $total packages done, $running at a time"
    else
      done_text="Package $((current > finished ? current : finished)) of $total"
    fi
    fit line "$done_text" $((rw - 4))
    tb_at 5 $((lw + 3)) "$line"
    tb_at 6 $((lw + 3)) "$T_ACCENT$bar$T_RESET $pct%"
    fit line "$pkg" $((rw - 4))
    tb_at 7 $((lw + 3)) "$T_DIM$line$T_RESET"
  else
    tb_at 5 $((lw + 3)) "Working ${spin[tick % 4]}"
  fi

  # The end of the log
  lh=$((TUI_ROWS - 12))
  tb_box 9 $((lw + 1)) $((lh + 2)) "$rw" "Log" "$T_ACCENT"
  mapfile -t log < <(tail -n 80 "$LOG_FILE" 2>/dev/null | tr -d '\r' | grep -v -e '^>>> Jobs:' -e '^[[:space:]]*$' | tail -n "$lh")
  row=10
  for line in "${log[@]}"; do
    fit line "${line//$'\t'/ }" $((rw - 4))
    if [[ $line == ERROR* ]]; then line=$T_RED$line$T_RESET; fi
    tb_at "$row" $((lw + 3)) "$line"
    row=$((row + 1))
  done

  fit line "Log: $LOG_FILE   Ctrl-C stops; --resume continues" $((TUI_COLS - 2))
  tb_at "$TUI_ROWS" 2 "$T_DIM$line$T_RESET"
  tb_flush force
}

progress_loop() {
  local offset=$LOG_START size line cur=-1 finished=0 current=0 total=0 running=0 pkg="" tick=0 i now
  local re='\(([0-9]+) of ([0-9]+)\) ([^ :]+)'
  local jobs_re='Jobs: ([0-9]+) of ([0-9]+) complete(, ([0-9]+) running)?'
  trap - ERR EXIT
  trap 'exit 0' TERM
  set +e
  PROG_DUR=() PROG_T0=$(date +%s)
  while true; do
    size=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo "$offset")
    if ((size > offset)); then
      now=$(date +%s)
      while IFS= read -r line; do
        case $line in
          '==> '*)
            for i in "${!PROG_TITLES[@]}"; do
              if [[ ${PROG_TITLES[i]} == "${line#'==> '}" ]]; then
                if ((cur >= 0)); then PROG_DUR[cur]=$((now - PROG_T0)); fi
                cur=$i finished=0 current=0 total=0 running=0 pkg="" PROG_T0=$now
              fi
            done
            ;;
          '>>> Emerging '* | '>>> Installing '*)
            if [[ $line =~ $re ]]; then
              # Another emerge in the same step starts counting again
              if ((BASH_REMATCH[2] != total)); then finished=0 running=0; fi
              current=${BASH_REMATCH[1]} total=${BASH_REMATCH[2]} pkg=${BASH_REMATCH[3]}
            fi
            ;;
          '>>> Completed '*)
            # With several packages at a time they finish out of order
            if [[ $line =~ $re ]] && ((BASH_REMATCH[2] != total || BASH_REMATCH[1] > finished)); then
              finished=${BASH_REMATCH[1]} total=${BASH_REMATCH[2]}
            fi
            ;;
          '>>> Jobs: '*)
            if [[ $line =~ $jobs_re ]]; then
              finished=${BASH_REMATCH[1]} total=${BASH_REMATCH[2]} running=${BASH_REMATCH[4]:-0}
            fi
            ;;
        esac
      done < <(tail -c +$((offset + 1)) "$LOG_FILE" | head -c $((size - offset)))
      offset=$size
    fi
    progress_draw "$cur" "$finished" "$current" "$total" "$running" "$pkg" "$tick"
    tick=$((tick + 1))
    sleep 1
  done
}

progress_start() {
  local key
  PROG_TITLES=() PROG_LABELS=()
  for key in "${PROGRESS_KEYS[@]}"; do
    PROG_TITLES+=("$(step_title "$key")")
    PROG_LABELS+=("$(step_label "$key")")
  done
  if ((INSTALL_START == 0)); then INSTALL_START=$(date +%s); fi
  progress_loop &
  PROGRESS_PID=$!
}

progress_stop() {
  if [[ -z $PROGRESS_PID ]]; then return 0; fi
  kill "$PROGRESS_PID" 2>/dev/null || true
  wait "$PROGRESS_PID" 2>/dev/null || true
  PROGRESS_PID=""
}

# The reasons an installation stopped: the ERROR lines this run logged
last_errors() {
  if [[ -z $LOG_FILE || ! -r $LOG_FILE ]]; then
    if [[ -n $LAST_ERROR ]]; then printf 'ERROR: %s\n' "$LAST_ERROR"; fi
    return 0
  fi
  tail -c +$((LOG_START + 1)) "$LOG_FILE" 2>/dev/null | grep -E '^ERROR:' | tail -n 4 || true
}

# Shown when the installation stops; waits for a key.
tui_error_screen() { # tui_error_screen EXIT_CODE
  local rc=$1 row line w=$((TUI_COLS - 4)) reason
  local -a lines=() log=()
  if ((rc == 130)); then
    reason="You stopped the installation."
  else
    reason=$(last_errors)
  fi
  tui_size
  tb_reset error
  tb_bar 1 "$T_BAR_RED" " The installation stopped" "$(elapsed_text $(($(date +%s) - INSTALL_START))) "
  wrap lines "${reason:-The reason is in the log.}" $((w - 2))
  if ((${#lines[@]} > 5)); then lines=("${lines[@]:0:5}"); fi
  tb_box 2 1 $((${#lines[@]} + 2)) "$TUI_COLS" "What happened" "$T_RED"
  row=3
  for line in "${lines[@]}"; do
    tb_at "$row" 3 "$T_RED$line$T_RESET"
    row=$((row + 1))
  done
  row=$((row + 1))
  local lh=$((TUI_ROWS - row - 5))
  tb_box "$row" 1 $((lh + 2)) "$TUI_COLS" "End of the log" "$T_ACCENT"
  mapfile -t log < <(tail -n 80 "$LOG_FILE" 2>/dev/null | tr -d '\r' | grep -v -e '^>>> Jobs:' -e '^[[:space:]]*$' | tail -n "$lh")
  for line in "${log[@]}"; do
    row=$((row + 1))
    fit line "${line//$'\t'/ }" $((w - 2))
    tb_at "$row" 3 "$line"
  done
  fit line "Fix the problem, then continue where it stopped: $SCRIPT_CMD --resume" $((TUI_COLS - 2))
  tb_at $((TUI_ROWS - 2)) 2 "$T_BOLD$line$T_RESET"
  fit line "Full log: $LOG_FILE" $((TUI_COLS - 2))
  tb_at $((TUI_ROWS - 1)) 2 "$line"
  tb_at "$TUI_ROWS" 2 "${T_DIM}Press any key to leave$T_RESET"
  tb_flush force
  tui_drain
  IFS= read -rsn1 line </dev/tty 2>/dev/null || true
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
        sys-block/partitionmanager)
      ;;
    gnome)
      DM=gdm
      DE_REQUIRED=(gnome-base/gnome-light gnome-base/gdm)
      DE_OPTIONAL=(x11-terms/gnome-terminal app-editors/gedit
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
      DE_OPTIONAL=(x11-terms/xfce4-terminal app-editors/mousepad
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
    DE_REQUIRED=(x11-base/xorg-server app-admin/sudo "${DE_REQUIRED[@]}")
    DE_OPTIONAL+=(x11-apps/xinit)
    # OpenRC starts the display manager through the display-manager service
    if [[ ${CFG[INIT]} == openrc ]]; then DE_REQUIRED+=(gui-libs/display-manager-init); fi
  fi
  case ${CFG[NETWORK]} in
    networkmanager) DE_REQUIRED+=(net-misc/networkmanager) ;;
    # systemd-networkd is part of systemd
    dhcp) if [[ ${CFG[INIT]} == openrc ]]; then DE_REQUIRED+=(net-misc/dhcpcd); fi ;;
  esac
  DE_OPTIONAL+=(app-misc/fastfetch sys-process/htop)
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then DE_OPTIONAL+=(sys-fs/btrfsmaintenance); fi
  # Bluetooth: BlueZ and the desktop's Bluetooth settings
  if [[ ${CFG[BLUETOOTH]} == yes ]]; then
    DE_REQUIRED+=(net-wireless/bluez)
    case ${CFG[DESKTOP]} in
      kde) DE_OPTIONAL+=(kde-plasma/bluedevil) ;;
      gnome) DE_OPTIONAL+=(net-wireless/gnome-bluetooth) ;;
      xfce) DE_OPTIONAL+=(net-wireless/blueman) ;;
    esac
  fi
  # Swap on zram: zram-generator (as on Fedora and Arch) or the OpenRC service zram-init
  if swap_has_zram; then
    if [[ ${CFG[INIT]} == systemd ]]; then DE_REQUIRED+=(sys-apps/zram-generator); else DE_REQUIRED+=(sys-block/zram-init); fi
  fi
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

# A plan line naming the repositories the ticked apps add
apps_plan_repos() {
  local id repo
  local -a ids=() repos=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do
    repo=$(app_field "$id" 4 || true)
    if [[ -n $repo && $repo != gentoo && " ${repos[*]} " != *" $repo "* ]]; then repos+=("$repo"); fi
  done
  if ((${#repos[@]})); then
    printf '  %-15s %s\n' "" "(adds the repositories: ${repos[*]})"
  fi
}

# The partitions the installation creates, one "PARTITION|SIZE|SHORT|LONG"
# line each: SHORT for the settings screen, LONG for the plan.
disk_layout() {
  local disk=${CFG[DISK]} n=1 swap bytes=0 rest root
  swap=$(swap_partition_gib)
  if [[ -b $disk ]]; then bytes=$(lsblk -dnbo SIZE "$disk" 2>/dev/null || echo 0); fi
  rest=$((bytes / 1048576 - 1 - swap * 1024)) # MiB; partitions start at 1 MiB
  if [[ ${CFG[BOOT_MODE]} == uefi ]]; then
    printf '%s|1 GiB|EFI, /boot|EFI system partition (FAT32), mounted on /boot\n' "$(part_path "$disk" 1)"
    n=2 rest=$((rest - 1024))
  fi
  if ((swap > 0)); then
    printf '%s|%s GiB|swap|swap\n' "$(part_path "$disk" "$n")" "$swap"
    n=$((n + 1))
  fi
  root="ext4, /|root, ext4"
  if [[ ${CFG[FILESYSTEM]} == btrfs ]]; then root="Btrfs, /|root, Btrfs with subvolumes"; fi
  if ((rest >= 1024)); then
    printf '%s|%s GiB|%s\n' "$(part_path "$disk" "$n")" $((rest / 1024)) "$root"
  else
    printf '%s|rest|%s\n' "$(part_path "$disk" "$n")" "$root"
  fi
}

show_plan() {
  local disk=${CFG[DISK]} swap notes zram part size what
  swap=$(swap_partition_gib)
  load_desktop_spec
  section "Installation plan"
  printf '  %-15s %s (%s)\n' "Disk" "$disk" "$(disk_summary "$disk")"
  printf '  %-15s %sALL DATA ON %s WILL BE ERASED%s\n' "" "$C_RED" "$disk" "$C_RESET"
  while IFS='|' read -r part size _ what; do
    printf '  %-15s %-18s %-9s %s\n' "" "$part" "$size" "$what"
  done < <(disk_layout)
  case ${CFG[SWAP]} in
    zram) zram="zram: compressed swap in RAM, as large as the RAM (at most 8 GiB)" ;;
    partition) zram="the $swap GiB swap partition" ;;
    zram+partition) zram="zram (in RAM) first, then the $swap GiB swap partition" ;;
    *) zram="none" ;;
  esac
  printf '  %-15s %s\n' "Desktop" "$DE_NAME" "Init system" "$(menu_value INIT)" "Swap" "$zram" \
    "Packages" "$(menu_value BINPKG)" "Profile" "$(target_profile)" \
    "Boot loader" "GRUB (${CFG[BOOT_MODE]^^})" "Kernel" "gentoo-kernel-bin" \
    "Graphics" "${CFG[GPU]}" "Host name" "${CFG[HOSTNAME]}" "Network" "$(net_plan)" \
    "Bluetooth" "${CFG[BLUETOOTH]}" "Apps" "$(apps_text)" \
    "User" "${CFG[USERNAME]} (sudo)" \
    "Time zone" "${CFG[TIMEZONE]}" "Keyboard" "${CFG[KEYMAP]}" "Locale" "${CFG[LOCALE]}" \
    "Extra packages" "${CFG[EXTRA_PACKAGES]:-(none)}"
  apps_plan_repos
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
    UNFINISHED=1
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

# Removes terminal escape sequences from output for the log file: colours, and
# the cursor movement OpenRC's "[ ok ]" lines use
strip_escapes() {
  sed -u -E 's#\x1b\[[0-9;?]*[ -/]*[@-~]##g; s#\x1b[()][0-9A-Za-z]##g; s#\x1b[78=>]##g'
}

start_logging() {
  LOG_FILE=/var/log/gentooinstall.log
  if ! { mkdir -p /var/log && touch "$LOG_FILE"; } 2>/dev/null; then LOG_FILE=/tmp/gentooinstall.log; fi
  LOG_START=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
  INSTALL_START=$(date +%s)
  if [[ $UI == tui ]]; then
    # The progress screen follows the log, so everything goes only there
    exec > >(strip_escapes >>"$LOG_FILE") 2>&1
  else
    # Screen keeps the colours, the log file gets plain text
    exec > >(tee >(strip_escapes >>"$LOG_FILE")) 2>&1
  fi
  printf '\n===== gentooinstall %s, %s =====\n' "$VERSION" "$(date)"
  printf 'Log file: %s\n' "$LOG_FILE"
}

# Turn off swap and unmount leftovers of an earlier attempt on the disk.
release_disk() {
  local disk=${CFG[DISK]} name mp
  if mountpoint -q "$TARGET"; then
    info "Unmounting $TARGET (left over from an earlier attempt)"
    stop_chroot_processes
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
  local disk=${CFG[DISK]} swap_mib=$(($(swap_partition_gib) * 1024)) start n=1 table name_swap name_root part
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
  legacy_settings "${READ_KEYS[@]}" # installations started by older versions
  read_kv "$1$STATE_DIR/layout.conf" LAYOUT "${LAYOUT_KEYS[@]}"
  normalize_config
}

# Each step's heading in the log, which the progress screen follows, and its
# short name on that screen.
readonly -a PROGRESS_KEYS=(partition filesystems mount stage3 chroot settings sync portage
  fstab bootloader kernel grubcfg world desktop extras apps services users verify finish)

step_title() {
  case $1 in
    partition) echo "Partitioning ${CFG[DISK]}" ;;
    filesystems) echo "Creating file systems" ;;
    mount) echo "Mounting the new system on $TARGET" ;;
    stage3) echo "Downloading and checking the stage3 archive" ;;
    chroot) echo "Preparing the new system for chroot" ;;
    settings) echo "Time zone, host name, keyboard and locale" ;;
    sync) echo "Downloading the Gentoo package repository" ;;
    portage) echo "Profile and Portage settings" ;;
    fstab) echo "Writing /etc/fstab" ;;
    bootloader) echo "Installing the GRUB boot loader" ;;
    kernel) echo "Installing the kernel, firmware and initramfs" ;;
    grubcfg) echo "Writing the GRUB menu" ;;
    world) echo "Updating the base system (@world)" ;;
    desktop) echo "Installing $DE_NAME" ;;
    extras) echo "Installing extra packages" ;;
    apps) echo "Installing apps" ;;
    services) echo "Enabling services" ;;
    users) echo "Creating the user and setting passwords" ;;
    verify) echo "Checking the installed system" ;;
    finish) echo "Finishing" ;;
  esac
}

step_label() {
  case $1 in
    partition) echo "Partition the disk" ;;
    filesystems) echo "Create file systems" ;;
    mount) echo "Mount" ;;
    stage3) echo "Stage3 archive" ;;
    chroot) echo "Prepare the chroot" ;;
    settings) echo "System settings" ;;
    sync) echo "Package repository" ;;
    portage) echo "Portage profile" ;;
    fstab) echo "fstab" ;;
    bootloader) echo "Boot loader" ;;
    kernel) echo "Kernel" ;;
    grubcfg) echo "Boot menu" ;;
    world) echo "Update @world" ;;
    desktop) echo "$DE_NAME" ;;
    extras) echo "Extra packages" ;;
    apps) echo "Apps" ;;
    services) echo "Services" ;;
    users) echo "User and passwords" ;;
    verify) echo "Final checks" ;;
    finish) echo "Finish" ;;
  esac
}

# step NAME FUNCTION - runs FUNCTION unless an earlier run finished it
step() {
  local name=$1 fn=$2 start
  local marker=$ROOT_PREFIX$STATE_DIR/done/$name
  section "$(step_title "$name")"
  if [[ -e $marker ]]; then
    info "Already done in an earlier run, skipping."
    return 0
  fi
  start=$SECONDS
  "$fn"
  # How long each step took, for the summary at the end
  printf '%s %s\n' "$name" $((SECONDS - start)) >>"$ROOT_PREFIX$STATE_DIR/times"
  touch "$marker"
}

# The slowest steps of this installation, "KDE Plasma 18m 10s, Kernel 4m 35s"
slowest_steps() {
  local file=$TARGET$STATE_DIR/times name secs out=""
  if [[ ! -s $file ]]; then return 0; fi
  while read -r name secs; do
    if ((secs < 60)); then continue; fi
    out+="${out:+, }$(step_label "$name") $(elapsed_text "$secs")"
  done < <(sort -k2,2nr "$file" | head -n 3)
  printf '%s' "$out"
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
  if [[ $GI_COLOR != 1 || $UI == tui ]]; then progress=(--silent --show-error); fi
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

# Copies the live system's NetworkManager connections, Wi-Fi passwords included,
# readable by root only as NetworkManager requires. A binding to an interface
# name is dropped: the live system may name the network cards differently.
copy_live_connections() {
  local dest=$TARGET/etc/NetworkManager/system-connections entry file name
  local -a conns=()
  live_connections conns
  if ((${#conns[@]} == 0)); then
    info "This live system has no saved network connections to copy."
    return 0
  fi
  install -d -m 0700 "$dest"
  for entry in "${conns[@]}"; do
    file=${entry%%$'\t'*}
    name=${file##*/}
    if [[ $name != *.nmconnection ]]; then name+=.nmconnection; fi
    (
      umask 077
      sed '/^interface-name=/d' "$file" >"$dest/$name"
    )
    chmod 600 "$dest/$name"
    info "Network connection copied: ${entry#*$'\t'}"
  done
}

prepare_chroot() {
  section "$(step_title chroot)"
  [[ -e /etc/resolv.conf ]] || die "The live environment has no /etc/resolv.conf, so the new system would have no DNS."
  cp --dereference --remove-destination /etc/resolv.conf "$TARGET/etc/resolv.conf"
  if [[ ${CFG[NETWORK]} == networkmanager && ${CFG[NET_COPY]} == yes ]]; then copy_live_connections; fi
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
  local rc=0
  section "Continuing inside the new system"
  chroot "$TARGET" /usr/bin/env -i HOME=/root TERM="${TERM:-linux}" GI_COLOR="$GI_COLOR" \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /bin/bash "$STATE_DIR/gentooinstall.sh" --in-chroot || rc=$?
  stop_chroot_processes
  if ((rc)); then die "The installation stopped inside the new system (the reason is shown above)."; fi
}

# Programs started inside the new system that keep running (gpg-agent, which
# getuto starts) hold it busy, and a busy file system cannot be unmounted.
stop_chroot_processes() {
  local p root signal
  local -a pids
  for signal in TERM KILL; do
    pids=()
    for p in /proc/[0-9]*; do
      root=$(readlink "$p/root" 2>/dev/null) || continue
      if [[ $root == "$TARGET" || $root == "$TARGET"/* ]]; then pids+=("${p#/proc/}"); fi
    done
    if ((${#pids[@]} == 0)); then return 0; fi
    kill -s "$signal" "${pids[@]}" 2>/dev/null || true
    sleep 1
  done
}

unmount_target() {
  stop_chroot_processes
  sync
  if ! umount -R "$TARGET" 2>/dev/null; then
    sleep 2
    if ! umount -R "$TARGET"; then
      # Everything was written by sync above; this only detaches it
      info "$TARGET is still in use, so it is detached lazily." >&2
      umount -Rl "$TARGET"
    fi
  fi
  if [[ -n ${LAYOUT[PART_SWAP]} ]]; then swapoff "${LAYOUT[PART_SWAP]}" 2>/dev/null || true; fi
}

finish_install() {
  local state=$TARGET$STATE_DIR
  section "$(step_title finish)"
  save_config "$state/install.conf" 0 # drops the password hashes
  rm -f -- "$state/gentooinstall.sh"
  touch "$state/done/complete"
  RESUMABLE=0
  if [[ -n $LOG_FILE && -f $LOG_FILE ]]; then
    cp -- "$LOG_FILE" "$TARGET/var/log/gentooinstall.log" || warn "Could not copy the log into the new system."
  fi
  if [[ $UI == tui ]]; then
    progress_stop
    tui_drain
    if ((OPT_UNATTENDED == 0)); then
      local text
      text="$(finish_summary)"
      if [[ -s $state/warnings ]]; then
        text+=$'\n\nWorth a look:\n'"$(sed "s/^/$G_DOT /" "$state/warnings")"
      fi
      tui_dialog "Gentoo is installed" "$text" "$T_GREEN" 0 "Unmount and finish" "Keep it mounted"
      if ((TUI_CHOICE == 0)); then unmount_target; fi
    fi
    tui_stop
    finish_report | tee /dev/tty
    return 0
  fi
  finish_report
  if ((OPT_UNATTENDED == 0)) && confirm "Unmount $TARGET now?" y; then
    unmount_target
    echo "Done. Remove the installation medium and reboot."
  fi
}

finish_summary() {
  local elapsed="" slowest
  if ((INSTALL_START)); then elapsed=" in $(elapsed_text $(($(date +%s) - INSTALL_START)))"; fi
  printf 'Gentoo is installed%s: %s on %s, on %s.\n' "$elapsed" "$DE_NAME" "$(menu_value INIT)" "${CFG[DISK]}"
  slowest=$(slowest_steps)
  if [[ -n $slowest ]]; then printf 'Slowest steps: %s.\n' "$slowest"; fi
  printf 'Log in as %s. The log of this installation is in /var/log/gentooinstall.log.\n' "${CFG[USERNAME]}"
}

# Warnings, the summary and what to do next; also left on the terminal after
# the full-screen interface closes.
finish_report() {
  local state=$TARGET$STATE_DIR
  if [[ -s $state/warnings ]]; then
    printf '\n%sWorth a look:%s\n' "$C_YELLOW" "$C_RESET"
    sed 's/^/  - /' "$state/warnings"
  fi
  printf '\n%s' "$C_GREEN"
  finish_summary
  printf '%s' "$C_RESET"
  if mountpoint -q "$TARGET"; then
    printf 'The new system is still mounted on %s. When you are ready:\n  umount -R %s\n  reboot\n' "$TARGET" "$TARGET"
  else
    echo "Remove the installation medium and reboot."
  fi
}

continue_install() {
  WARN_FILE=$TARGET$STATE_DIR/warnings
  load_desktop_spec
  step stage3 install_stage3
  prepare_chroot
  run_chroot
  finish_install
}

fresh_install() {
  section "$(step_title partition)"
  release_disk
  partition_disk
  section "$(step_title filesystems)"
  format_partitions
  section "$(step_title mount)"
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
    if [[ $UI == tui ]]; then
      tui_start
      tui_pick_disk || die "No disk chosen."
    else
      select_disk
    fi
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
  if [[ ! -r $TARGET$STATE_DIR/install.conf ]]; then mount_for_resume; fi
  [[ -r $TARGET$STATE_DIR/install.conf ]] || die "No unfinished installation found."
  load_state "$TARGET"
  normalize_config
  mount_rest
  if [[ -e $TARGET$STATE_DIR/done/complete ]]; then
    tui_stop
    info "This installation already finished. Nothing to do."
    return 0
  fi
  for key in "${SECRET_KEYS[@]}"; do
    [[ -n ${CFG[$key]} ]] || die "The saved settings have no $key; this installation cannot be resumed."
  done
  check_install_tools
  start_logging
  section "Resuming an unfinished installation"
  info "Installing $(desktop_label "${CFG[DESKTOP]}") on ${CFG[DISK]}"
  check_network_and_clock
  ROOT_PREFIX=$TARGET
  RESUMABLE=1
  if [[ $UI == tui ]]; then
    tui_start
    load_desktop_spec
    progress_start
  fi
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
dev-qt/qtbase sql sqlite
EOF
      # Without KWallet when compiling; the binary packages are built with it,
      # and turning it off would compile KIO
      if [[ ${CFG[BINPKG]} == no ]]; then
        cat >>"$dir/package.use/kde" <<'EOF'
kde-frameworks/kio -kwallet
kde-frameworks/kwallet-runtime -keyring -legacy-kwallet
kde-frameworks/kwallet -keyring -legacy-kwallet
EOF
      fi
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
    console)
      # The binary package host builds systemd packages only for desktops;
      # these flags match those builds, so the packages are not compiled
      if [[ ${CFG[INIT]} == systemd && ${CFG[BINPKG]} == yes ]]; then
        cat >"$dir/package.use/console" <<'EOF'
sys-apps/dbus X
net-misc/modemmanager policykit
net-misc/networkmanager policykit
net-libs/nghttp2 xml
EOF
      fi
      ;;
  esac
  if [[ ${CFG[BINPKG]} == no ]]; then
    # Compiled packages use this processor's instructions (binary packages
    # are built for many processors, and other flags would make Portage
    # compile them instead)
    printf '*/* CPU_FLAGS_X86: %s\n' "$(cpu_flags_x86)" >"$dir/package.use/00cpu-flags"
  fi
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

# Portage settings for the ticked apps: testing keywords where needed, the
# overlays masked except for the chosen packages, a GUI for Transmission
write_app_files() {
  local id repo pkg dir=/etc/portage
  local -a ids=() keywords=() unmask=() masked=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do
    repo=$(app_field "$id" 4)
    read -ra keywords <<<"$(app_field "$id" 6)"
    for pkg in "${keywords[@]}"; do echo "$pkg ~amd64"; done >>"$dir/package.accept_keywords/gentooinstall-apps"
    if [[ " ${MASKED_REPOS[*]} " == *" $repo "* ]]; then
      if [[ " ${masked[*]} " != *" $repo "* ]]; then
        masked+=("$repo")
        echo "*/*::$repo" >>"$dir/package.mask/gentooinstall-overlays"
      fi
      read -ra unmask <<<"$(app_field "$id" 7)"
      for pkg in "${unmask[@]}"; do echo "$pkg::$repo"; done >>"$dir/package.unmask/gentooinstall-overlays"
    fi
    if [[ ${CFG[BINPKG]} == yes ]]; then
      # Prebuilt apps such as Claude Code require processor features
      printf '%s CPU_FLAGS_X86: %s\n' "$(app_field "$id" 3)" "$(cpu_flags_x86)" >>"$dir/package.use/gentooinstall-apps"
    fi
    if [[ $id == transmission ]]; then
      if [[ ${CFG[DESKTOP]} == kde ]]; then
        echo "net-p2p/transmission qt6" >>"$dir/package.use/gentooinstall-apps"
      else
        echo "net-p2p/transmission gtk" >>"$dir/package.use/gentooinstall-apps"
      fi
    fi
  done
}

chroot_apps() {
  local id repo dir=/etc/portage
  local -a ids=() atoms=() repos=() failed=()
  read -ra ids <<<"${CFG[APPS]}"
  if ((${#ids[@]} == 0)); then
    info "None chosen."
    return 0
  fi
  mkdir -p "$dir/package.mask" "$dir/package.unmask" "$dir/package.use" "$dir/package.accept_keywords"
  rm -f "$dir/package.accept_keywords/gentooinstall-apps" "$dir/package.mask/gentooinstall-overlays" \
    "$dir/package.unmask/gentooinstall-overlays" "$dir/package.use/gentooinstall-apps"
  write_app_files

  for id in "${ids[@]}"; do
    repo=$(app_field "$id" 4)
    if [[ $repo != gentoo && " ${repos[*]} " != *" $repo "* ]]; then repos+=("$repo"); fi
  done
  if ((${#repos[@]})); then
    emerge_req app-eselect/eselect-repository dev-vcs/git
    for repo in "${repos[@]}"; do
      if ! grep -qs "^\[$repo\]" /etc/portage/repos.conf/eselect-repo.conf; then
        if ! eselect repository enable "$repo"; then
          warn "Could not add the $repo repository; its apps are not installed."
          failed+=("$repo")
          continue
        fi
      fi
      info "Downloading the $repo repository"
      if ! retry 3 emaint sync -r "$repo"; then
        warn "Could not download the $repo repository; its apps are not installed."
        failed+=("$repo")
      fi
    done
  fi

  for id in "${ids[@]}"; do
    repo=$(app_field "$id" 4)
    if [[ " ${failed[*]} " == *" $repo "* ]]; then continue; fi
    atoms+=("$(app_field "$id" 3)")
  done
  if ((${#atoms[@]})); then emerge_opt "${atoms[@]}"; fi
  enable_app_services
}

# Services some apps need (Windscribe's privileged helper)
enable_app_services() {
  local id svc
  local -a ids=()
  read -ra ids <<<"${CFG[APPS]}"
  for id in "${ids[@]}"; do
    svc=$(app_field "$id" 8)
    if [[ -z $svc ]]; then continue; fi
    if [[ ${CFG[INIT]} == systemd && -e /usr/lib/systemd/system/$svc.service ]]; then
      systemctl enable "$svc.service"
    elif [[ ${CFG[INIT]} == openrc && -e /etc/init.d/$svc ]]; then
      if [[ ! -e /etc/runlevels/default/$svc ]]; then rc-update add "$svc" default; fi
    fi
  done
}

openrc_enable() { # openrc_enable SERVICE RUNLEVEL
  [[ -e /etc/init.d/$1 ]] || die "The $1 service is missing (/etc/init.d/$1)."
  if [[ ! -e /etc/runlevels/$2/$1 ]]; then rc-update add "$1" "$2"; fi
  info "$1 starts in the $2 runlevel."
}

services_openrc() {
  if [[ -e /etc/init.d/dbus ]]; then openrc_enable dbus default; fi
  case ${CFG[NETWORK]} in
    networkmanager) openrc_enable NetworkManager default ;;
    dhcp) openrc_enable dhcpcd default ;;
  esac
  if [[ ${CFG[BLUETOOTH]} == yes ]]; then openrc_enable bluetooth default; fi
  if [[ ${CFG[DESKTOP]} == console ]]; then
    openrc_enable sshd default
    return 0
  fi
  if [[ -e /etc/init.d/elogind ]]; then openrc_enable elogind boot; fi
  openrc_enable display-manager default
}

services_systemd() {
  local unit
  local -a user_units=()
  systemd-machine-id-setup
  systemctl preset-all --preset-mode=enable-only
  # Only the chosen network service runs (the presets enable systemd-networkd)
  if [[ ${CFG[NETWORK]} == dhcp ]]; then
    mkdir -p /etc/systemd/network
    cat >/etc/systemd/network/20-wired.network <<'EOF'
# Every wired interface gets an address by DHCP
[Match]
Name=en* eth*

[Network]
DHCP=yes
EOF
    systemctl enable systemd-networkd.service systemd-resolved.service
  else
    # The presets enable systemd-networkd; turn it off so it cannot fight NetworkManager
    for unit in systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service; do
      if [[ -e /usr/lib/systemd/system/$unit ]]; then
        systemctl disable "$unit" || warn "Could not turn off $unit."
      fi
    done
  fi
  if [[ ${CFG[NETWORK]} == networkmanager ]]; then systemctl enable NetworkManager.service; fi
  if [[ ${CFG[BLUETOOTH]} == yes ]]; then systemctl enable bluetooth.service; fi
  if [[ ${CFG[DESKTOP]} == console ]]; then
    systemctl enable sshd.service
    systemctl set-default multi-user.target
    return 0
  fi
  systemctl enable "$DM.service"
  systemctl set-default graphical.target
  for unit in pipewire.socket pipewire-pulse.socket wireplumber.service; do
    if [[ -e /usr/lib/systemd/user/$unit ]]; then user_units+=("$unit"); fi
  done
  if ((${#user_units[@]})); then systemctl --global enable "${user_units[@]}"; fi
}

# Swap on zram, set up like Fedora: as large as the RAM, at most 8 GiB, zstd
# compression. Its priority is higher than a swap partition's, so it is used first.
setup_zram() {
  if ! swap_has_zram; then return 0; fi
  if [[ ${CFG[INIT]} == systemd ]]; then
    cat >/etc/systemd/zram-generator.conf <<'ZRAM'
# Written by gentooinstall: swap on zram, like Fedora. See zram-generator.conf(5).
[zram0]
zram-size = min(ram, 8192)
compression-algorithm = zstd
ZRAM
    info "Swap on zram: /etc/systemd/zram-generator.conf"
  else
    cat >/etc/conf.d/zram-init <<'ZRAM'
# Written by gentooinstall: swap on zram, like Fedora - as large as the RAM, at
# most 8 GiB, zstd compression. The upstream example with every option is in
# /usr/share/doc/zram-init-*.
load_on_start=yes
unload_on_stop=yes
num_devices=1
type0=swap
flag0= # priority 16383, so zram is used before a swap partition
size0=$(awk '/^MemTotal:/ { mb = int($2 / 1024); print (mb < 8192 ? mb : 8192) }' /proc/meminfo)
algo0=zstd
labl0=zram_swap
ZRAM
    openrc_enable zram-init boot
  fi
}

chroot_services() {
  if [[ ${CFG[INIT]} == systemd ]]; then services_systemd; else services_openrc; fi
  setup_zram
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
  if [[ ${CFG[INIT]} == systemd && ${CFG[NETWORK]} == dhcp ]]; then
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

connections_private() {
  [[ -z $(find /etc/NetworkManager/system-connections -type f ! -perm 0600 2>/dev/null) ]]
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
  section "$(step_title verify)"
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
  case ${CFG[NETWORK]}:${CFG[INIT]} in
    networkmanager:*) services=(NetworkManager) ;;
    dhcp:openrc) services=(dhcpcd) ;;
    dhcp:systemd) services=(systemd-networkd) ;;
  esac
  if [[ ${CFG[BLUETOOTH]} == yes ]]; then services+=(bluetooth); fi
  case ${CFG[INIT]}:${CFG[DESKTOP]} in
    *:console) services+=(sshd) ;;
    openrc:*) services+=(display-manager) ;;
    systemd:*) services+=("$DM") ;;
  esac
  for svc in "${services[@]}"; do verify "$svc starts at boot" service_enabled "$svc"; done
  if [[ ${CFG[INIT]} == systemd && ${CFG[NETWORK]} != dhcp ]]; then
    verify "systemd-networkd is off" test ! -e /etc/systemd/system/multi-user.target.wants/systemd-networkd.service
  fi
  if swap_has_zram && [[ ${CFG[INIT]} == systemd ]]; then
    verify "zram-generator is installed" portageq has_version / sys-apps/zram-generator
    verify "Swap on zram is configured" grep -q '^\[zram0\]' /etc/systemd/zram-generator.conf
  elif swap_has_zram; then
    verify "zram-init starts at boot" test -e /etc/runlevels/boot/zram-init
    verify "Swap on zram is configured" grep -q '^type0=swap' /etc/conf.d/zram-init
  fi
  if [[ -d /etc/NetworkManager/system-connections ]]; then
    verify "Network connections are readable by root only" connections_private
  fi
  if swap_has_partition; then
    verify "/etc/fstab has the swap partition" grep -Eq "^UUID=${LAYOUT[SWAP_UUID]}[[:space:]]+none[[:space:]]+swap" /etc/fstab
  fi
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
  step settings chroot_settings
  step sync chroot_sync
  step portage chroot_portage
  step fstab chroot_fstab
  step bootloader chroot_bootloader
  step kernel chroot_kernel
  step grubcfg chroot_grub_config
  step world chroot_world
  step desktop chroot_desktop
  step extras chroot_extras
  step apps chroot_apps
  step services chroot_services
  step users chroot_users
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
setting is shown in a full-screen menu (arrow keys, Enter) before anything is
written to disk.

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
      --plain         Line-by-line questions instead of the full-screen
                      interface (also used when there is no terminal, and
                      better with screen readers)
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
      --plain) OPT_PLAIN=1 ;;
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
  if ((OPT_PLAIN == 0)) && tui_possible; then UI=tui; fi
  set_defaults
  if [[ -n $OPT_CONFIG ]]; then
    read_kv "$OPT_CONFIG" CFG "${CONFIG_KEYS[@]}" "${SECRET_KEYS[@]}"
    # A complete file (every saved file has HOSTNAME) from an older version
    if [[ " ${READ_KEYS[*]} " == *" HOSTNAME "* ]]; then legacy_settings "${READ_KEYS[@]}"; fi
  fi
  if [[ -n $OPT_DESKTOP ]]; then CFG[DESKTOP]=$OPT_DESKTOP; fi
  # Console installs get no desktop apps (--desktop console wins over a settings
  # file's apps) and no Bluetooth unless the file asked for it
  if [[ ${CFG[DESKTOP]} == console ]]; then
    if [[ -n $OPT_DESKTOP || " ${READ_KEYS[*]} " != *" APPS "* ]]; then apps_drop_desktop_only; fi
    if [[ " ${READ_KEYS[*]} " != *" BLUETOOTH "* ]]; then CFG[BLUETOOTH]=no; fi
  fi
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
    show_plan
  elif [[ $UI == tui ]]; then
    tui_start
    if ((UNFINISHED)) && tui_confirm "Unfinished installation" \
      "An installation that did not finish is still mounted on $TARGET. Continue it where it stopped, or set up a new one? A new one erases the disk again." \
      "Continue it" "New installation"; then
      resume_install
      return 0
    fi
    tui_menu
  else
    run_menu
    show_plan
  fi

  if ((OPT_DRY_RUN)); then
    path=$(default_config_path)
    save_config "$path" 1
    tui_stop
    printf '\nDry run: nothing was changed. Settings (with password hashes) saved to %s\n' "$path"
    printf 'Install with: %s --config %s\n' "$SCRIPT_CMD" "$path"
    return 0
  fi
  if ((OPT_UNATTENDED == 0)) && [[ $UI != tui ]]; then confirm_erase; fi

  start_logging
  check_install_tools
  ROOT_PREFIX=$TARGET
  if [[ $UI == tui ]]; then
    tui_start
    load_desktop_spec
    progress_start
  fi
  fresh_install
}

# Sourcing the file (for tests) only defines the functions
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
