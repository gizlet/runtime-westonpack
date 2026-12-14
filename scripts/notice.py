#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-westonpack from gizlet.toml, runtime-meta.json, and Debian locks."""

import json
from pathlib import Path
import sys
import tomllib


def main() -> None:
    if len(sys.argv) != 5:
        sys.exit(f"usage: {sys.argv[0]} PROJECT_DIR RUNTIME_META_JSON VERSION OUTPUT_MD")

    project = Path(sys.argv[1]).resolve()
    meta_path = Path(sys.argv[2])
    version = sys.argv[3]
    output = Path(sys.argv[4])

    spec = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    weston_lock = json.loads((project / "debian/weston/packages.lock.json").read_text(encoding="utf-8"))
    rt1_lock = json.loads((project / "debian/runtime1/packages.lock.json").read_text(encoding="utf-8"))

    pkg = spec["packages"][0]
    mount_names = ", ".join(f"`{name}`" for name in pkg.get("mount_names", []))
    snapshot = weston_lock["snapshot"]
    suite = weston_lock["suite"]
    release = f"https://github.com/gizlet/runtime-westonpack/releases/tag/v{version}"

    sources: list[str] = meta.get("sources", [])
    installed: list[dict[str, str]] = meta.get("installed", [])

    lines = [
        f"# {spec['name']} ({spec['id']}) {version}: notices",
        "",
        f"This package provides the Gizlet Schema 3 shared runtime `{spec['id']}`",
        f"(mount aliases: {mount_names}), assembled for `aarch64-unknown-linux-gnu` from",
        f"Debian `{suite}` snapshot `{snapshot}`",
        f"(`https://snapshot.debian.org/archive/debian/{snapshot}/`), plus the MIT-licensed",
        "`westonwrap.sh` PortMaster launcher wrapper and `weston.ini` configuration.",
        "",
        "## Runtime 1 alignment & excluded libraries",
        "",
        "Runtime 1 supplies `libopengl0`, `libfreetype6`, `libjpeg62-turbo`, `libpng16-16t64`.",
        "",
        "`runtime.sqfs` excludes `libc6`, `ld-linux-aarch64.so.1`, `libstdc++6`, `libgcc_s`,",
        "Mesa core/EGL/GLES/GBM/DRM/Gallium/DRI/LLVM (`libEGL*`, `libGLES*`, `libGLdispatch*`,",
        "`libgbm*`, `libdrm*`, `libgallium*`, `libLLVM*`, `dri/*`, `gbm/*`, `libvulkan*`),",
        "`libwayland-client*`, ALSA (`libasound*`), and `libSDL2*`, reusing Gizlet OS `Runtime 1`",
        "at run time. `libGL.so.1`, `libGLX.so.0`, and `libGLX_mesa.so.0` (absent from Runtime 1)",
        "are included from the exact same `forky` snapshot (`26.2.8-2`) so `Xwayland` and X11/GLX",
        "apps bridge directly into Runtime 1's `libgallium-26.2.8-2.so` and Panfrost DRI drivers.",
        "Full license texts are embedded inside `runtime.sqfs` under `/usr/share/doc/<package>/copyright`.",
        "",
        "## Gizlet components",
        "",
        "- **westonwrap.sh, weston.ini, Bazel & packaging scripts**: MIT License (`https://github.com/gizlet/runtime-westonpack`)",
        "",
        "## Corresponding source",
        "",
        f"The complete corresponding source archive is attached to {release} as",
        f"`{spec['id']}-{version}-source.tar`, containing every pinned Debian `{suite}` source",
        "package listed below plus this repository's Bazel definitions, `westonwrap.sh`,",
        "`weston.ini`, and packaging scripts.",
        "",
        "| Debian source package | Version |",
        "| --- | --- |",
    ]
    for entry in sources:
        name, _, ver = entry.partition("=")
        lines.append(f"| {name} | {ver} |")

    lines += [
        "",
        "## Installed packages and their licenses",
        "",
        "| Package | Licenses (from its copyright file) |",
        "| --- | --- |",
    ]
    for item in installed:
        pkg_name = item["package"]
        lic = item.get("licenses") or "see its copyright file"
        lines.append(f"| {pkg_name} | {lic} |")

    lines += [
        "",
        "## Runtime 1 ABI baseline packages (not bundled in `runtime.sqfs`)",
        "",
        "| Package | Version |",
        "| --- | --- |",
    ]
    baseline = (
        "libc6",
        "libdrm2",
        "libfreetype6",
        "libjpeg62-turbo",
        "libopengl0",
        "libpng16-16t64",
        "libegl1",
        "libegl-mesa0",
        "libgbm1",
        "libgles2",
        "libglvnd0",
        "libwayland-client0",
        "mesa-libgallium",
        "libasound2t64",
    )
    for p in rt1_lock["packages"]:
        if p["name"] in baseline:
            lines.append(f"| {p['name']} | {p['version']} |")

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
