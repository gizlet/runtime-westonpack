#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project=$PWD
dist=${GIZLET_DIST:-"$project/dist"}
bazel_bin=${BAZEL:-bazel}
jobs_flag=""
if [ -n "${BAZEL_JOBS:-}" ]; then
    jobs_flag="--jobs=$BAZEL_JOBS"
fi

if [ -z "${PYTHON:-}" ]; then
    for cand in python3 python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
            python=$cand
            break
        fi
    done
    [ -n "${python:-}" ] || { echo "Python 3.11 or newer is required." >&2; exit 1; }
else
    python=$PYTHON
fi
target=aarch64-unknown-linux-gnu

case ${1:-} in
    build)
        # shellcheck disable=SC2086
        "$bazel_bin" build $jobs_flag //runtime:runtime
        ;;
    test)
        sh -n runtime/westonwrap.sh runtime/package_weston.sh \
            bazel/build_sysroot.sh bazel/build_runtime1_fixture.sh \
            scripts/dev.sh scripts/ci.sh
        bash -n runtime/smoke_weston.sh
        "$python" -m py_compile \
            scripts/manifest.py scripts/pack.py scripts/notice.py \
            scripts/sources.py scripts/test_packaging.py scripts/update_lock.py
        "$python" scripts/test_packaging.py
        # shellcheck disable=SC2086
        "$bazel_bin" test $jobs_flag --test_output=errors //runtime:weston_smoke_test
        # shellcheck disable=SC2086
        "$bazel_bin" build $jobs_flag //runtime:runtime
        ;;
    package)
        if [ "$#" -gt 2 ] || [ "${2:-$target}" != "$target" ]; then
            echo "This project packages $target." >&2
            exit 2
        fi
        # shellcheck disable=SC2086
        "$bazel_bin" build $jobs_flag //runtime:runtime
        mkdir -p "$dist"
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        mkdir -p "$staging/licenses"
        install -m 0644 bazel-bin/runtime/runtime.sqfs "$staging/runtime.sqfs"
        install -m 0644 LICENSE "$staging/LICENSE"
        install -m 0644 LICENSE "$staging/licenses/runtime-westonpack-MIT.txt"
        "$python" scripts/manifest.py gizlet.toml "$staging/manifest.json"
        version=$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$staging/manifest.json")
        "$python" scripts/notice.py "$project" bazel-bin/runtime/runtime-meta.json "$version" "$staging/NOTICE.md"
        "$python" scripts/pack.py "$staging" "$dist"
        ;;
    smoke)
        gzl=$(ls -t "$dist"/io.gizlet.runtime-westonpack-*-"$target"-lite.gzl 2>/dev/null | head -n 1 || true)
        [ -n "$gzl" ] || { echo "No .gzl package found in $dist; run '$0 package' first." >&2; exit 2; }
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        "$python" -I -m zipfile -e "$gzl" "$work/pkg"
        if command -v sha256sum >/dev/null 2>&1; then
            (cd "$work/pkg" && sha256sum --quiet -c CHECKSUMS)
        else
            (cd "$work/pkg" && shasum -a 256 -c CHECKSUMS >/dev/null)
        fi
        cmp -s "$work/pkg/runtime.sqfs" "$project/bazel-bin/runtime/runtime.sqfs" || {
            echo "Packaged runtime.sqfs differs from bazel-bin/runtime/runtime.sqfs" >&2
            exit 1
        }
        [ -s "$work/pkg/NOTICE.md" ] || { echo "Packaged NOTICE.md is missing or empty" >&2; exit 1; }
        "$python" - "$work/pkg/manifest.json" "$project/gizlet.toml" <<'PY'
import json, sys, tomllib
m = json.loads(open(sys.argv[1]).read())
t = tomllib.loads(open(sys.argv[2]).read())
pkg = t["packages"][0]
assert m["schema"] == 3, m
assert m["kind"] == "runtime", m
assert m["id"] == t["id"] == "io.gizlet.runtime-westonpack", m
assert m["name"] == t["name"], m
assert m["version"] == t["version"], m
assert m["runtime"] == t.get("runtime", 1) == 1, m
assert m["target"] == pkg["target"], m
assert m["tier"] == pkg["tier"], m
assert m["rootfs"] == pkg["rootfs"] == "runtime.sqfs", m
assert m["mount_names"] == pkg["mount_names"] == [
    "weston_pkg_0.2.squashfs",
    "weston_pkg_0.3.squashfs",
    "weston.squashfs",
], m
assert "entry" not in m, m
PY
        # shellcheck disable=SC2086
        "$bazel_bin" test $jobs_flag --test_output=errors //runtime:weston_smoke_test
        echo "Smoke verification passed for $gzl"
        ;;
    sources)
        if [ ! -f bazel-bin/runtime/runtime-meta.json ]; then
            # shellcheck disable=SC2086
            "$bazel_bin" build $jobs_flag //runtime:runtime
        fi
        "$python" scripts/sources.py bazel-bin/runtime/runtime-meta.json
        ;;
    run)
        echo "io.gizlet.runtime-westonpack is a shared display runtime mounted by io.gizlet.runtime-pm." >&2
        exit 2
        ;;
    *)
        echo "Usage: $0 build|test|package [TARGET]|smoke|sources|run" >&2
        exit 2
        ;;
esac
