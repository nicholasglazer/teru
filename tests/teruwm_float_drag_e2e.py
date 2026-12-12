#!/usr/bin/env python3
"""teruwm floating-pane position end-to-end test (headless).

A native terminal pane is drawn by its own wlr_scene_buffer, while the node
registry, which teruwm_list_windows reports and every mouse path converts the
pointer through, holds the pane's position separately. If the two disagree,
the pane is drawn in one place while mouse reports, drag-select and drag grabs
are computed against the other, so clicks land rows away from the pointer.

What it covers, on one terminal pane whose program turns on SGR mouse tracking
(modes 1002 and 1006) and logs every byte it receives:
  - Super+click on the TILED pane with no motion. This auto-floats it (the case
    seen on a live desktop). It must float in place, keeping its tile rect,
    even when the click is far from the tile centre; the pane must be drawn
    where teruwm_list_windows says it is, and a plain click must be reported
    at the cell under the pointer;
  - a Super+drag right after must move the pane by the drag delta, not jump;
  - Super+right-drag (resize) on the tiled pane: the top-left corner stays at
    the tile's, the size changes by the drag delta, and the same checks;
  - fullscreen on the tiled pane: the same checks.
  - a scratchpad sunk into the tiling (Mod+S), then hidden, summoned on
    another workspace, or dragged out: the workspace's tiling list drops it,
    so no empty tile is left behind.

Where the pane is drawn is measured from the scene graph, never from the
registry: teruwm_click reports `hit` from wlroots' scene hit test, and a
binary search along a line finds the left and top edges of what is drawn.
Where the scene has nothing, the hit test falls back to the registry rects, so
the search finds the top-left corner of the union of the drawn rect and the
registry rect. Every scenario here starts from the one tile at the top-left
of the tiling area, and the faults it guards against leave the drawing at or
above-left of the registry rect, so the union's corner is the drawn corner and
a stale drawing cannot hide.

The expected cell comes from a calibration click made while the pane is tiled,
where one arrange sets both stores: the same offset from the drawn origin has
to report the same cell after the pane moves.

Isolation. The compositor runs on the headless backend with an environment
built from scratch: a private XDG_RUNTIME_DIR and HOME under one mkdtemp
(which honours TMPDIR), SHELL=/bin/sh, and no WAYLAND_DISPLAY, DISPLAY or
TERUWM_* from the session. The MCP socket is addressed by its exact path
rt/teruwm-mcp-<pid>.sock, and the compositor is stopped only through its
Popen handle.

Usage:
    python3 tests/teruwm_float_drag_e2e.py [path/to/teruwm]

Exit code 0 = all checks passed; non-zero = a check failed.
"""
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from teruwm_e2e import Mcp  # noqa: E402

BTN_LEFT, BTN_RIGHT = 272, 273

# SGR mouse report: ESC [ < button ; column ; row (M = press, m = release).
SGR = re.compile(rb"\x1b\[<(\d+);(\d+);(\d+)([Mm])")

# The pane's program: raw mode so every byte arrives unedited, mouse tracking
# on, a ready marker, then log stdin verbatim.
LOGGER = r"""stty raw -echo
printf '\033[?1002h\033[?1006h'
: > "$1.ready"
exec cat > "$1"
"""


