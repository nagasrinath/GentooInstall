#!/usr/bin/env bash
# Full unattended console installation onto a loop disk, checked afterwards,
# and optionally booted in QEMU until its SSH server answers.
#
#   tests/install.sh [--boot uefi|bios] [--fs ext4|btrfs] [--init openrc|systemd]
#                    [--swap zram|partition|zram+partition|none]
#                    [--network networkmanager|dhcp|none] [--copy-connections]
#                    [--apps "ID..."] [--bluetooth yes|no] [--boot-test]
#
# --copy-connections gives the installer saved NetworkManager connections as if
# the live system had them, and checks they arrive in the new system.
#
# Needs root, an amd64 machine and about 15 GB of free space in $GI_TEST_DIR
# (default /var/tmp). The boot test needs qemu-system-x86_64 (and OVMF for
# UEFI); it uses KVM when /dev/kvm is available.
set -u
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need_root

boot=bios fs=ext4 init=openrc swap=zram network=dhcp copy=no apps="" bluetooth=no boot_test=0
while (($#)); do
  case $1 in
    --boot) boot=$2 && shift ;;
    --fs) fs=$2 && shift ;;
    --init) init=$2 && shift ;;
    --swap) swap=$2 && shift ;;
    --network) network=$2 && shift ;;
    --copy-connections) copy=yes ;;
    --apps) apps=$2 && shift ;;
    --bluetooth) bluetooth=$2 && shift ;;
    --boot-test) boot_test=1 ;;
    *) echo "Unknown option: $1" >&2 && exit 2 ;;
  esac
  shift
done

qemu_pid=""
finish() {
  if [[ -n $qemu_pid ]]; then kill "$qemu_pid" 2>/dev/null || true; fi
  cleanup_loops
}
trap finish EXIT

