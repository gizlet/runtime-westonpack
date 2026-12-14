# gizlet/runtime-westonpack

Shared lightweight **Weston + XWayland + `westonwrap.sh`** ARM64 runtime (`io.gizlet.runtime-westonpack`) for Gizlet OS (`Runtime 1`).

Built with **Bazel + `@gizlet_os`** (`debian_rootfs` + `krun_action`) against Debian `forky` arm64 snapshot `20261208T000000Z`, matching Gizlet OS `Runtime 1` Mesa 26.2 Panfrost and glibc 2.43.

This revision requires Runtime 1 from Gizlet OS v0.12.3 or later for OpenGL (`libOpenGL.so.0`, [Gizlet OS #223](https://github.com/gizlet/os/pull/223)). Runtime 1 also provides `libjpeg.so.62`, `libpng16.so.16` and `libfreetype.so.6`. Update the system runtime before installing this revision on an older card. The ARM64 smoke test loads the shared libraries from the Runtime 1 fixture.

## Highlights

- **Schema 3 `kind = "runtime"`** with `runtime = 1` and PortMaster mount aliases:
  - `weston_pkg_0.2.squashfs`
  - `weston_pkg_0.3.squashfs`
  - `weston.squashfs`
- **Zero duplicate Runtime 1 system libraries**: excludes `libc6`, `ld-linux-aarch64.so.1`, `libstdc++6`, `libgcc_s`, Mesa EGL/GLES/GBM/DRM/Gallium/DRI/LLVM, `libwayland-client`, ALSA (`libasound`), and `libSDL2`. Ships `libGL.so.1` / `libGLX.so.0` / `libGLX_mesa.so.0` (absent from Runtime 1) from the exact same `26.2.8-2` Mesa build so `Xwayland` and X11/GLX apps link directly to Runtime 1's `libgallium-26.2.8-2.so`.
- **Non-root compatible (`gizlet/os#180`)**: runs cleanly under unprivileged per-app UIDs (`20000+`) with `NoNewPrivileges` and no `/etc/passwd` entry. Places `XDG_RUNTIME_DIR` (`0700`) under `$XDG_RUNTIME_DIR`, `$GIZLET_SAVE_DIR`, or `/tmp`, selects `LIBSEAT_BACKEND` without root (`seatd` socket -> `builtin` with `SEATD_VTBOUND=0` -> `noop`), and traps `EXIT`/`INT`/`TERM`/`HUP` to tear down Weston and XWayland with zero orphan processes.
- **PortMaster `westonwrap.sh` CLI compatibility**:
  - `westonwrap.sh <backend> <renderer> <shell> <gl_library> [ENV=VAL ...] [cmd [args...]]`
  - `westonwrap.sh <backend> [ENV=VAL ...] [cmd [args...]]`
  - `westonwrap.sh <weston_dir> <weston_bin> [ENV=VAL ...] <cmd> [args...]`
  - `westonwrap.sh cleanup`
  - Supports `WRAPPED_LIBRARY_PATH`, `WRAPPED_LIBRARY_PATH_PANFROST`, `WRAPPED_PRELOAD`, `WRAPPED_PATH`, `WESTON_HEADLESS_WIDTH`/`HEIGHT`, `CRUSTY_RESOLUTION`, `CRUSTY_SHOW_CURSOR`.

## Build, Test, and Package

```sh
./scripts/dev.sh test
./scripts/dev.sh package
./scripts/dev.sh smoke
./scripts/dev.sh sources
```

Or run the complete CI pipeline:

```sh
./scripts/ci.sh
```
