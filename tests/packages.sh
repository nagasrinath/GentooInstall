#!/usr/bin/env bash
# Checks that every package set the installer uses still resolves against the
# current Gentoo repository and binary package host. Runs inside a Gentoo
# container (gentoo/stage3 for OpenRC, gentoo/stage3:systemd for systemd):
#
#   tests/packages.sh INIT DESKTOP:BINPKG[:drop]...
#   tests/packages.sh systemd kde:yes gnome:yes xfce:yes console:yes gnome:no
#
# ":drop" removes the ~amd64 keywords that source builds normally accept.
# ":apps" also ticks every app in the installer's catalogue, adds the
# repositories they come from, and checks that each app resolves from the
# expected repository and that the masked overlays replace nothing else.
set -u
INIT=$1
shift
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=gentooinstall.sh
source "$INSTALLER" # functions only
set +e
trap - ERR

[[ -e /etc/gentoo-release ]] || { echo "Run this inside a Gentoo container." >&2 && exit 2; }
emerge-webrsync >/tmp/webrsync.log 2>&1 || { tail -20 /tmp/webrsync.log && exit 1; }
getuto >/dev/null 2>&1 || echo "getuto failed; binary packages cannot be verified"
cp -a /etc/portage /etc/portage.orig

# --pretend does not apply the changes --autounmask-continue makes during a real
# installation, so copy the USE and keyword changes Portage asks for into the
# configuration and resolve again, as the installer would.
resolve() { # resolve LOG ARGS...
  local logfile=$1 kind lines changed
  shift
  for _ in 1 2 3 4 5 6; do
    if emerge -p "${EMERGE_OPTS[@]}" "$@" >"$logfile" 2>&1; then return 0; fi
    changed=0
    for kind in USE:package.use keyword:package.accept_keywords; do
      lines=$(awk -v h="The following ${kind%%:*} changes are necessary to proceed:" '
        index($0, h) == 1 { f = 1; next }
        f && /^$/ { if (n) f = 0; next }
        f && /^[>=<~]*[a-z0-9-]+\// { print; n++ }' "$logfile")
      if [[ -n $lines ]]; then
        printf '%s\n' "$lines" >>"/etc/portage/${kind#*:}/zz-autounmask"
        printf '%s\n' "$lines" | sed "s/^/    automatic ${kind%%:*} change: /"
        changed=1
      fi
    done
    if ((changed == 0)); then return 1; fi
  done
  return 1
}

check_apps() {
  local entry id atom repo log
  local -a ids=()
  for entry in "${APP_CATALOGUE[@]}"; do ids+=("${entry%%|*}"); done
  CFG[APPS]="${ids[*]}"
  mkdir -p /etc/portage/package.mask /etc/portage/package.unmask /etc/portage/package.use \
    /etc/portage/package.accept_keywords
  write_app_files
  emerge --ask=n --quiet-build=y --noreplace app-eselect/eselect-repository dev-vcs/git >/tmp/apps-tools.log 2>&1 ||
    { echo "FAIL eselect-repository and git could not be installed" && tail -20 /tmp/apps-tools.log && status=1 && return; }
  for repo in guru kde bentoo Miezhiko vitaly-zdanevich-overlay; do
    eselect repository enable "$repo" >/dev/null 2>&1
    if ! emaint sync -r "$repo" >"/tmp/sync-$repo.log" 2>&1; then
      echo "FAIL repository $repo could not be downloaded"
      tail -5 "/tmp/sync-$repo.log"
      status=1
    fi
  done
  for id in "${ids[@]}"; do
    atom=$(app_field "$id" 3) repo=$(app_field "$id" 4) log=/tmp/app-$id.log
    # --verbose shows each package's repository ("::guru")
    if ! resolve "$log" --verbose "$atom"; then
      echo "FAIL app $id ($atom) does not resolve:"
      grep -v '^\[' "$log" | tail -15
      status=1
    elif [[ $repo != gentoo ]] && ! grep -qE "^\[[^]]*\] $atom-[0-9][^ ]*::$repo" "$log"; then
      echo "FAIL app $id ($atom) does not come from ::$repo:"
      grep -E "$atom" "$log" | head -3
      status=1
    else
      echo "PASS app $id ($atom${repo:+ from ::$repo}): $(grep -c '^\[binary' "$log") binary, $(grep -c '^\[ebuild' "$log") compiled"
    fi
  done
  # The masked overlays must not replace anything in an update of the whole system
  resolve /tmp/world-overlays.log --verbose --update --deep --newuse @world
  if grep -qE '::(kde|bentoo|Miezhiko|vitaly-zdanevich-overlay)( |$)' /tmp/world-overlays.log; then
    echo "FAIL the masked overlays replace packages:"
    grep -E '::(kde|bentoo|Miezhiko|vitaly-zdanevich-overlay)( |$)' /tmp/world-overlays.log | head
    status=1
  else
    echo "PASS the masked overlays replace no other packages"
  fi
}

status=0
for combo in "$@"; do
  IFS=: read -r de binpkg keywords <<<"$combo"
  rm -rf /etc/portage
  cp -a /etc/portage.orig /etc/portage
  set_defaults
  CFG[DESKTOP]=$de CFG[INIT]=$INIT CFG[BINPKG]=$binpkg CFG[GPU]=amd CFG[FILESYSTEM]=btrfs CFG[BOOT_MODE]=uefi
  load_desktop_spec
  profile=$(target_profile)
  echo "== $INIT / $de / binary packages: $binpkg${keywords:+ / keywords: $keywords}"
  if ! eselect profile set "$profile"; then
    echo "FAIL profile $profile does not exist"
    status=1
    continue
  fi
  write_make_conf >/dev/null
  if [[ $binpkg == yes ]]; then setup_binhost >/dev/null 2>&1; fi
  write_package_files
  if [[ ${keywords:-} == drop ]]; then rm -f /etc/portage/package.accept_keywords/desktop; fi
  env-update >/dev/null 2>&1
  source /etc/profile >/dev/null 2>&1

  required=()
  map_atoms required "${DE_REQUIRED[@]}" 2>/dev/null
  results=()
  resolve /tmp/kernel.log sys-kernel/linux-firmware sys-fs/btrfs-progs sys-fs/dosfstools \
    sys-boot/grub sys-boot/efibootmgr sys-kernel/gentoo-kernel-bin
  results+=("kernel:$?")
  resolve /tmp/world.log --update --deep --newuse @world
  results+=("world:$?")
  resolve /tmp/desktop.log "${required[@]}"
  results+=("desktop:$?")

  unavailable=()
  for atom in "${DE_OPTIONAL[@]}"; do
    if [[ -z $(portageq best_visible / "$(current_atom "$atom" 2>/dev/null)" 2>/dev/null) ]]; then
      unavailable+=("$atom")
    fi
  done
  binaries=$(grep -c '^\[binary' /tmp/desktop.log)
  sources=$(grep -c '^\[ebuild' /tmp/desktop.log)
  for result in "${results[@]}"; do
    if [[ ${result#*:} == 0 ]]; then
      echo "PASS ${result%%:*} resolves"
    else
      echo "FAIL ${result%%:*} does not resolve:"
      grep -v '^\[' "/tmp/${result%%:*}.log" | tail -30
      status=1
    fi
  done
  echo "     $de: $binaries binary, $sources compiled; optional packages not available: ${unavailable[*]:-none}"
  if [[ $binpkg == yes ]]; then
    # Each compiled package costs minutes: a USE flag that differs from the
    # binary package host is worth fixing
    echo "     compiled: $(cat /tmp/kernel.log /tmp/world.log /tmp/desktop.log | grep '^\[ebuild' |
      sed -E 's/^\[[^]]*\] ([^ ]+).*/\1/' | sort -u | tr '\n' ' ')"
  fi
  if [[ ${keywords:-} == apps ]]; then check_apps; fi
done
exit "$status"
