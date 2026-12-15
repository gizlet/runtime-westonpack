#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-westonpack from gizlet.toml, runtime-meta.json, and Debian locks."""

import hashlib
import json
import os
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path
import sys
import tomllib



def _checked(condition, detail):
    if not condition:
        raise SystemExit(f"invalid development G31 pair: {detail}")


def _unique(items):
    _checked(len(dict(items)) == len(items), "duplicate JSON key")
    return dict(items)


def _digest(data):
    return hashlib.sha256(data).hexdigest()


def _stage_g31(source: Path, component: str, destination: Path):
    """Recheck both archives before installing one of the two runtime layers."""
    _checked(component in ("runtime", "weston"), "unknown component")
    raw = (source / "graphics.json").read_bytes()
    pin = (source / "graphics.sha256").read_text().strip()
    _checked(_digest(raw) == pin, "manifest pin mismatch")
    doc = json.loads(raw, object_pairs_hook=_unique)
    _checked(doc["schema"] == 1 and doc["qualification"] == "development" and
             doc["target"] == "aarch64-unknown-linux-gnu", "wrong manifest identity")
    files = doc["files"]
    vendor = "libGLX_g31.so.0"
    core = "libg31_core.so.1"
    libs = {core, "libEGL_g31.so.0", "libgbm.so.1", "libvulkan_g31.so"}
    abi = {entry["soname"]: entry for entry in doc["abi"]}
    _checked(len(doc["abi"]) == 5 and set(abi) == libs | {vendor}, "unexpected ABI set")
    notice = "share/doc/g31/NOTICE"
    egl = "share/glvnd/egl_vendor.d/50_g31.json"
    vk = "share/vulkan/icd.d/g31_icd.json"
    expected = {
        "runtime": {"lib/" + name for name in libs} | {notice, egl, vk},
        "weston": {"lib/" + vendor, notice},
    }
    content = {}
    for part, names in expected.items():
        archive = source / f"g31-{part}-aarch64.tar"
        _checked(_digest(archive.read_bytes()) == files[archive.name], f"{part} archive digest")
        _checked({k for k in files if k.startswith(part + "/")} ==
                 {part + "/" + k for k in names}, f"{part} file list")
        content[part] = {}
        with tarfile.open(archive, "r:") as tree:
            for entry in tree:
                name = entry.name
                _checked(name in names and name not in content[part] and
                         entry.type == tarfile.REGTYPE and not entry.sparse and
                         0 < entry.size <= archive.stat().st_size, f"unexpected entry {name}")
                data = tree.extractfile(entry).read()
                _checked(_digest(data) == files[part + "/" + name], f"{name} digest")
                content[part][name] = data
        _checked(set(content[part]) == names, f"{part} incomplete")
    _checked(content["runtime"][notice] == content["weston"][notice], "notice mismatch")
    for name, icd in [(egl, {"library_path": "libEGL_g31.so.0"}),
                      (vk, {"library_path": "../../../lib/libvulkan_g31.so", "api_version": "1.0.0"})]:
        parsed = json.loads(content["runtime"][name], object_pairs_hook=_unique)
        _checked(parsed == {"file_format_version": "1.0.0", "ICD": icd}, name)
    with tempfile.TemporaryDirectory() as tmp:
        for name in sorted(libs | {vendor}):
            layer = "weston" if name == vendor else "runtime"
            data = content[layer]["lib/" + name]
            _checked(data[:6] == b"\x7fELF\x02\x01" and data[16:20] == b"\x03\x00\xb7\x00", name)
            path = Path(tmp) / name
            path.write_bytes(data)
            info = subprocess.check_output(["readelf", "-dnW", path], text=True, env={**os.environ, "LC_ALL":"C"})
            needed = re.findall(r"\(NEEDED\).*\[(.*?)\]", info)
            _checked(re.findall(r"\(SONAME\).*\[(.*?)\]", info) == [name] and
                     re.findall(r"Build ID: ([0-9a-f]+)", info) == [abi[name]["build_id"]] and
                     sorted(needed) == sorted(abi[name]["needed"]) and
                     (core in needed) == (name != core) and
                     not any("mesa" in dep or "gallium" in dep for dep in needed) and
                     "(RPATH)" not in info and "(RUNPATH)" not in info, f"ELF identity {name}")
            exports = subprocess.check_output(["nm", "-D", "--defined-only", path], text=True)
            symbols = sorted(line.split()[-1] for line in exports.splitlines())
            _checked(symbols == sorted(abi[name]["symbols"]), f"exports {name}")
            if name == vendor:
                _checked(symbols == ["__glx_Main"], "GLVND GLX entry")
            if name == core:
                _checked(symbols == ["g31_get_api_v1"], "private core entry")

    runtime = content["runtime"]
    runtime["share/doc/g31/graphics.json"] = raw
    weston = {
        "usr/lib/aarch64-linux-gnu/" + vendor: content["weston"]["lib/" + vendor],
        "usr/share/doc/g31/copyright": content["weston"][notice],
        "usr/share/doc/g31/graphics.json": raw,
    }
    if component == "weston":
        # Embed trusted checksums into this package's wrapper. Verification on
        # the handheld needs only sha256sum and the visible runtime roots.
        wrapper = destination / "westonwrap.sh"
        text = wrapper.read_text()
        for variable, value in [
            ("G31_GENERATION", pin),
            ("G31_RUNTIME", "".join(f"{_digest(data)}  {key}\n" for key, data in sorted(runtime.items()))),
            ("G31_WESTON", "".join(f"{_digest(data)}  {key}\n" for key, data in sorted(weston.items()))),
        ]:
            marker = f"{variable}=''"
            _checked(text.count(marker) == 1, f"missing wrapper marker {variable}")
            text = text.replace(marker, f"{variable}='{value}'")
        wrapper.write_text(text)
    for name, data in (weston if component == "weston" else runtime).items():
        path = destination / name
        _checked(not path.is_symlink() and not path.exists(), f"duplicate output {name}")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