# ── harness ─────────────────────────────────────────────────────────────
class Compositor:
    """A headless teruwm with a private runtime dir, HOME and log."""

    def __init__(self, teruwm_bin):
        # Short prefix: the MCP socket path has to fit in sun_path (108).
        self.base = tempfile.mkdtemp(prefix="fd-")
        self.runtime_dir = os.path.join(self.base, "rt")
        self.home = os.path.join(self.base, "home")
        self.log_path = os.path.join(self.base, "teruwm.log")
        os.mkdir(self.runtime_dir, 0o700)
        os.mkdir(self.home, 0o700)

        # Built from scratch: nothing of the session that runs the test
        # reaches the compositor or the shells it spawns.
        env = {
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "HOME": self.home,
            "XDG_RUNTIME_DIR": self.runtime_dir,
            "SHELL": "/bin/sh",
            "WLR_BACKENDS": "headless",
            "WLR_HEADLESS_OUTPUTS": "1",
            "WLR_RENDERER": "pixman",
            "WLR_LIBINPUT_NO_DEVICES": "1",
        }
        self.log = open(self.log_path, "w")
        self.proc = subprocess.Popen(
            [os.path.abspath(teruwm_bin)], env=env, cwd=self.home,
            stdout=self.log, stderr=self.log, stdin=subprocess.DEVNULL,
            start_new_session=True)

        # From here on the handle is the only way this compositor is ever
        # stopped, so no exception may leave it running.
        try:
            self.sock = os.path.join(self.runtime_dir,
                                     "teruwm-mcp-%d.sock" % self.proc.pid)
            for _ in range(50):
                time.sleep(0.2)
                if self.proc.poll() is not None or os.path.exists(self.sock):
                    break
            if not os.path.exists(self.sock):
                raise RuntimeError("teruwm did not create %s — see %s"
                                   % (self.sock, self.log_path))
            time.sleep(0.5)
            self.mcp = Mcp(self.sock)
        except BaseException:
            self.stop()
            raise

    def stop(self):
        """Stop the compositor through its own handle. True if it hung."""
        hung = False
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
        dir is removed only if the compositor left nothing in it but the
        scratchpad-name side file of a hot restart, which teruwm reads on
        restore and never unlinks."""
        if self.proc.poll() is None:
            return
        shutil.rmtree(self.home, ignore_errors=True)
        try:
            os.unlink(os.path.join(self.runtime_dir, "teruwm-restart-scratch"))
        except FileNotFoundError:
            pass
        try:
            os.unlink(self.log_path)
            os.rmdir(self.runtime_dir)
            os.rmdir(self.base)
        except OSError:
            pass


class Pane:
    """The terminal pane under test and the byte log of its program."""

    def __init__(self, comp, nid, log_path):
        self.comp = comp
        self.mcp = comp.mcp
        self.nid = nid
        self.log_path = log_path

    def rect(self):
        """Where the REGISTRY says the pane is (teruwm_list_windows)."""
        for w in self.mcp.call_json("teruwm_list_windows"):
            if w["id"] == self.nid:
                return w
        raise AssertionError("pane %d is gone" % self.nid)

    def log_size(self):
        return os.path.getsize(self.log_path)

    def hit(self, x, y):
        """The window wlroots' scene hit test finds at (x, y). This clicks."""
        return self.mcp.call_json("teruwm_click", {"x": x, "y": y})["hit"]

    def _edge(self, inner, axis):
        """Smallest coordinate along `axis` (0 = x, 1 = y) on the line through
        `inner` where the hit test still finds this pane. `inner` must be a
        point the pane is drawn over."""
        if self.hit(*inner) != self.nid:
            raise AssertionError("probe point %s is not over the pane" % (inner,))
        at = list(inner)
        at[axis] = 0
        if self.hit(*at) == self.nid:
            return 0
        lo, hi = 0, inner[axis]  # hit(lo) misses, hit(hi) is the pane
        while hi - lo > 1:
            mid = (lo + hi) // 2
            at[axis] = mid
            if self.hit(*at) == self.nid:
                hi = mid
            else:
                lo = mid
        return hi

    def drawn_origin(self, inner):
        """Top-left of the pane as the scene draws it, measured along the two
        lines through `inner`."""
        return (self._edge(inner, 0), self._edge(inner, 1))

    def settle(self):
        """Wait until the log stops growing. The probe clicks of
        drawn_origin() are reported to the program too, and those bytes reach
        the log asynchronously (PTY, then the program's write)."""
        size = self.log_size()
        for _ in range(30):
            time.sleep(0.15)
            now = self.log_size()
            if now == size:
                return now
            size = now
        raise AssertionError("the program's log never went quiet")

    def click_report(self, x, y):
        """Plain left click at (x, y); returns the (column, row) of the SGR
        press report the program received for it (1-based)."""
        start = self.settle()
        self.mcp.call("teruwm_click", {"x": x, "y": y})
        for _ in range(40):
            time.sleep(0.05)
            with open(self.log_path, "rb") as f:
                f.seek(start)
                data = f.read()
            presses = [m for m in SGR.finditer(data) if m.group(4) == b"M"]
            if presses:
                if len(presses) != 1:
                    raise AssertionError("one click, %d press reports: %r"
                                         % (len(presses), data))
                m = presses[0]
                return (int(m.group(2)), int(m.group(3)))
        raise AssertionError("no SGR press report reached the program for the "
                             "click at (%d,%d)" % (x, y))


