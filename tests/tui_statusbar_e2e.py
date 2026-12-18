#!/usr/bin/env python3
"""End-to-end test of the TUI status bar's mouse affordances + keyboard copy.

Drives a REAL `teru` TUI client over a controlling-terminal PTY (the sshd
model) and asserts the things unit tests can't reach — that a click on the
rendered bar lands on the element the user sees:

  - left-click a workspace indicator switches to that workspace
  - right-click one opens the inline rename prompt; Enter commits, and the
    new label replaces the digit in the bar (and survives a workspace switch,
    i.e. it lives on the daemon, not in the client)
  - left-click the layout name cycles the layout
  - prefix+R renames the active workspace from the keyboard; Esc cancels
  - `CSI 27;6;67~` (what teruwm sends for Ctrl+Shift+C over a nested teru)
    copies the live mouse selection out as OSC 52

Run:  python3 tests/tui_statusbar_e2e.py [session-name]
Exit: 0 = all assertions pass.
"""
import os, sys, time, threading, fcntl, termios, struct, signal

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TERU = os.path.join(REPO, "zig-out", "bin", "teru")
SESS = sys.argv[1] if len(sys.argv) > 1 else "e2e_bar"
RUNTIME = os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
SOCK = os.path.join(RUNTIME, f"teru-session-{SESS}.sock")
TSESS = f"/tmp/teru_{SESS}.tsess"
ROWS, COLS = 24, 100

def log(m): print(f"  {m}", flush=True)

def scan(pat):
    out = []
    for d in os.listdir("/proc"):
        if not d.isdigit(): continue
        try: cl = open(f"/proc/{d}/cmdline","rb").read().replace(b"\0",b" ").decode("utf-8","replace")
        except OSError: continue
        if pat in cl: out.append(int(d))
    return out

def cleanup():
    for p in scan(f"--daemon {SESS}"):
        try: os.kill(p, signal.SIGKILL)
        except ProcessLookupError: pass
    for p in (SOCK, TSESS):
        try: os.unlink(p)
        except OSError: pass

