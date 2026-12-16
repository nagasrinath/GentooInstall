# Tests

| Script | What it checks | Needs | Time |
|--------|----------------|-------|------|
| `cli.sh` | Options, the menu, settings files, validation, the wrappers. Nothing is installed. | root, Linux | < 1 min |
| `disk.sh` | Partitioning, file systems and mounting for UEFI/ext4 and BIOS/Btrfs, resume detection, the stage3 download and its checksum and signature | root, Linux, network | 2–5 min |
| `tui.sh` | The full-screen interface in a pseudo-terminal (via `tui.py`): every editor, validation, search, Esc, the plan and the disk-name confirmation, the plain fallbacks, the progress and error screens. Nothing is installed. | root, Linux, python3, tzdata | 1–2 min |
| `packages.sh` | That every package set still resolves against today's Gentoo repository and binary package host, for each desktop and init system; lists the packages that would be compiled instead of downloaded; with `:apps`, also every app in the catalogue from its repository, and that the masked overlays replace nothing | a Gentoo container | 5–15 min per desktop, more with `:apps` |
| `install.sh` | A full unattended console installation (choose init, boot mode, file system, swap, network, apps and Bluetooth, optionally with copied live connections), checked afterwards, and with `--boot-test` booted in QEMU until its SSH server answers | root, amd64, ~15 GB | 30–90 min |

The tests use loop devices and `/mnt/gentoo`, so run them on a machine or container where
that is fine — not on a live system you are installing from.

## On Linux

```bash
sudo tests/cli.sh
sudo tests/disk.sh                 # GI_SKIP_STAGE3=1 skips the 300 MB download
sudo tests/tui.sh
sudo tests/install.sh --init systemd --boot uefi --fs btrfs --swap zram --network networkmanager --copy-connections --boot-test
docker run --rm -v "$PWD":/src:ro gentoo/stage3:systemd bash /src/tests/packages.sh systemd kde:yes gnome:yes
```

Needed tools: `parted`, `dosfstools`, `btrfs-progs`, `e2fsprogs`, `curl`, `xz`, `gnupg`,
`openssl`; for `--boot-test` also `qemu-system-x86_64` and OVMF.

## With Docker (macOS too)

```bash
tests/docker.sh all                # lint, cli.sh, disk.sh, tui.sh
tests/docker.sh packages systemd kde:yes gnome:yes xfce:yes console:yes
tests/docker.sh install --init openrc --boot bios --fs ext4
```

On Apple Silicon the containers run as amd64 under emulation: `cli`, `disk` and `packages` are
fine, but a full installation takes many hours (unpacking `linux-firmware` alone is very slow).

## In GitHub Actions

- **CI** (every push and pull request): shellcheck, shfmt, `cli.sh`, `disk.sh`, `tui.sh`.
- **Nightly** (and on demand): `packages.sh` for every desktop on OpenRC and systemd (KDE on
  systemd with `:apps`), and
  `install.sh --boot-test` for systemd/UEFI/Btrfs/zram/NetworkManager with copied connections and
  OpenRC/BIOS/ext4/zram+partition/DHCP.
