"""Reusable Bazel rules for io.gizlet.runtime-westonpack (Debian forky + Runtime 1 ABI)."""

load("@gizlet_os//devops/bazel/krun:defs.bzl", "KRUN_ATTRS", "krun_action")

_DEFAULT_EPOCH = "1795325029"
_DEFAULT_ENV = {"LC_ALL": "C", "SOURCE_DATE_EPOCH": _DEFAULT_EPOCH, "TZ": "UTC"}

def _package_path(ctx, out):
    prefix = ctx.bin_dir.path + "/" + ctx.label.package + "/" if ctx.label.package else ctx.bin_dir.path + "/"
    return out.path.removeprefix(prefix)

def _quote(value):
    return "'" + value.replace("'", "'\\''") + "'"

def _guest_path(short_path):
    return "/in/" + ("external/" + short_path[3:] if short_path.startswith("../") else short_path)

def _forky_sysroot_impl(ctx):
    out = ctx.outputs.out
    inputs = {ctx.file._script: "build_sysroot.sh"}
    for deb in ctx.files.debs:
        inputs[deb] = "debs/" + deb.basename
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = inputs,
        outputs = [out],
        command = ["/bin/sh", "/in/build_sysroot.sh", _package_path(ctx, out), ctx.attr.suite],
        env = _DEFAULT_ENV,
        cpus = ctx.attr.cpus,
        mem = ctx.attr.mem,
        mnemonic = "ForkySysroot",
        progress_message = "Building Debian %s arm64 VM root %%{output}" % ctx.attr.suite,
    )
    return [DefaultInfo(files = depset([out]))]

forky_sysroot = rule(
    implementation = _forky_sysroot_impl,
    doc = "Builds a reproducible Debian arm64 VM root SquashFS using mmdebstrap inside the bookworm build VM.",
    attrs = KRUN_ATTRS | {
        "cpus": attr.int(default = 4),
        "debs": attr.label(mandatory = True, allow_files = [".deb"]),
        "mem": attr.int(default = 4096),
        "out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True),
        "suite": attr.string(default = "forky"),
        "_script": attr.label(default = Label("//bazel:build_sysroot.sh"), allow_single_file = True),
    },
)

def _g31_args(ctx, inputs):
    if not ctx.files.g31_inputs:
        return []
    if not ctx.attr.testonly:
        fail("G31 development drivers require a test-only target")
    for f in ctx.files.g31_inputs:
        inputs[f] = "g31/" + f.basename
    return ["g31-dev"]

def _weston_runtime_sqfs_impl(ctx):
    out = ctx.outputs.out
    meta_out = ctx.outputs.meta_out
    inputs = {
        ctx.file.script: "package_weston.sh",
        ctx.file.westonwrap: "overlay/westonwrap.sh",
        ctx.file.weston_ini: "overlay/weston.ini",
        ctx.file.fonts_conf: "overlay/fonts.conf",
        ctx.file.license: "notices/runtime-westonpack",
    }
    extra = _g31_args(ctx, inputs)
    for deb in ctx.files.debs + ctx.files.standalone_debs:
        inputs[deb] = "debs/" + deb.basename
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = inputs,
        outputs = [out, meta_out],
        command = [
            "/bin/sh",
            "/in/package_weston.sh",
            _package_path(ctx, out),
            _package_path(ctx, meta_out),
        ] + extra,
        env = _DEFAULT_ENV,
        cpus = ctx.attr.cpus,
        mem = ctx.attr.mem,
        mnemonic = "WestonRuntimeSqfs",
        progress_message = "Assembling %{output} and verifying zero duplicate Runtime 1 libraries",
    )
    return [
        DefaultInfo(files = depset([out, meta_out])),
        OutputGroupInfo(
            sqfs = depset([out]),
            meta = depset([meta_out]),
        ),
    ]

weston_runtime_sqfs = rule(
    implementation = _weston_runtime_sqfs_impl,
    doc = "Assembles the lean Weston + XWayland + westonwrap.sh runtime.sqfs without duplicating Runtime 1 libraries.",
    attrs = KRUN_ATTRS | {
        "cpus": attr.int(default = 4),
        "debs": attr.label(mandatory = True, allow_files = [".deb"]),
        "standalone_debs": attr.label(allow_files = [".deb"]),
        "g31_inputs": attr.label_list(allow_files = True),
        "fonts_conf": attr.label(mandatory = True, allow_single_file = True),
        "license": attr.label(mandatory = True, allow_single_file = True),
        "mem": attr.int(default = 4096),
        "meta_out": attr.output(mandatory = True),
        "out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True),
        "script": attr.label(mandatory = True, allow_single_file = True),
        "weston_ini": attr.label(mandatory = True, allow_single_file = True),
        "westonwrap": attr.label(mandatory = True, allow_single_file = True),
    },
)

