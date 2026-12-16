# Changelog

## Unreleased (0.3.0)

### Added
- The progress screen shows how long each step took; the summary at the end names the
  slowest steps. The nightly lists the packages that are compiled instead of downloaded.
- The settings screen shows the partitions the chosen disk will get, lists long app choices
  as "Firefox, Ghostty +2 more", and `?` shows the keys.
- `CPU_FLAGS_X86` from the processor when compiling, and for the apps (Claude Code's package
  requires AVX2; the settings screen says so on a processor without it).
- An Apps setting: a checklist of 17 apps (browsers, terminals, developer tools, chat, media,
  1Password, Windscribe) with Firefox ticked by default (`APPS` in settings files). Apps come
  from Gentoo, Gentoo's KDE overlay (Kwi), GURU and third-party overlays, as binary packages
  where they exist. Repositories are added only when needed; the KDE and third-party overlays
  are masked except for the ticked packages, so they never replace Gentoo's own; testing
  keywords are accepted only where an app needs them. Apps that fail are listed at the end.
  `examples/my-apps.conf` ticks all of them. The nightly checks every app resolves from its
  repository and that the masked overlays replace nothing.
- A Bluetooth setting (on when the computer has an adapter): BlueZ, the desktop's Bluetooth
  settings (bluedevil, gnome-bluetooth or Blueman) and the bluetooth service.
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
- The full-screen interface no longer flickers or lags: frames are drawn over the previous one
  instead of clearing the screen on every key (and every second on the progress screen), as
  one synchronized update where the terminal supports it, and keys typed while drawing are
  handled before the next frame. Holding an arrow key for 40 rows writes 4 KiB instead of
  178 KiB and settles in 0.1 s instead of 0.6 s (4.8 s under emulation). The settings screen
  works out its values only after a setting changes: moving the cursor redraws in about a
  millisecond instead of 30 ms.
- KDE with binary packages keeps KWallet, as Gentoo's binary packages are built: turning it
  off made KIO compile. Compiling from source still turns it off.
- systemd console installs set the USE flags of the binary host's systemd builds for dbus,
  ModemManager, NetworkManager and nghttp2, which were compiled before.
- Firefox is an app in the Apps setting (ticked by default) rather than always installed.
- GNOME's Bluetooth menu is no longer turned off (the old scripts set `gnome-shell -bluetooth`,
  which also forced gnome-shell to be compiled).
- Save settings and Quit are the `s` and `q` keys rather than rows on the settings screen, so
  every setting fits on an 80x24 screen; the plan screen says when there is more to scroll.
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
- Programs left running in the new system (gpg-agent, started by getuto) kept it busy, so it
  could only be detached lazily; they are now stopped before unmounting. The nightly booted
  its Btrfs test image before the last changes were written, which looked like a systemd
  boot without NetworkManager, SSH or swap.
- On systemd the kernel is installed as `/boot/kernel-<version>`, which the checks did not
  recognise, so every systemd installation stopped after the kernel step.
- SDDM moved to `gui-apps/sddm` in the Gentoo repository; the old KDE script's
  `emerge --search` check silently skipped installing it.
- The console keymap was written as `KEYMAP=` in `/etc/conf.d/keymaps`, which OpenRC ignores.
- Partition names for disks whose name ends in a digit other than NVMe/MMC (for example loop
  devices).

## 0.2.0 and earlier

See the git history.
