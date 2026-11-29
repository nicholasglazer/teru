#!/usr/bin/env python3
"""teruwm X11 stacking end-to-end test (headless).

Xwayland delivers pointer input by re-picking the target window from the X
server's OWN stacking order at the pointer position, not from the wl_surface
the compositor entered. teruwm therefore has to keep X stacking in step with
what the scene shows. This test covers the workspace half of that contract:

    A managed X window on a HIDDEN workspace must never sit above a VISIBLE
    one in X stacking. If it does, every click on the visible window is
    delivered to the hidden one and the visible window is dead to the mouse.

The reproduction is the sequence that broke a live session: X window A tiled
on one workspace, X window B mapped and made fullscreen on another (both raise
B to the X top), then a switch back to A's workspace. Tiled windows are never
raised on focus, so before the fix B stayed above A in X while only A was on
screen.

What it checks, reading the X stacking with `xwininfo -root -children`:
  - after a workspace switch the visible X windows are above every hidden one
    (both directions, and with a third workspace),
  - a float stays above a tiled window on the same workspace after a
    fullscreen round trip, in the scene (probed through teruwm_click's `hit`)
    and in X,
  - and that still holds after leaving and re-entering the workspace,
  - a visibility pass that changes nothing on screen sends the visible X
    windows no ConfigureNotify (watched with `xev -id`): the sync must not
    reshuffle windows that are already in order.

Isolation. The compositor under test runs on the headless backend with its own
private XDG_RUNTIME_DIR and HOME, so it shares no socket and no config with a
desktop session. X clients are started only on the DISPLAY this compositor
logged, and only after /tmp/.X<N>-lock is confirmed to hold this compositor's
pid. Every process is stopped through the Popen handle that started it.

Needs xterm and xwininfo on PATH; the ConfigureNotify check also needs xev and
is reported as SKIP without it.

Usage:
    python3 tests/teruwm_x11_stacking_e2e.py [path/to/teruwm]

Exit code 0 = all checks passed; non-zero = a check failed.
"""
import os
import pty
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from teruwm_e2e import Mcp  # noqa: E402

TITLE_A = "TERUWM_STACK_A"      # tiled, workspace 0
TITLE_B = "TERUWM_STACK_B"      # tiled + fullscreen, workspace 1
TITLE_C = "TERUWM_STACK_C"      # tiled, workspace 2
TITLE_F = "TERUWM_STACK_FLOAT"  # managed float, workspace 0
WS_A, WS_B, WS_C = 0, 1, 2


