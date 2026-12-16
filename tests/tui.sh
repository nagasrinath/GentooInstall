#!/usr/bin/env bash
# The full-screen interface, driven in a pseudo-terminal by tests/tui.py:
# the guided settings, validation, the plan and erase confirmation, the plain
# fallbacks, and the progress and error screens. Nothing is installed.
# Needs root, python3 and tzdata (for the time zone list).
set -u
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need_root
if ! command -v python3 >/dev/null; then
  echo "python3 is needed for the interface tests." >&2
  exit 2
fi

saved=/root/gentooinstall.conf
backup=""
if [[ -e $saved ]]; then
  backup=$(mktemp)
  cp -p "$saved" "$backup"
fi
finish() {
  cleanup_loops
  rm -f "$saved" /tmp/gentooinstall-tui-test.log
  if [[ -n $backup ]]; then mv "$backup" "$saved"; fi
}
trap finish EXIT

disk=""
new_loop_disk disk 64G
work=$(mktemp -d)
write_config "$work/complete.conf" "DISK=$disk"
make_live_connections "$work/live-nm"

GI_INSTALLER=$INSTALLER GI_DISK=$disk GI_DISK_INDEX=$(disk_menu_index "$disk") \
  GI_CONFIG=$work/complete.conf GI_SAVED=$saved GI_LIVE_NM_DIR=$work/live-nm python3 "$REPO/tests/tui.py"
rc=$?
check "the disk was not touched" test -z "$(blkid -p "$disk" 2>/dev/null)"
rm -rf "$work"
summary
if ((rc != 0 || FAIL != 0)); then exit 1; fi
