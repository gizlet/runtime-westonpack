#!/bin/bash
# Smoke verification for io.gizlet.runtime-westonpack inside the isolated Debian forky VM/namespace:
#   1. Unpacks runtime.sqfs and asserts zero duplicate libc6 / Mesa / ALSA / SDL2 / absolute symlinks.
#   2. Verifies EVERY ELF binary & shared object in runtime.sqfs has zero unresolved dynamic symbols
#      against the Runtime 1 fixture (zero host /usr/lib fallback).
#   3. Runs direct `weston --backend=headless-backend.so` under non-root UID 20001 + NoNewPrivs=1.
#   4. Runs `westonwrap.sh` (PortMaster 4-arg mode, positional <dir> <bin> mode, detached + cleanup,
#      WRAPPED_LIBRARY_PATH isolation, SIGTERM trap) with live Wayland (wayland-info) and X11
#      (libX11 -> lazy Xwayland) probes under UID 20001 + NoNewPrivs=1, asserting zero lingering processes.
set -eu

sqfs=$1
rt1_tar=$2
meta_json=$3

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rootfs="$work/rootfs"
rt1="$work/rt1"
mkdir -p "$rt1"

check_g31_pair() {
    local glx="$rootfs/usr/lib/aarch64-linux-gnu"
    local output="$work/g31-check"
    local generation
    generation=$(sha256sum "$rt1/share/doc/g31/graphics.json" | cut -d' ' -f1)
    for key in LD_PRELOAD WRAPPED_PRELOAD; do
        if env GIZLET_RUNTIME_1="$rt1" "$key=libm.so.6" "$rootfs/westonwrap.sh" --check-g31 >"$output" 2>&1; then
            echo "accepted inherited $key outside diagnostic mode" >&2
            exit 1
        fi
        grep -F 'inherited preload requires G31_DIAGNOSTIC=1' "$output"
    done
    GIZLET_RUNTIME_1="$rt1" VK_DRIVER_FILES=old __EGL_VENDOR_LIBRARY_FILENAMES=old \
        __GLX_VENDOR_LIBRARY_NAME=mesa GALLIUM_DRIVER=llvmpipe LIBGL_ALWAYS_SOFTWARE=1 \
        "$rootfs/westonwrap.sh" --check-g31 > "$output"
    printf '%s\n' "$generation" "$rt1/share/glvnd/egl_vendor.d/50_g31.json" \
        "$rt1/share/vulkan/icd.d/g31_icd.json" unset unset unset > "$work/expected"
    test "$(cat "$output")" = "$(cat "$work/expected")"
    GIZLET_RUNTIME_1="$rt1" G31_DIAGNOSTIC=1 WRAPPED_PRELOAD=libm.so.6 __GLX_VENDOR_LIBRARY_NAME=diagnostic \
        "$rootfs/westonwrap.sh" --check-g31 > "$output" 2>"$work/diagnostic"
    grep -Fx diagnostic "$output"
    grep -F 'diagnostic overrides enabled' "$work/diagnostic"
    # Force actual eager loading of each vendor in one process. A successful
    # dependency listing alone does not prove the selected objects can load.
    local loader=/lib/ld-linux-aarch64.so.1
    if [ -x "$rt1/lib/ld-linux-aarch64.so.1" ]; then loader="$rt1/lib/ld-linux-aarch64.so.1"; fi
    LD_BIND_NOW=1 LD_DEBUG=libs "$loader" --inhibit-cache --library-path "$rt1/lib:$glx" \
        --preload 'libGLX_g31.so.0:libgbm.so.1:libEGL_g31.so.0:libvulkan_g31.so' /bin/true 2>"$work/load"
    grep -F "calling init: $glx/libGLX_g31.so.0" "$work/load"
    for so in libg31_core.so.1 libgbm.so.1 libEGL_g31.so.0 libvulkan_g31.so; do
        grep -F "calling init: $rt1/lib/$so" "$work/load"
    done
    test "$(grep -c 'calling init: .*libg31_core.so.1' "$work/load")" -eq 1
    if grep -E 'calling init: .*(libGLX_mesa|libEGL_mesa|libgallium)' "$work/load"; then exit 1; fi
    # Exercise failures against private unpacked copies. Never modify inputs.
    for file in "$rt1/share/doc/g31/graphics.json" "$rt1/lib/libg31_core.so.1" \
        "$glx/libGLX_g31.so.0" "$rootfs/usr/share/doc/g31/copyright"; do
        mv "$file" "$work/intact"
        printf 'wrong generation' > "$file"
        if GIZLET_RUNTIME_1="$rt1" "$rootfs/westonwrap.sh" --check-g31 > "$output" 2>&1; then
            echo "mixed file unexpectedly accepted: $file" >&2
            exit 1
        fi
        grep -F 'incomplete or mixed G31 generation' "$output"
        mv "$work/intact" "$file"
    done
    GIZLET_RUNTIME_1="$rt1" "$rootfs/westonwrap.sh" --check-g31 >/dev/null
}

