#!/usr/bin/env python3
"""Unit tests for Schema 3 runtime-westonpack manifest, .gzl packaging, and notice generation."""

import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

PROJECT = Path(__file__).resolve().parent.parent


class PackagingTests(unittest.TestCase):
    def test_manifest_omits_entry_and_sets_schema3_mount_names(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "manifest.json"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(out)],
                check=True,
            )
            manifest = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(manifest["schema"], 3)
            self.assertEqual(manifest["kind"], "runtime")
            self.assertEqual(manifest["id"], "io.gizlet.runtime-westonpack")
            self.assertEqual(manifest["runtime"], 1)
            self.assertEqual(manifest["target"], "aarch64-unknown-linux-gnu")
            self.assertEqual(manifest["tier"], "lite")
            self.assertEqual(manifest["rootfs"], "runtime.sqfs")
            self.assertEqual(
                manifest["mount_names"],
                ["weston_pkg_0.2.squashfs", "weston_pkg_0.3.squashfs", "weston.squashfs"],
            )
            self.assertNotIn("entry", manifest)
            self.assertNotIn("license", manifest)
            self.assertNotIn("links", manifest)

    def test_pack_creates_valid_schema3_gzl_without_entry(self) -> None:
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "stage"
            dist = root / "dist"
            stage.mkdir()
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "runtime.sqfs").write_bytes(b"hsqs" + b"\x00" * 64)
            (stage / "LICENSE").write_text("MIT\n", encoding="utf-8")
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                check=True,
            )
            gzls = list(dist.glob("*.gzl"))
            self.assertEqual(len(gzls), 1)
            with zipfile.ZipFile(gzls[0]) as archive:
                names = set(archive.namelist())
                self.assertIn("manifest.json", names)
                self.assertIn("runtime.sqfs", names)
                self.assertIn("CHECKSUMS", names)
                manifest = json.loads(archive.read("manifest.json"))
                self.assertEqual(manifest["schema"], 3)
                self.assertNotIn("entry", manifest)

    def test_notice_includes_pinned_snapshot_sources_and_exclusions(self) -> None:
        with TemporaryDirectory() as tmp:
            meta = Path(tmp) / "runtime-meta.json"
            meta.write_text(
                json.dumps(
                    {
                        "sources": ["weston=16.0.2-1", "xwayland=2:24.1.15-1", "seatd=0.9.3-2"],
                        "installed": [
                            {"package": "weston", "licenses": "MIT"},
                            {"package": "xwayland", "licenses": "MIT"},
                        ],
                    }
                ),
                encoding="utf-8",
            )
            out = Path(tmp) / "NOTICE.md"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/notice.py"), str(PROJECT), str(meta), "0.2.0-dev.1", str(out)],
                check=True,
            )
            text = out.read_text(encoding="utf-8")
            self.assertIn("20261208T000000Z", text)
            self.assertIn("weston", text)
            self.assertIn("16.0.2-1", text)
            self.assertIn("xwayland", text)
            self.assertIn("io.gizlet.runtime-westonpack-0.2.0-dev.1-source.tar", text)
            self.assertIn("weston_pkg_0.2.squashfs", text)

    def test_development_notice_names_the_pinned_pair_without_a_release(self) -> None:
        with TemporaryDirectory() as tmp:
            meta = Path(tmp) / "runtime-g31-dev-meta.json"
            digest = "7a" * 32
            meta.write_text(json.dumps({"g31_manifest_sha256": digest}), encoding="utf-8")
            out = Path(tmp) / "NOTICE.md"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/notice.py"), str(PROJECT), str(meta), "0.2.0-dev.1", str(out)],
                check=True,
            )
            text = out.read_text(encoding="utf-8")
            self.assertIn(digest, text)
            self.assertIn("usr/share/doc/g31/copyright", text)
            self.assertNotIn("libGLX_mesa", text)
            self.assertNotIn("releases/tag", text)

    def test_debian_locks_pin_runtime1_forky_snapshot(self) -> None:
        for rel in ("debian/weston/packages.lock.json", "debian/runtime1/packages.lock.json", "debian/forky-test/packages.lock.json"):
            lock = json.loads((PROJECT / rel).read_text(encoding="utf-8"))
            self.assertEqual(lock["suite"], "forky", rel)
            self.assertEqual(lock["snapshot"], "20261208T000000Z", rel)
            self.assertEqual(lock["architecture"], "arm64", rel)


if __name__ == "__main__":
    unittest.main()
