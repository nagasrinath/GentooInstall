#!/usr/bin/env bash
# Command line, menu, settings files and validation. Nothing is installed:
# every run is a --dry-run or stops at validation. Needs root and a loop device.
set -u
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need_root

saved=/root/gentooinstall.conf
backup=""
if [[ -e $saved ]]; then
  backup=$(mktemp)
  cp -p "$saved" "$backup"
fi
finish() {
  cleanup_loops
  rm -f "$saved"
  if [[ -n $backup ]]; then mv "$backup" "$saved"; fi
}
trap finish EXIT
work=$(mktemp -d)
# Never the machine's own NetworkManager connections; tests that need some set this
export GI_LIVE_NM_DIR=$work/no-connections

out=$(bash -c "source '$INSTALLER'; printf 'Updating\e[A\e[72C \e[34;01m[ \e[32;01mok\e[34;01m ]\e[0m\n' | strip_escapes")
check "log filter removes colour and cursor codes" test "$out" = "Updating [ ok ]"

out=$(bash "$INSTALLER" --help)
check "--help lists --resume" grep -q -- '--resume' <<<"$out"
check "--version" test "$(bash "$INSTALLER" --version)" = "gentooinstall $(sed -n 's/^readonly VERSION="\(.*\)"/\1/p' "$INSTALLER")"
out=$(bash "$INSTALLER" --bogus 2>&1)
check "unknown option is rejected" grep -q 'Unknown option' <<<"$out"

disk=""
new_loop_disk disk 64G
index=$(disk_menu_index "$disk")
mode=$(if [[ -d /sys/firmware/efi ]]; then echo uefi; else echo bios; fi)

# Guided dry run: disk, GNOME, systemd, user, both passwords, time zone, install
input=(1 "$index" 5 2 6 2 12 alice 13 pw1 pw1 14 pw2 pw2 15 Europe/Berlin i)
out=$(printf '%s\n' "${input[@]}" | bash "$INSTALLER" --dry-run 2>&1)
rc=$?
check "guided dry run succeeds" test $rc -eq 0
check "plan shows GNOME" grep -q 'Desktop *GNOME' <<<"$out"
check "plan shows the GNOME systemd profile" grep -q '23.0/desktop/gnome/systemd' <<<"$out"
# zram is the default swap, so there is no swap partition before the root partition
if [[ $mode == uefi ]]; then root_part=${disk}p2; else root_part=${disk}p1; fi
check "plan puts root on $root_part ($mode)" grep -q "$root_part .*root" <<<"$out"
check "plan gives the root partition's size" grep -qE "$root_part +[0-9]+ GiB +root" <<<"$out"
check "swap on zram by default" grep -q 'Swap *zram: compressed swap in RAM' <<<"$out"
check "no swap partition with zram" bash -c "! grep -q 'GiB *swap$' <<<\"\$1\"" _ "$out"
check "settings saved" test -f "$saved"
check "settings file is private (600)" test "$(stat -c %a "$saved")" = 600
check "password stored as a hash only" bash -c "grep -q '^ROOT_PASSWORD_HASH=.\\\$6\\\$' '$saved' && ! grep -q pw1 '$saved'"
cp "$saved" "$work/guided.conf"

out=$(bash "$INSTALLER" --config "$work/guided.conf" --unattended --dry-run 2>&1)
check "saved settings replay unattended" test $? -eq 0
check "replay keeps the time zone" grep -q 'Time zone *Europe/Berlin' <<<"$out"

# Values from the old per-desktop scripts and command line overrides
write_config "$work/legacy.conf" "DISK=$disk" GPU=amdgpu BINPKG=n DESKTOP=gnome
out=$(bash "$INSTALLER" --config "$work/legacy.conf" --desktop kde --init openrc --unattended --dry-run 2>&1)
check "old values are accepted" test $? -eq 0
check "--desktop overrides the file" grep -q 'Desktop *KDE Plasma' <<<"$out"
check "source build uses desktop/plasma" grep -q '23.0/desktop/plasma$' <<<"$out"
check "amdgpu becomes amd" grep -q 'Graphics *amd$' <<<"$out"