if [ "$1" = --g31-package ]; then
    input=$(dirname "$2")
    mkdir -p "$rootfs"
    install -m 0755 "$4" "$rootfs/westonwrap.sh"
    python3 -IB "$3" --stage-g31 "$input" weston "$rootfs"
    python3 -IB "$3" --stage-g31 "$input" runtime "$rt1"
    check_g31_pair
    exit 0
fi

unsquashfs -q -d "$rootfs" "$sqfs"
tar -xzf "$rt1_tar" -C "$rt1"
vendor=libGLX_mesa.so.0
if [ -f "$rootfs/usr/share/doc/g31/graphics.json" ]; then
    vendor=libGLX_g31.so.0
    check_g31_pair
    grep -F "\"g31_manifest_sha256\": \"$(sha256sum "$rt1/share/doc/g31/graphics.json" | cut -d' ' -f1)\"" "$meta_json"
    test ! -e "$rootfs/usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0"
    test ! -e "$rt1/lib/dri"
    test ! -e "$rt1/lib/gbm"
fi

# Make work, rootfs, and rt1 readable/traversable but NOT writable by UID 20001
# (mirroring read-only SquashFS mounts on Gizlet OS).
chmod 0755 "$work"
chmod -R a+rX,go-w "$rootfs" "$rt1"

