#!/usr/bin/env python3
"""Resolve Debian packages into a pinned lock file.

Usage: python3 -I scripts/update_lock.py <spec>/packages.json

Reads the snapshot, suite, architecture and requested packages from the JSON
input and writes packages.lock.json beside it.
"""

import json
import lzma
from pathlib import Path
import re
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

SNAPSHOT = "https://snapshot.debian.org/archive/debian/{snapshot}/"


def fetch(url: str) -> bytes:
    last_err: Exception | None = None
    for attempt in range(6):
        try:
            req = Request(url, headers={"User-Agent": "gizlet-runtime-westonpack-lock/1.0"})
            with urlopen(req, timeout=300) as response:
                return response.read()
        except (HTTPError, URLError, TimeoutError) as err:
            last_err = err
            time.sleep(min(2**attempt, 20))
    raise RuntimeError(f"Failed fetching {url}: {last_err}")


def parse_packages(text: str):
    for block in text.split("\n\n"):
        fields: dict[str, str] = {}
        key: str | None = None
        for line in block.splitlines():
            if line[:1] in (" ", "\t") and key:
                fields[key] += "\n" + line
            elif ":" in line:
                key, value = line.split(":", 1)
                fields[key] = value.strip()
        if "Package" in fields:
            yield fields


def relations(value: str) -> list[list[str]]:
    """Returns a list of alternative lists of package names, ignoring versions."""
    groups: list[list[str]] = []
    for group in value.split(","):
        names = [re.sub(r"[\s(\[<].*", "", alt.strip()).split(":")[0] for alt in group.split("|")]
        names = [name for name in names if name]
        if names:
            groups.append(names)
    return groups


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} PACKAGES_JSON")

    spec_path = Path(sys.argv[1])
    spec = json.loads(spec_path.read_text(encoding="utf-8"))
    base = SNAPSHOT.format(snapshot=spec["snapshot"])
    index = f"{base}dists/{spec['suite']}/main/binary-{spec['architecture']}/Packages.xz"
    packages: dict[str, dict[str, str]] = {}
    providers: dict[str, list[str]] = {}
    for fields in parse_packages(lzma.decompress(fetch(index)).decode("utf-8", errors="replace")):
        name = fields["Package"]
        packages.setdefault(name, fields)
        for virtual in relations(fields.get("Provides", "")):
            providers.setdefault(virtual[0], []).append(name)

    prefer = spec.get("prefer", {})
    exclude = set(spec.get("exclude", []))

    def choose(alternatives: list[str], selected: set[str]) -> str:
        for name in alternatives:
            if name in selected:
                return name
        for name in alternatives:
            if name in prefer:
                return prefer[name]
            if name in packages and name not in exclude:
                return name
            candidates = [p for p in providers.get(name, []) if p not in exclude]
            if candidates:
                return next((p for p in candidates if p in selected), sorted(candidates)[0])
        raise SystemExit(f"Unresolvable dependency: {' | '.join(alternatives)}")

    roots: list[str] = []
    if spec.get("required", True):
        roots = [n for n, f in packages.items() if f.get("Priority") == "required" and n not in exclude]
    roots += spec["packages"]
    selected: set[str] = set()
    queue = list(roots)
    while queue:
        name = choose([queue.pop()], selected)
        if name in selected:
            continue
        selected.add(name)
        fields = packages[name]
        for key in ("Pre-Depends", "Depends"):
            for alternatives in relations(fields.get(key, "")):
                queue.append(choose(alternatives, selected))

    standalone = set(spec.get("standalone", []))
    for name in sorted(standalone):
        if name in selected:
            raise SystemExit(f"{name} is both standalone and a dependency")
        if name not in packages:
            raise SystemExit(f"Unknown standalone package: {name}")

    lock = {
        "snapshot": spec["snapshot"],
        "suite": spec["suite"],
        "architecture": spec["architecture"],
        "packages": [
            {
                "name": name,
                "version": packages[name]["Version"],
                "path": packages[name]["Filename"],
                "sha256": packages[name]["SHA256"],
                "size": int(packages[name]["Size"]),
            }
            | ({"standalone": True} if name in standalone else {})
            for name in sorted(selected | standalone)
        ],
    }
    out = spec_path.with_name(spec_path.name.removesuffix(".json") + ".lock.json")
    out.write_text(json.dumps(lock, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    total = sum(p["size"] for p in lock["packages"])
    print(f"{len(selected | standalone)} packages, {total / 1e6:.2f} MB -> {out}")


if __name__ == "__main__":
    main()