def main() -> None:
    if len(sys.argv) == 5 and sys.argv[1] == "--stage-g31":
        source = Path(sys.argv[2])
        _stage_g31(source, sys.argv[3], Path(sys.argv[4]))
        return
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
    generation = meta.get("g31_manifest_sha256")
    if generation is not None:
        _checked(re.fullmatch("[0-9a-f]{64}", generation), "bad generation")
        vendor_lines = [
            "at run time. This development image includes Debian GLVND and the G31 GLX vendor.",
            f"The matched G31 manifest has SHA-256 `{generation}`.",
            "The driver notices and source checksums are in `usr/share/doc/g31/copyright`.",
        ]
        source_lines = [
            "This test-only image has no release or distribution authorization.",
            "Keep the pinned Debian source list and the original G31 archives with the test record.",
        ]
    else:
        vendor_lines = [
            "at run time. `libGL.so.1`, `libGLX.so.0`, and `libGLX_mesa.so.0` (absent from Runtime 1)",
            "are included from the exact same `forky` snapshot (`26.2.8-2`) so `Xwayland` and X11/GLX",
            "apps bridge directly into Runtime 1's `libgallium-26.2.8-2.so` and Panfrost DRI drivers.",
        ]
        source_lines = [
            f"The complete corresponding source archive is attached to {release} as",
            f"`{spec['id']}-{version}-source.tar`, containing every pinned Debian `{suite}` source",
            "package listed below plus this repository's Bazel definitions, `westonwrap.sh`,",
            "`weston.ini`, and packaging scripts.",
        ]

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
        *vendor_lines,
        "Full license texts are embedded inside `runtime.sqfs` under `/usr/share/doc/<package>/copyright`.",
        "",
        "## Gizlet components",
        "",
        "- **westonwrap.sh, weston.ini, Bazel & packaging scripts**: MIT License (`https://github.com/gizlet/runtime-westonpack`)",
        "",
        "## Corresponding source",
        "",
        *source_lines,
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
        if generation and p["name"] in ("libgbm1", "libegl-mesa0", "mesa-libgallium"):
            continue
        if p["name"] in baseline:
            lines.append(f"| {p['name']} | {p['version']} |")

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