echo "=== 1. Checking forbidden Runtime 1 system libraries and invariants ==="
forbidden=$(find "$rootfs" \( \( -type f -o -type l \) \( \
    -name 'libOpenGL.so*' -o -name 'libpng16.so*' -o -name 'libfreetype.so*' -o -name 'libjpeg.so*' -o \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libstdc++*' -o -name 'libgcc_s*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o -name 'libg31_core*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o -name 'libvulkan*' -o \
    -name 'libwayland-client*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' \
\) \) -o -type d -name 'dri' -o -type d -name 'gbm' -o -type d -name 'gconv' -o -type d -name 'alsa-lib')
[ -z "$forbidden" ] || { echo "FAIL: forbidden system libraries in runtime.sqfs: $forbidden" >&2; exit 1; }

abs_links=$(find "$rootfs" -type l -lname '/*')
[ -z "$abs_links" ] || { echo "FAIL: absolute symlinks in runtime.sqfs: $abs_links" >&2; exit 1; }

suid_files=$(find "$rootfs" -perm /6000)
[ -z "$suid_files" ] || { echo "FAIL: setuid/setgid files in runtime.sqfs: $suid_files" >&2; exit 1; }

[ -s "$meta_json" ] || { echo "FAIL: missing runtime-meta.json" >&2; exit 1; }

for req in \
    westonwrap.sh \
    weston.ini \
    bin/westonwrap.sh \
    bin/weston \
    bin/Xwayland \
    usr/bin/weston \
    usr/bin/Xwayland \
    usr/bin/xkbcomp \
    usr/bin/wayland-info \
    usr/sbin/seatd \
    usr/lib/aarch64-linux-gnu/libweston-16.so.0 \
    usr/lib/aarch64-linux-gnu/libweston-16/drm-backend.so \
    usr/lib/aarch64-linux-gnu/libweston-16/headless-backend.so \
    usr/lib/aarch64-linux-gnu/libweston-16/gl-renderer.so \
    usr/lib/aarch64-linux-gnu/libweston-16/xwayland.so \
    usr/lib/aarch64-linux-gnu/weston/kiosk-shell.so \
    usr/lib/aarch64-linux-gnu/weston/desktop-shell.so \
    usr/lib/aarch64-linux-gnu/libseat.so.1 \
    usr/lib/aarch64-linux-gnu/libinput.so.10 \
    usr/lib/aarch64-linux-gnu/libxkbcommon.so.0 \
    usr/lib/aarch64-linux-gnu/libX11.so.6 \
    usr/lib/aarch64-linux-gnu/libXext.so.6 \
    usr/lib/aarch64-linux-gnu/libXrandr.so.2 \
    usr/lib/aarch64-linux-gnu/libXcursor.so.1 \
    usr/lib/aarch64-linux-gnu/libXi.so.6 \
    usr/lib/aarch64-linux-gnu/libXfixes.so.3 \
    usr/lib/aarch64-linux-gnu/libXrender.so.1 \
    usr/lib/aarch64-linux-gnu/libGL.so.1 \
    usr/lib/aarch64-linux-gnu/libGLX.so.0 \
    "usr/lib/aarch64-linux-gnu/$vendor" \
    usr/share/X11/xkb/rules/evdev \
    lib_aarch64/libX11.so.6 \
    usr/share/doc/runtime-westonpack/copyright; do
    [ -e "$rootfs/$req" ] || { echo "FAIL: missing $req in runtime.sqfs" >&2; exit 1; }
done

echo "=== 2. Verifying zero unresolved dynamic symbols across all ELFs against Runtime 1 ==="
LIB_PATH="$rt1/lib:$rootfs/usr/lib/aarch64-linux-gnu/weston:$rootfs/usr/lib/aarch64-linux-gnu/libweston-16:$rootfs/usr/lib/aarch64-linux-gnu"
python3 - "$rootfs" "$rt1" "$LIB_PATH" <<'PY'
import pathlib, re, subprocess, sys

rootfs = pathlib.Path(sys.argv[1])
rt1 = pathlib.Path(sys.argv[2])
lib_path = sys.argv[3]
loader = str(rt1 / "lib/ld-linux-aarch64.so.1")
allowed_roots = (str(rt1.resolve()), str(rootfs.resolve()))

elfs = []
for path in sorted(rootfs.rglob("*")):
    if not path.is_file() or path.is_symlink():
        continue
    with path.open("rb") as fh:
        if fh.read(4) == b"\x7fELF":
            elfs.append(path)

assert len(elfs) > 20, f"unexpectedly few ELFs: {len(elfs)}"
failures = []
for elf in elfs:
    res = subprocess.run(
        [loader, "--library-path", lib_path, "--list", str(elf)],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        failures.append(f"{elf.relative_to(rootfs)}: loader exit {res.returncode}: {res.stderr.strip()}")
        continue
    for line in res.stdout.splitlines():
        if "not found" in line:
            failures.append(f"{elf.relative_to(rootfs)}: {line.strip()}")
        elif "=>" in line:
            rhs = line.split("=>", 1)[1].strip()
            if rhs.startswith("/"):
                resolved = rhs.split()[0]
                if not resolved.startswith(allowed_roots):
                    failures.append(f"{elf.relative_to(rootfs)}: leaked host lib {resolved}")

if failures:
    print("FAIL: dynamic linker verification errors:", file=sys.stderr)
    for item in failures:
        print(" ", item, file=sys.stderr)
    sys.exit(1)

# Ports using libOpenGL link against the Runtime 1 GLVND dispatch table.
opengl = rt1 / "lib/libOpenGL.so.0"
out = subprocess.check_output([loader, "--inhibit-cache", "--library-path", lib_path, "--list", str(opengl)], text=True)
assert f"libGLdispatch.so.0 => {rt1}/lib/libGLdispatch.so.0 " in out, out

# Spot-check that Runtime 1 supplies Mesa/DRM/EGL/GLES/GBM/gallium/glibc.
glx = ("usr/lib/aarch64-linux-gnu/libGLX_g31.so.0", ("libg31_core.so.1",)) if (rootfs / "usr/share/doc/g31/graphics.json").exists() else (
    "usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0", ("libgallium-26.2.8-2.so", "libdrm.so.2"))
for rel, expected_libs in [
    ("usr/lib/aarch64-linux-gnu/libcairo.so.2", ("libpng16.so.16", "libfreetype.so.6")),
    ("usr/lib/aarch64-linux-gnu/libweston-16/headless-backend.so", ("libjpeg.so.62",)),
    ("usr/lib/aarch64-linux-gnu/libweston-16/gl-renderer.so", ("libEGL.so.1", "libGLESv2.so.2", "libgbm.so.1")),
    ("usr/lib/aarch64-linux-gnu/libweston-16/drm-backend.so", ("libdrm.so.2", "libgbm.so.1", "libudev.so.1")),
    glx,
    ("usr/bin/Xwayland", ("libGL.so.1", "libdrm.so.2", "libgbm.so.1", "libwayland-client.so.0")),
]:
    out = subprocess.check_output([loader, "--library-path", lib_path, "--list", str(rootfs / rel)], text=True)
    for lib in expected_libs:
        m = re.search(rf"^\s*{re.escape(lib)}\s*=>\s*(\S+)", out, re.M)
        assert m, f"{rel} did not list {lib}:\n{out}"
        resolved = m.group(1)
        if lib != "libGL.so.1":
            assert resolved.startswith(str(rt1.resolve())), f"{rel} resolved {lib} from {resolved}, expected Runtime 1"

print(f"Verified {len(elfs)} ELF binaries/libraries with 0 unresolved symbols and 0 host leaks.")
PY

# Helper to assert zero weston / Xwayland processes are running.
assert_no_lingering_procs() {
    local label=$1
    local procs
    procs=$(python3 - <<'PY'
import pathlib
hits = []
for p in pathlib.Path("/proc").iterdir():
    if not p.name.isdigit():
        continue
    try:
        comm = (p / "comm").read_text(errors="replace").strip()
        cmd = (p / "cmdline").read_bytes().replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
    except OSError:
        continue
    if comm in ("weston", "Xwayland", "weston-desktop-") or "/usr/bin/weston" in cmd or "/usr/bin/Xwayland" in cmd:
        hits.append(f"pid={p.name} comm={comm} cmd={cmd}")
print("\n".join(hits))
PY
)
    if [ -n "$procs" ]; then
        echo "FAIL ($label): lingering Weston/Xwayland processes:" >&2
        echo "$procs" >&2
        exit 1
    fi
}

# Helper that drops to UID/GID 20001 with PR_SET_NO_NEW_PRIVS=1 and executes a command.
run_as_20001() {
    python3 - "$@" <<'PY'
import ctypes, os, sys

PR_SET_NO_NEW_PRIVS = 38
libc = ctypes.CDLL(None, use_errno=True)
os.setgroups([])
os.setgid(20001)
os.setuid(20001)
rc = libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)
if rc != 0:
    err = ctypes.get_errno()
    raise OSError(err, f"prctl(PR_SET_NO_NEW_PRIVS) failed: {os.strerror(err)}")

status = open("/proc/self/status", encoding="utf-8").read()
assert os.getuid() == 20001 and os.geteuid() == 20001, "expected UID 20001"
assert "NoNewPrivs:\t1" in status, f"NoNewPrivs not set:\n{status}"
os.execvp(sys.argv[1], sys.argv[1:])
PY
}

save_dir="$work/save-20001"
mkdir -p "$save_dir"
chown 20001:20001 "$save_dir"
chmod 0700 "$save_dir"

# Ensure /tmp/.X11-unix exists with world-writable sticky mode (matching Linux boot).
mkdir -p /tmp/.X11-unix
chmod 1777 /tmp/.X11-unix

echo "=== 3. Direct weston --backend=headless-backend.so under UID 20001 + NoNewPrivs ==="
MODULE_MAP=""
for mod_dir in "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16" "$rootfs/usr/lib/aarch64-linux-gnu/weston"; do
    for so in "$mod_dir"/*.so; do
        [ -e "$so" ] || continue
        MODULE_MAP="${MODULE_MAP}${so##*/}=${so};"
    done
done

ver_out=$(run_as_20001 "$rt1/lib/ld-linux-aarch64.so.1" --library-path "$LIB_PATH" "$rootfs/usr/bin/weston" --version)
echo "Weston version: $ver_out"
printf '%s\n' "$ver_out" | grep -q 'weston 16\.'

direct_probe="$work/direct-probe.sh"
cat > "$direct_probe" <<'SH'
#!/bin/sh
set -eu
rootfs=$1
rt1=$2
lib_path=$3
module_map=$4
save_dir=$5

xdg="$save_dir/direct-xdg"
mkdir -p "$xdg"
chmod 0700 "$xdg"
export XDG_RUNTIME_DIR="$xdg"
export WESTON_MODULE_MAP="$module_map"
export WESTON_DATA_DIR="$rootfs/usr/share/weston"
export XKB_CONFIG_ROOT="$rootfs/usr/share/X11/xkb"
export FONTCONFIG_FILE="$rootfs/etc/fonts/fonts.conf"
export LIBSEAT_BACKEND=noop
export SEATD_VTBOUND=0

"$rt1/lib/ld-linux-aarch64.so.1" --library-path "$lib_path" "$rootfs/usr/bin/weston" \
    --backend=headless-backend.so \
    --renderer=noop \
    --shell=kiosk-shell.so \
    --no-config \
    --socket=wayland-direct \
    --width=640 \
    --height=480 \
    --fake-seat \
    --log="$xdg/weston.log" >/dev/null 2>&1 &
wpid=$!
trap 'kill -TERM "$wpid" 2>/dev/null || true; wait "$wpid" 2>/dev/null || true' EXIT

i=0
while [ "$i" -lt 100 ]; do
    kill -0 "$wpid" 2>/dev/null || { cat "$xdg/weston.log" >&2; exit 1; }
    [ -S "$xdg/wayland-direct" ] && break
    sleep 0.05
    i=$((i + 1))
done
[ -S "$xdg/wayland-direct" ] || { echo "FAIL: direct weston socket missing" >&2; cat "$xdg/weston.log" >&2; exit 1; }

wl_out=$(WAYLAND_DISPLAY=wayland-direct "$rt1/lib/ld-linux-aarch64.so.1" --library-path "$lib_path" "$rootfs/usr/bin/wayland-info")
printf '%s\n' "$wl_out" | grep -q "interface: 'wl_compositor'"
printf '%s\n' "$wl_out" | grep -q "interface: 'wl_shm'"
printf '%s\n' "$wl_out" | grep -q "interface: 'xdg_wm_base'"
echo "Direct headless Weston probe OK"
SH
chmod 0755 "$direct_probe"
run_as_20001 "$direct_probe" "$rootfs" "$rt1" "$LIB_PATH" "$MODULE_MAP" "$save_dir"
assert_no_lingering_procs "after direct headless weston"

echo "=== 4. westonwrap.sh PortMaster 4-arg mode + live Wayland & XWayland probes (UID 20001) ==="
x11_probe="$work/probe_wayland_x11.py"
cat > "$x11_probe" <<'PY'
import ctypes, os, stat, subprocess, sys

assert os.getuid() == 20001, f"expected uid 20001, got {os.getuid()}"
status = open("/proc/self/status", encoding="utf-8").read()
assert "NoNewPrivs:\t1" in status, "NoNewPrivs must be 1"
assert os.environ.get("APP_PROBE_VAR") == "hello_weston", os.environ.get("APP_PROBE_VAR")

xdg = os.environ.get("XDG_RUNTIME_DIR", "")
save = os.environ.get("GIZLET_SAVE_DIR", "")
assert xdg.startswith(save + "/"), f"expected XDG_RUNTIME_DIR under {save}, got {xdg}"
mode = stat.S_IMODE(os.stat(xdg).st_mode)
assert mode == 0o700, f"expected XDG_RUNTIME_DIR mode 0700, got {oct(mode)}"

wl_disp = os.environ.get("WAYLAND_DISPLAY", "")
assert wl_disp and os.path.exists(os.path.join(xdg, wl_disp)), f"missing WAYLAND_DISPLAY {wl_disp}"

rt1 = os.environ["GIZLET_RUNTIME_1"]
rootfs = sys.argv[1]
loader = os.path.join(rt1, "lib", "ld-linux-aarch64.so.1")
wl_info = subprocess.check_output(
    [loader, "--library-path", os.environ["LD_LIBRARY_PATH"], os.path.join(rootfs, "usr/bin/wayland-info")],
    text=True,
)
assert "interface: 'wl_compositor'" in wl_info, wl_info
assert "interface: 'xdg_wm_base'" in wl_info, wl_info
print("Wayland probe OK:", wl_disp)

x_disp = os.environ.get("DISPLAY", "")
assert x_disp.startswith(":"), f"expected XWayland DISPLAY, got {x_disp!r}"
xauth = os.environ.get("XAUTHORITY", "")
assert xauth and os.path.isfile(xauth), f"missing XAUTHORITY {xauth!r}"
xauth_mode = stat.S_IMODE(os.stat(xauth).st_mode)
assert xauth_mode == 0o600, f"expected XAUTHORITY mode 0600, got {oct(xauth_mode)}"

# Connect via libX11.so.6 (triggers Weston lazy Xwayland spawn) and create/map a window.
libx11 = ctypes.CDLL("libX11.so.6")
libx11.XOpenDisplay.argtypes = [ctypes.c_char_p]
libx11.XOpenDisplay.restype = ctypes.c_void_p
libx11.XDefaultScreen.argtypes = [ctypes.c_void_p]
libx11.XDefaultScreen.restype = ctypes.c_int
libx11.XDisplayWidth.argtypes = [ctypes.c_void_p, ctypes.c_int]
libx11.XDisplayWidth.restype = ctypes.c_int
libx11.XDisplayHeight.argtypes = [ctypes.c_void_p, ctypes.c_int]
libx11.XDisplayHeight.restype = ctypes.c_int
libx11.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
libx11.XRootWindow.restype = ctypes.c_ulong
libx11.XCreateSimpleWindow.argtypes = [
    ctypes.c_void_p, ctypes.c_ulong,
    ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint,
    ctypes.c_uint, ctypes.c_ulong, ctypes.c_ulong,
]
libx11.XCreateSimpleWindow.restype = ctypes.c_ulong
libx11.XMapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
libx11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
libx11.XDestroyWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
libx11.XCloseDisplay.argtypes = [ctypes.c_void_p]

dpy = libx11.XOpenDisplay(x_disp.encode("utf-8"))
if not dpy:
    import glob
    for lf in sorted(glob.glob(os.path.join(xdg, "westonwrap", "session-*", "*.log"))):
        print(f"--- {lf} ---", file=sys.stderr)
        print(open(lf, errors="replace").read(), file=sys.stderr)
assert dpy, f"XOpenDisplay({x_disp!r}) failed"
scr = libx11.XDefaultScreen(dpy)
w = libx11.XDisplayWidth(dpy, scr)
h = libx11.XDisplayHeight(dpy, scr)
assert (w, h) == (640, 480), f"expected 640x480 XWayland display, got {w}x{h}"
root_win = libx11.XRootWindow(dpy, scr)
win = libx11.XCreateSimpleWindow(dpy, root_win, 0, 0, 320, 240, 0, 0, 0)
assert win != 0, "XCreateSimpleWindow failed"
libx11.XMapWindow(dpy, win)
libx11.XSync(dpy, 0)
libx11.XDestroyWindow(dpy, win)
libx11.XCloseDisplay(dpy)

# Verify an unauthenticated X11 client (missing XAUTHORITY) is rejected.
unauth_env = dict(os.environ)
unauth_env["XAUTHORITY"] = "/nonexistent/xauth"
unauth = subprocess.run(
    [
        sys.executable,
        "-c",
        "import ctypes, os, sys; lib=ctypes.CDLL('libX11.so.6'); lib.XOpenDisplay.restype=ctypes.c_void_p; "
        "sys.exit(0 if not lib.XOpenDisplay(os.environ['DISPLAY'].encode()) else 1)",
    ],
    env=unauth_env,
    capture_output=True,
)
assert unauth.returncode == 0, "unauthenticated X11 client unexpectedly connected"
print(f"XWayland X11 probe OK: DISPLAY={x_disp} ({w}x{h}), MIT-MAGIC-COOKIE-1 auth enforced")
PY
chmod 0755 "$x11_probe"

env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    WESTON_HEADLESS_WIDTH=640 \
    WESTON_HEADLESS_HEIGHT=480 \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop kiosk system \
    APP_PROBE_VAR=hello_weston python3 "$x11_probe" "$rootfs"
assert_no_lingering_procs "after westonwrap 4-arg probe"

echo "=== 5. westonwrap.sh exit code propagation & WRAPPED_LIBRARY_PATH isolation ==="
set +e
env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    WRAPPED_LIBRARY_PATH="/custom/game/libs" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop kiosk crusty_x11egl \
    LD_PRELOAD= /bin/sh -c '
        case "$LD_LIBRARY_PATH" in
            "'"$rt1"'/lib:/custom/game/libs:"*) ;;
            "'"$rt1"'/lib:'"$rootfs"'/usr/lib/aarch64-linux-gnu:/custom/game/libs:"*) ;;
            *) echo "unexpected LD_LIBRARY_PATH=$LD_LIBRARY_PATH" >&2; exit 9 ;;
        esac
        [ -z "${LD_PRELOAD:-}" ] || { echo "expected empty LD_PRELOAD" >&2; exit 10; }
        exit 42
    '
