# Gentoo Installation Scripts

![Gentoo](https://img.shields.io/badge/Gentoo-Linux-54487A?logo=gentoo&logoColor=white)
![Shell](https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnu-bash&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-orange)

A guided Bash installer for Gentoo Linux with KDE Plasma, GNOME, XFCE or a minimal console-only server, on **OpenRC or systemd**.

## 🎯 Project Goal

The main intention of this project is to **simplify the Gentoo installation process**, which is traditionally tedious. With this installer, you can have a fully functional Gentoo system ready with just **a single file to execute**.

> ⚡ **Precompiled packages (default)**: The installer can use Gentoo's official [binary package host](https://wiki.gentoo.org/wiki/Gentoo_Binary_Host_Quickstart). With it (the default), signed, prebuilt packages are installed for nearly everything — Qt/KDE, GNOME, Mesa, LLVM, Rust, Python, etc. — which skips nearly all of the compile time. Packages without a matching binary are still compiled locally with `-march=native`. On CPUs with AVX2 the optimized `x86-64-v3` binaries are used automatically.
>
> ⏳ **Compiling from source**: Turn binary packages off to build everything on your machine, as Gentoo traditionally does. This can take several hours depending on your hardware. In this mode the only precompiled packages used are:
> - **Kernel**: `gentoo-kernel-bin` (precompiled kernel)
> - **Firefox**: `www-client/firefox-bin` (binary version)

> 🧩 **Minimal Desktop Experience**: The desktop environments installed by this installer are intentionally **rustic and minimal**. They don't include all the applications that typically come bundled with a full desktop installation. This is by design — it gives you a **more modular system** and the **freedom to install only what you actually need**, without bloating your system with components you'll never use.
>
> The installer includes a curated selection of tools that I personally find useful for managing technical aspects of the system (terminal, file manager, text editor, partition manager, system monitors, etc.) — yes, Gentoo can be that modular. Consider this a **starting point to build your own tailored system** — add what you need, remove what you don't.

## 🚀 Desktops

Everything is installed by one script, `gentooinstall.sh`; the desktop and the init system are choices in its menu.

| Desktop | Display Manager | Description |
|---------|-----------------|-------------|
| KDE Plasma | SDDM | Full-featured KDE Plasma desktop with Wayland support |
| XFCE | LightDM | Lightweight GTK-based desktop environment |
| GNOME | GDM | Modern GNOME desktop with Wayland support |
| Console Only | - | Minimal server installation without GUI, SSH enabled |

Each can be installed with **OpenRC** or **systemd**.

The old per-desktop scripts (`GentooInstall-KDE.sh`, `GentooInstall-XFCE.sh`, `GentooInstall-GNOME.sh`, `GentooInstall-Console.sh`) still work: they start `gentooinstall.sh` with that desktop preselected, so keep `gentooinstall.sh` next to them.

## 📸 Screenshots

### KDE Plasma
![KDE Plasma Desktop](https://raw.githubusercontent.com/Alexdaz/GentooInstall/main/Assets/SSKDE.png)

### XFCE
![XFCE Desktop](https://raw.githubusercontent.com/Alexdaz/GentooInstall/main/Assets/SSXFCE.png)

### GNOME
![GNOME Desktop](https://raw.githubusercontent.com/Alexdaz/GentooInstall/main/Assets/SSGNOME.png)

## ✨ Features

- **Full-screen interface** - Every setting on one screen with help next to it, arrow-key navigation, searchable lists for time zone, keyboard and locale, and checks as you type. Problems (missing password, disk too small, invalid host name, ...) are listed and block the installation until fixed. Plain bash: nothing to install on the live system.
- **Progress screen** - Shows each step with how long it took, the package being installed (for example "Package 214 of 466"), elapsed time and the end of the log. If something fails, an error screen shows the reason and how to continue. The summary at the end names the slowest steps.
- **Fewer compiles** - The USE flags follow the binary package host's builds, so packages are downloaded instead of compiled wherever Gentoo provides them; the nightly lists the packages that still compile.
- **OpenRC or systemd** - Uses the matching stage3 and profile (for example `desktop/plasma/systemd`) and configures services for the chosen init system
- **Saved settings and unattended installs** - Save the settings to a file and repeat the installation with `--config FILE --unattended`, with no questions asked
- **Resume after a failure** - Each step is recorded on the new system; after fixing a problem, `--resume` continues where the installation stopped instead of starting over
- **Safety checks** - Root, architecture, required tools, network and clock are checked first; the disk must not be in use; you must type the disk name before it is erased
- **Verified downloads** - The stage3 archive is checked against its SHA512 checksum and Gentoo's release signature; the package repository and binary packages are signature-checked by Portage
- **Stops on real errors** - A failing required step stops the installation with the reason and how to resume. Optional extras (terminal, editor, plugins, ...) never stop it; the ones that failed are listed at the end.
- **Full log** - Everything is written to `/var/log/gentooinstall.log` and copied into the new system
- **Final checks** - Kernel, initramfs, GRUB entry, fstab, init, users, passwords and services are checked before the installation is reported as finished
- **UEFI and BIOS support** - Detected automatically; on UEFI GRUB is also installed to the fallback path for firmware that forgets boot entries
- **ext4 and Btrfs filesystems** - Btrfs includes automatic subvolume creation (`@`, `@home`, `@var`, `@tmp`, `@snapshots`) and zstd compression
- **Precompiled packages** - Optional use of Gentoo's signed binary package host (enabled by default), with automatic source-build fallback
- **Precompiled kernel** - Uses `gentoo-kernel-bin`; new kernels are added to the GRUB menu automatically on updates
- **GPU support** - AMD, NVIDIA*, and Intel graphics drivers, detected automatically
  - *⚠️ NVIDIA support has not been tested yet*
- **Swap on zram** - Compressed swap in RAM by default, as on Fedora and Arch: as large as the RAM (at most 8 GiB), zstd compression, nothing on the disk. Set up with `zram-generator` on systemd and `zram-init` on OpenRC. A swap partition (for hibernation) can be chosen instead or in addition; zram is then used first.
- **Memory-aware builds** - One build job per 2 GiB of RAM (at most one per CPU thread), so large builds don't run out of memory
- **Bluetooth** - BlueZ, the desktop's Bluetooth settings (KDE, GNOME or Blueman on XFCE) and Bluetooth audio, on by default when the computer has an adapter.
- **Apps** - A checklist of desktop apps, browsers and developer tools, with Firefox ticked by default. Apps come from Gentoo, Gentoo's KDE overlay, GURU and a few third-party overlays (binary packages wherever they exist); only the ticked packages are taken from the overlays. See [Apps](#-apps).
- **Network setup** - NetworkManager by default, console installs included, so wired and Wi-Fi networks work and `nmtui` is there to change them. The connections saved on the live system (for example the Wi-Fi joined with `nmtui` for the installation, password included) are copied into the new system, readable by root only, so the network works on the first boot. Simple DHCP on wired interfaces (dhcpcd or systemd-networkd), or no network setup, can be chosen instead.
- **User creation** - User in the `wheel` group with `sudo` (password required)

## 📋 Requirements

- An **amd64 (x86_64)** computer and an internet connection
- A Gentoo Live USB/CD (recommended, it has every tool) or any Linux live environment with bash 4.4+ and:
  `parted`, `wipefs`, `mkfs.ext4` / `mkfs.btrfs`, `mkfs.vfat` (UEFI), `mkswap`, `curl`, `tar`, `xz`, `sha512sum`, `openssl`, `lsblk`, `blkid`, `chroot`
  (`gpg` is optional and used to check the stage3 signature)
- A disk of at least 40 GiB for a desktop, or 20 GiB for the console install (plus the swap partition, if you choose one)

## 🛠️ Usage

### 1. Boot into a Live Environment
Boot from a Gentoo Live USB or any Linux live environment and connect to the internet.

### 2. Download the Installer
```bash
# Clone the repository
git clone https://github.com/Alexdaz/GentooInstall.git
cd GentooInstall

# Or download just the installer
wget https://raw.githubusercontent.com/Alexdaz/GentooInstall/main/gentooinstall.sh
```

### 3. Run as Root
```bash
bash gentooinstall.sh
```

### 4. Review the Settings
The settings screen shows every setting with its current value; help for the highlighted one is on the right, and anything still missing is listed under "To do before installing":

```text
     Gentoo installer 0.3.0                                     Gentoo Linux, amd64
    ┌─ Settings ─────────────────────────────────┐┌─ Apps ─────────────────────────┐
    │   Disk            /dev/nvme0n1 (476.9 GiB) ││ Apps to install with the       │
    │   Boot mode       UEFI (detected)          ││ system; only Firefox is ticked │
    │   File system     Btrfs with subvolumes    ││ by default. Apps from GURU     │
    │   Swap            zram (compressed RAM)    ││ (Gentoo's community            │
    │   Desktop         KDE Plasma               ││ repository) and third-party    │
    │   Init system     systemd                  ││ overlays are marked: only the  │
    │   Graphics        amd                      ││ ticked packages are taken from │
    │   Binary packages yes, precompiled         ││ those overlays. An app that    │
    │   Host name       gentoo-box               ││ cannot be installed is listed  │
    │   Network         NetworkManager + 2 saved ││ at the end and does not stop   │
    │   Bluetooth       yes                      ││ the installation.              │
    │   User name       alice                    ││                                │
    │   Root password   set                      ││ Now: Firefox, Ghostty, Kwi     │
    │   User password   set                      ││ (KDE terminal), Claude Code    │
    │   Time zone       Asia/Kolkata             ││                                │
    │   Keyboard        us                       ││                                │
    │   Locale          en_US.UTF-8              ││                                │
    │ ▶ Apps            Firefox, Ghostty +2 more ││                                │
    │   Extra packages  (none)                   ││                                │
    │   Install         ready                    ││ Ready to install.              │
    └────────────────────────────────────────────┘└────────────────────────────────┘
     ↑↓ move   Enter change   i install   s save   ? keys   q quit
```

On the Disk row, the help shows the partitions the disk will get (for example `nvme0n1p1 1 GiB EFI, /boot` and `nvme0n1p2 475 GiB Btrfs, /`).

| Key | Action |
|-----|--------|
| `↑` `↓` (or `j` `k`), `Home` `End` | Move |
| `Enter` | Change the highlighted setting; in lists, choose |
| typing | Search long lists (time zone, keyboard, locale) |
| `Esc` | Cancel a change (or clear the search) |
| `i` | Install: shows the plan, then asks you to type the disk name |
| `s` | Save the settings to a file |
| `?` | List the keys |
| `q` | Quit without changing anything |

On terminals smaller than 80x24, without a terminal, or with `--plain`, the installer asks line by line instead (better with screen readers).

| Setting | Default |
|---------|---------|
| Disk | chosen from a list (size and model shown) |
| Boot mode | detected (`UEFI` or `BIOS`) |
| File system | `ext4` (or Btrfs with subvolumes) |
| Swap | zram: compressed swap in RAM, like Fedora and Arch. Or a swap partition (asks for the size; default RAM size, at most 8 GiB), zram plus a swap partition, or none |
| Desktop | KDE Plasma, GNOME, XFCE or console only |
| Init system | OpenRC or systemd |
| Graphics | detected (`amd`, `intel`, `nvidia`* or `other`) |
| Binary packages | yes |
| Host name, user name, passwords | asked; passwords are stored only as SHA-512 hashes |
| Network | NetworkManager, with the live system's saved connections when it has any; or simple DHCP on wired interfaces, or none |
| Time zone | from the live system, otherwise `UTC` |
| Keyboard, locale | `us`, `en_US.UTF-8` |
| Bluetooth | on when the computer has a Bluetooth adapter |
| Apps | Firefox ticked; see [Apps](#-apps) for the others |
| Extra packages | none (any packages to add, for example `app-editors/vim`) |

Before the disk is erased, the installer shows the full plan and asks you to type the disk name. During the installation the progress screen shows how far it has got:

```text
     Installing KDE Plasma (systemd) on /dev/nvme0n1        step 14 of 20   24m 22s
    ┌─ Steps ──────────────────────┐┌─ Now ────────────────────────────────────────┐
    │ ✔ Partition the disk      1s ││ Installing KDE Plasma                        │
    │ ✔ Create file systems     2s ││                                              │
    │ ✔ Mount                   0s ││ Package 215 of 466                           │
    │ ✔ Stage3 archive         41s ││ ███████████████░░░░░░░░░░░░░░░░░░░ 44%       │
    │ ✔ Prepare the chroot      3s ││ kde-plasma/powerdevil-6.6.4                  │
    │ ✔ System settings         6s │└──────────────────────────────────────────────┘
    │ ✔ Package repository     38s │┌─ Log ────────────────────────────────────────┐
    │ ✔ Portage profile         2s ││ ==> Updating the base system (@world)        │
    │ ✔ fstab                   0s ││ ==> Installing KDE Plasma                    │
    │ ✔ Boot loader            17s ││   -> emerge kde-plasma/plasma-meta gui-apps… │
    │ ✔ Kernel               2m32s ││ >>> Emerging binary (212 of 466) kde-plasma… │
    │ ✔ Boot menu               1s ││ >>> Emerging binary (213 of 466) kde-plasma… │
    │ ✔ Update @world        3m16s ││ >>> Installing (211 of 466) kde-plasma/libk… │
    │ ● KDE Plasma           5m12s ││ >>> Completed (211 of 466) kde-plasma/libks… │
    │ ○ Extra packages             ││ >>> Emerging binary (214 of 466) kde-plasma… │
    │ ○ Apps                       ││ >>> Installing (210 of 466) kde-frameworks/… │
    │ ○ Services                   ││ >>> Completed (210 of 466) kde-frameworks/k… │
    │ ○ User and passwords         ││ >>> Emerging binary (215 of 466) kde-plasma… │
    │ ○ Final checks               ││ >>> Installing (212 of 466) kde-plasma/kscr… │
    └──────────────────────────────┘└──────────────────────────────────────────────┘
    
     Log: /var/log/gentooinstall.log   Ctrl-C stops; --resume continues
```

> ⚠️ **Note**: NVIDIA driver support has not been tested yet. Use at your own risk.

### Options

```
-c, --config FILE   Start from settings saved earlier (menu option "s" or --dry-run)
    --desktop NAME  Preselect the desktop: kde, gnome, xfce or console
    --init NAME     Preselect the init system: openrc or systemd
    --unattended    Install without any questions (erases the disk without asking)
    --dry-run       Go through the settings, show the plan and save them; change nothing
    --resume        Continue an installation that stopped, after fixing the cause
    --plain         Line-by-line questions instead of the full-screen interface
```

### Unattended Installs

Prepare the settings once (`--dry-run` saves them with the password hashes to `/root/gentooinstall.conf`), then install without questions:

```bash
bash gentooinstall.sh --dry-run
bash gentooinstall.sh --config /root/gentooinstall.conf --unattended
```

The settings file is plain `KEY='value'` lines; it is read, never executed:

```bash
DISK='/dev/nvme0n1'
BOOT_MODE='uefi'
FILESYSTEM='btrfs'
SWAP_GB='8'
DESKTOP='kde'
INIT='systemd'
GPU='amd'
BINPKG='yes'
HOSTNAME='gentoo'
USERNAME='alice'
TIMEZONE='Europe/Berlin'
KEYMAP='de'
LOCALE='de_DE.UTF-8'
EXTRA_PACKAGES='app-editors/vim'
ROOT_PASSWORD_HASH='$6$...'   # openssl passwd -6
USER_PASSWORD_HASH='$6$...'
```

### When Something Fails

The installation stops at the failing step and shows the reason (the full log is in `/var/log/gentooinstall.log`). Fix the cause — for example a network problem or a package that needs a USE flag change in `/mnt/gentoo/etc/portage` — then run:

```bash
bash gentooinstall.sh --resume
```

Finished steps are skipped. This also works after restarting the live system: the installer finds the installation on the disk again (it asks for the disk, or takes it from `--config`).

## 📦 Included Packages

### KDE Plasma
- KDE Plasma Desktop
- Konsole (terminal)
- Dolphin (file manager)
- KWrite (text editor)
- Firefox (ticked in Apps by default)
- Partition Manager
- fastfetch
- htop

### XFCE
- XFCE Desktop
- XFCE Terminal
- Thunar (file manager)
- Mousepad (text editor)
- Firefox (ticked in Apps by default)
- GParted
- Various XFCE plugins (pulseaudio, battery, whiskermenu, etc.)
- fastfetch
- htop

### GNOME
- GNOME Desktop (gnome-light)
- GNOME Terminal
- Nautilus (file manager)
- gedit (text editor)
- Firefox (ticked in Apps by default)
- GNOME Disk Utility
- Various GNOME apps (Calendar, Weather, Calculator, etc.)
- fastfetch
- htop

### Console
- Minimal base system
- OpenSSH server (enabled by default)
- sudo
- btop (resource monitor)
- NetworkManager (`nmtui` for Wi-Fi), or with the simple DHCP choice dhcpcd (OpenRC) or systemd-networkd (systemd)
- fastfetch
- htop

All desktops also get sudo and Xorg, and NetworkManager unless another network choice is made.

## 📦 Apps

Tick these in the Apps setting, or list them in a settings file as `APPS='id id ...'`. [`examples/my-apps.conf`](examples/my-apps.conf) has all of them ticked plus Bluetooth: `bash gentooinstall.sh --config examples/my-apps.conf` opens the menu with that list, everything else at its defaults.

| App | `APPS` id | Package | Comes from |
|-----|-----------|---------|------------|
| Firefox (ticked by default) | `firefox` | `www-client/firefox-bin` | Gentoo |
| Google Chrome | `chrome` | `www-client/google-chrome` | Gentoo |
| Brave Origin | `brave-origin` | `www-client/brave-origin-bin` | third-party overlay `Miezhiko` |
| Ladybird | `ladybird` | `www-client/ladybird-bin` | third-party overlay `bentoo` |
| Ghostty | `ghostty` | `gui-terms/ghostty` | Gentoo (compiled) |
| Kwi (KDE's new terminal) | `kwi` | `gui-terms/kwi` | Gentoo's KDE overlay `kde` (compiled) |
| Claude Code | `claude-code` | `dev-util/claude-code` | Gentoo |
| opencode | `opencode` | `dev-util/opencode-bin` | GURU |
| Grok | `grok` | `app-misc/grok-bot-bin` | third-party overlay `bentoo` |
| Obsidian | `obsidian` | `app-office/obsidian` | GURU |
| 1Password | `1password` | `gui-apps/1password` | GURU |
| Telegram | `telegram` | `net-im/telegram-desktop-bin` | Gentoo |
| Discord | `discord` | `net-im/discord` | Gentoo |
| Spotify | `spotify` | `media-sound/spotify` | Gentoo |
| Transmission | `transmission` | `net-p2p/transmission` (Qt on KDE, GTK otherwise) | Gentoo (compiled) |
| OBS Studio | `obs` | `media-video/obs-studio` | Gentoo |
| Windscribe | `windscribe` | `net-vpn/windscribe-bin` (its `windscribe-helper` service is enabled) | third-party overlay `vitaly-zdanevich-overlay` |

Only Claude Code and opencode can go on a console install; the others need a desktop.

How the repositories are handled:
- A repository is added (with `eselect repository`) only when one of its apps is ticked.
- **GURU** is Gentoo's official community repository: less reviewed than Gentoo itself, and its packages here are testing (`~amd64`) versions.
- **Third-party overlays** (`Miezhiko`, `bentoo`, `vitaly-zdanevich-overlay`) are maintained by individuals and not reviewed by Gentoo. They, and Gentoo's KDE overlay (which carries newer KDE than Gentoo's stable one), are masked except for the ticked packages, so they never replace Gentoo's own packages: see `/etc/portage/package.mask/gentooinstall-overlays` and `package.unmask/gentooinstall-overlays` in the new system.
- Testing keywords are accepted only for the ticked apps that need them (`/etc/portage/package.accept_keywords/gentooinstall-apps`).
- An app that cannot be installed does not stop the installation; it is listed at the end. The nightly CI checks that every app still resolves from its repository and that the masked overlays replace nothing else.

## ⚙️ Configuration Details

### Disk Layout

```
UEFI                                       BIOS (MBR)
/dev/sdX1 - EFI, 1 GiB, mounted on /boot   /dev/sdX1 - Swap (only with a swap partition)
/dev/sdX2 - Swap (only with a swap         /dev/sdX2 - Root (rest of the disk)
            partition)
/dev/sdX3 - Root (rest of the disk)
```

Without a swap partition (the default, swap on zram) the root partition takes its number. NVMe and MMC disks use `p1`, `p2`, ... (`/dev/nvme0n1p1`).

#### Btrfs Subvolumes
```
@           -> /
@home       -> /home
@var        -> /var
@tmp        -> /tmp
@snapshots  -> /.snapshots
```

### Profiles

| Desktop | OpenRC | systemd |
|---------|--------|---------|
| KDE | `desktop/plasma` | `desktop/plasma/systemd` |
| GNOME | `desktop/gnome` (`desktop` when compiling) | `desktop/gnome/systemd` (`desktop/systemd` when compiling) |
| XFCE | `desktop` | `desktop/systemd` |
| Console | base (`23.0`) | `23.0/systemd` |

### USE Flags by Environment

With **precompiled packages**, Portage only uses a binary when its USE flags match the local configuration, so the installer keeps the profile defaults instead of the custom flags below:

| Environment | USE flags in `make.conf` |
|-------------|--------------------------|
| KDE | *(profile defaults)* |
| XFCE | `-qt6` |
| GNOME | `-qt6` |
| Console | `-dbus -X -wayland -gtk -qt -pulseaudio -alsa -gdk -opengl` (plus `-systemd` on OpenRC) |

The binary host builds systemd packages only for desktops, so console installs on systemd also set `sys-apps/dbus X`, `net-misc/modemmanager policykit`, `net-misc/networkmanager policykit` and `net-libs/nghttp2 xml`, which match those builds. KDE keeps KWallet as the binary packages have it (when compiling, KIO and KWallet are built without it, as before). `VIDEO_CARDS` and `INPUT_DEVICES` are also left at the profile defaults (which cover AMD, Intel and Nouveau), and the `~amd64` (testing) keywords for KDE/GNOME/XFCE are skipped because the binary host only provides stable packages.

When **compiling from source**, these flags are used, plus `elogind -systemd` (OpenRC) or `systemd -elogind` (systemd):

| Environment | Key USE Flags |
|-------------|---------------|
| KDE | `X wayland kde plasma sddm pipewire pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan qt6 qt5` |
| XFCE | `X xfce gtk gtk3 pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan -kde -plasma -qt5 -qt6 -sddm` |
| GNOME | `X wayland gnome gtk gtk3 introspection pulseaudio udev dbus policykit bluetooth networkmanager opengl vulkan -kde -plasma -qt5 -qt6 -xfce -sysprof` |
| Console | `-dbus -X -wayland -gtk -qt -pulseaudio -alsa -gdk -opengl` |

`VIDEO_CARDS` is set from the graphics choice (`amdgpu radeonsi radeon`, `intel` or `nvidia`), and `CPU_FLAGS_X86` from the processor (as `cpuid2cpuflags` would).

## 🔧 Post-Installation

When the installation finishes, the installer shows anything worth a look (for example optional packages that could not be installed) and offers to unmount the new system. Then remove the installation medium and reboot:

```bash
reboot
```

**First boot**: The system boots into your chosen display manager (or the console for the server install). The installation log is in `/var/log/gentooinstall.log`, and the settings used (without passwords) in `/var/lib/gentooinstall/install.conf`.

## ⚠️ Troubleshooting

### Installation Stopped
- Read the error and the end of `/var/log/gentooinstall.log`
- Fix the cause, then run `bash gentooinstall.sh --resume`

### Boot Issues
- Verify kernel exists: `ls /mnt/gentoo/boot/vmlinuz-* /mnt/gentoo/boot/kernel-*` (on systemd the kernel is named `kernel-<version>`)
- Verify initramfs exists: `ls /mnt/gentoo/boot/initramfs*`
- Check GRUB config: `cat /mnt/gentoo/boot/grub/grub.cfg`
- Verify fstab: `cat /mnt/gentoo/etc/fstab`
- UEFI: make sure the firmware boots the disk in UEFI mode (the boot mode shown in the menu)

### Display Manager Not Starting
- OpenRC: `rc-update show default | grep display-manager` and `cat /etc/conf.d/display-manager`
- systemd: `systemctl status display-manager` and `journalctl -b -u sddm` (or `gdm`, `lightdm`)
- Check `/var/log/Xorg.0.log`

### Network Issues
- Check the interface name: `ip link show`
- NetworkManager: `nmcli device` shows the state, `nmtui` joins a Wi-Fi network or changes a connection; copied connections are in `/etc/NetworkManager/system-connections`
- Simple DHCP on OpenRC: `rc-service dhcpcd status`
- Simple DHCP on systemd: `networkctl status` and `cat /etc/systemd/network/20-wired.network`

## ⭕ Disclaimer

- **This installer is not perfect.** It may contain redundancies, especially for KDE where some packages might overlap.
- **Many configurations reflect personal preferences.** USE flags and package selection are based on what works for the author — not universal standards.
- **This is not the definitive way to install Gentoo.** The official [Gentoo Handbook](https://wiki.gentoo.org/wiki/Handbook:AMD64) remains the authoritative guide. This installer is simply a convenience tool.
- **Use at your own risk.** Always review the installer before running it and ensure you have backups of any important data.

## 🤝 Contributing

Contributions are welcome! Feel free to:
- Open issues for bugs (the form asks for the log and your settings)
- Submit pull requests with improvements
- Share your experience and suggestions

See [CONTRIBUTING.md](CONTRIBUTING.md) for how the installer is organised, and [tests/README.md](tests/README.md) for the tests. GitHub Actions runs shellcheck and the disk tests on every push, and every night checks that all package sets still resolve and that a full installation boots in QEMU. Changes are listed in [CHANGELOG.md](CHANGELOG.md).