disk=""
new_loop_disk disk 30G
image=${LOOPS[0]#*:}
work=$(mktemp -d)
export GI_LIVE_NM_DIR=$work/no-connections
if [[ $copy == yes ]]; then
  make_live_connections "$work/live-nm"
  GI_LIVE_NM_DIR=$work/live-nm
fi
write_config "$work/test.conf" "DISK=$disk" "BOOT_MODE=$boot" "FILESYSTEM=$fs" "INIT=$init" "SWAP=$swap" \
  "NETWORK=$network" "NET_COPY=$copy" "APPS=$apps" "BLUETOOTH=$bluetooth" \
  TIMEZONE=Europe/Berlin KEYMAP=de LOCALE=de_DE.UTF-8 \
  "EXTRA_PACKAGES=app-editors/nano app-misc/this-package-does-not-exist"

echo "== Installing: console, $init, $boot, $fs, swap $swap, network $network on $disk"
start=$(date +%s)
bash "$INSTALLER" --config "$work/test.conf" --unattended
rc=$?
echo "== Installer exited with $rc after $((($(date +%s) - start) / 60)) minutes"

T=/mnt/gentoo
S=$T/var/lib/gentooinstall
check "installer finished successfully" test $rc -eq 0
check "completion recorded" test -e "$S/done/complete"
check "password hashes removed from the saved settings" bash -c "! grep -q PASSWORD_HASH '$S/install.conf'"
check "log copied into the new system" test -s "$T/var/log/gentooinstall.log"
check "log has no colour codes" bash -c "! grep -q $'\e' '$T/var/log/gentooinstall.log'"
check "missing extra package reported, not fatal" grep -q this-package-does-not-exist "$S/warnings"
check "host name" grep -qx gitest "$T/etc/hostname"
check "time zone" test "$(readlink "$T/etc/localtime")" = ../usr/share/zoneinfo/Europe/Berlin
check "locale generated" grep -qx 'de_DE.UTF-8 UTF-8' "$T/etc/locale.gen"
root_uuid=$(blkid -s UUID -o value "$(blkid -L gentoo-root)")
check "fstab mounts root by UUID" grep -q "^UUID=$root_uuid" "$T/etc/fstab"
check "GRUB menu boots the root UUID" grep -q "root=UUID=$root_uuid" "$T/boot/grub/grub.cfg"
check "kernel installed" bash -c "compgen -G '$T/boot/vmlinuz-*' || compgen -G '$T/boot/kernel-*'"
check "initramfs installed" compgen -G "$T/boot/initramfs-*"
check "user created" grep -q '^alice:' "$T/etc/passwd"
check "user in wheel" bash -c "grep '^wheel:' '$T/etc/group' | grep -q alice"
check "root password set" grep -q '^root:\$6\$' "$T/etc/shadow"
check "sudo for wheel, with password" grep -qx '%wheel ALL=(ALL:ALL) ALL' "$T/etc/sudoers.d/10-wheel"
check "no passwordless sudo" bash -c "! grep -q '^%wheel.*NOPASSWD' '$T/etc/sudoers'"
if [[ $init == systemd ]]; then
  check "systemd: keyboard in vconsole.conf" grep -qx KEYMAP=de "$T/etc/vconsole.conf"
  check "systemd: locale.conf" grep -q de_DE.UTF-8 "$T/etc/locale.conf"
  check "systemd: sshd enabled" chroot "$T" systemctl is-enabled sshd
  check "systemd: boots to multi-user.target" bash -c "readlink '$T/etc/systemd/system/default.target' | grep -q multi-user"
  if [[ $network == dhcp ]]; then
    check "systemd: networkd enabled" chroot "$T" systemctl is-enabled systemd-networkd
    check "systemd: resolv.conf uses systemd-resolved" test "$(readlink "$T/etc/resolv.conf")" = /run/systemd/resolve/stub-resolv.conf
  elif [[ $network == networkmanager ]]; then
    check "systemd: NetworkManager enabled" chroot "$T" systemctl is-enabled NetworkManager
    check "systemd: networkd disabled" test ! -e "$T/etc/systemd/system/multi-user.target.wants/systemd-networkd.service"
  fi
  check "systemd: machine-id" test -s "$T/etc/machine-id"
  check "systemd: profile" bash -c "readlink '$T/etc/portage/make.profile' | grep -q '23.0/systemd$'"
else
  check "OpenRC: keyboard in conf.d/keymaps" grep -qx 'keymap="de"' "$T/etc/conf.d/keymaps"
  # Runlevel entries are absolute symlinks; test -e would follow them into this machine's /etc
  check "OpenRC: sshd in default runlevel" test -L "$T/etc/runlevels/default/sshd"
  if [[ $network == dhcp ]]; then
    check "OpenRC: dhcpcd in default runlevel" test -L "$T/etc/runlevels/default/dhcpcd"
  elif [[ $network == networkmanager ]]; then
    check "OpenRC: NetworkManager in default runlevel" test -L "$T/etc/runlevels/default/NetworkManager"
  fi
  check "OpenRC: profile" bash -c "readlink '$T/etc/portage/make.profile' | grep -q '23.0$'"
fi
if [[ $boot == uefi ]]; then check "UEFI fallback loader" test -f "$T/boot/EFI/BOOT/BOOTX64.EFI"; fi
case $swap:$init in
  zram*:systemd) check "zram: zram-generator configured" grep -q '^\[zram0\]' "$T/etc/systemd/zram-generator.conf" ;;
  zram*:openrc)
    check "zram: zram-init in the boot runlevel" test -L "$T/etc/runlevels/boot/zram-init"
    check "zram: zram-init configured" grep -q '^type0=swap' "$T/etc/conf.d/zram-init"
    ;;
esac
for app in $apps; do
  # shellcheck source=gentooinstall.sh
  atom=$(source "$INSTALLER" && app_field "$app" 3)
  check "app $app ($atom) installed" chroot "$T" portageq has_version / "$atom"
done
if [[ $bluetooth == yes ]]; then
  check "bluetooth: BlueZ installed" chroot "$T" portageq has_version / net-wireless/bluez
  if [[ $init == systemd ]]; then
    check "bluetooth: service enabled" chroot "$T" systemctl is-enabled bluetooth
  else
    check "bluetooth: service in the default runlevel" test -L "$T/etc/runlevels/default/bluetooth"
  fi
fi
if [[ $copy == yes ]]; then
  check "live Wi-Fi connection copied, readable by root only" \
    test "$(stat -c %a "$T/etc/NetworkManager/system-connections/HomeWiFi.nmconnection")" = 600