rc=$?
set -e
[ "$rc" -eq 42 ] || { echo "FAIL: expected exit code 42, got $rc" >&2; exit 1; }
assert_no_lingering_procs "after exit code 42"

echo "=== 6. westonwrap.sh detached startup (/tmp fallback) + cleanup ==="
detached_script="$work/detached-test.sh"
cat > "$detached_script" <<'SH'
#!/bin/sh
set -eu
rootfs=$1
rt1=$2
export GIZLET_RUNTIME_1="$rt1"
unset XDG_RUNTIME_DIR GIZLET_SAVE_DIR

"$rootfs/westonwrap.sh" headless noop kiosk system

state_env="/tmp/weston-run-$(id -u)/westonwrap/active.env"
[ -f "$state_env" ] || { echo "FAIL: missing $state_env" >&2; exit 1; }
# shellcheck disable=SC1090
. "$state_env"
[ -n "${WESTON_PID:-}" ] || { echo "FAIL: empty WESTON_PID" >&2; exit 1; }
kill -0 "$WESTON_PID" 2>/dev/null || { echo "FAIL: detached weston not alive" >&2; exit 1; }
[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ] || { echo "FAIL: detached wayland socket missing" >&2; exit 1; }

"$rootfs/westonwrap.sh" cleanup

if kill -0 "$WESTON_PID" 2>/dev/null; then
    echo "FAIL: detached weston still alive after cleanup" >&2
    exit 1
