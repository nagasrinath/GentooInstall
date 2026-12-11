#!/usr/bin/env bash
# Kept for compatibility: the installer is now gentooinstall.sh, which covers
# every desktop and both init systems. This starts it with Console preselected.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [[ ! -f "$here/gentooinstall.sh" ]]; then
  echo "gentooinstall.sh was not found next to $0. Download it with:" >&2
  echo "  wget https://raw.githubusercontent.com/Alexdaz/GentooInstall/main/gentooinstall.sh" >&2
  exit 1
fi
exec bash "$here/gentooinstall.sh" --desktop console "$@"
