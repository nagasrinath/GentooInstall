#!/usr/bin/env bash
# Partitioning, file systems, mounting, resume detection and the stage3
# download, on a 64 GiB loop disk. Needs root. Set GI_SKIP_STAGE3=1 to skip
# the stage3 download (about 300 MB).
set -u
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need_root
# shellcheck source=gentooinstall.sh
source "$INSTALLER" # functions only; main does not run when sourced
set +e
trap - ERR
trap cleanup_loops EXIT

hash=$(hash_password test)
disk=""
new_loop_disk disk 64G

reset_settings() {
  CFG=() LAYOUT=()
  set_defaults
  CFG[DISK]=$disk CFG[USERNAME]=alice CFG[ROOT_PASSWORD_HASH]=$hash CFG[USER_PASSWORD_HASH]=$hash
}

# Each installer function runs in a subshell with errexit, as in the installer,
# so a failing command fails the step instead of being ignored.
run() { (set -Eeuo pipefail && "$@"); }

prepare_disk() {
  release_disk
  partition_disk
  format_partitions
  mount_root
  mount_rest
  record_layout
}

# --- UEFI, ext4, 2 GiB swap
reset_settings
CFG[BOOT_MODE]=uefi CFG[FILESYSTEM]=ext4 CFG[SWAP]=partition CFG[SWAP_GB]=2 CFG[DESKTOP]=kde CFG[INIT]=systemd
ROOT_PREFIX=$TARGET
check "UEFI/ext4: tools present" run check_install_tools
run prepare_disk
load_state "$TARGET" # the subshell's results, as --resume would read them
check "UEFI/ext4: p1 is the FAT32 EFI partition" test "$(blkid -s TYPE -o value "${disk}p1")" = vfat
check "UEFI/ext4: p2 is swap" test "$(blkid -s TYPE -o value "${disk}p2")" = swap
check "UEFI/ext4: p3 is ext4 labelled gentoo-root" test "$(blkid -s LABEL -o value "${disk}p3")" = gentoo-root
check "UEFI/ext4: ESP flag set" grep -q esp <<<"$(parted -s "$disk" print)"
check "UEFI/ext4: root mounted" test "$(findmnt -no SOURCE "$TARGET")" = "${disk}p3"
check "UEFI/ext4: /boot mounted" test "$(findmnt -no SOURCE "$TARGET/boot")" = "${disk}p1"
check "UEFI/ext4: swap on" grep -q "${disk}p2" /proc/swaps
check "state: settings file is private" test "$(stat -c %a "$TARGET$STATE_DIR/install.conf")" = 600
check "state: layout records the root UUID" \
  grep -q "ROOT_UUID='$(blkid -s UUID -o value "${disk}p3")'" "$TARGET$STATE_DIR/layout.conf"

if [[ -z ${GI_SKIP_STAGE3:-} ]]; then
  run step stage3 install_stage3
  check "stage3: unpacked" test -f "$TARGET/etc/gentoo-release"
  check "stage3: systemd flavour" test -e "$TARGET/usr/lib/systemd/systemd"
  check "stage3: archive removed" bash -c "! compgen -G '$TARGET/stage3-*'"
  check "stage3: step recorded" test -e "$TARGET$STATE_DIR/done/stage3"
  check "stage3: skipped on the next run" grep -q 'Already done' <<<"$(run step stage3 install_stage3)"
  check "stage3: state survived unpacking" test -r "$TARGET$STATE_DIR/install.conf"
fi

# --- The live system's NetworkManager connections are copied privately, without interface bindings
LIVE_NM_DIR=$(mktemp -d)
make_live_connections "$LIVE_NM_DIR"
mkdir -p "$TARGET/etc"
CFG[NETWORK]=networkmanager CFG[NET_COPY]=yes
run copy_live_connections
nm=$TARGET/etc/NetworkManager/system-connections
check "network: Wi-Fi connection copied" test -f "$nm/HomeWiFi.nmconnection"
check "network: old-style keyfile gets the .nmconnection name" test -f "$nm/Office.nmconnection"
check "network: loopback and other files are not copied" bash -c "! compgen -G '$nm/lo*' && ! compgen -G '$nm/README*'"
check "network: copies are readable by root only" test "$(stat -c %a "$nm/HomeWiFi.nmconnection")" = 600
check "network: their directory is private" test "$(stat -c %a "$nm")" = 700
check "network: interface binding dropped" bash -c "! grep -q '^interface-name=' '$nm/HomeWiFi.nmconnection'"
check "network: Wi-Fi password kept" grep -q '^psk=correct horse battery staple$' "$nm/HomeWiFi.nmconnection"
rm -rf "$LIVE_NM_DIR"

# --- Resume after the live system restarted: nothing mounted, settings unknown
run unmount_target
check "resume: everything unmounted" bash -c "! mountpoint -q $TARGET"
CFG=() LAYOUT=()
set_defaults
CFG[DISK]=$disk
run mount_for_resume
load_state "$TARGET"
normalize_config
run mount_rest
check "resume: root found by label and mounted" mountpoint -q "$TARGET"
check "resume: /boot mounted again" mountpoint -q "$TARGET/boot"
check "resume: settings restored" test "${CFG[INIT]}:${CFG[DESKTOP]}" = systemd:kde
check "resume: password hashes restored" test "${CFG[ROOT_PASSWORD_HASH]}" = "$hash"

# --- BIOS, Btrfs, swap on zram (no swap partition), over the leftovers of the first layout
reset_settings
CFG[BOOT_MODE]=bios CFG[FILESYSTEM]=btrfs CFG[SWAP]=zram CFG[SWAP_GB]=8 CFG[DESKTOP]=console CFG[INIT]=openrc
check "own leftovers do not count as 'in use'" bash -c "source '$INSTALLER'; ! disk_in_use $disk"
run prepare_disk
load_state "$TARGET"
check "BIOS/Btrfs: MBR partition table" grep -q 'Partition Table: msdos' <<<"$(parted -s "$disk" print)"
check "BIOS/Btrfs: single Btrfs partition" test "$(blkid -s TYPE -o value "${disk}p1")" = btrfs
check "BIOS/Btrfs: boot flag set" grep -q boot <<<"$(parted -s "$disk" print | sed -n '/^ 1/p')"
check "BIOS/Btrfs: no swap partition with zram" bash -c "! grep -q '$disk' /proc/swaps"
for mp in / /home /var /tmp /.snapshots; do
  check "BIOS/Btrfs: $mp is a Btrfs subvolume" test "$(findmnt -no FSTYPE "$TARGET${mp%/}")" = btrfs
done
check "BIOS/Btrfs: @ is the root" grep -Eq 'subvol=/?@(,|$)' <<<"$(findmnt -no OPTIONS "$TARGET")"
check "BIOS/Btrfs: zstd compression" grep -q compress=zstd <<<"$(findmnt -no OPTIONS "$TARGET/home")"

run unmount_target
CFG=() LAYOUT=()
set_defaults
CFG[DISK]=$disk
run mount_for_resume
load_state "$TARGET"
normalize_config
run mount_rest
check "resume Btrfs: @var mounted before reading the state" mountpoint -q "$TARGET/var"
check "resume Btrfs: every subvolume mounted" mountpoint -q "$TARGET/.snapshots"
run unmount_target

summary