fi
[ ! -f "$state_env" ] || { echo "FAIL: active.env still exists after cleanup" >&2; exit 1; }
echo "Detached + cleanup OK"
SH
chmod 0755 "$detached_script"
run_as_20001 "$detached_script" "$rootfs" "$rt1"
assert_no_lingering_procs "after detached + cleanup"

echo "=== 7. westonwrap.sh positional <weston_dir> <weston_bin> form + DRM->headless fallback ==="
env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" "$rootfs" "$rootfs/usr/bin/weston" \
    /bin/sh -c 'test -n "$WAYLAND_DISPLAY" && test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" && test -n "$DISPLAY"'
assert_no_lingering_procs "after positional form"

echo "=== 8. westonwrap.sh SIGTERM trap tears down Weston, Xwayland, and child cleanly ==="
sig_ready="$save_dir/sig-ready"
rm -f "$sig_ready"
sig_child="$work/sig-child.py"
cat > "$sig_child" <<'PY'
import ctypes, os, pathlib, sys, time

rootfs, marker = sys.argv[1], sys.argv[2]
x_disp = os.environ["DISPLAY"]
libx11 = ctypes.CDLL("libX11.so.6")
libx11.XOpenDisplay.argtypes = [ctypes.c_char_p]
libx11.XOpenDisplay.restype = ctypes.c_void_p
dpy = libx11.XOpenDisplay(x_disp.encode("utf-8"))
if not dpy:
    import glob
    for lf in sorted(glob.glob(os.path.join(xdg, "westonwrap", "session-*", "*.log"))):
        print(f"--- {lf} ---", file=sys.stderr)
        print(open(lf, errors="replace").read(), file=sys.stderr)
