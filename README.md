# gizlet/runtime-westonpack

Shared lightweight **Weston + XWayland + `westonwrap.sh`** ARM64 runtime (`io.gizlet.runtime-westonpack`) for Gizlet OS (`Runtime 1`).

It is a support-only runtime: `gizlet.toml` sets no `entry`, so it cannot be used as a `runner`. Apps and other runtimes declare it in `runtimes` and start their program through `westonwrap.sh` to get a Wayland/XWayland session with desktop OpenGL.

Built with **Bazel + `@gizlet_os`** (`debian_rootfs` + `krun_action`) from locked Debian `forky` arm64 packages. The snapshot follows gizlet/os `runtime/packages.json`.

Requires Runtime 1 from Gizlet OS 0.12.3 or later, which provides OpenGL (`libOpenGL.so.0`), `libjpeg.so.62`, `libpng16.so.16` and `libfreetype.so.6`. The ARM64 smoke test loads the shared libraries from the Runtime 1 fixture.

## Using it

Godot 4 apps get this runtime transitively from `runtime-godot4`. With `runtime-box64 --weston` or `runtime-mono --desktop-gl`, the app declares it itself:

```toml
[[packages]]
target = "aarch64-unknown-linux-gnu"
tier = "lite"
runner = "github.com/gizlet/runtime-box64"
entry = "game.x86_64"
args = ["--weston"]
runtimes = ["github.com/gizlet/runtime-westonpack"]
```

A native launcher (`bin/launch`) that declares `runtimes = ["github.com/gizlet/runtime-westonpack"]` finds the runtime's root in `GIZLET_RUNTIMES_JSON` (or `/run/gizlet/mnt/io.gizlet.runtime-westonpack`) and runs:

```sh
<weston>/westonwrap.sh drm gl kiosk system "$GIZLET_RUNTIME_1/bin/gizlet-run" <target> [args...]
```

See the [runtime guide](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/runtimes.md) and [porting guide](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/porting.md) for the full picture.

`mount_names` (`weston_pkg_0.2.squashfs`, `weston_pkg_0.3.squashfs`, `weston.squashfs`) is kept only as legacy compatibility for existing PortMaster ports.

## `westonwrap.sh`

PortMaster-compatible call forms:

- `westonwrap.sh <backend> <renderer> <shell> <gl_library> [ENV=VAL ...] [cmd [args...]]`
- `westonwrap.sh <backend> [ENV=VAL ...] [cmd [args...]]`
- `westonwrap.sh <weston_dir> <weston_bin> [ENV=VAL ...] <cmd> [args...]`
- `westonwrap.sh -- [ENV=VAL ...] <cmd> [args...]`
- `westonwrap.sh cleanup`

It runs in the caller's process under the per-app UID (no root, no passwd entry, `NoNewPrivileges`), picks a writable `XDG_RUNTIME_DIR` and a rootless `LIBSEAT_BACKEND`, falls back to headless when DRM is unusable, and tears down Weston, XWayland and the app on exit. The environment it reads and exports is listed in [AGENTS.md](AGENTS.md#westonwrapsh-contract).

## What `runtime.sqfs` contains

- Weston 16 (DRM and headless backends, GL renderer, kiosk and desktop shells), XWayland, `xkbcomp`, `wayland-info`, `seatd` / `libseat`, `libinput`, `libxkbcommon` and XKB data
- X11 client libraries for PortMaster X11 compatibility
- GLVND `libGL.so.1` and `libGLX.so.0` (Runtime 1 has no desktop GLX entry points) and Debian's `libGLX_mesa.so.0`, for XWayland and X11/GLX apps
- `westonwrap.sh` at the root (with `bin/` and `usr/bin/` symlinks), `weston.ini`, and a fontconfig file pointing at Runtime 1 fonts

It ships no library that Runtime 1 already provides (glibc, Mesa EGL/GLES/GBM/DRM, ALSA, SDL, …); the build fails if one slips in. Invariants for contributors: [AGENTS.md](AGENTS.md).

## Build, Test, and Package

```sh
./scripts/dev.sh build
./scripts/dev.sh test
./scripts/dev.sh package
./scripts/dev.sh smoke
./scripts/dev.sh sources
```

Or run the complete CI pipeline:

```sh
./scripts/ci.sh
```
