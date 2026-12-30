#!/bin/bash
# Smoke verification for io.gizlet.runtime-westonpack inside the isolated Debian bookworm
# (glibc 2.36) VM/namespace against the Debian forky (glibc 2.43) Runtime 1 fixture:
#   1. Unpacks runtime.sqfs and asserts zero duplicate libc6 / Mesa / ALSA / SDL2 / absolute symlinks,
#      and verifies a cross-glibc host/Runtime 1 mismatch (negative control).
#   2. Verifies EVERY ELF binary & shared object in runtime.sqfs has zero unresolved dynamic symbols
#      against the Runtime 1 fixture (zero host /usr/lib fallback).
#   3. Runs direct `weston --backend=headless-backend.so` under non-root UID 20001 + NoNewPrivs=1.
#   4. Runs `westonwrap.sh` (PortMaster 4-arg mode, gizlet-run style wrapper, desktop shell,
#      positional <dir> <bin> mode, detached + cleanup, WRAPPED_LIBRARY_PATH/WRAPPED_PRELOAD
#      isolation, SIGTERM trap) with live Wayland (wayland-info) and X11 (Unix socket handshake ->
#      lazy Xwayland + xkbcomp) probes under UID 20001 + NoNewPrivs=1, asserting zero lingering processes.
set -eu

sqfs=$1
rt1_tar=$2
meta_json=$3

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rootfs="$work/rootfs"
rt1="$work/rt1"
mkdir -p "$rt1"

unsquashfs -q -d "$rootfs" "$sqfs"
tar -xzf "$rt1_tar" -C "$rt1"

# Make work, rootfs, and rt1 readable/traversable but NOT writable by UID 20001
# (mirroring read-only SquashFS mounts on Gizlet OS).
chmod 0755 "$work"
chmod -R a+rX,go-w "$rootfs" "$rt1"

echo "=== 0. Cross-glibc host vs Runtime 1 negative control ==="
# Prove this test VM has an older host glibc than Runtime 1 and that exporting
# $rt1/lib into LD_LIBRARY_PATH breaks host binaries (reproducing the #239 failure).
if cmp -s /lib/ld-linux-aarch64.so.1 "$rt1/lib/ld-linux-aarch64.so.1"; then
    echo "FAIL: expected host loader to differ from Runtime 1 loader in cross-glibc smoke test" >&2
    exit 1
fi
if LD_LIBRARY_PATH="$rt1/lib" /usr/bin/env true >/dev/null 2>&1; then
    echo "FAIL: expected LD_LIBRARY_PATH=$rt1/lib /usr/bin/env true to fail across glibc versions" >&2
    exit 1
fi
echo "Confirmed cross-glibc mismatch: host /usr/bin/env fails when LD_LIBRARY_PATH includes Runtime 1"