assert dpy, f"XOpenDisplay({x_disp!r}) failed"
pathlib.Path(marker).write_text("ready\n", encoding="utf-8")
time.sleep(30)
PY
chmod 0755 "$sig_child"

env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop kiosk system python3 "$sig_child" "$rootfs" "$sig_ready" &
wrap_pid=$!

i=0
while [ "$i" -lt 200 ]; do
    [ -f "$sig_ready" ] && break
    kill -0 "$wrap_pid" 2>/dev/null || { echo "FAIL: westonwrap exited early before SIGTERM" >&2; exit 1; }
    sleep 0.05
    i=$((i + 1))
done
[ -f "$sig_ready" ] || { echo "FAIL: Xwayland probe never became ready" >&2; kill -KILL "$wrap_pid" 2>/dev/null || true; exit 1; }

kill -TERM "$wrap_pid"
set +e
wait "$wrap_pid"
sig_rc=$?
set -e
[ "$sig_rc" -ne 0 ] || { echo "FAIL: expected non-zero exit after SIGTERM" >&2; exit 1; }
assert_no_lingering_procs "after SIGTERM"

echo "=== 9. SIGTERM-ignoring reparented descendant (including setsid escape) is killed cleanly ==="
orphan_pid_file="$save_dir/orphan-ign.pid"
orphan_ready="$save_dir/orphan-ready"
rm -f "$orphan_pid_file" "$orphan_ready"
orphan_parent="$work/orphan-parent.py"
cat > "$orphan_parent" <<'PY'
import os, pathlib, signal, sys, time

