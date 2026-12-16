# shellcheck shell=bash
# Helpers shared by the test scripts. Source this file, do not run it.

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC2034 # used by the scripts that source this file
INSTALLER=$REPO/gentooinstall.sh
TEST_DIR=${GI_TEST_DIR:-/var/tmp}
PASS=0 FAIL=0
LOOPS=()

# check NAME COMMAND... - runs COMMAND quietly and records the result
check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'PASS %s\n' "$name"
    PASS=$((PASS + 1))
  else
    printf 'FAIL %s\n' "$name"
    FAIL=$((FAIL + 1))
  fi
}

# Prints the totals; the exit status is non-zero if anything failed.
summary() {
  printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
  ((FAIL == 0))
}

need_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Run the tests as root: they create loop devices and file systems." >&2
    exit 2
  fi
}

hash_password() { printf '%s\n' "$1" | openssl passwd -6 -stdin; }

# new_loop_disk VAR SIZE - sparse image file attached to a loop device with
# partition scanning; the device name is stored in VAR.
new_loop_disk() {
  local -n __dev=$1
  local image
  image=$(mktemp "$TEST_DIR/gentooinstall-test-XXXXXX.img")
  truncate -s "$2" "$image"
  __dev=$(losetup --find --show --partscan "$image")
  LOOPS+=("$__dev:$image")
}

# Unmounts the target, turns off swap on the test disks and removes them.
cleanup_loops() {
  local entry dev
  if mountpoint -q /mnt/gentoo; then umount -R /mnt/gentoo 2>/dev/null || umount -Rl /mnt/gentoo; fi
  for entry in "${LOOPS[@]}"; do
    dev=${entry%%:*}
    swapoff "$dev"p* 2>/dev/null || true
    losetup -d "$dev" 2>/dev/null || true
    rm -f "${entry#*:}"
  done
  LOOPS=()
}

# Position of DEV in the installer's disk menu (same filter as select_disk)
disk_menu_index() {
  lsblk -dnpb -o NAME,TYPE,RO,SIZE | awk -v dev="$1" '
    ($2 == "disk" || $2 == "loop") && $3 == 0 && $4 != 0 && $1 !~ /^\/dev\/(zram|ram)/ {
      n++
      if ($1 == dev) print n
    }'
}

# make_live_connections DIR - saved NetworkManager connections as a live system
# has them: Wi-Fi bound to wlan0, an old-style keyfile without the .nmconnection
# extension, and a loopback connection and a non-connection file to be skipped
make_live_connections() {
  local dir=$1
  mkdir -p "$dir"
  printf '%s\n' '[connection]' 'id=HomeWiFi' 'uuid=8d2b6c1e-7c1a-4c5e-9d1e-2f3a4b5c6d7e' 'type=wifi' \
    'interface-name=wlan0' '' '[wifi]' 'mode=infrastructure' 'ssid=HomeWiFi' '' '[wifi-security]' \
    'key-mgmt=wpa-psk' 'psk=correct horse battery staple' '' '[ipv4]' 'method=auto' >"$dir/HomeWiFi.nmconnection"
  printf '%s\n' '[connection]' 'id=Office' 'type=ethernet' '' '[ipv4]' 'method=auto' >"$dir/Office"
  printf '%s\n' '[connection]' 'id=lo' 'type=loopback' >"$dir/lo.nmconnection"
  echo "not a connection" >"$dir/README"
  chmod 600 "$dir"/*
}

# write_config FILE KEY=VALUE... - a settings file with test defaults
write_config() {
  local file=$1 hash
  shift
  hash=$(hash_password test)
  {
    printf '%s\n' "BOOT_MODE='bios'" "FILESYSTEM='ext4'" "SWAP_GB='2'" "DESKTOP='console'" \
      "INIT='openrc'" "GPU='other'" "BINPKG='yes'" "HOSTNAME='gitest'" "USERNAME='alice'" \
      "TIMEZONE='UTC'" "KEYMAP='us'" "LOCALE='en_US.UTF-8'" "EXTRA_PACKAGES=''" \
      "ROOT_PASSWORD_HASH='$hash'" "USER_PASSWORD_HASH='$hash'"
    local kv
    for kv in "$@"; do printf "%s='%s'\n" "${kv%%=*}" "${kv#*=}"; done
  } >"$file"
}
