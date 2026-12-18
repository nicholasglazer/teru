# Dependencies

teru and teruwm are built from one source tree and have no Zig package
dependencies (`build.zig.zon` declares none). Everything they use falls into
four groups: the Zig toolchain, system libraries they link, vendored C/Zig
code checked into the tree, and external programs they launch at runtime.
This page lists each one, the version we build against, and why it is there.
For the module layout see [ARCHITECTURE.md](ARCHITECTURE.md).

## Zig toolchain

| Item | Value | Where it is set |
|---|---|---|
| Minimum Zig | `0.17.0-dev.1509` | `build.zig.zon` (`.minimum_zig_version`) |
| Verified Zig | `0.17.0-dev.2122+3e15e99e6` (2026-10-31); earlier `dev.1946` (2026-09-01) | Arch package `zig-master-bin` |
| Stable Zig | **0.16.0 does not build this project** | — |

Install `zig-master-bin` (it provides `zig-unstable` on Arch), not `zig`.
The `zig` package on Arch is 0.16 and fails.

### Toolchain workarounds

Both are optional and self-disarming. Run `./tools/fix-crt.sh --check` to see
whether they are needed on the current toolchain.

- `tools/fix-crt.sh` — GCC 15+ `.sframe` CRT relocation gap. It probes a bare
  `zig build-exe -lc`, and when that links it deletes its generated
  `.cache/crt-fix-all/libc.txt`, so the Makefile's `$(CRT_FIX_FLAG)` expands to
  nothing. A stale `libc.txt` once broke every target at once after a Zig schema
  change (2026-09-01). If a build fails with `libc installation is missing crt
  directory`, run `./tools/fix-crt.sh --check`.
- `tools/zig-lib-fix.sh` — prints an extra `zig build` argument that points at
  the Zig lib directory. The Makefile calls it as `$$(./tools/zig-lib-fix.sh)`.

A bare `zig build` is the supported invocation; do not pass `--libc` by hand.

## System libraries (linked)

Verified with `readelf -d` on ReleaseFast binaries and with `pkg-config` on the
build host. Versions are the ones this tree was last built against.

| Library | pkg-config | Built against | Used by | Purpose |
|---|---|---:|---|---|
| libxkbcommon | `xkbcommon` | 1.13.2 | teru, teruwm | keysym → UTF-8 / keymap translation |
| libxcb + xcb-shm | `xcb`, `xcb-shm` | 1.17.0 | teru (`-Dx11`) | X11 window + SHM pixel upload |
| libwayland-client | `wayland-client` | 1.26.0 | teru (`-Dwayland`) | Wayland client backend |
| wlroots 0.18 | `wlroots-0.18` | 0.18.3 | teruwm | the compositor framework (backend, scene graph, seat, xwayland, output mgmt) |
| libwayland-server | `wayland-server` | 1.26.0 | teruwm | protocol server, event loop |
| pixman-1 | `pixman-1` | 0.46.4 | teruwm | pixel regions and format handling used by wlroots |
| libinput | `input` (link name) | 1.32.0 | teruwm | input device events (wlroots backend) |
| libc | — | glibc | all | everything else |

Notes:
- teruwm links `pixman-1` and `libinput` **directly** (build.zig lines 234, 239),
  not only through wlroots, because the C glue and the event code reference them.
- teruwm does **not** link libxcb. XWayland runs as a separate process that
  wlroots launches; teruwm talks to it over the X11 socket, not via libxcb.
- Windows builds link `user32`, `gdi32`, `kernel32`, `shell32`, `imm32`
  (no X11 or Wayland).
- macOS builds use AppKit, CoreGraphics and Carbon frameworks.

### Build flags that drop libraries

| Flag | Effect |
|---|---|
| `-Dx11=false` | teru without libxcb / xcb-shm |
| `-Dwayland=false` | teru without libwayland-client |
| `-Dcompositor=true` | adds teruwm (requires wlroots-0.18, wayland-server, pixman-1, libinput) |

`teruwmctl` (the MCP client tool) links only libc.

### Installing on Arch

| Package | Provides |
|---|---|
| `wlroots0.18` (0.18.3-1 on this machine) | `wlroots-0.18` pkg-config + `.so`. teruwm links it, so do not remove it even though it looks like an orphan. |
| `libxkbcommon`, `libxcb`, `libpixman`, `libinput`, `wayland` | the rest (`-devel` variants on Fedora, `-dev` on Debian) |

Verify: `pkg-config --exists wlroots-0.18 && echo ok`.

## Vendored code (in-tree)

Everything under `vendor/` is compiled in; no downloads happen at build time.

| File | Origin | Compiled into | Notes |
|---|---|---|---|
| `stb_truetype.h`, `stb_truetype.c` | upstream stb, public domain | teru, teruwm | font rasterization for `render/FontAtlas.zig`. The only font library used. |
| `xdg-shell.xml` → `xdg-shell-protocol.{c,h}` | generated from wayland-protocols | teruwm | xdg-shell server side |
| `xdg-shell-client-protocol.h` | generated | — | **currently unreferenced** by `build.zig` or `src/`. Candidate for removal after a check. |
| `tearing-control-v1-protocol.h` | generated from wayland-protocols | teruwm | `wp_tearing_control_v1` (tearing / VRR control for fullscreen clients) |
| `pointer-constraints-unstable-v1-protocol.h` | generated | teruwm | pointer lock / confine |
| `cursor-shape-v1-protocol.h` | generated | teruwm | `wp_cursor_shape_v1` |
| `wlr-output-power-management-unstable-v1-protocol.h` | generated | teruwm | DPMS-style output power control |
| `miozu-wlr-glue.c` | this project | teruwm | C accessors for wlroots struct fields that Zig's `extern` cannot reach cleanly (see `.claude/rules/compositor.md`) |
| `klava/` (`klava.zig`, `keysym.zig`, `keysym_unicode.zig`) | upstream klava v0.1.0 (`7fe9a61`) | teruwm only (imported as the `klava` module by `miozu_mod` and the wm test module) | keystroke-display (keys OSD) engine, copied from `~/code/workbench/foss/klava`. Re-sync per `vendor/klava/VENDORED.md`. |

FreeType, fontconfig, OpenGL, EGL, GTK and Vulkan are **not** used. The
renderer is CPU-only (see the dependency invariant in `CLAUDE.md`).

## External programs (runtime, exec'd)

Not linked; launched when a feature needs them.

| Program | Platform | Used for |
|---|---|---|
| `xclip` / `wl-copy` (`wl-clipboard`) | Linux | clipboard copy/paste (`core/Clipboard.zig`) |
| `pbcopy` / `pbpaste` | macOS | clipboard |
| Win32 clipboard API | Windows | clipboard |
| `xdg-open` | Linux | open URLs |
| `open` | macOS | open URLs |
| `ShellExecuteW` | Windows | open URLs |

## Adding a dependency

The project rule is **no new dependencies without discussion** (CLAUDE.md,
"Key rules"). Binary size and the zero-GPU property depend on it. Prefer std
or code in-tree. Any addition must update this file and the table in
[ARCHITECTURE.md](ARCHITECTURE.md#dependencies).