class Screen:
    """Minimal ANSI screen reconstruction: CUP, ED(2J), EL(K), text runs."""
    def __init__(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.buf = [[" "]*cols for _ in range(rows)]
        self.r = self.c = 0
    def feed(self, s):
        i, n = 0, len(s)
        while i < n:
            ch = s[i]
            if ch == "\x1b" and i+1 < n and s[i+1] == "[":
                j = i+2
                while j < n and not (0x40 <= ord(s[j]) <= 0x7e): j += 1
                if j >= n: break
                final = s[j]; params = s[i+2:j]
                if final == "H":
                    parts = params.split(";")
                    self.r = (int(parts[0])-1) if parts and parts[0] else 0
                    self.c = (int(parts[1])-1) if len(parts)>1 and parts[1] else 0
                    self.r = max(0,min(self.rows-1,self.r)); self.c = max(0,min(self.cols-1,self.c))
                elif final == "J" and params in ("2",""):
                    self.buf = [[" "]*self.cols for _ in range(self.rows)]
                elif final == "K":
                    for cc in range(self.c, self.cols): self.buf[self.r][cc] = " "
                i = j+1; continue
            if ch == "\r": self.c = 0; i += 1; continue
            if ch == "\n": self.r = min(self.rows-1, self.r+1); i += 1; continue
            if ch == "\x1b": i += 1; continue
            if ord(ch) < 32: i += 1; continue
            if self.c < self.cols:
                self.buf[self.r][self.c] = ch
                self.c += 1
            i += 1
    def row_text(self, r): return "".join(self.buf[r]).rstrip()

def spawn(args):
    master, slave = os.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
    pid = os.fork()
    if pid == 0:
        os.setsid()
        try: fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        except OSError: pass
        os.dup2(slave,0); os.dup2(slave,1); os.dup2(slave,2)
        if slave>2: os.close(slave)
        os.close(master)
        env = dict(os.environ); env.pop("DISPLAY",None); env.pop("WAYLAND_DISPLAY",None)
        env["TERM"]="xterm-256color"
        env.pop("TERM_PROGRAM",None); env.pop("TERU_NESTED",None)
        try: os.execvpe(TERU,[TERU]+args,env)
        except Exception as e:
            os.write(2,f"exec failed: {e}\n".encode()); os._exit(127)
    os.close(slave)
    return pid, master

def drain(fd, sink):
    try:
        while True:
            b = os.read(fd,65536)
            if not b: break
            sink.append(b)
    except OSError: pass

def main():
    if not os.path.exists(TERU): sys.exit(f"FAIL: {TERU} not built")
    cleanup()
    # Two occupied workspaces, so the bar draws two indicators to click.
    t = ["[session]", f"name={SESS}", ""]
    for w in (1, 2):
        t += [f"[workspace.{w}]", f"name=w{w}", "layout=monocle", "",
              f"[workspace.{w}.pane.1]", f"role=p{w}", "cmd=/bin/bash", "auto_start=true", ""]
    open(TSESS,"w").write("\n".join(t))

    ver = os.popen(f"{TERU} --version").read().strip()
    print(f"\n=== teru TUI status-bar E2E (session '{SESS}', {ver}) ===")
    print(f"binary: {TERU}\n")
    fails = []

    sink = []
    pid, master = spawn(["-n", SESS, "-t", TSESS])
    threading.Thread(target=drain,args=(master,sink),daemon=True).start()
    time.sleep(4.0)

    def screen():
        sc = Screen(ROWS, COLS)
        sc.feed(b"".join(sink).decode("utf-8","replace"))
        return sc

    def bar():
        return screen().row_text(ROWS-1)

    # SGR mouse: press then release as separate writes, like a real click.
    def clickat(col, row, button=0):
        os.write(master, f"\x1b[<{button};{col};{row}M".encode()); time.sleep(0.45)
        os.write(master, f"\x1b[<{button};{col};{row}m".encode()); time.sleep(0.45)

    # ── 1. Bar renders both workspaces ───────────────────────────────
    print("[1] Status bar renders workspace indicators")
    b0 = bar()
    log(f"bar: {b0!r}")
    if "[1]" not in b0: fails.append(f"workspace 1 not active in bar: {b0!r}")
    if "2" not in b0: fails.append(f"workspace 2 missing from bar: {b0!r}")

    # ── 2. Left-click workspace 2 switches to it ─────────────────────
    print("[2] Left-click workspace 2 -> switch")
    col2 = b0.index("2") + 1  # 1-indexed for SGR
    clickat(col2, ROWS)
    b1 = bar()
    log(f"bar: {b1!r}")
    if "[2]" not in b1: fails.append(f"left-click did not switch to workspace 2: {b1!r}")

    # ── 3. Right-click workspace 2 opens the rename prompt ───────────
    print("[3] Right-click workspace 2 -> rename prompt")
    b1_col2 = b1.index("[2]") + 2
    os.write(master, f"\x1b[<2;{b1_col2};{ROWS}M".encode()); time.sleep(0.6)
    b2 = bar()
    log(f"bar: {b2!r}")
    if "rename 2" not in b2: fails.append(f"right-click did not open rename prompt: {b2!r}")

    # ── 4. Type a name, commit, and see it in the bar ────────────────
    print("[4] Type 'dev' + Enter -> label replaces the digit")
    os.write(master, b"dev"); time.sleep(0.5)
    b3 = bar()
    log(f"prompt: {b3!r}")
    if "dev" not in b3: fails.append(f"typed text not echoed into prompt: {b3!r}")
    os.write(master, b"\r"); time.sleep(0.8)
    b4 = bar()
    log(f"bar: {b4!r}")
    if "[dev]" not in b4: fails.append(f"label not applied to the bar: {b4!r}")

    # ── 5. Label lives on the daemon, not the client ─────────────────
    print("[5] Switch away and back -> label persists (daemon-side state)")
    col1 = b4.index("1") + 1
    clickat(col1, ROWS)
    b5 = bar()
    log(f"bar: {b5!r}")
    if "[1]" not in b5: fails.append(f"left-click did not switch back to workspace 1: {b5!r}")
    if "dev" not in b5: fails.append(f"label lost after switching workspaces: {b5!r}")

    # ── 6. Left-click the layout name cycles the layout ──────────────
    print("[6] Left-click layout name -> cycle")
    before = b5
    lay_col = None
    for name in ("monocle", "master", "grid", "spiral", "dishes", "columns", "accordion", "three"):
        if name in before:
            lay_col = before.index(name) + 1
            break
    if lay_col is None:
        fails.append(f"no layout name found in bar: {before!r}")
    else:
        clickat(lay_col, ROWS)
        b6 = bar()
        log(f"bar: {b6!r}")
        if b6 == before: fails.append(f"layout click did not cycle the layout: {b6!r}")

    # ── 7. Ctrl+Shift+C (modifyOtherKeys) copies via OSC 52 ──────────
    print("[7] CSI 27;6;67~ after a drag -> OSC 52 on stdout")
    os.write(master, b"echo SELECTME\r"); time.sleep(1.0)
    mark = len(sink)
    # press, then drag-motion (button 32) without releasing: the release path
    # auto-copies, so holding proves the KEYBOARD chord did the work.
    os.write(master, f"\x1b[<0;3;3M".encode()); time.sleep(0.4)
    os.write(master, f"\x1b[<32;20;3M".encode()); time.sleep(0.4)
    tail_before = b"".join(sink[mark:])
    if b"\x1b]52;c;" in tail_before:
        fails.append("OSC 52 emitted by the drag itself — test cannot isolate the chord")
    mark2 = len(sink)
    os.write(master, b"\x1b[27;6;67~"); time.sleep(0.8)
    tail = b"".join(sink[mark2:])
    got_osc52 = b"\x1b]52;c;" in tail
    log(f"OSC 52 emitted after the chord: {got_osc52}")
    if not got_osc52: fails.append("Ctrl+Shift+C chord produced no OSC 52 clipboard write")

    # ── 8. prefix+R renames the ACTIVE workspace from the keyboard ───
    print("[8] Ctrl+B R -> rename prompt for the active workspace")
    os.write(master, b"\x02R"); time.sleep(0.8)
    b7 = bar()
    log(f"bar: {b7!r}")
    if "rename 1" not in b7: fails.append(f"prefix+R did not open the rename prompt: {b7!r}")
    os.write(master, b"\x1b"); time.sleep(0.6)  # Esc cancels
    b8 = bar()
    if "rename" in b8: fails.append(f"Esc did not close the rename prompt: {b8!r}")

    # ── Teardown ─────────────────────────────────────────────────────
    os.write(master, b"\x1c"); time.sleep(0.6)  # Ctrl+\ = detach
    try: os.kill(pid, signal.SIGKILL)
    except ProcessLookupError: pass
    cleanup()

    print()
    if fails:
        print(f"=== FAIL ({len(fails)}) ===")
        for f in fails: print(f"  - {f}")
        return 1
    print("=== PASS: status-bar clicks, rename, and keyboard copy all work ===")
    return 0

if __name__ == "__main__":
    sys.exit(main())