# ── harness ─────────────────────────────────────────────────────────────
class Compositor:
    """A headless teruwm with a private runtime dir, HOME and log."""

    def __init__(self, teruwm_bin):
        self.base = tempfile.mkdtemp(prefix="teruwm-x11-stack-")
        self.runtime_dir = os.path.join(self.base, "rt")
        self.home = os.path.join(self.base, "home")
        self.log_path = os.path.join(self.base, "teruwm.log")
        os.mkdir(self.runtime_dir, 0o700)
        os.mkdir(self.home, 0o700)

        env = dict(os.environ)
        # The compositor sets DISPLAY and WAYLAND_DISPLAY itself; do not hand
        # it (or anything it spawns) the ones of the session running the test.
        env.pop("DISPLAY", None)
        env.pop("WAYLAND_DISPLAY", None)
        env.update(WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="1",
                   WLR_RENDERER="pixman", XDG_RUNTIME_DIR=self.runtime_dir,
                   HOME=self.home)
        self.log = open(self.log_path, "w")
        self.proc = subprocess.Popen(
            [teruwm_bin], env=env, stdout=self.log, stderr=self.log,
            stdin=subprocess.DEVNULL, start_new_session=True)
        self.clients = []

        # From here on the handle is the only way this compositor is ever
        # stopped, so no exception may leave it running.
        try:
            want = "teruwm-mcp-%d.sock" % self.proc.pid
            self.sock = None
            for _ in range(50):
                time.sleep(0.2)
                if self.proc.poll() is not None:
                    break
                if want in os.listdir(self.runtime_dir):
                    self.sock = os.path.join(self.runtime_dir, want)
                    break
            if not self.sock:
                raise RuntimeError("teruwm did not create its MCP socket — "
                                   "see %s" % self.log_path)
            time.sleep(0.5)
            self.mcp = Mcp(self.sock)
            self.display = self._own_display()
        except BaseException:
            self.stop()
            raise

    def _own_display(self):
        """The Xwayland DISPLAY of THIS compositor, verified two ways: it is
        the one this process logged, and its X lock file holds this pid."""
        with open(self.log_path) as f:
            m = re.search(r"XWayland enabled \(DISPLAY=(:\d+)\)", f.read())
        if not m:
            raise RuntimeError("teruwm logged no Xwayland DISPLAY — see %s"
                               % self.log_path)
        display = m.group(1)
        lock = "/tmp/.X%s-lock" % display[1:]
        with open(lock) as f:
            # "%10d\n", and wlroots writes the terminating NUL as well.
            owner = int(f.read().replace("\0", " ").split()[0])
        if owner != self.proc.pid:
            raise RuntimeError(
                "refusing to use DISPLAY=%s: %s is held by pid %d, not by the "
                "compositor under test (pid %d)"
                % (display, lock, owner, self.proc.pid))
        if display == os.environ.get("DISPLAY"):
            raise RuntimeError("refusing to use DISPLAY=%s: it is the display "
                               "of the session running this test" % display)
        return display

    def x_env(self):
        env = dict(os.environ)
        env.pop("WAYLAND_DISPLAY", None)
        env.update(DISPLAY=self.display, HOME=self.home)
        return env

    def start_xterm(self, title, extra=()):
        """Start an xterm on the test Xwayland and return its node id."""
        before = self.window_ids()
        client = subprocess.Popen(
            ["xterm", "-title", title, *extra, "-e", "sleep", "600"],
            env=self.x_env(), stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.clients.append(client)
        # The first X client also starts Xwayland itself (lazy), so be patient.
        for _ in range(100):
            time.sleep(0.2)
            new = self.window_ids() - before
            if new:
                assert len(new) == 1, "one xterm mapped %d windows" % len(new)
                time.sleep(0.5)
                return new.pop()
            if client.poll() is not None:
                raise RuntimeError("xterm '%s' exited (rc %d) before mapping"
                                   % (title, client.returncode))
        raise RuntimeError("xterm '%s' never mapped a window" % title)

    def windows(self):
        return {w["id"]: w for w in self.mcp.call_json("teruwm_list_windows")}

    def window_ids(self):
        return set(self.windows())

    def tiled_count(self, ws):
        return self.mcp.call_json("teruwm_list_workspaces")[ws]["windows"]

    def switch(self, ws):
        self.mcp.call("teruwm_switch_workspace", {"workspace": ws})
        time.sleep(0.3)

    def x_children(self):
        """(window id, title) of the X root's named children, top first."""
        out = subprocess.run(
            ["xwininfo", "-root", "-children"], env=self.x_env(),
            capture_output=True, text=True, timeout=10, check=True).stdout
        return re.findall(r'^\s+(0x[0-9a-f]+) "(.*)": \(', out, re.MULTILINE)

    def x_stack(self):
        """Titles of the X root's named children, top of the stack first."""
        return [title for _, title in self.x_children()]

    def watch_configure(self, title):
        """Start `xev -id` on the window titled `title` and return a function
        that gives the number of ConfigureNotify events seen since the last
        call. xev block-buffers into a pipe, so it gets a pty for stdout."""
        wid = dict((t, w) for w, t in self.x_children())[title]
        master, slave = pty.openpty()
        client = subprocess.Popen(
            ["xev", "-id", wid, "-event", "structure"], env=self.x_env(),
            stdin=subprocess.DEVNULL, stdout=slave, stderr=subprocess.DEVNULL)
        os.close(slave)
        os.set_blocking(master, False)
        self.clients.append(client)

        def count():
            data = b""
            while True:
                try:
                    chunk = os.read(master, 65536)
                except (BlockingIOError, OSError):
                    break
                if not chunk:
                    break
                data += chunk
            return data.count(b"ConfigureNotify event")
        return count

    def stop(self):
        """Stop the clients, then the compositor, through their own handles."""
        hung = False
        for c in self.clients:
            if c.poll() is None:
                c.terminate()
        for c in self.clients:
            try:
                c.wait(timeout=5)
            except subprocess.TimeoutExpired:
                c.kill()
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                hung = True
                self.proc.kill()
                self.proc.wait(timeout=5)
        if not self.log.closed:
            self.log.close()
        return hung

    def cleanup(self):
        """Remove the private dirs once the compositor is gone. The runtime
        dir is removed only if the compositor left it empty; nothing in it is
        deleted by name."""
        if self.proc.poll() is None:
            return
        shutil.rmtree(self.home, ignore_errors=True)
        try:
            os.unlink(self.log_path)
            os.rmdir(self.runtime_dir)
            os.rmdir(self.base)
        except OSError:
            pass


def above(stack, upper, lower):
    """True when every title in `upper` is above every title in `lower`."""
    return max(stack.index(t) for t in upper) < min(stack.index(t) for t in lower)


def describe(stack, titles):
    ours = [t for t in stack if t in titles]
    return "X stacking top-first: " + " > ".join(ours)


# ── test ────────────────────────────────────────────────────────────────
def main():
    teruwm = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/teruwm"
    if not os.path.exists(teruwm):
        print("teruwm binary not found: %s" % teruwm, file=sys.stderr)
        return 2
    for tool in ("xterm", "xwininfo"):
        if not shutil.which(tool):
            print("%s not found on PATH — this test needs it" % tool,
                  file=sys.stderr)
            return 2

    comp = Compositor(teruwm)
    mcp = comp.mcp
    failures = []
    known = []  # titles mapped so far

    def report(label, ok, detail):
        if ok:
            print("  PASS %s — %s" % (label, detail))
        else:
            failures.append(label)
            print("  FAIL %s — %s" % (label, detail))

    def check_x(label, upper, lower):
        """Assert X stacking has `upper` above `lower`. Restacks reach the X
        server asynchronously, so poll briefly before calling it a failure."""
        stack = []
        ok = False
        for _ in range(15):
            stack = comp.x_stack()
            missing = [t for t in upper + lower if t not in stack]
            if missing:
                raise AssertionError("not in the X tree: %s" % missing)
            ok = above(stack, upper, lower)
            if ok:
                break
            time.sleep(0.2)
        report(label, ok, describe(stack, known))

    def check_scene(label, rect_of, expect_id, names):
        """Assert the scene's topmost window at `rect_of`'s centre is
        `expect_id`. teruwm_click reports `hit` from the scene z-order
        (nodeAtPoint) before it synthesizes the button.

        Only used after a visibility recompute (fullscreen toggle, workspace
        switch). Right after an X window maps the probe is not reliable:
        wlroots leaves the window's scene node disabled until the surface's
        next commit when its first buffer arrived before the X association,
        and the hit-test then sees through it. That is a separate problem
        from the one this test covers; a recompute re-enables the node."""
        w = comp.windows()[rect_of]
        x, y = w["x"] + w["w"] // 2, w["y"] + w["h"] // 2
        hit = mcp.call_json("teruwm_click", {"x": x, "y": y})["hit"]
        time.sleep(0.3)
        report(label, hit == expect_id, "scene top at (%d,%d) is %s, expected %s"
               % (x, y, names.get(hit, hit), names[expect_id]))

    try:
        print("test compositor pid %d, MCP socket %s" % (comp.proc.pid, comp.sock))
        print("test Xwayland DISPLAY=%s (lock held by pid %d); "
              "WAYLAND_DISPLAY is not passed to X clients"
              % (comp.display, comp.proc.pid))
        cfg = mcp.call_json("teruwm_get_config")
        out_w, out_h = cfg["output_width"], cfg["output_height"]

        def is_fullscreen(nid):
            w = comp.windows()[nid]
            return (w["x"], w["y"], w["w"], w["h"]) == (0, 0, out_w, out_h)

        # ── A: tiled on workspace 0 ────────────────────────────────────
        comp.switch(WS_A)
        a = comp.start_xterm(TITLE_A)
        known.append(TITLE_A)
        assert comp.windows()[a]["workspace"] == WS_A, "A is not on workspace 0"
        assert comp.tiled_count(WS_A) == 1, "A is not tiled"

        # ── B: mapped on workspace 1, then fullscreen (both raise it X-top)
        comp.switch(WS_B)
        b = comp.start_xterm(TITLE_B)
        known.append(TITLE_B)
        assert comp.windows()[b]["workspace"] == WS_B, "B is not on workspace 1"
        mcp.call("teruwm_test_key", {"action": "fullscreen_toggle"})
        time.sleep(0.4)
        assert is_fullscreen(b), "B did not go fullscreen"
        check_x("ws1 shown, B fullscreen: B above A", [TITLE_B], [TITLE_A])

        # ── the bug: back to A's workspace, hidden B must not cover A ───
        comp.switch(WS_A)
        check_x("back on ws0: visible A above hidden B", [TITLE_A], [TITLE_B])

        # ── reverse direction ──────────────────────────────────────────
        comp.switch(WS_B)
        check_x("ws1 again: visible B above hidden A", [TITLE_B], [TITLE_A])

        # ── third workspace, third client ──────────────────────────────
        comp.switch(WS_C)
        c = comp.start_xterm(TITLE_C)
        known.append(TITLE_C)
        assert comp.windows()[c]["workspace"] == WS_C, "C is not on workspace 2"
        check_x("ws2 shown: C above A and B", [TITLE_C], [TITLE_A, TITLE_B])
        comp.switch(WS_A)
        check_x("ws2 -> ws0: A above B and C", [TITLE_A], [TITLE_B, TITLE_C])
        comp.switch(WS_B)
        check_x("ws0 -> ws1: B above A and C", [TITLE_B], [TITLE_A, TITLE_C])
        comp.switch(WS_C)
        check_x("ws1 -> ws2: C above A and B", [TITLE_C], [TITLE_A, TITLE_B])

        # ── float over tiled on workspace 0, through a fullscreen trip ──
        # WM_CLASS "Xmessage" is on teruwm's always-float list: the window is
        # managed (workspace-gated) but never joins the tiling list.
        comp.switch(WS_A)
        f = comp.start_xterm(TITLE_F, ("-class", "Xmessage",
                                       "-geometry", "40x10+200+150"))
        known.append(TITLE_F)
        names = {a: "A", b: "B", c: "C", f: "FLOAT", None: "nothing"}
        assert comp.windows()[f]["workspace"] == WS_A, "float is not on ws0"
        assert comp.tiled_count(WS_A) == 1, "the float joined the tiling list"
        check_x("float mapped over tiled A: FLOAT above A", [TITLE_F], [TITLE_A])

        mcp.call("teruwm_focus_window", {"node_id": a})
        mcp.call("teruwm_test_key", {"action": "fullscreen_toggle"})
        time.sleep(0.4)
        assert is_fullscreen(a), "A did not go fullscreen"
        check_x("A fullscreen: A above everything",
                [TITLE_A], [TITLE_F, TITLE_B, TITLE_C])
        mcp.call("teruwm_test_key", {"action": "fullscreen_toggle"})
        time.sleep(0.4)
        assert not is_fullscreen(a), "A did not leave fullscreen"
        check_x("after fullscreen exit: FLOAT above A in X", [TITLE_F], [TITLE_A])
        check_scene("after fullscreen exit: FLOAT above A in the scene", f, f, names)
        check_x("after fullscreen exit: ws0 windows above hidden B and C",
                [TITLE_F, TITLE_A], [TITLE_B, TITLE_C])

        # ── and the stratum survives a workspace round trip ─────────────
        comp.switch(WS_B)
        check_x("ws0 -> ws1: B above A, FLOAT and C",
                [TITLE_B], [TITLE_A, TITLE_F, TITLE_C])
        comp.switch(WS_A)
        check_x("ws1 -> ws0: FLOAT above A in X", [TITLE_F], [TITLE_A])
        check_x("ws1 -> ws0: ws0 windows above hidden B and C",
                [TITLE_F, TITLE_A], [TITLE_B, TITLE_C])
        check_scene("ws1 -> ws0: FLOAT above A in the scene", f, f, names)

        # ── a pass that changes nothing must not reshuffle X ────────────
        # A and FLOAT are visible and already in order. Moving hidden C
        # between two hidden workspaces runs the visibility pass (and the X
        # sync) without changing anything on screen. Raising each visible
        # window in turn would put A above FLOAT for a moment on every such
        # pass: a ConfigureNotify for both, and a Leave/Enter pair for
        # whichever is under the pointer.
        if shutil.which("xev"):
            watchers = [(t, comp.watch_configure(t)) for t in (TITLE_A, TITLE_F)]
            time.sleep(0.6)
            for _, count in watchers:
                count()
            # Control: a real change (the workspace round trip restacks both
            # above B) must be visible to the watchers, or a zero below would
            # prove nothing.
            comp.switch(WS_B)
            comp.switch(WS_A)
            time.sleep(0.4)
            seen = dict((t, count()) for t, count in watchers)
            report("control: a workspace round trip restacks A and FLOAT",
                   all(n > 0 for n in seen.values()),
                   "ConfigureNotify seen: %s" % seen)
            for ws in (3, WS_C, 3, WS_C):
                mcp.call("teruwm_move_to_workspace", {"node_id": c, "workspace": ws})
                time.sleep(0.2)
            time.sleep(0.4)
            seen = dict((t, count()) for t, count in watchers)
            report("unrelated visibility passes leave A and FLOAT alone",
                   all(n == 0 for n in seen.values()),
                   "ConfigureNotify seen over 4 passes: %s" % seen)
            check_x("after the unrelated passes: FLOAT above A in X",
                    [TITLE_F], [TITLE_A])
            check_x("after the unrelated passes: ws0 windows above hidden B and C",
                    [TITLE_F, TITLE_A], [TITLE_B, TITLE_C])
        else:
            print("  SKIP ConfigureNotify check — xev not found on PATH")

        if comp.proc.poll() is not None:
            failures.append("compositor died")
            print("  FAIL compositor exited during the test (rc %d)"
                  % comp.proc.returncode)
    except Exception as e:  # noqa: BLE001 — report, then always tear down
        failures.append("aborted")
        print("  FAIL aborted — %s: %s" % (type(e).__name__, e))
    finally:
        if comp.stop():
            failures.append("shutdown hang")
            print("  FAIL shutdown — teruwm did not exit on SIGTERM")

    print()
    if failures:
        print("FAILED: %s" % ", ".join(failures))
        print("compositor log kept at %s" % comp.log_path)
        return 1
    comp.cleanup()
    print("PASS — X stacking follows the visible scene across workspaces")
    return 0


if __name__ == "__main__":
    sys.exit(main())