# Swap choices, and settings files from before there was a choice
write_config "$work/old.conf" "DISK=$disk" SWAP_GB=3
out=$(bash "$INSTALLER" --config "$work/old.conf" --unattended --dry-run 2>&1)
check "old settings with a swap size keep their swap partition" grep -q '3 GiB *swap$' <<<"$out"
check "saved settings now say partition" grep -qx "SWAP='partition'" "$saved"
write_config "$work/old0.conf" "DISK=$disk" SWAP_GB=0
out=$(bash "$INSTALLER" --config "$work/old0.conf" --unattended --dry-run 2>&1)
check "old settings with swap size 0 mean no swap" grep -q 'Swap *none' <<<"$out"
write_config "$work/both.conf" "DISK=$disk" SWAP=zram+partition SWAP_GB=4
out=$(bash "$INSTALLER" --config "$work/both.conf" --unattended --dry-run 2>&1)
check "zram+partition: plan has the swap partition" grep -q '4 GiB *swap$' <<<"$out"
check "zram+partition: zram is used first" grep -q 'Swap *zram (in RAM) first, then the 4 GiB swap partition' <<<"$out"
write_config "$work/zram.conf" "DISK=$disk" SWAP=zram SWAP_GB=9999
out=$(bash "$INSTALLER" --config "$work/zram.conf" --unattended --dry-run 2>&1)
check "zram: the partition size is ignored" bash -c "! grep -q 'too small' <<<\"\$1\"" _ "$out"
write_config "$work/nosize.conf" "DISK=$disk" SWAP=partition SWAP_GB=0
out=$(bash "$INSTALLER" --config "$work/nosize.conf" --unattended --dry-run 2>&1)
check "a swap partition needs a size" grep -q 'needs a size of at least 1 GiB' <<<"$out"
write_config "$work/badswap.conf" "DISK=$disk" SWAP=file
out=$(bash "$INSTALLER" --config "$work/badswap.conf" --unattended --dry-run 2>&1)
check "unknown swap types are rejected" grep -q 'Swap must be zram, partition, zram+partition or none' <<<"$out"

# Network, and settings files from before there was a choice
out=$(bash "$INSTALLER" --config "$work/guided.conf" --unattended --dry-run 2>&1)
check "network: NetworkManager by default" grep -q 'Network *NetworkManager$' <<<"$out"
make_live_connections "$work/live-nm"
out=$(GI_LIVE_NM_DIR=$work/live-nm bash "$INSTALLER" --config "$work/guided.conf" --unattended --dry-run 2>&1)
check "network: the live system's connections are listed" \
  grep -q "Network *NetworkManager, with this live system's saved connections: HomeWiFi, Office$" <<<"$out"
write_config "$work/oldconsole.conf" "DISK=$disk"
out=$(GI_LIVE_NM_DIR=$work/live-nm bash "$INSTALLER" --config "$work/oldconsole.conf" --unattended --dry-run 2>&1)
check "network: old console settings keep DHCP" grep -q 'Network *DHCP on wired interfaces (dhcpcd)' <<<"$out"
write_config "$work/olddesktop.conf" "DISK=$disk" DESKTOP=kde
out=$(GI_LIVE_NM_DIR=$work/live-nm bash "$INSTALLER" --config "$work/olddesktop.conf" --unattended --dry-run 2>&1)
check "network: old desktop settings keep NetworkManager, without copying" grep -q 'Network *NetworkManager$' <<<"$out"
write_config "$work/none.conf" "DISK=$disk" NETWORK=none
out=$(bash "$INSTALLER" --config "$work/none.conf" --unattended --dry-run 2>&1)
check "network: none is allowed, with a note" grep -q 'No network is set up' <<<"$out"
write_config "$work/badnet.conf" "DISK=$disk" NETWORK=wifi
out=$(bash "$INSTALLER" --config "$work/badnet.conf" --unattended --dry-run 2>&1)
check "network: unknown values are rejected" grep -q 'Network must be networkmanager, dhcp or none' <<<"$out"

# Apps and Bluetooth
out=$(bash "$INSTALLER" --config "$work/guided.conf" --unattended --dry-run 2>&1)
check "apps: Firefox is ticked by default" grep -q 'Apps *Firefox$' <<<"$out"
write_config "$work/apps.conf" "DISK=$disk" DESKTOP=kde "APPS=ghostty brave-origin opencode" BLUETOOTH=yes
out=$(bash "$INSTALLER" --config "$work/apps.conf" --unattended --dry-run 2>&1)
check "apps: the plan lists them" grep -q 'Apps *Ghostty, Brave Origin, opencode$' <<<"$out"
check "apps: the plan names the added repositories" grep -q '(adds the repositories: Miezhiko guru)' <<<"$out"
check "bluetooth: shown in the plan" grep -q 'Bluetooth *yes$' <<<"$out"
write_config "$work/consoleapps.conf" "DISK=$disk" "APPS=ghostty claude-code"
out=$(bash "$INSTALLER" --config "$work/consoleapps.conf" --unattended --dry-run 2>&1)
check "apps: desktop apps are refused for console installs" grep -q 'Ghostty needs a desktop' <<<"$out"
write_config "$work/unknownapp.conf" "DISK=$disk" DESKTOP=kde "APPS=firefox notanapp"
out=$(bash "$INSTALLER" --config "$work/unknownapp.conf" --unattended --dry-run 2>&1)
check "apps: unknown apps are rejected" grep -q "Unknown app 'notanapp'" <<<"$out"
write_config "$work/badbt.conf" "DISK=$disk" BLUETOOTH=maybe
out=$(bash "$INSTALLER" --config "$work/badbt.conf" --unattended --dry-run 2>&1)
check "bluetooth: unknown values are rejected" grep -q 'Bluetooth must be yes or no' <<<"$out"
out=$(bash "$INSTALLER" --config "$work/oldconsole.conf" --unattended --dry-run 2>&1)
check "old console settings: no apps, no Bluetooth" bash -c 'grep -q "Apps *none$" <<<"$1" && grep -q "Bluetooth *no$" <<<"$1"' _ "$out"
out=$(bash "$INSTALLER" --config "$work/olddesktop.conf" --unattended --dry-run 2>&1)
check "old desktop settings: Firefox, as before" grep -q 'Apps *Firefox$' <<<"$out"
# A short file with just an apps list keeps every other default (zram, NetworkManager)
printf "APPS='firefox claude-code'\n" >"$work/myapps.conf"
out=$(printf 'q\n' | bash "$INSTALLER" --config "$work/myapps.conf" --dry-run 2>&1)
check "apps-only settings file: apps taken" grep -q 'Apps *Firefox, Claude Code' <<<"$out"
check "apps-only settings file: other defaults kept" \
  bash -c 'grep -q "Swap *zram" <<<"$1" && grep -q "Network *NetworkManager" <<<"$1"' _ "$out"
