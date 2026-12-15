"""The G31 pair is available to explicit development tests only."""

def _digest(value):
    if type(value) != "string" or len(value) != 64 or not all([c in "0123456789abcdef" for c in value.elems()]):
        fail("Expected a lowercase G31 SHA-256 pin")
    return value

def _fetch(ctx):
    url = ctx.getenv("G31_DIST_URL", "").rstrip("/")
    if not url.startswith(("file:///", "https://")):
        fail("Set --repo_env=G31_DIST_URL to an absolute file:/// or HTTPS directory")
    pin = _digest(ctx.getenv("G31_MANIFEST_SHA256"))
    ctx.download(url + "/graphics.json", "graphics.json", sha256 = pin)
    doc = json.decode(ctx.read("graphics.json"))
    if doc.get("schema") != 1 or doc.get("target") != "aarch64-unknown-linux-gnu" or doc.get("qualification") != "development":
        fail("Expected a schema 1 G31 development package")
    ctx.file("graphics.sha256", pin + "\n", executable = False)
    exports = ["graphics.sha256", "graphics.json"]
    for part in ["runtime", "weston"]:
        name = "g31-" + part + "-aarch64.tar"
        ctx.download(url + "/" + name, name, sha256 = _digest(doc["files"].get(name)))
        exports.append(name)
    ctx.file("BUILD.bazel", "exports_files(%s)\n" % repr(exports))

g31_development = repository_rule(implementation = _fetch)
