"""Pinned Debian snapshot repositories for build VM, test VM, Westonpack runtime, and Runtime 1 fixture."""

load("@gizlet_os//devops/bazel/debian:repositories.bzl", "debian_packages")

def _debian_impl(module_ctx):
    debian_packages(
        name = "bookworm",
        bootstrap = True,
        lock = Label("//debian/bookworm:packages.lock.json"),
    )
    debian_packages(
        name = "forky_test",
        lock = Label("//debian/forky-test:packages.lock.json"),
    )
    debian_packages(
        name = "forky_runtime1",
        lock = Label("//debian/runtime1:packages.lock.json"),
    )
    debian_packages(
        name = "forky_weston",
        lock = Label("//debian/weston:packages.lock.json"),
    )
    return module_ctx.extension_metadata(reproducible = True)

debian = module_extension(implementation = _debian_impl)
