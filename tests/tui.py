#!/usr/bin/env python3
"""Drives gentooinstall.sh's full-screen interface in a pseudo-terminal.

Run through tests/tui.sh, which prepares a loop disk and passes its name in
GI_DISK and its position in the disk list in GI_DISK_INDEX. Only the Python
standard library is used. The terminal output is interpreted into a screen
grid, so the checks look at what a user would see.
"""
import codecs
import fcntl
import os
import pty
import re
import struct
import sys
import termios
import threading
import time

INSTALLER = os.environ["GI_INSTALLER"]
DISK = os.environ["GI_DISK"]
DISK_INDEX = int(os.environ["GI_DISK_INDEX"])
SAVED = os.environ.get("GI_SAVED", "/root/gentooinstall.conf")

UP, DOWN, HOME, ENTER, ESC, CTRL_U = "\x1b[A", "\x1b[B", "\x1b[H", "\r", "\x1b", "\x15"
CSI = re.compile(r"\x1b\[([?0-9;]*)([A-Za-z])")
RESULTS = {"pass": 0, "fail": 0}


def check(name, ok, screen=None):
    if ok:
        RESULTS["pass"] += 1
        print(f"PASS {name}", flush=True)
    else:
        RESULTS["fail"] += 1
        print(f"FAIL {name}", flush=True)
        if screen is not None:
            print("---- screen ----\n" + screen + "\n----------------", flush=True)


class Session:
    """A program running in a pseudo-terminal of ROWS x COLS."""

    def __init__(self, argv, rows=24, cols=80):
        self.rows, self.cols = rows, cols
        self.grid = [[" "] * cols for _ in range(rows)]
        self.r = self.c = 0
        self.raw = ""
        self.pending = ""
        self.lock = threading.Lock()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            env = dict(os.environ, TERM="xterm-256color", LANG="C.UTF-8", LC_ALL="C.UTF-8")
            os.execvpe(argv[0], argv, env)
        self.status = None
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        decoder = codecs.getincrementaldecoder("utf-8")("replace")
        while True:
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            text = decoder.decode(data)
            with self.lock:
                self.raw += text
                self._feed(text)

    def _feed(self, data):
        data = self.pending + data
        self.pending = ""
        i = 0
        while i < len(data):
            ch = data[i]
            if ch == "\x1b":
                m = CSI.match(data, i)
                if m:
                    params, cmd = m.group(1), m.group(2)
                    if cmd == "H":
                        parts = params.split(";") if params else []
                        self.r = int(parts[0]) - 1 if parts and parts[0] else 0
                        self.c = int(parts[1]) - 1 if len(parts) > 1 and parts[1] else 0
                    elif cmd == "J" and params == "2":
                        self.grid = [[" "] * self.cols for _ in range(self.rows)]
                    elif cmd == "K" and params in ("", "0") and 0 <= self.r < self.rows:
                        for col in range(max(self.c, 0), self.cols):
                            self.grid[self.r][col] = " "
                    i = m.end()
                elif re.fullmatch(r"\x1b(\[[?0-9;]*)?", data[i:]):
                    self.pending = data[i:]  # the rest arrives with the next read
                    break
                else:
                    i += 1
                continue
            if ch == "\r":
                self.c = 0
            elif ch == "\n":
                self.r = min(self.r + 1, self.rows - 1)
            elif ch >= " ":
                if 0 <= self.r < self.rows and 0 <= self.c < self.cols:
                    self.grid[self.r][self.c] = ch
                self.c += 1
            i += 1

    def screen(self):
        with self.lock:
            return "\n".join("".join(row).rstrip() for row in self.grid)

    def send(self, keys, pause=0.3):
        os.write(self.fd, keys.encode())
        time.sleep(pause)

    def type(self, text):
        for ch in text:
            self.send(ch, 0.05)
        time.sleep(0.2)

    def wait_for(self, text, timeout=15, raw=False):
        end = time.time() + timeout
        while time.time() < end:
            haystack = self.raw if raw else self.screen()
            if text in haystack:
                return True
            if self.exited():
                haystack = self.raw if raw else self.screen()
                return text in haystack
            time.sleep(0.1)
        return False

    def wait_re(self, pattern, timeout=15):
        """Like wait_for, with a regular expression (settings rows are padded)."""
        end = time.time() + timeout
        while time.time() < end:
            if re.search(pattern, self.screen()):
                return True
            if self.exited():
                return bool(re.search(pattern, self.screen()))
            time.sleep(0.1)
        return False

    def exited(self):
        if self.status is None:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.status = os.waitstatus_to_exitcode(status)
        return self.status is not None

    def wait_exit(self, timeout=15):
        end = time.time() + timeout
        while time.time() < end:
            if self.exited():
                time.sleep(0.3)  # let the reader catch the last output
                return self.status
            time.sleep(0.1)
        os.kill(self.pid, 9)
        return None