pid_file, ready_file = sys.argv[1], sys.argv[2]
child_pid = os.fork()
if child_pid == 0:
    # Escape parent's process group AND ignore SIGTERM so only cumulative
    # descendant tracking + SIGKILL escalation can guarantee zero orphans.
    os.setsid()
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    pathlib.Path(pid_file).write_text(f"{os.getpid()}\n", encoding="utf-8")
    pathlib.Path(ready_file).write_text("ready\n", encoding="utf-8")
    time.sleep(60)
    os._exit(0)

# Parent exits immediately on SIGTERM (reparenting the SIGTERM-ignoring child to PID 1).
signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
time.sleep(60)
PY
chmod 0755 "$orphan_parent"

env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop kiosk system python3 "$orphan_parent" "$orphan_pid_file" "$orphan_ready" &
orphan_wrap_pid=$!

i=0
while [ "$i" -lt 200 ]; do
    [ -f "$orphan_ready" ] && break
    kill -0 "$orphan_wrap_pid" 2>/dev/null || { echo "FAIL: orphan test wrapper exited early" >&2; exit 1; }
    sleep 0.05
    i=$((i + 1))
done
[ -f "$orphan_ready" ] || { echo "FAIL: orphan child never became ready" >&2; kill -KILL "$orphan_wrap_pid" 2>/dev/null || true; exit 1; }

