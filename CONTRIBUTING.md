# Contributing

Thanks for helping! Bug reports, fixes and improvements are all welcome.

## Reporting a problem

Open an issue with the bug report form. The most useful things to include are:

- the end of `/var/log/gentooinstall.log` (on the live system, or in the new system after it
  finished),
- your settings: `/root/gentooinstall.conf` if you saved them, or
  `/mnt/gentoo/var/lib/gentooinstall/install.conf`. **Delete the `*_PASSWORD_HASH` lines first.**

## Making changes

The installer is one file on purpose, so it can be downloaded and run on its own. A few notes:

- **What gets installed** for each desktop is in `load_desktop_spec`, `make_use` and
  `write_package_files`. Required packages stop the installation when they fail; optional ones
  are reported at the end.
- **Steps inside the new system** are run through `step`, which records them so `--resume` can
  skip finished ones. A new step must be safe to run again if it was interrupted.
- **Settings** are listed in `CONFIG_KEYS`, validated in `config_problems` and shown in the
  menu by `menu_label`, `menu_value` and `menu_edit`.
- Settings files are parsed by `read_kv` and must never be sourced.
- **The full-screen interface** (section "Full-screen interface") draws everything into `$TB` and
  writes it with `tb_flush`; keys come from `tui_key`. Frames are drawn over the previous one
  without clearing the screen (clearing on every key flickers), so a screen must paint every
  cell: boxes fill their insides, and text outside a box ends with `\e[K`. A new kind of screen
  passes its own name to `tb_reset`, which clears once when it first appears. `tb_flush` skips
  drawing while keys are waiting; a screen that reads no keys uses `tb_flush force`. Dialogs are `tui_select`, `tui_input`,
  `tui_password` and `tui_dialog`; `tui_edit` maps each setting to one. The settings screen
  draws from `tui_cache`, which works its values out again only after a key that can change a
  setting (cursor keys just redraw), so a value that changes on its own needs
  `TUI_CACHE_OK=0`. Rules for typed-in
  settings live in `field_problem`, shared by both interfaces. The progress screen follows the
  log's `==> ` headings, which come from `step_title`, so a new step needs an entry in
  `PROGRESS_KEYS`, `step_title` and `step_label`. Everything must fit 80x24.
- **Apps** are rows in `APP_CATALOGUE`: id, name, package, repository, whether it needs a
  desktop, packages to accept in testing, packages to unmask in a masked overlay, and a
  service to enable. Prefer Gentoo, then GURU, then a third-party overlay listed in Gentoo's
  `repositories.xml`; add a new masked overlay to `MASKED_REPOS`. Check it with
  `tests/docker.sh packages systemd kde:yes:apps`.
- The plain prompts (`run_menu`) stay for `--plain`, small terminals and screen readers; keep
  both interfaces working.

### Style

- `shellcheck -x -P SCRIPTDIR -S warning` must pass.
- Format with `shfmt -i 2 -ci`, version 3.15.0 (versions disagree on details; `tests/docker.sh lint`
  and CI use that one).
- Under `set -e`, write `if cond; then ...; fi` rather than `cond && action`: a false
  condition as the last command of a function or loop makes it fail.

### Testing

See [tests/README.md](tests/README.md). Before opening a pull request, run at least:

```bash
tests/docker.sh all        # or, on Linux as root: tests/cli.sh && tests/disk.sh && tests/tui.sh
```

and, if you changed package lists, profiles or USE flags (with binary packages it also lists
the packages that would be compiled: each costs minutes, and a USE flag that differs from the
binary host's builds is usually why):

```bash
tests/docker.sh packages openrc kde:yes gnome:yes xfce:yes console:yes
tests/docker.sh packages systemd kde:yes gnome:yes xfce:yes console:yes
```

A real installation in a virtual machine is the best test for anything that runs inside the
new system. `--dry-run` shows the plan without changing anything.
