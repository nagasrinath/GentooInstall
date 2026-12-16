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
  writes it with `tb_flush`; keys come from `tui_key`. Dialogs are `tui_select`, `tui_input`,
  `tui_password` and `tui_dialog`; `tui_edit` maps each setting to one. Rules for typed-in
  settings live in `field_problem`, shared by both interfaces. The progress screen follows the
  log's `==> ` headings, which come from `step_title`, so a new step needs an entry in
  `PROGRESS_KEYS`, `step_title` and `step_label`. Everything must fit 80x24.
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

and, if you changed package lists, profiles or USE flags:

```bash
tests/docker.sh packages openrc kde:yes gnome:yes xfce:yes console:yes
tests/docker.sh packages systemd kde:yes gnome:yes xfce:yes console:yes
```

A real installation in a virtual machine is the best test for anything that runs inside the
new system. `--dry-run` shows the plan without changing anything.
