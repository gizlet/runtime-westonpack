# runtime-westonpack

`io.gizlet.runtime-westonpack`: Weston 16 + XWayland + libseat/seatd and the PortMaster-compatible `westonwrap.sh`, shipped as a Schema 3 `kind = "runtime"` package (`runtime = 1`, `rootfs = "runtime.sqfs"`, tier `lite`). It is mount-only: `gizlet.toml` sets no `entry` and no `runtimes`, only `mount_names = ["weston_pkg_0.2.squashfs", "weston_pkg_0.3.squashfs", "weston.squashfs"]` for legacy PortMaster ports. See `README.md` for details.

## Consumers
- Runner runtimes find this runtime's root in `GIZLET_RUNTIMES_JSON` (entry with `id == "io.gizlet.runtime-westonpack"`), falling back to `/run/gizlet/mnt/io.gizlet.runtime-westonpack`. They then run `/bin/sh <root>/westonwrap.sh drm gl kiosk system <Runtime 1 loader> <app args...>`:
  - `runtime-godot4` declares `runtimes = ["github.com/gizlet/runtime-westonpack"]` itself, so Godot apps get this runtime transitively. It wraps by default, but not with `--no-weston` or a headless Godot flag.
  - `runtime-box64 --weston` and `runtime-mono --desktop-gl` require the app's own `gizlet.toml` to declare `runtimes = ["github.com/gizlet/runtime-westonpack"]`. Mono also sets `SDL_VIDEO_GL_DRIVER` to `<root>/usr/lib/aarch64-linux-gnu/libGL.so.1`.
- Keep these paths and the 4-argument form stable: `westonwrap.sh` at the rootfs root (with `bin/` and `usr/bin/` symlinks to it) and `usr/lib/aarch64-linux-gnu/libGL.so.1`. `runtime/package_weston.sh` fails if any required file is missing.

## `westonwrap.sh` contract
- Call forms: `<backend> <renderer> <shell> <gl_library> [ENV=VAL ...] [cmd [args...]]`, `<backend> [...]`, `<weston_dir> <weston_bin> [...]`, `-- [...]`, `cleanup`.
  - Backends: `drm`, `headless`, `auto`, `wayland`. `auto` (and `drm` when no DRM device or seatd socket is usable) falls back to headless.
  - With no command, Weston stays running (detached mode) and `$XDG_RUNTIME_DIR/westonwrap/active.env` records `WAYLAND_DISPLAY`, `DISPLAY` and `XAUTHORITY`.
- Environment it reads:
  - Runtime and session: `GIZLET_RUNTIME_1`, `GIZLET_SAVE_DIR`, `XDG_RUNTIME_DIR`
  - Weston defaults: `WESTON_BACKEND`, `WESTON_RENDERER`, `WESTON_SHELL`, `WESTON_GL_LIB`, `WESTON_DISABLE_XWAYLAND`, `WESTON_HEADLESS_WIDTH`/`HEIGHT`, `WESTON_NO_HEADLESS_INPUT`
  - Wrapper behaviour: `WESTONWRAP_STATE_DIR`, `WESTONWRAP_HEADLESS_FALLBACK`
  - Seat: `LIBSEAT_BACKEND`, `SEATD_SOCK`, `SEATD_VTBOUND`
  - PortMaster: `WRAPPED_LIBRARY_PATH`, `WRAPPED_LIBRARY_PATH_PANFROST`, `WRAPPED_PRELOAD`, `WRAPPED_PATH`, `CRUSTY_RESOLUTION`, `CRUSTY_SHOW_CURSOR`
