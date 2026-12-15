#!/bin/sh
# Assembles io.gizlet.runtime-westonpack runtime.sqfs from locked Debian forky
# 20261208T000000Z .deb packages, excluding all Runtime 1 system libraries
# (libc6, Mesa EGL/GLES/GBM/DRM/Gallium/DRI/LLVM, ALSA, SDL2, etc.), pruning
# unused Weston backends and demos, installing westonwrap.sh and weston.ini,
# asserting zero forbidden libraries and zero absolute symlinks, and recording
# runtime-meta.json for NOTICE.md and corresponding source collection.
set -eu

out=$1
meta_out=$2
variant=${3:-mesa}
case "$variant" in
    mesa) vendor=libGLX_mesa.so.0 ;;
    g31-dev) vendor=libGLX_g31.so.0 ;;
    *) exit 2 ;;
esac
rootfs=/tmp/weston-rootfs
mkdir -p "$rootfs"

# Unpack only non-Runtime-1 Debian packages (keeping libx11-6 / libx11-data /
# libx11-xcb1 for PortMaster X11 compatibility and X11 locale/XErrorDB data,
# and libgl1 / libglx0 / libglx-mesa0 which are absent from
# Runtime 1 and bridge XWayland/GLX directly to Runtime 1's libgallium-26.2.8-2.so).
python3 - "$rootfs" /tmp/sources.list /tmp/unpacked.pkgs "$variant" <<'PY'
import pathlib, subprocess, sys

rootfs = pathlib.Path(sys.argv[1])
sources_out = pathlib.Path(sys.argv[2])
pkgs_out = pathlib.Path(sys.argv[3])

# Packages already shipped in Gizlet OS Runtime 1 (gizlet/os/runtime/packages.lock.json)
# or Debian packaging/init scripts unneeded in a runtime squashfs.
SKIP_PACKAGES = {
    # glibc & GCC runtime (Runtime 1)
    "gcc-16-base",
    "libatomic1",
    "libc-gconv-modules-extra",
    "libc6",
    "libgcc-s1",
    "libstdc++6",
    # Mesa EGL/GLES/GBM/DRM/DRI/Gallium/Vulkan/LLVM/glvnd core (Runtime 1)
    "libdrm-amdgpu1",
    "libdrm-common",
    "libdrm2",
    "libegl-mesa0",
    "libegl1",
    "libgbm1",
    "libgl1-mesa-dri",
    "libgles2",
    "libglvnd0",
    "libllvm22",
    "libvulkan1",
    "libz3-4",
    "mesa-libgallium",
    # ALSA & SDL (Runtime 1)
    "libasound2-data",
    "libasound2-plugin-bluez",
    "libasound2t64",
    "libsdl2-2.0-0",
    # Base libraries already in Runtime 1
    "libblkid1",
    "libbrotli1",
    "libbsd0",
    "libbz2-1.0",
    "libcap2",
    "libcom-err2",
    "libdbus-1-3",
    "libdisplay-info3",
    "libedit2",
    "libelf1t64",
    "libexpat1",
    "libffi8",
    "libfreetype6",
    "libglib2.0-0t64",
    "libgssapi-krb5-2",
    "libgudev-1.0-0",
    "libjpeg62-turbo",
    "libk5crypto3",
    "libkeyutils1",
    "libkrb5-3",
    "libkrb5support0",
    "libmd0",
    "libmount1",
    "libopengl0",
    "libpcre2-8-0",
    "libpng16-16t64",
    "libselinux1",
    "libsensors-config",
    "libsensors5",
    "libsharpyuv0",
    "libssl3t64",
    "libsystemd0",
    "libtinfo6",
    "libudev1",
    "libwayland-client0",
    "libwebp7",
    "libwebpmux3",
    "libxau6",
    "libxcb-dri3-0",
    "libxcb-present0",
    "libxcb-randr0",
    "libxcb-shm0",
    "libxcb-sync1",
    "libxcb-xfixes0",
    "libxcb1",
    "libxdmcp6",
    "libxml2-16",
    "libxshmfence1",
    "libzstd1",
    "openssl-provider-legacy",
    "zlib1g",
    # Debian maintainer/init glue not needed inside runtime.sqfs
    "debconf",
    "lsb-base",
    "sysvinit-utils",
    "x11-common",
}

if sys.argv[4] == "g31-dev":
    SKIP_PACKAGES.add("libglx-mesa0")

sources = set()
unpacked = []
for deb in sorted(pathlib.Path("/in/debs").glob("*.deb")):
    pkg = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Package"], text=True).strip()
    ver = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Version"], text=True).strip()
    src_raw = subprocess.check_output(["dpkg-deb", "-f", str(deb), "Source"], text=True).strip()
    if src_raw:
        src_name, _, rest = src_raw.partition(" ")
        src_ver = rest.strip("()") or ver
    else:
        src_name, src_ver = pkg, ver
    if pkg in SKIP_PACKAGES or src_name == "glibc":
        continue
    subprocess.check_call(["dpkg-deb", "-x", str(deb), str(rootfs)])
    sources.add(f"{src_name}={src_ver}")
    unpacked.append(f"{pkg}={ver}")

