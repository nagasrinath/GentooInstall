#!/usr/bin/env bash
# Runs the tests in Docker, for machines that are not Linux (macOS with
# Docker Desktop or OrbStack works, including Apple Silicon) or where you would
# rather not run them as root on the host.
#
#   tests/docker.sh lint                          shellcheck and shfmt
#   tests/docker.sh cli                           menu, settings and validation
#   tests/docker.sh disk                          partitioning, mounting, resume, stage3
#   tests/docker.sh tui                           the full-screen interface
#   tests/docker.sh all                           the four above
#   tests/docker.sh install [install.sh options]  full installation (slow under emulation)
#   tests/docker.sh packages INIT COMBO...        package resolution, see packages.sh
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Loop partitions need a devtmpfs of their own and permission for block
# devices created after the container started.
prelude() { # prelude EXTRA_PACKAGES...
  cat <<EOF
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq openssl util-linux fdisk parted dosfstools btrfs-progs e2fsprogs \
  curl xz-utils gnupg dirmngr ca-certificates python3 tzdata $* >/dev/null
mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/shm /dev/pts
mount -t tmpfs -o nosuid,nodev,noexec shm /dev/shm
chmod 1777 /dev/shm
mount -t devpts devpts /dev/pts
EOF
}

linux() { # linux "EXTRA_PACKAGES" SCRIPT ARGS...
  local extra=$1
  shift
  docker run --rm --platform linux/amd64 --privileged --device-cgroup-rule='b *:* rwm' \
    -v "$REPO":/src:ro -e "GI_SKIP_STAGE3=${GI_SKIP_STAGE3:-}" debian:bookworm-slim \
    bash -c "$(prelude "$extra")"$'\nexec bash "/src/tests/$0" "$@"' "$@"
}

lint() {
  local -a scripts=(gentooinstall.sh GentooInstall-*.sh tests/*.sh)
  docker run --rm -v "$REPO":/mnt:ro -w /mnt koalaman/shellcheck:stable -x -P SCRIPTDIR -S warning "${scripts[@]}"
  docker run --rm -v "$REPO":/mnt:ro -w /mnt mvdan/shfmt:v3.15.0 -i 2 -ci -d "${scripts[@]}"
  echo "lint: clean"
}

cd "$REPO"
suite=${1:-all}
shift || true
case $suite in
  lint) lint ;;
  cli) linux "" cli.sh ;;
  disk) linux "" disk.sh ;;
  tui) linux "" tui.sh ;;
  all)
    lint
    linux "" cli.sh
    linux "" disk.sh
    linux "" tui.sh
    ;;
  install) linux "qemu-system-x86 ovmf" install.sh "$@" ;;
  packages)
    image=gentoo/stage3:latest
    if [[ ${1:-} == systemd ]]; then image=gentoo/stage3:systemd; fi
    docker run --rm --platform linux/amd64 -v "$REPO":/src:ro "$image" bash /src/tests/packages.sh "$@"
    ;;
  *)
    sed -n '2,14p' "$0"
    exit 2
    ;;
esac