- What the wrapped app gets:
  - `WAYLAND_DISPLAY`. When XWayland is up, also `DISPLAY` and `XAUTHORITY`; the Xauthority file holds a private per-session MIT-MAGIC-COOKIE-1.
  - `LD_LIBRARY_PATH`, in this order: `gl4es` (when selected and present), `WRAPPED_LIBRARY_PATH`, `WRAPPED_LIBRARY_PATH_PANFROST`, the caller's `LD_LIBRARY_PATH`, then this runtime's libraries. `westonwrap.sh` never injects `$GIZLET_RUNTIME_1/lib` into `LD_LIBRARY_PATH` (host binaries and `gizlet-run` use the host glibc, while `gizlet-run` prepends Runtime 1's `lib` via `$GIZLET_RUNTIME_1/lib/ld-linux-aarch64.so.1 --library-path`; `runtime-pm` already places `$GIZLET_RUNTIME_1/lib` first in the caller's `LD_LIBRARY_PATH`).
  - `__EGL_VENDOR_LIBRARY_DIRS`, `LIBGL_DRIVERS_PATH`, `GBM_BACKENDS_PATH` and `VK_DRIVER_FILES`, defaulting to paths inside Runtime 1.
  - `XKB_CONFIG_ROOT` and `FONTCONFIG_FILE`, pointing inside this runtime.

## Invariants
- **Runtime 1 sharing**: Runtime 1 is `${GIZLET_RUNTIME_1:-/data/device/runtime/1}`; nothing else is probed. Weston, Xwayland, xkbcomp and weston-desktop-shell run through `$GIZLET_RUNTIME_1/lib/ld-linux-aarch64.so.1 --library-path …`. Runtime 1's contents are listed in gizlet/os `runtime/README.md`.
- **No duplicate system libraries**: `package_weston.sh` strips, then fails the build on, any of these in `runtime.sqfs`:
  - glibc libraries and `ld-linux-aarch64.so*`
  - `libstdc++`, `libgcc_s`
  - `libEGL*`, `libGLES*`, `libGLdispatch*`, `libglvnd*`, `libOpenGL*`
  - `libgbm*`, `libdrm*`, `libgallium*`, `libglapi*`, `libLLVM*`, `libvulkan*`
  - `libwayland-client*`, `libasound*`, `libSDL*`
  - `libpng16*`, `libfreetype*`, `libjpeg*`
  - the `dri/`, `gbm/`, `gconv/` and `alsa-lib/` directories

  The GL libraries it does ship are GLVND `libGL.so.1` and `libGLX.so.0` (absent from Runtime 1) and Debian's `libGLX_mesa.so.0`. The image may not contain absolute symlinks or setuid/setgid files.
- **Execution model / non-root**: there is no container or namespace. `westonwrap.sh` runs in the caller's process under the caller's per-app UID, and must not need a passwd entry, root, `CAP_SYS_ADMIN` or `/dev/uinput`.
  - `XDG_RUNTIME_DIR` (mode `0700`) comes from `$XDG_RUNTIME_DIR`, then `$GIZLET_SAVE_DIR/.weston-run`, then `/tmp`.
  - `LIBSEAT_BACKEND` falls back in this order: seatd, builtin (`SEATD_VTBOUND=0`), noop.
  - On EXIT/INT/TERM/HUP it tears down the Weston and app process trees (SIGTERM, then SIGKILL) and leaves no orphans.
  - `runtime/smoke_weston.sh` (`//runtime:weston_smoke_test`) runs inside `:bookworm-root` (Debian 12 glibc 2.36 host vs. Debian forky glibc 2.43 Runtime 1) and checks all of this as UID 20001 with `NoNewPrivs: 1`, including cross-glibc Wayland, XWayland/`xkbcomp`, desktop shell, and a child that ignores SIGTERM.
- **Build**: build and test only through Bazel. `MODULE.bazel` depends on `gizlet_os`, which provides `debian_rootfs` and `krun_action`. Builds run the same way on macOS (libkrun) and `ubuntu-24.04-arm` CI; never run bare `mmdebstrap`.
  - The Debian `forky` arm64 snapshot in `debian/{weston,runtime1,forky-test}` must match gizlet/os `runtime/packages.json`. `scripts/test_packaging.py` pins the snapshot value, so update it together with the lockfiles.
  - `debian/runtime1` only builds the Runtime 1 test fixture.
  - Validate with `./scripts/ci.sh`, which runs `./scripts/dev.sh test`, `package`, `smoke` and `sources`.
- **Compliance**: the `.gzl` ships `NOTICE.md`. `dev.sh sources` writes `dist/sources/io.gizlet.runtime-westonpack-<version>-NOTICE.md` and `-source.tar`.