sources_out.write_text("".join(f"{s}\n" for s in sorted(sources)), encoding="utf-8")
pkgs_out.write_text("".join(f"{p}\n" for p in sorted(unpacked)), encoding="utf-8")
PY

# Prune unused Weston remote/desktop backends, demo binaries, and unneeded XKB GUI tools
# whose optional dependencies (FreeRDP, NeatVNC, PipeWire, Lua, LCMS2, libXaw/libXt) are
# intentionally excluded to keep runtime.sqfs lean and free of unresolved symbols.
rm -f \
    "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16/rdp-backend.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16/vnc-backend.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16/pipewire-backend.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16/x11-backend.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/libweston-16/color-lcms.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/weston/lua-shell.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/weston/ivi-shell.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/weston/hmi-controller.so" \
    "$rootfs/usr/lib/aarch64-linux-gnu/weston/systemd-notify.so" \
    "$rootfs/usr/libexec/shell.lua" \
    "$rootfs/usr/libexec/weston-ivi-shell-user-interface" \
    "$rootfs/usr/libexec/weston-simple-im" \
    "$rootfs/etc/pam.d/weston-remote-access" \
    "$rootfs/usr/bin/xkbvleds" \
    "$rootfs/usr/bin/xkbwatch" \
    "$rootfs/usr/bin/xkbbell" \
    "$rootfs/usr/bin/xkbevd" \
    "$rootfs/usr/bin/xkbprint"

# Remove Weston demo client binaries (keep usr/bin/weston itself).
for bin in "$rootfs"/usr/bin/weston-*; do
    [ -e "$bin" ] || continue
    rm -f "$bin"
done

# Strip man pages, pkgconfig, changelogs, systemd units, init scripts, and bug scripts
# while keeping every package's copyright file under /usr/share/doc/<pkg>/copyright.
rm -rf \
    "$rootfs/usr/share/man" \
    "$rootfs/usr/share/info" \
    "$rootfs/usr/share/bug" \
    "$rootfs/usr/share/lintian" \
    "$rootfs/usr/share/applications" \
    "$rootfs/usr/share/wayland-sessions" \
    "$rootfs/usr/share/pkgconfig" \
    "$rootfs/usr/lib/aarch64-linux-gnu/pkgconfig" \
    "$rootfs/usr/lib/systemd" \
    "$rootfs/etc/init.d" \
    "$rootfs/etc/default" \
    "$rootfs/lib/udev" \
    "$rootfs/usr/lib/udev"
find "$rootfs/usr/share/doc" -mindepth 2 -maxdepth 2 ! -name copyright -exec rm -rf {} + 2>/dev/null || true