def _runtime1_fixture_impl(ctx):
    out = ctx.outputs.out
    inputs = {ctx.file._script: "build_runtime1_fixture.sh"}
    extra = _g31_args(ctx, inputs)
    for deb in ctx.files.debs:
        inputs[deb] = "debs/" + deb.basename
    krun_action(
        ctx,
        root_disk = ctx.file.root,
        inputs = inputs,
        outputs = [out],
        command = ["/bin/sh", "/in/build_runtime1_fixture.sh", _package_path(ctx, out)] + extra,
        env = _DEFAULT_ENV,
        cpus = 2,
        mem = 2048,
        mnemonic = "Runtime1Fixture",
        progress_message = "Assembling Runtime 1 test fixture %{output}",
    )
    return [DefaultInfo(files = depset([out]))]

runtime1_fixture = rule(
    implementation = _runtime1_fixture_impl,
    doc = "Builds a Runtime 1 fixture tarball from locked forky Runtime 1 debs matching gizlet/os/runtime/packages.lock.json.",
    attrs = KRUN_ATTRS | {
        "debs": attr.label(mandatory = True, allow_files = [".deb"]),
        "out": attr.output(mandatory = True),
        "root": attr.label(mandatory = True, allow_single_file = True),
        "g31_inputs": attr.label_list(allow_files = True),
        "_script": attr.label(default = Label("//bazel:build_runtime1_fixture.sh"), allow_single_file = True),
    },
)

def _krun_vm_test_impl(ctx):
    files = [ctx.file.src] + ctx.files.data
    paths = {f.short_path: _guest_path(f.short_path) for f in files}
    targets = [ctx.attr.src] + ctx.attr.data
    args = []
    for arg in ctx.attr.guest_args:
        expanded = ctx.expand_location(arg, targets)
        args.append(paths.get(expanded, expanded))
    interpreter = ["python3", "-I"] if ctx.file.src.extension == "py" else ["bash"]
    run = ctx.actions.declare_file(ctx.label.name + ".krun-run")
    env = _DEFAULT_ENV | ctx.attr.env | {"TEST_TMPDIR": "/tmp"}
    run_lines = (
        ["set -u", "export PATH=/usr/sbin:/usr/bin:/sbin:/bin"] +
        ["export %s=%s" % (name, _quote(value)) for name, value in sorted(env.items())] +
        [
            'if { [ "${KRUN_BACKEND:-}" = namespace ] || { /bin/mount -t tmpfs -o mode=1777,size=85% tmpfs /tmp && /bin/mount -t virtiofs out /out; }; } && cd /tmp; then',
            "    " + " ".join([_quote(arg) for arg in (interpreter + [paths[ctx.file.src.short_path]] + args)]),
            "    status=$?",
            "else",
            "    status=125",
            "fi",
            "echo $status > /in/.krun-status",
            "exit $status",
            "",
        ]
    )
    ctx.actions.write(run, "\n".join(run_lines))
    manifest = ctx.actions.declare_file(ctx.label.name + ".krun-inputs")
    entries = [(run, ".krun-run")] + [(f, paths[f.short_path][len("/in/"):]) for f in files]
    ctx.actions.write(manifest, "".join(["%s\t%s\n" % (f.short_path, dest) for f, dest in entries]))
    entry = ["/bin/sh", "-c", "{ [ -e /in/.krun-run ] || /bin/mount -t virtiofs in /in; } && exec /bin/sh /in/.krun-run"]
    launcher = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.write(launcher, "\n".join([
        "#!/bin/sh",
        "exec " + " ".join([_quote(arg) for arg in [
            ctx.executable._krun_vm.short_path,
            "--krunfw",
            ctx.file._krunfw.short_path,
            "--root-disk",
            ctx.file.root.short_path,
            "--cpus",
            str(ctx.attr.cpus),
            "--mem",
            str(ctx.attr.mem),
            "--inputs",
            manifest.short_path,
        ]]) + ' --outputs "$TEST_TMPDIR" -- ' + " ".join([_quote(arg) for arg in entry]),
        "",
    ]), is_executable = True)
    runfiles = ctx.runfiles(files = files + [run, manifest, ctx.file.root, ctx.file._krunfw]).merge(
        ctx.attr._krun_vm[DefaultInfo].default_runfiles,
    )
    return [
        DefaultInfo(executable = launcher, runfiles = runfiles),
        testing.ExecutionInfo({"no-remote": "1", "no-sandbox": "1"}),
    ]

krun_vm_test = rule(
    implementation = _krun_vm_test_impl,
    doc = "Runs a test script inside the specified krun root disk (macOS libkrun or Linux namespaces).",
    attrs = KRUN_ATTRS | {
        "cpus": attr.int(default = 4),
        "data": attr.label_list(allow_files = True),
        "env": attr.string_dict(),
        "guest_args": attr.string_list(),
        "mem": attr.int(default = 4096),
        "root": attr.label(mandatory = True, allow_single_file = True),
        "src": attr.label(mandatory = True, allow_single_file = [".py", ".sh"]),
    },
    test = True,
)