def saved_settings():
    values = {}
    with open(SAVED) as f:
        for line in f:
            m = re.match(r"([A-Z_]+)='(.*)'$", line.strip())
            if m:
                values[m.group(1)] = m.group(2)
    return values


def guided_dry_run():
    s = Session(["bash", INSTALLER, "--dry-run"])
    check("main screen appears", s.wait_for("Settings") and s.wait_for("Gentoo installer"), s.screen())
    check("missing disk is listed as a to-do", s.wait_for("Choose the disk"), s.screen())
    check("box drawing and markers are Unicode", "┌" in s.screen() and "▶" in s.screen(), s.screen())

    s.send(ENTER)  # Disk
    check("disk picker lists the test disk", s.wait_for(DISK), s.screen())
    for _ in range(DISK_INDEX - 1):
        s.send(DOWN, 0.15)
    s.send(ENTER)
    check("disk chosen", s.wait_re(r"Disk\s+" + re.escape(DISK)), s.screen())
    check("the partitions to be created are shown",
          s.wait_for("New partitions:") and s.wait_re(re.escape(os.path.basename(DISK)) + r"p[12]\s+\d+ GiB\s+ext4, /"),
          s.screen())
    s.send("?")
    check("? lists the keys", s.wait_for("Home and End"), s.screen())
    s.send(ENTER)
    check("the keys dialog closes", s.wait_for("New partitions:") and "Home and End" not in s.screen(), s.screen())
    check("swap on zram by default", s.wait_re(r"Swap\s+zram \(compressed RAM\)"), s.screen())

    for _ in range(3):
        s.send(DOWN, 0.15)
    s.send(ENTER)  # Swap: zram plus a 4 GiB partition
    check("swap picker opens", s.wait_for("zram, plus a swap partition"), s.screen())
    s.send(DOWN, 0.15)
    s.send(DOWN, 0.15)
    s.send(ENTER)
    check("swap partition size is asked", s.wait_for("Size of the swap partition in GiB"), s.screen())
    s.send(CTRL_U)
    s.type("4")
    s.send(ENTER)
    check("zram + swap partition chosen", s.wait_re(r"Swap\s+zram \+ 4 GiB partition"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # Desktop
    check("desktop picker opens", s.wait_for("KDE Plasma (SDDM)"), s.screen())
    s.send(DOWN)
    s.send(ENTER)
    check("GNOME chosen", s.wait_re(r"Desktop\s+GNOME"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # Init system
    s.send(DOWN)
    s.send(ENTER)
    check("systemd chosen", s.wait_re(r"Init system\s+systemd"), s.screen())

    for _ in range(3):
        s.send(DOWN, 0.15)
    s.send(ENTER)  # Host name
    s.send(CTRL_U)
    s.type("bad host!")
    s.send(ENTER)
    check("invalid host name is refused in place", s.wait_for("Host name may only use letters"), s.screen())
    s.send(CTRL_U)
    s.type("gitest")
    s.send(ENTER)
    check("host name set", s.wait_re(r"Host name\s+gitest"), s.screen())

    check("live connections are copied by default", s.wait_re(r"Network\s+NetworkManager \+ 2 saved"), s.screen())
    s.send(DOWN)
    s.send(ENTER)  # Network
    check("network picker offers the live connections",
          s.wait_for("NetworkManager + saved connections: HomeWiFi, Office"), s.screen())
    s.send(DOWN, 0.15)
    s.send(DOWN, 0.15)
    s.send(ENTER)
    check("simple DHCP chosen", s.wait_re(r"Network\s+DHCP, wired only"), s.screen())
    s.send(ENTER)
    s.send(HOME)
    s.send(ENTER)
    check("NetworkManager with the live connections chosen again", s.wait_re(r"Network\s+NetworkManager \+ 2 saved"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # Bluetooth (the test machine has no adapter, so it starts off)
    check("bluetooth picker opens", s.wait_for("Yes, set up Bluetooth"), s.screen())
    s.send(HOME)
    s.send(ENTER)
    check("bluetooth turned on", s.wait_re(r"Bluetooth\s+yes"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # User name
    s.type("alice")
    s.send(ENTER)
    check("user name set", s.wait_re(r"User name\s+alice"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # Root password
    s.type("pw1")
    check("password is masked", s.wait_for("•••_") and "pw1" not in s.screen(), s.screen())
    s.send(ENTER)
    s.type("pw1")
    s.send(ENTER)
    check("root password set", s.wait_re(r"Root password\s+set"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # User password, with a mismatch first
    s.type("pw2")
    s.send(ENTER)
    s.type("other")
    s.send(ENTER)
    check("mismatched passwords are refused", s.wait_for("did not match"), s.screen())
    s.type("pw2")
    s.send(ENTER)
    s.type("pw2")
    s.send(ENTER)
    check("user password set", s.wait_re(r"User password\s+set"), s.screen())

    s.send(DOWN)
    s.send(ENTER)  # Time zone: search
    check("time zone list is searchable", s.wait_for("Search:"), s.screen())
    s.type("berlin")
    check("search finds Europe/Berlin", s.wait_for("Europe/Berlin"), s.screen())
    s.send(ENTER)
    check("time zone set", s.wait_re(r"Time zone\s+Europe/Berlin"), s.screen())

    s.send(ENTER)  # Time zone again: Esc keeps the old value
    s.type("zzzz")
    check("search without a match says so", s.wait_for("No match for 'zzzz'"), s.screen())
    s.send(ESC, 0.4)
    s.send(ESC, 0.4)
    check("Esc clears the search, then cancels and keeps the value", s.wait_re(r"Time zone\s+Europe/Berlin"), s.screen())

    for _ in range(3):
        s.send(DOWN, 0.15)
    s.send(ENTER)  # Apps: Firefox is ticked, tick Ghostty through the search
    check("apps checklist opens with Firefox ticked", s.wait_for("[x] Firefox"), s.screen())
    check("apps from overlays are marked", s.wait_for("third-party overlay Miezhiko"), s.screen())
    s.type("ghost")
    s.send(" ")
    check("space ticks an app", s.wait_for("[x] Ghostty"), s.screen())
    s.send(CTRL_U)
    s.type("kwi")
    s.send(" ")
    check("a second app ticked", s.wait_for("[x] Kwi"), s.screen())
    s.send(CTRL_U)
    s.send(ENTER)
    check("apps chosen, the row says how many more", s.wait_re(r"Apps\s+Firefox, Ghostty \+1 more"), s.screen())

    check("ready to install once everything is set", s.wait_for("Ready to install"), s.screen())
    s.send("i")
    check("plan screen appears", s.wait_for("Installation plan"), s.screen())
    screen = s.screen()
    check("plan shows the choices", "GNOME" in screen and "desktop/gnome/systemd" in screen, screen)
    check("plan says it is a dry run", "Dry run:" in screen, screen)
    check("plan says there is more below", "(more below)" in screen, screen)
    for _ in range(8):
        s.send(DOWN, 0.15)
    check("plan scrolls to the rest", s.wait_for("Europe/Berlin") and s.wait_for("Firefox, Ghostty"), s.screen())
    s.send(ENTER)
    rc = s.wait_exit()
    check("dry run exits 0", rc == 0, s.raw[-2000:])
    check("terminal restored (alternate screen left, cursor shown)", "\x1b[?1049l" in s.raw and "\x1b[?25h" in s.raw)
    check("summary printed after the interface closes", "Dry run: nothing was changed" in s.raw)

    v = saved_settings()
    check("saved: disk", v.get("DISK") == DISK, str(v))
    check("saved: desktop and init", v.get("DESKTOP") == "gnome" and v.get("INIT") == "systemd", str(v))
    check("saved: host, user, time zone, keyboard",
          (v.get("HOSTNAME"), v.get("USERNAME"), v.get("TIMEZONE"), v.get("KEYMAP")) == ("gitest", "alice", "Europe/Berlin", "us"), str(v))
    check("saved: swap", (v.get("SWAP"), v.get("SWAP_GB")) == ("zram+partition", "4"), str(v))
    check("saved: network", (v.get("NETWORK"), v.get("NET_COPY")) == ("networkmanager", "yes"), str(v))
    check("saved: bluetooth and apps", (v.get("BLUETOOTH"), v.get("APPS")) == ("yes", "firefox ghostty kwi"), str(v))
    check("saved: password hashes, not passwords",
          v.get("ROOT_PASSWORD_HASH", "").startswith("$6$") and v.get("USER_PASSWORD_HASH", "").startswith("$6$")
          and "pw1" not in open(SAVED).read(), str(v))


def not_ready_and_quit():
    s = Session(["bash", INSTALLER, "--dry-run"])
    s.wait_for("Settings")
    s.send("i")
    check("install is refused while settings are missing", s.wait_for("Not ready yet") and s.wait_for("Choose the disk"), s.screen())
    s.send(ENTER)
    s.send("q")
    check("quit asks first", s.wait_for("Leave the installer?"), s.screen())
    s.send("q")
    rc = s.wait_exit()
    check("quit exits 0 and says nothing changed", rc == 0 and "Nothing was changed" in s.raw, s.raw[-1000:])


def plain_fallbacks():
    s = Session(["bash", INSTALLER, "--dry-run"], rows=20, cols=70)
    check("terminal smaller than 80x24 uses plain prompts", s.wait_for("Number to change", raw=True), s.raw[-1500:])
    s.send("q\r")
    check("plain quit exits 0", s.wait_exit() == 0)
    s = Session(["bash", INSTALLER, "--dry-run", "--plain"])
    check("--plain uses plain prompts", s.wait_for("Number to change", raw=True), s.raw[-1500:])
    s.send("q\r")
    s.wait_exit()


def erase_guard():
    """A real (not dry) run: typing the wrong disk name must not start anything."""
    s = Session(["bash", INSTALLER, "--config", os.environ["GI_CONFIG"]])
    if not s.wait_for("Settings", timeout=60):
        check("real run reaches the settings screen", False, s.raw[-2000:])
        return
    s.send("i")
    check("real run asks for the disk name", s.wait_for(f"Type {DISK} and press Enter to start"), s.screen())
    s.type("/dev/wrong")
    s.send(ENTER)
    check("wrong disk name is refused", s.wait_for(f"That is not {DISK}"), s.screen())
    s.send(ESC, 0.5)
    check("Esc goes back to the settings", s.wait_for("Settings"), s.screen())
    s.send("q")
    s.send("q")
    check("leaving changes nothing", s.wait_exit() == 0 and "Nothing was changed" in s.raw, s.raw[-1000:])


def progress_and_error_screens():
    log = "/tmp/gentooinstall-tui-test.log"
    with open(log, "w") as f:
        for key in ["partition", "filesystems", "mount", "stage3", "chroot", "settings", "sync",
                    "portage", "fstab", "bootloader", "kernel"]:
            f.write(f"@@{key}\n")
        f.write(">>> Emerging (3 of 9) sys-kernel/gentoo-kernel-bin-6.18.67::gentoo\n")
        f.write("A line from emerge\n")
    script = f"""
source {INSTALLER}
set_defaults
CFG[DISK]={DISK} CFG[DESKTOP]=kde CFG[INIT]=systemd
load_desktop_spec
LOG_FILE={log}
# turn the @@key placeholders into this installer's step headings
while IFS= read -r line; do
  if [[ $line == @@* ]]; then printf '==> %s\\n' "$(step_title "${{line#@@}}")"; else printf '%s\\n' "$line"; fi
done <"$LOG_FILE" >"$LOG_FILE.new"
mv "$LOG_FILE.new" "$LOG_FILE"
UI=tui RESUMABLE=1
tui_start
progress_start
sleep 4
echo "ERROR: Could not install: sys-kernel/gentoo-kernel-bin" >>"$LOG_FILE"
sleep 2
die "Test failure"
"""
    s = Session(["bash", "-c", script])
    check("progress screen shows the package count", s.wait_for("Package 3 of 9"), s.screen())
    screen = s.screen()
    check("progress screen marks finished and current steps",
          "✔ Boot loader" in screen and "● Kernel" in screen and "○ Boot menu" in screen, screen)
    check("progress screen shows the package and the log",
          "sys-kernel/gentoo-kernel-bin-6.18.67" in screen and "A line from emerge" in screen, screen)
    check("progress header counts steps", "step 11 of 20" in screen, screen)
    check("error screen appears when the installation stops", s.wait_for("The installation stopped", timeout=20), s.screen())
    screen = s.screen()
    check("error screen shows the reason and how to resume",
          "Could not install: sys-kernel/gentoo-kernel-bin" in screen and "--resume" in screen, screen)
    s.send(" ")
    rc = s.wait_exit()
    check("stopping exits non-zero", rc not in (0, None))
    check("reason and resume hint stay on the terminal",
          "Fix the problem shown above" in s.raw.split("\x1b[?1049l")[-1], s.raw[-1500:])


def main():
    for test in (guided_dry_run, not_ready_and_quit, plain_fallbacks, erase_guard, progress_and_error_screens):
        print(f"== {test.__name__}", flush=True)
        try:
            test()
        except Exception as e:  # keep going so every failure is reported
            check(f"{test.__name__} ran without exceptions ({e!r})", False)
    print(f"\n{RESULTS['pass']} passed, {RESULTS['fail']} failed")
    sys.exit(1 if RESULTS["fail"] else 0)


if __name__ == "__main__":
    main()