# Defensive strip of any forbidden Runtime 1 system libraries.
find "$rootfs" \( -type f -o -type l \) \( \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libutil.so*' -o -name 'libanl.so*' -o -name 'libBrokenLocale.so*' -o \
    -name 'libnss_*.so*' -o -name 'libnsl*.so*' -o -name 'libthread_db*.so*' -o \
    -name 'libstdc++*' -o -name 'libgcc_s*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o -name 'libg31_core*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o -name 'libvulkan*' -o \
    -name 'libwayland-client*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' \
\) -delete
rm -rf \
    "$rootfs/usr/lib/aarch64-linux-gnu/dri" \
    "$rootfs/usr/lib/aarch64-linux-gnu/gbm" \
    "$rootfs/usr/lib/aarch64-linux-gnu/gconv" \
    "$rootfs/usr/lib/aarch64-linux-gnu/alsa-lib" \
    "$rootfs/usr/share/alsa" \
    "$rootfs/usr/share/glvnd"

# Normalize any absolute symlinks from Debian packages into relative symlinks
# so runtime.sqfs is 100% relocatable when mounted at any $weston_dir.
python3 - "$rootfs" <<'PY'
import os, pathlib, sys

rootfs = pathlib.Path(sys.argv[1])
for path in sorted(rootfs.rglob("*")):
    if not path.is_symlink():
        continue
    target = os.readlink(path)
    if target.startswith("/"):
        abs_target = rootfs / target.lstrip("/")
        rel = os.path.relpath(abs_target, start=path.parent)
        path.unlink()
        path.symlink_to(rel)
PY

# Make Xwayland resolve `xkbcomp` through $PATH instead of hardcoded /usr/bin/xkbcomp.
# In xwayland 24.1.15 xkb/ddxLoad.c, RunXkbComp guards `if ((ld >= lps) && ...)` so an
# empty XkbBinDirectory ("") emits `"xkbcomp" ...` via /bin/sh $PATH lookup, allowing
# westonwrap.sh to provide a Runtime 1-aware xkbcomp wrapper regardless of mount path.
python3 - "$rootfs/usr/bin/Xwayland" <<'PY'
import pathlib, sys

xw = pathlib.Path(sys.argv[1])
data = xw.read_bytes()
needle = b"\x00/usr/bin\x00"
count = data.count(needle)
if count != 1:
    raise SystemExit(f"Expected exactly 1 NUL-delimited /usr/bin literal in Xwayland, found {count}")
patched = data.replace(needle, b"\x00" * len(needle), 1)
assert len(patched) == len(data)
xw.write_bytes(patched)
PY

# Install westonwrap.sh, weston.ini, fontconfig pointing to Runtime 1 fonts,
# PortMaster compatibility symlinks, and package copyright notice.
mkdir -p \
    "$rootfs/bin" \
    "$rootfs/etc/xdg/weston" \
    "$rootfs/etc/fonts" \
    "$rootfs/usr/share/doc/runtime-westonpack"

install -m 0755 /in/overlay/westonwrap.sh "$rootfs/westonwrap.sh"
install -m 0644 /in/overlay/weston.ini "$rootfs/weston.ini"
install -m 0644 /in/overlay/fonts.conf "$rootfs/etc/fonts/fonts.conf"
install -m 0644 /in/notices/runtime-westonpack "$rootfs/usr/share/doc/runtime-westonpack/copyright"

ln -sf ../westonwrap.sh "$rootfs/bin/westonwrap.sh"
ln -sf ../../westonwrap.sh "$rootfs/usr/bin/westonwrap.sh"
ln -sf ../../../weston.ini "$rootfs/etc/xdg/weston/weston.ini"
ln -sf ../usr/bin/weston "$rootfs/bin/weston"
ln -sf ../usr/bin/Xwayland "$rootfs/bin/Xwayland"
ln -sf usr/lib/aarch64-linux-gnu "$rootfs/lib_aarch64"

if [ "$variant" = g31-dev ]; then
    python3 -IB /in/g31/notice.py --stage-g31 /in/g31 weston "$rootfs"
    test ! -e "$rootfs/usr/lib/aarch64-linux-gnu/libGLX_mesa.so.0"
fi
chmod -R u-s,g-s "$rootfs"

# Verify zero forbidden Runtime 1 system libraries exist in runtime.sqfs.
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
if [ -n "$forbidden" ]; then
    echo "ERROR: forbidden Runtime 1 libraries present in runtime.sqfs:" >&2
    echo "$forbidden" >&2
    exit 1
fi

# Verify zero absolute symlinks remain.
abs_links=$(find "$rootfs" -type l -lname '/*')
if [ -n "$abs_links" ]; then
    echo "ERROR: absolute symlinks present in runtime.sqfs:" >&2
    echo "$abs_links" >&2
    exit 1
fi

# Verify required files exist.
for req in \
    westonwrap.sh \
    weston.ini \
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
    [ -e "$rootfs/$req" ] || { echo "ERROR: missing required file $req in runtime.sqfs" >&2; exit 1; }
done

# Emit runtime-meta.json (sources, unpacked packages, and extracted licenses).
mkdir -p "$(dirname "/out/$meta_out")"
python3 - "$rootfs" /tmp/sources.list /tmp/unpacked.pkgs "/out/$meta_out" <<'PY'
import json, pathlib, re, sys

rootfs = pathlib.Path(sys.argv[1])
sources = [l.strip() for l in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines() if l.strip()]
unpacked = [l.strip() for l in pathlib.Path(sys.argv[3]).read_text(encoding="utf-8").splitlines() if l.strip()]
doc_dir = rootfs / "usr/share/doc"
installed = []
if doc_dir.is_dir():
    for pkg_dir in sorted(p for p in doc_dir.iterdir() if p.is_dir()):
        cfile = pkg_dir / "copyright"
        found = []
        if cfile.is_file():
            for m in re.finditer(r"^License:\s*(\S.*)$", cfile.read_text(errors="replace"), re.M):
                name = m.group(1).strip()
                if name not in found:
                    found.append(name)
        installed.append({"package": pkg_dir.name, "licenses": ", ".join(found[:6])})

meta = {"sources": sources, "packages": unpacked, "installed": installed}
graphics = doc_dir / "g31/graphics.json"
if graphics.exists():
    import hashlib
    meta["g31_manifest_sha256"] = hashlib.sha256(graphics.read_bytes()).hexdigest()
pathlib.Path(sys.argv[4]).write_text(
    json.dumps(meta, indent=2, sort_keys=True) + "\n",
    encoding="utf-8",
)
PY

epoch=$SOURCE_DATE_EPOCH
find "$rootfs" -exec touch -h -d "@$epoch" {} +
unset SOURCE_DATE_EPOCH
mkdir -p "$(dirname "/out/$out")"
mksquashfs "$rootfs" "/out/$out" -comp zstd -b 256K -all-root -noappend -no-xattrs \
    -all-time "$epoch" -mkfs-time "$epoch" -no-progress -quiet