echo "=== 1. Checking forbidden Runtime 1 system libraries and invariants ==="
forbidden=$(find "$rootfs" \( \( -type f -o -type l \) \( \
    -name 'libOpenGL.so*' -o -name 'libpng16.so*' -o -name 'libfreetype.so*' -o -name 'libjpeg.so*' -o \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libstdc++*' -o -name 'libgcc_s*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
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
    usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0 \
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
for rel, expected_libs in [
    ("usr/lib/aarch64-linux-gnu/libcairo.so.2", ("libpng16.so.16", "libfreetype.so.6")),
    ("usr/lib/aarch64-linux-gnu/libweston-16/headless-backend.so", ("libjpeg.so.62",)),
    ("usr/lib/aarch64-linux-gnu/libweston-16/gl-renderer.so", ("libEGL.so.1", "libGLESv2.so.2", "libgbm.so.1")),
    ("usr/lib/aarch64-linux-gnu/libweston-16/drm-backend.so", ("libdrm.so.2", "libgbm.so.1", "libudev.so.1")),
    ("usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0", ("libgallium-26.2.8-2.so", "libdrm.so.2")),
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
import glob, os, socket, stat, struct, subprocess, sys

def read_xauth_cookie(path):
    data = open(path, "rb").read()
    pos = 0
    _family, = struct.unpack_from(">H", data, pos); pos += 2
    addr_len, = struct.unpack_from(">H", data, pos); pos += 2 + addr_len
    num_len, = struct.unpack_from(">H", data, pos); pos += 2 + num_len
    name_len, = struct.unpack_from(">H", data, pos); pos += 2
    name = data[pos:pos + name_len]; pos += name_len
    cookie_len, = struct.unpack_from(">H", data, pos); pos += 2
    cookie = data[pos:pos + cookie_len]
    return name, cookie

def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"short read from Xwayland: wanted {n}, got {len(buf)}")
        buf.extend(chunk)
    return bytes(buf)

def x11_connect(display, auth_name=b"", auth_data=b""):
    disp_num = display.lstrip(":").split(".", 1)[0]
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(10.0)
    sock.connect(f"/tmp/.X11-unix/X{disp_num}")
    pad_n = (-len(auth_name)) % 4
    pad_d = (-len(auth_data)) % 4
    req = (
        struct.pack("<BBHHHHH", ord("l"), 0, 11, 0, len(auth_name), len(auth_data), 0)
        + auth_name + (b"\x00" * pad_n)
        + auth_data + (b"\x00" * pad_d)
    )
    sock.sendall(req)
    hdr = recv_exact(sock, 8)
    status, reason_len, _maj, _min, extra_words = struct.unpack("<BBHHH", hdr)
    payload = recv_exact(sock, extra_words * 4)
    return sock, status, reason_len, payload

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
app_ld = os.environ.get("LD_LIBRARY_PATH", "")
rt1_lib = os.path.join(rt1, "lib")
assert rt1_lib not in app_ld.split(":"), f"LD_LIBRARY_PATH must not contain {rt1_lib}: {app_ld}"

# Run wayland-info the same way gizlet-run does: Runtime 1 lib/ first, then app LD_LIBRARY_PATH.
loader = os.path.join(rt1_lib, "ld-linux-aarch64.so.1")
wl_info = subprocess.check_output(
    [loader, "--library-path", f"{rt1_lib}:{app_ld}", os.path.join(rootfs, "usr/bin/wayland-info")],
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

# Connect over /tmp/.X11-unix/X<N> with the MIT-MAGIC-COOKIE-1 from XAUTHORITY
# (triggers lazy Xwayland + xkbcomp spawn across host glibc 2.36 / Runtime 1 glibc 2.43),
# verify 640x480 screen dimensions, and create/map/sync/destroy a real X11 window.
auth_name, auth_data = read_xauth_cookie(xauth)
assert auth_name == b"MIT-MAGIC-COOKIE-1" and len(auth_data) == 16
try:
    sock, xstatus, rlen, payload = x11_connect(x_disp, auth_name, auth_data)
except Exception:
    for lf in sorted(glob.glob(os.path.join(xdg, "westonwrap", "session-*", "*.log"))):
        print(f"--- {lf} ---", file=sys.stderr)
        print(open(lf, errors="replace").read(), file=sys.stderr)
    raise
if xstatus != 1:
    for lf in sorted(glob.glob(os.path.join(xdg, "westonwrap", "session-*", "*.log"))):
        print(f"--- {lf} ---", file=sys.stderr)
        print(open(lf, errors="replace").read(), file=sys.stderr)
    raise AssertionError(f"X11 Setup failed (status={xstatus}): {payload[:rlen]!r}")

_rel, rid_base, _rid_mask, _mbuf, vendor_len, _max_req, num_screens, num_formats = struct.unpack_from("<IIIIHHBB", payload, 0)
assert num_screens >= 1, f"expected >= 1 screen, got {num_screens}"
screen_off = 32 + vendor_len + ((-vendor_len) % 4) + num_formats * 8
root_win, _cmap, _wp, _bp, _imask, w, h = struct.unpack_from("<IIIIIHH", payload, screen_off)
assert (w, h) == (640, 480), f"expected 640x480 XWayland display, got {w}x{h}"

wid = rid_base + 1
sock.sendall(
    struct.pack("<BBHIIhhhhHHII", 1, 0, 8, wid, root_win, 0, 0, 320, 240, 0, 0, 0, 0)
    + struct.pack("<BBHI", 8, 0, 2, wid)
    + struct.pack("<BBH", 43, 0, 1)
)
sync_reply = recv_exact(sock, 32)
assert sync_reply[0] == 1, f"unexpected X11 reply/error after MapWindow: {sync_reply!r}"
sock.sendall(struct.pack("<BBHI", 4, 0, 2, wid) + struct.pack("<BBH", 43, 0, 1))
destroy_reply = recv_exact(sock, 32)
assert destroy_reply[0] == 1, f"unexpected X11 reply/error after DestroyWindow: {destroy_reply!r}"
sock.close()

# Verify an unauthenticated X11 client (no cookie) is rejected.
unauth_sock, unauth_status, _, _ = x11_connect(x_disp)
unauth_sock.close()
assert unauth_status == 0, f"unauthenticated X11 client unexpectedly got status={unauth_status}"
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

echo "=== 4b. westonwrap.sh gizlet-run style wrapper + desktop shell across glibc ==="
mock_gizlet_run="$work/mock-gizlet-run"
cat > "$mock_gizlet_run" <<'SH'
#!/bin/sh
# Host-linked /bin/sh simulating Runtime 1's bin/gizlet-run:
# must start without SIGBUS (no $RT1/lib in LD_LIBRARY_PATH) and prepend
# $RT1/lib ahead of caller LD_LIBRARY_PATH when invoking $RT1_LOADER.
set -eu
rt1=$GIZLET_RUNTIME_1
case ":${LD_LIBRARY_PATH:-}:" in
    *":$rt1/lib:"*) echo "FAIL: $rt1/lib leaked into gizlet-run LD_LIBRARY_PATH=$LD_LIBRARY_PATH" >&2; exit 21 ;;
esac
libpath="$rt1/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$rt1/lib/ld-linux-aarch64.so.1" --library-path "$libpath" "$@"
SH
chmod 0755 "$mock_gizlet_run"

wl_desktop_out=$(env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    WRAPPED_LIBRARY_PATH="/custom/runner/lib" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop desktop system \
    "$mock_gizlet_run" "$rootfs/usr/bin/wayland-info")
printf '%s\n' "$wl_desktop_out" | grep -q "interface: 'wl_compositor'"
printf '%s\n' "$wl_desktop_out" | grep -q "interface: 'xdg_wm_base'"
assert_no_lingering_procs "after gizlet-run + desktop shell probe"
echo "gizlet-run + desktop shell cross-glibc probe OK"

echo "=== 5. westonwrap.sh exit code propagation & WRAPPED_LIBRARY_PATH / WRAPPED_PRELOAD isolation ==="
set +e
env -i \
    PATH="/usr/sbin:/usr/bin:/sbin:/bin" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_SAVE_DIR="$save_dir" \
    LD_LIBRARY_PATH="/caller/priority/libs" \
    WRAPPED_LIBRARY_PATH="/custom/game/libs" \
    WRAPPED_PRELOAD="/nonexistent/app-only-preload.so" \
    python3 -c '
import ctypes, os, sys
os.setgroups([]); os.setgid(20001); os.setuid(20001)
assert ctypes.CDLL(None, use_errno=True).prctl(38, 1, 0, 0, 0) == 0
os.execvp(sys.argv[1], sys.argv[1:])
' "$rootfs/westonwrap.sh" headless noop kiosk crusty_x11egl \
    LD_PRELOAD= /bin/sh -c '
        case ":$LD_LIBRARY_PATH:" in
            *":'"$rt1"'/lib:"*) echo "unexpected Runtime 1 lib in LD_LIBRARY_PATH=$LD_LIBRARY_PATH" >&2; exit 8 ;;
        esac
        case "$LD_LIBRARY_PATH" in
            "/custom/game/libs:/caller/priority/libs:'"$rootfs"'/usr/lib/aarch64-linux-gnu/weston:"*) ;;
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
import glob, os, pathlib, socket, struct, sys, time

rootfs, marker = sys.argv[1], sys.argv[2]
xdg = os.environ.get("XDG_RUNTIME_DIR", "")
x_disp = os.environ["DISPLAY"]
xauth = open(os.environ["XAUTHORITY"], "rb").read()
pos = 2
addr_len, = struct.unpack_from(">H", xauth, pos); pos += 2 + addr_len
num_len, = struct.unpack_from(">H", xauth, pos); pos += 2 + num_len
name_len, = struct.unpack_from(">H", xauth, pos); pos += 2
auth_name = xauth[pos:pos + name_len]; pos += name_len
cookie_len, = struct.unpack_from(">H", xauth, pos); pos += 2
auth_data = xauth[pos:pos + cookie_len]

disp_num = x_disp.lstrip(":").split(".", 1)[0]
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(10.0)
sock.connect(f"/tmp/.X11-unix/X{disp_num}")
req = (
    struct.pack("<BBHHHHH", ord("l"), 0, 11, 0, len(auth_name), len(auth_data), 0)
    + auth_name + (b"\x00" * ((-len(auth_name)) % 4))
    + auth_data + (b"\x00" * ((-len(auth_data)) % 4))
)
sock.sendall(req)
hdr = bytearray()
while len(hdr) < 8:
    chunk = sock.recv(8 - len(hdr))
    if not chunk:
        break
    hdr.extend(chunk)
if len(hdr) < 8 or hdr[0] != 1:
    for lf in sorted(glob.glob(os.path.join(xdg, "westonwrap", "session-*", "*.log"))):
        print(f"--- {lf} ---", file=sys.stderr)
        print(open(lf, errors="replace").read(), file=sys.stderr)
    raise AssertionError(f"X11 Setup on {x_disp!r} failed: hdr={hdr!r}")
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