fi
if [[ $swap == *partition ]]; then
  check "swap partition in fstab" grep -Eq '^UUID=[^ ]+[[:space:]]+none[[:space:]]+swap' "$T/etc/fstab"
else
  check "no swap partition in fstab" bash -c "! grep -q 'swap' '$T/etc/fstab'"
fi

out=$(bash "$INSTALLER" --resume --config "$work/test.conf" --unattended 2>&1)
check "--resume after completion does nothing" grep -q 'already finished' <<<"$out"

echo "--- warnings"
cat "$S/warnings" 2>/dev/null

if ((boot_test)); then
  # GRUB's menu and the kernel's console go to the serial port too (only in this
  # test image), so a boot that does not reach SSH shows where it stopped
  cfg=$T/boot/grub/grub.cfg
  sed -i -E 's/^([[:space:]]*linux[[:space:]].*)$/\1 console=tty0 console=ttyS0,115200/' "$cfg"
  {
    printf '%s\n' 'serial --unit=0 --speed=115200' 'terminal_input serial console' 'terminal_output serial console'
    cat "$cfg"
  } >"$cfg.new"
  mv "$cfg.new" "$cfg"
  echo "--- GRUB menu"
  grep -E '^[[:space:]]*(menuentry|linux|initrd)[[:space:]]' "$cfg" | head -6
  if [[ $boot == uefi ]]; then
    echo "--- EFI system partition"
    find "$T/boot/EFI" -maxdepth 2 | sort
  fi
fi
# Booting the image while the file system is still mounted here shows a stale
# Btrfs (its last 30 seconds of changes missing), so it must really unmount
# shellcheck source=gentooinstall.sh
(source "$INSTALLER" && stop_chroot_processes)
sync
check "the new system unmounts cleanly" umount -R "$T"
if mountpoint -q "$T"; then
  echo "--- still using $T:"
  for p in /proc/[0-9]*; do
    if [[ $(readlink "$p/root" 2>/dev/null) == "$T"* ]]; then echo "${p#/proc/} $(tr '\0' ' ' <"$p/cmdline")"; fi
  done
  umount -Rl "$T"
fi
swapoff "$disk"p* 2>/dev/null
losetup -d "$disk" # the image file stays for the boot test; cleanup removes it

if ((boot_test)); then
  echo "== Booting the installed disk in QEMU"
  accel=(-accel tcg)
  if [[ -w /dev/kvm ]]; then accel=(-accel kvm -cpu host); fi
  echo "QEMU acceleration: ${accel[*]}"
  firmware=()
  if [[ $boot == uefi ]]; then
    code="" vars=""
    for dir in /usr/share/OVMF /usr/share/edk2/x64 /usr/share/qemu; do
      for name in OVMF_CODE_4M.fd OVMF_CODE.fd; do
        if [[ -z $code && -f $dir/$name ]]; then code=$dir/$name vars=$dir/${name/CODE/VARS}; fi
      done
    done
    [[ -n $code && -f $vars ]] || { echo "OVMF firmware not found" >&2 && exit 1; }
    cp "$vars" "$work/vars.fd"
    firmware=(-drive "if=pflash,format=raw,readonly=on,file=$code" -drive "if=pflash,format=raw,file=$work/vars.fd")
  fi
  qemu-system-x86_64 "${accel[@]}" -m 2048 -smp 2 "${firmware[@]}" \
    -drive "file=$image,format=raw,if=virtio" \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22 \
    -display none -serial "file:$work/serial.log" &
  qemu_pid=$!
  banner=""
  for ((i = 0; i < 120 && ${#banner} == 0; i++)); do
    sleep 5
    banner=$(timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/2222 && read -r -t 4 line <&3 && echo "$line"' 2>/dev/null || true)
  done
  echo "SSH banner: ${banner:-(none after 10 minutes)}"
  cp "$work/serial.log" /var/log/gentooinstall-boot.log 2>/dev/null || true
  if [[ $banner != SSH-* ]]; then
    echo "--- end of the serial console"
    tail -n 100 "$work/serial.log" 2>/dev/null | tr -d '\r'
  fi
  check "installed system boots and its SSH server answers" grep -q '^SSH-' <<<"$banner"
fi

rm -rf "$work"
summary