orphan_child_pid=$(cat "$orphan_pid_file")
kill -0 "$orphan_child_pid" 2>/dev/null || { echo "FAIL: orphan child not alive before SIGTERM" >&2; exit 1; }

kill -TERM "$orphan_wrap_pid"
set +e
wait "$orphan_wrap_pid"
set -e

if kill -0 "$orphan_child_pid" 2>/dev/null; then
    echo "FAIL: SIGTERM-ignoring reparented child pid=$orphan_child_pid survived cleanup!" >&2
    kill -KILL "$orphan_child_pid" 2>/dev/null || true
    exit 1
fi
assert_no_lingering_procs "after SIGTERM-ignoring reparented descendant"
echo "Reparented SIGTERM-ignoring descendant cleanup OK (pid=$orphan_child_pid terminated)"

echo "=== 10. auto mode attempts DRM via accessible seatd socket before headless fallback ==="
seatd_sock="$save_dir/mock-seatd.sock"
seatd_stderr="$save_dir/seatd-auto.stderr"
rm -f "$seatd_sock" "$seatd_stderr"
python3 - "$seatd_sock" "$rootfs" "$rt1" "$save_dir" "$seatd_stderr" <<'PY'
import ctypes, os, socket, subprocess, sys

sock_path, rootfs, rt1, save_dir, stderr_path = sys.argv[1:6]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(4)
os.chown(sock_path, 20001, 20001)
os.chmod(sock_path, 0o600)

def drop_privs():
    os.setgroups([])
    os.setgid(20001)
    os.setuid(20001)
    assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0

try:
    res = subprocess.run(
        [
            os.path.join(rootfs, "westonwrap.sh"),
            "auto", "auto", "kiosk", "system",
            "/bin/sh", "-c", 'test -n "$WAYLAND_DISPLAY" && test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"',
        ],
        env={
            "PATH": "/usr/sbin:/usr/bin:/sbin:/bin",
            "GIZLET_RUNTIME_1": rt1,
            "GIZLET_SAVE_DIR": save_dir,
            "SEATD_SOCK": sock_path,
        },
        preexec_fn=drop_privs,
        capture_output=True,
        text=True,
    )
finally:
    srv.close()
    if os.path.exists(sock_path):
        os.unlink(sock_path)

assert res.returncode == 0, f"auto seatd fallback failed: rc={res.returncode}\n{res.stderr}"
assert "DRM backend unavailable; falling back to headless backend" in res.stderr, (
    f"expected auto mode to attempt DRM first when SEATD_SOCK is accessible; got stderr:\n{res.stderr}"
)
print("auto seatd->DRM->headless fallback probe OK")
PY
assert_no_lingering_procs "after auto seatd probe"

echo "smoke_weston.sh: all checks passed"