out=$(printf 'q\n' | bash "$INSTALLER" --config "$REPO/examples/my-apps.conf" --dry-run 2>&1)
check "examples/my-apps.conf loads without problems" \
  bash -c '! grep -qE "Unknown app|needs a desktop" <<<"$1" && grep -q "Apps *Firefox, Google Chrome, Brave Origin" <<<"$1"' _ "$out"
out=$(bash "$REPO/GentooInstall-Console.sh" --config "$work/apps.conf" --unattended --dry-run 2>&1)
check "--desktop console drops desktop apps from a settings file" grep -q 'Apps *opencode$' <<<"$out"

# Validation
write_config "$work/bad.conf" "DISK=$disk" "HOSTNAME=bad host!" USERNAME=root SWAP_GB=9999 \
  TIMEZONE=Mars/Olympus "EXTRA_PACKAGES=--oneshot app-misc/foo"
out=$(bash "$INSTALLER" --config "$work/bad.conf" --unattended --dry-run 2>&1)
check "invalid settings are rejected" test $? -ne 0
check "host name is checked" grep -q 'Host name may only' <<<"$out"
check "root as user name is refused" grep -q 'and not root' <<<"$out"
check "disk size is checked" grep -q 'too small' <<<"$out"
check "time zone is checked" grep -q "Unknown time zone 'Mars/Olympus'" <<<"$out"
check "options cannot be injected into emerge" grep -q "'--oneshot' is not a package name" <<<"$out"

write_config "$work/nohash.conf" "DISK=$disk" ROOT_PASSWORD_HASH=
out=$(bash "$INSTALLER" --config "$work/nohash.conf" --unattended 2>&1)
check "incomplete settings stop before the disk is touched" grep -q 'Set the root password' <<<"$out"
check "disk is still blank" test -z "$(blkid -p "$disk" 2>/dev/null)"

printf "UNKNOWN_KEY='x'\n" >"$work/unknown.conf"
out=$(bash "$INSTALLER" --config "$work/unknown.conf" --dry-run 2>&1 </dev/null)
check "unknown settings are rejected" grep -q 'unknown setting UNKNOWN_KEY' <<<"$out"
printf 'DISK=$(touch %s/pwned)\n' "$work" >"$work/inject.conf"
bash "$INSTALLER" --config "$work/inject.conf" --unattended --dry-run >/dev/null 2>&1
check "settings files are never executed" test ! -e "$work/pwned"

write_config "$work/glob.conf" "DISK=$disk" "EXTRA_PACKAGES=dev-*"
touch "$work/dev-a" "$work/dev-b"
out=$(cd "$work" && bash "$INSTALLER" --config "$work/glob.conf" --unattended --dry-run 2>&1)
check "package names are not glob-expanded" grep -q 'Extra packages *dev-\*' <<<"$out"

out=$(printf 'q\n' | bash "$INSTALLER" --dry-run 2>&1)
check "quitting the menu exits cleanly" test $? -eq 0

for wrapper in KDE:kde GNOME:gnome XFCE:xfce Console:console; do
  out=$(bash "$REPO/GentooInstall-${wrapper%%:*}.sh" --config "$work/guided.conf" --unattended --dry-run 2>&1)
  check "GentooInstall-${wrapper%%:*}.sh preselects ${wrapper#*:}" \
    grep -q "Desktop *$(case ${wrapper#*:} in kde) echo KDE ;; gnome) echo GNOME ;; xfce) echo XFCE ;; *) echo Console ;; esac)" <<<"$out"
done

rm -rf "$work"
summary
