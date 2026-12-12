#!/usr/bin/env python3
"""Collects pinned Debian forky corresponding sources and packaging files into dist/sources/."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import lzma
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import time
import tomllib
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

EPOCH = int(os.environ.get("SOURCE_DATE_EPOCH", "1795325029"))
IGNORE_DIRS = {".git", "dist", "target", ".cache", "build", "__pycache__"}


def fields(index: str):
    for paragraph in index.split("\n\n"):
        record: dict[str, str] = {}
        key = ""
        for line in paragraph.splitlines():
            if line.startswith((" ", "\t")) and key:
                record[key] += "\n" + line.strip()
            elif ":" in line:
                key, value = line.split(":", 1)
                record[key] = value.strip()
        if record:
            yield record


def read_bytes(url: str) -> bytes:
    last_err: Exception | None = None
    for attempt in range(6):
        try:
            req = Request(url, headers={"User-Agent": "gizlet-runtime-westonpack-sources/1.0"})
            with urlopen(req, timeout=120) as response:
                return response.read()
        except (HTTPError, URLError, TimeoutError) as err:
            last_err = err
            time.sleep(min(2**attempt, 20))
    raise RuntimeError(f"Failed fetching {url}: {last_err}")


def fetch_verified(url: str, sha256: str, destination: Path, cache_dir: Path | None = None) -> None:
    if cache_dir is not None:
        cache_dir.mkdir(parents=True, exist_ok=True)
        cached = cache_dir / destination.name
        if cached.is_file():
            with cached.open("rb") as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() == sha256:
                    shutil.copy2(cached, destination)
                    return

    last_err: Exception | None = None
    for attempt in range(6):
        try:
            req = Request(url, headers={"User-Agent": "gizlet-runtime-westonpack-sources/1.0"})
            part = destination.with_suffix(destination.suffix + ".part")
            with urlopen(req, timeout=240) as response, part.open("wb") as stream:
                shutil.copyfileobj(response, stream)
            with part.open("rb") as stream:
                got = hashlib.file_digest(stream, "sha256").hexdigest()
            if got != sha256:
                part.unlink(missing_ok=True)
                raise ValueError(f"SHA-256 mismatch for {url}: expected {sha256}, got {got}")
            part.rename(destination)
            if cache_dir is not None:
                shutil.copy2(destination, cache_dir / destination.name)
            return
        except (HTTPError, URLError, TimeoutError) as err:
            last_err = err
            time.sleep(min(2**attempt, 20))
    raise RuntimeError(f"Failed fetching {url}: {last_err}")


def add_normalized(archive: tarfile.TarFile, path: Path, arcname: str) -> None:
    info = archive.gettarinfo(str(path), arcname=arcname)
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = EPOCH
    if info.isreg():
        info.mode = 0o755 if (path.stat().st_mode & 0o111) else 0o644
        with path.open("rb") as fh:
            archive.addfile(info, fh)
    else:
        if info.isdir():
            info.mode = 0o755
        archive.addfile(info)


def iter_packaging_files(project: Path):
    for root, dirs, files in os.walk(project):
        dirs[:] = sorted(
            d for d in dirs
            if d not in IGNORE_DIRS and not d.startswith(("bazel-", ".bazel"))
        )
        root_path = Path(root)
        for name in sorted(files):
            if name in {".git", ".DS_Store"} or name.endswith((".gzl", ".sqfs")):
                continue
            path = root_path / name
            if path.is_symlink():
                continue
            yield path


def collect_debian_sources(
    lock_path: Path,
    source_entries: list[str],
    dest_dir: Path,
    cache_dir: Path,
) -> list[str]:
    lock = json.loads(lock_path.read_text(encoding="utf-8"))
    base = f"https://snapshot.debian.org/archive/debian/{lock['snapshot']}/"
    suite = f"{base}dists/{lock['suite']}/main/"

    source_versions: set[tuple[str, str]] = set()
    for item in source_entries:
        src_name, _, src_ver = item.partition("=")
        if not src_name or not src_ver:
            raise ValueError(f"Invalid source entry in runtime-meta.json: {item!r}")
        source_versions.add((src_name, src_ver))

    sources_xz_cache = cache_dir / f"Sources-{lock['snapshot']}-{lock['suite']}.xz"
    cache_dir.mkdir(parents=True, exist_ok=True)
    if sources_xz_cache.is_file():
        raw_sources_xz = sources_xz_cache.read_bytes()
    else:
        raw_sources_xz = read_bytes(suite + "source/Sources.xz")
        sources_xz_cache.write_bytes(raw_sources_xz)

    source_index = fields(lzma.decompress(raw_sources_xz).decode("utf-8", errors="replace"))
    downloads: dict[str, str] = {}
    remaining = set(source_versions)
    for entry in source_index:
        key = (entry["Package"], entry["Version"])
        if key not in remaining:
            continue
        remaining.remove(key)
        for line in entry["Checksums-Sha256"].splitlines():
            if line:
                checksum, _, filename = line.split()
                downloads[f"{entry['Directory']}/{filename}"] = checksum
    if remaining:
        raise ValueError(f"Missing Debian source packages in pinned index: {sorted(remaining)}")

    with ThreadPoolExecutor(max_workers=4) as workers:
        tasks = [
            workers.submit(fetch_verified, base + path, checksum, dest_dir / Path(path).name, cache_dir)
            for path, checksum in sorted(downloads.items())
        ]
        for task in tasks:
            task.result()

    return sorted(f"{name}={ver}" for name, ver in source_versions)


def main() -> None:
    project = Path(__file__).resolve().parent.parent
    dist = Path(os.environ.get("GIZLET_DIST", str(project / "dist")))
    dist_sources = dist / "sources"
    dist_sources.mkdir(parents=True, exist_ok=True)
    cache_dir = project / ".cache/sources"

    meta_path = Path(sys.argv[1]) if len(sys.argv) > 1 else project / "bazel-bin/runtime/runtime-meta.json"
    if not meta_path.is_file():
        sys.exit(f"Missing {meta_path}; build //runtime:runtime first.")

    spec = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    pkg_id = spec["id"]
    version = spec["version"]
    meta = json.loads(meta_path.read_text(encoding="utf-8"))

    notice_path = dist_sources / f"{pkg_id}-{version}-NOTICE.md"
    subprocess.run(
        [sys.executable, str(project / "scripts/notice.py"), str(project), str(meta_path), version, str(notice_path)],
        check=True,
    )

    with TemporaryDirectory() as tmp:
        stage = Path(tmp)
        debian_dir = stage / "debian"
        debian_dir.mkdir()

        resolved = collect_debian_sources(
            project / "debian/weston/packages.lock.json",
            meta["sources"],
            debian_dir,
            cache_dir,
        )
        sources_list = stage / "sources.list"
        sources_list.write_text("".join(f"{line}\n" for line in resolved), encoding="utf-8")

        out_tar = dist_sources / f"{pkg_id}-{version}-source.tar"
        with tarfile.open(out_tar, "w") as archive:
            add_normalized(archive, sources_list, "sources.list")
            for item in sorted(debian_dir.iterdir()):
                add_normalized(archive, item, f"debian/{item.name}")
            for pkg_file in iter_packaging_files(project):
                rel = pkg_file.relative_to(project).as_posix()
                add_normalized(archive, pkg_file, f"packaging/{rel}")

    print(f"Generated {notice_path} and {out_tar} ({len(resolved)} Debian source packages)")


if __name__ == "__main__":
    main()
