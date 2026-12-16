# Changelog

## Unreleased (0.3.0)

### Added
- Full-screen interface in plain bash, with no dependencies: settings and help side by side,
  arrow keys, searchable time zone, keyboard and locale lists, checks as you type, a plan
  screen that asks for the disk name, a progress screen (steps, "package N of M", elapsed time,
  end of the log), and success and error screens. `--plain` keeps line-by-line questions, which
  are also used on small terminals and without a terminal.
- A Network setting: NetworkManager (the default, now also for console installs, so Wi-Fi
  works and `nmtui` is available), simple DHCP on wired interfaces (dhcpcd or
  systemd-networkd), or none. The live system's saved NetworkManager connections (such as the
  Wi-Fi joined with `nmtui` for the installation, password included) are copied into the new
  system, readable by root only and without interface-name bindings, so the network works on
  the first boot (`NET_COPY`). Settings files and resumed installations from older versions
  keep their previous network setup (console: DHCP, desktops: NetworkManager) and copy nothing.
- Swap on zram, the default as on Fedora and Arch: compressed swap in RAM, as large as the RAM
  (at most 8 GiB), zstd, with `zram-generator` (systemd) or `zram-init` (OpenRC). The new
  `SWAP` setting is `zram`, `partition`, `zram+partition` (zram used first) or `none`;
  `SWAP_GB` is now only the partition size. Settings files without `SWAP` keep their swap
  partition (or none for size 0), and so do installations resumed from older versions.
- One installer, `gentooinstall.sh`, for every desktop (KDE Plasma, GNOME, XFCE, console only).
- systemd as an alternative to OpenRC, with the matching stage3, profiles and services.
- A menu that shows every setting before anything is written to disk, with detected defaults
  (boot mode, graphics, time zone) and a list of problems that block the installation.
- Settings files: save from the menu or with `--dry-run`, install without questions with
  `--config FILE --unattended`. The files are parsed, never executed.
- `--resume`: continues an installation that stopped, skipping finished steps, also after the
  live system was restarted.
- Checks before installing: root, amd64, required tools, network, clock (corrected if wrong),
  disk not in use, disk large enough. The disk name must be typed to confirm erasing it.
- The stage3 archive is checked against its SHA512 checksum and Gentoo's release signature.
- Log in `/var/log/gentooinstall.log`, copied into the new system.
- Final checks of kernel, initramfs, GRUB entry, fstab, init, users, passwords and services.
- Time zone, keyboard layout, locale and extra packages are settings instead of hardcoded.
- The UEFI fallback loader (`EFI/BOOT/BOOTX64.EFI`) is installed too.
- New kernels are added to the GRUB menu automatically (`installkernel[grub]`).
- Build jobs are limited to one per 2 GiB of RAM.
- Package names that Gentoo moved are followed automatically.
- Tests (`tests/`) and GitHub Actions: lint and disk tests on every push; nightly package
  resolution for every desktop and init system, and a full installation booted in QEMU.

### Changed
- The four `GentooInstall-*.sh` scripts are now wrappers that start `gentooinstall.sh` with
  their desktop preselected.
- No swap partition by default (swap on zram instead). A swap partition's size is chosen
  (default: RAM size, at most 8 GiB) and the root partition gets the rest of the disk. Before,
  swap took all space after the root partition.
- A failing required step stops the installation with the reason instead of continuing.
  Optional packages never stop it; the ones that failed are listed at the end.
- Passwords are hashed in the live system; only hashes are stored or passed on.
- `sudo` for `wheel` asks for the password (the old scripts could enable `NOPASSWD`).
- Console installs use NetworkManager by default. With the simple DHCP choice, OpenRC uses
  dhcpcd for every interface instead of netifrc with four fixed interface names.
- `VIDEO_CARDS` for AMD is `amdgpu radeonsi radeon` (Mesa's radeonsi driver was missing).
- The repository is downloaded once with `emerge-webrsync` (signature-checked) instead of
  being synced up to four times.

### Fixed
- On systemd the kernel is installed as `/boot/kernel-<version>`, which the checks did not
  recognise, so every systemd installation stopped after the kernel step.
- SDDM moved to `gui-apps/sddm` in the Gentoo repository; the old KDE script's
  `emerge --search` check silently skipped installing it.
- The console keymap was written as `KEYMAP=` in `/etc/conf.d/keymaps`, which OpenRC ignores.
- Partition names for disks whose name ends in a digit other than NVMe/MMC (for example loop
  devices).

## 0.2.0 and earlier

See the git history.