# ── test ────────────────────────────────────────────────────────────────
def main():
    teruwm = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/teruwm"
    if not os.path.exists(teruwm):
        print("teruwm binary not found: %s" % teruwm, file=sys.stderr)
        return 2

    comp = Compositor(teruwm)
    mcp = comp.mcp
    failures = []

    def report(label, ok, detail):
        if ok:
            print("  PASS %s — %s" % (label, detail))
        else:
            failures.append(label)
            print("  FAIL %s — %s" % (label, detail))

    try:
        print("test compositor pid %d, MCP socket %s" % (comp.proc.pid, comp.sock))
        cfg = mcp.call_json("teruwm_get_config")
        cw, ch = cfg["cell_width"], cfg["cell_height"]
        out_w, out_h = cfg["output_width"], cfg["output_height"]

        # ── one tiled terminal running the SGR logger ──────────────────
        terms = [w for w in mcp.call_json("teruwm_list_windows")
                 if w["kind"] == "terminal"]
        if not terms:
            mcp.call("teruwm_spawn_terminal", {"workspace": 0})
            time.sleep(0.8)
            terms = [w for w in mcp.call_json("teruwm_list_windows")
                     if w["kind"] == "terminal"]
        assert len(terms) == 1, "expected one terminal, got %d" % len(terms)
        nid = terms[0]["id"]
        mcp.call("teruwm_focus_window", {"node_id": nid})

        script = os.path.join(comp.home, "sgrlog.sh")
        log_path = os.path.join(comp.home, "sgr.log")
        with open(script, "w") as f:
            f.write(LOGGER)
        mcp.call("teruwm_type", {"text": "sh %s %s" % (script, log_path)})
        mcp.call("teruwm_press", {"key": "Return"})
        for _ in range(50):
            time.sleep(0.1)
            if os.path.exists(log_path + ".ready"):
                break
        else:
            raise AssertionError("the logger never started in the pane")
        time.sleep(0.4)  # let the compositor parse the mode switches
        pane = Pane(comp, nid, log_path)

        tile = pane.rect()
        ws = tile["workspace"]
        tiled = mcp.call_json("teruwm_list_workspaces")[ws]["windows"]
        assert tiled == 1, "the pane is not the one tiled window (%d)" % tiled
        print("output %dx%d, cell %dx%d, tile at (%d,%d) %dx%d"
              % (out_w, out_h, cw, ch, tile["x"], tile["y"], tile["w"], tile["h"]))

        def center(r):
            return (r["x"] + r["w"] // 2, r["y"] + r["h"] // 2)

        # ── control: while tiled, both stores come from one arrange ─────
        d = pane.drawn_origin(center(tile))
        report("control: tiled pane drawn where list_windows says",
               d == (tile["x"], tile["y"]),
               "drawn at %s, list_windows (%d,%d)" % (d, tile["x"], tile["y"]))

        # Calibration: the cell under the tile centre. Every later click is
        # made at this same offset from where the pane is drawn.
        off = (tile["w"] // 2, tile["h"] // 2)
        expect = pane.click_report(tile["x"] + off[0], tile["y"] + off[1])
        print("calibration: offset %s from the drawn origin is cell "
              "col=%d row=%d" % (off, expect[0], expect[1]))

        def inner_of(*rects):
            """A point inside every rect given ((x, y) top-left pairs of
            rects that reach past it), two cells in from the bottom-right-most
            top-left."""
            x = max(r[0] for r in rects) + 2 * cw
            y = max(r[1] for r in rects) + 2 * ch
            assert x < out_w and y < out_h, "probe point off the output"
            return (x, y)

        def check_pane(tag, before):
            """`before` = the top-left the pane was drawn at before the
            operation. Checks the registry against the scene, and the SGR
            report against the cell under the pointer."""
            reg = pane.rect()
            d = pane.drawn_origin(inner_of(before, (reg["x"], reg["y"])))
            report("%s: list_windows reports the drawn position" % tag,
                   d == (reg["x"], reg["y"]),
                   "drawn at %s, list_windows (%d,%d) %dx%d"
                   % (d, reg["x"], reg["y"], reg["w"], reg["h"]))
            px, py = d[0] + off[0], d[1] + off[1]
            got = pane.click_report(px, py)
            report("%s: click reports the cell under the pointer" % tag,
                   got == expect,
                   "pointer (%d,%d) is over cell col=%d row=%d of the drawn "
                   "pane; the program got col=%d row=%d (%+d rows, %+d cols)"
                   % (px, py, expect[0], expect[1], got[0], got[1],
                      got[1] - expect[1], got[0] - expect[0]))
            return d, reg

        def retile(tag):
            mcp.call("teruwm_focus_window", {"node_id": nid})
            mcp.call("teruwm_test_key", {"action": "float_toggle"})
            time.sleep(0.4)
            reg = pane.rect()
            d = pane.drawn_origin(center(reg))
            report("%s: back in the tiling, drawn where list_windows says" % tag,
                   d == (reg["x"], reg["y"]) == (tile["x"], tile["y"]),
                   "drawn at %s, list_windows (%d,%d), tile (%d,%d)"
                   % (d, reg["x"], reg["y"], tile["x"], tile["y"]))

        def tiled_count():
            return mcp.call_json("teruwm_list_workspaces")[ws]["windows"]

        def in_output(reg):
            return (reg["x"] >= 0 and reg["y"] >= 0
                    and reg["x"] + reg["w"] <= out_w
                    and reg["y"] + reg["h"] <= out_h)

        # Super+click well below and right of the tile centre. Centring the
        # tile on the pointer there would push it past the output's right and
        # bottom edges; floating in place must leave it exactly where it is.
        sx = tile["x"] + 3 * tile["w"] // 4
        sy = tile["y"] + 3 * tile["h"] // 4
        before = (tile["x"], tile["y"])
        tile_rect = (tile["x"], tile["y"], tile["w"], tile["h"])

        # ── A: Super+click (no motion) floats the tiled pane ────────────
        mcp.call("teruwm_test_drag", {"from_x": sx, "from_y": sy,
                                      "to_x": sx, "to_y": sy,
                                      "super": True, "button": BTN_LEFT})
        time.sleep(0.3)
        drawn, reg = check_pane("A Super+click float", before)
        n = tiled_count()
        report("A Super+click float: floats in place, inside the output",
               n == 0 and drawn == before
               and (reg["x"], reg["y"], reg["w"], reg["h"]) == tile_rect
               and in_output(reg),
               "tiled windows %d, drawn at %s, list_windows (%d,%d) %dx%d, "
               "tile (%d,%d) %dx%d" % ((n, drawn, reg["x"], reg["y"], reg["w"],
                                         reg["h"]) + tile_rect))

        # A Super+drag from there must carry the pane by exactly the delta.
        dx, dy = 3 * cw, 2 * ch
        gx, gy = drawn[0] + off[0], drawn[1] + off[1]
        mcp.call("teruwm_test_drag", {"from_x": gx, "from_y": gy,
                                      "to_x": gx + dx, "to_y": gy + dy,
                                      "super": True, "button": BTN_LEFT})
        time.sleep(0.3)
        want = (drawn[0] + dx, drawn[1] + dy)
        reg = pane.rect()
        moved = pane.drawn_origin(inner_of(want, (reg["x"], reg["y"])))
        report("A Super+drag: pane moves by the drag delta, no jump",
               moved == want,
               "drawn at %s before + (%d,%d) = %s expected, drawn at %s after"
               % (drawn, dx, dy, want, moved))
        retile("A")

        # ── B: Super+right-drag (resize) floats the tiled pane ──────────
        mcp.call("teruwm_test_drag", {"from_x": sx, "from_y": sy,
                                      "to_x": sx - dx, "to_y": sy - dy,
                                      "super": True, "button": BTN_RIGHT})
        time.sleep(0.4)  # the terminal resize lands on the next frame
        drawn, reg = check_pane("B Super+right-drag resize", before)
        want = (tile["x"], tile["y"], tile["w"] - dx, tile["h"] - dy)
        n = tiled_count()
        report("B Super+right-drag resize: resized in place from the tile's "
               "top-left, inside the output",
               n == 0 and drawn == before
               and (reg["x"], reg["y"], reg["w"], reg["h"]) == want
               and in_output(reg),
               "tiled windows %d, drawn at %s, list_windows (%d,%d) %dx%d, "
               "expected (%d,%d) %dx%d" % ((n, drawn, reg["x"], reg["y"],
                                             reg["w"], reg["h"]) + want))
        retile("B")

        # ── C: fullscreen on the tiled pane ─────────────────────────────
        mcp.call("teruwm_focus_window", {"node_id": nid})
        mcp.call("teruwm_test_key", {"action": "fullscreen_toggle"})
        time.sleep(0.4)
        _, reg = check_pane("C fullscreen", before)
        report("C fullscreen: list_windows reports the whole output",
               (reg["x"], reg["y"], reg["w"], reg["h"]) == (0, 0, out_w, out_h),
               "list_windows (%d,%d) %dx%d, output %dx%d"
               % (reg["x"], reg["y"], reg["w"], reg["h"], out_w, out_h))
        mcp.call("teruwm_test_key", {"action": "fullscreen_toggle"})
        time.sleep(0.4)
        reg = pane.rect()
        d = pane.drawn_origin(center(reg))
        report("C fullscreen off: drawn where list_windows says",
               d == (reg["x"], reg["y"]) == (tile["x"], tile["y"]),
               "drawn at %s, list_windows (%d,%d)" % (d, reg["x"], reg["y"]))

        # ── D: a scratchpad, spawned and re-shown ───────────────────────
        # Positions only: the scratchpad runs a plain shell, not the logger.
        def check_drawn(tag, p):
            reg = p.rect()
            d = p.drawn_origin(center(reg))
            report("%s: drawn where list_windows says" % tag,
                   d == (reg["x"], reg["y"]),
                   "drawn at %s, list_windows (%d,%d) %dx%d"
                   % (d, reg["x"], reg["y"], reg["w"], reg["h"]))

        mcp.call("teruwm_scratchpad", {"name": "fdtest"})
        time.sleep(0.5)
        scratch = [w for w in mcp.call_json("teruwm_list_windows")
                   if w["kind"] == "terminal" and w["id"] != nid]
        assert len(scratch) == 1, "expected one scratchpad, got %d" % len(scratch)
        sp = Pane(comp, scratch[0]["id"], None)
        check_drawn("D scratchpad spawned", sp)
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})  # hide
        time.sleep(0.3)
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})  # show again
        time.sleep(0.4)
        check_drawn("D scratchpad shown again", sp)

        # ── D2: a scratchpad sunk into the tiling leaves it again ───────
        # Mod+S puts the scratchpad in the workspace's tiling list. Hiding
        # it, summoning it on another workspace and dragging it out all make
        # it a float again; the list must drop it each time, or the workspace
        # keeps an empty tile.
        other = (ws + 1) % 9

        def tile_is_whole():
            r = pane.rect()
            return (r["x"], r["y"], r["w"], r["h"]) == \
                (tile["x"], tile["y"], tile["w"], tile["h"])

        def sink(tag):
            mcp.call("teruwm_switch_workspace", {"workspace": ws})
            time.sleep(0.2)
            if sp.rect()["workspace"] != ws:
                mcp.call("teruwm_scratchpad", {"name": "fdtest"})
                time.sleep(0.4)
            mcp.call("teruwm_focus_window", {"node_id": sp.nid})
            mcp.call("teruwm_test_key", {"action": "float_toggle"})
            time.sleep(0.4)
            n = tiled_count()
            assert n == 2 and not tile_is_whole(), \
                "%s: the scratchpad did not sink (tiled %d)" % (tag, n)

        def left_tiling(tag):
            time.sleep(0.4)
            n = tiled_count()
            report("%s: the workspace has its one tile at full size" % tag,
                   n == 1 and tile_is_whole(),
                   "tiled %d, tile rect %s" % (n, tuple(pane.rect()[k] for k in "xywh")))

        sink("D2 hide")
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})  # hide
        left_tiling("D2 sunk scratchpad hidden")
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})  # show: a float
        left_tiling("D2 shown again")
        check_drawn("D2 shown again", sp)

        sink("D2 summon")
        mcp.call("teruwm_switch_workspace", {"workspace": other})
        time.sleep(0.2)
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})  # follow-me
        left_tiling("D2 sunk scratchpad summoned on another workspace")

        sink("D2 drag")
        r = sp.rect()
        gx, gy = r["x"] + r["w"] // 2, r["y"] + r["h"] // 2
        mcp.call("teruwm_test_drag", {"from_x": gx, "from_y": gy,
                                      "to_x": gx + cw, "to_y": gy + ch,
                                      "super": True, "button": BTN_LEFT})
        left_tiling("D2 sunk scratchpad dragged out")
        check_drawn("D2 dragged out", sp)

        # ── E: hot restart re-creates both panes from the restart blob ──
        # The new image re-registers each pane; a pane whose buffer is not
        # registered would be drawn at the scene origin, wherever its tile is.
        # The scratchpad is left shown: restore parks it, then a toggle
        # brings it back.
        mcp.call("teruwm_restart")
        for _ in range(50):
            time.sleep(0.2)
            if comp.proc.poll() is not None:
                raise AssertionError("teruwm exited during the restart (rc %d)"
                                     % comp.proc.returncode)
            try:
                ids = [w["id"] for w in mcp.call_json("teruwm_list_windows")]
            except (OSError, ValueError, RuntimeError):
                continue
            if nid in ids and sp.nid in ids:
                break
        else:
            raise AssertionError("the panes did not come back after the restart")
        time.sleep(0.5)
        comp.log.flush()
        with open(comp.log_path) as f:
            m = re.search(r"restored (\d+)/(\d+) panes", f.read())
        assert m and m.group(1) == m.group(2) == "2", \
            "the restart did not restore both panes: %s" % (m and m.group(0))
        check_drawn("E after restart, tiled pane", pane)
        mcp.call("teruwm_scratchpad", {"name": "fdtest"})
        time.sleep(0.4)
        check_drawn("E after restart, scratchpad shown", sp)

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
    print("PASS — a terminal pane is drawn where the registry says, and mouse "
          "reports follow the drawn pane")
    return 0


if __name__ == "__main__":
    sys.exit(main())
