"""A shared library and a program that opens it, built by buildrules' launcher with the pinned zig.

buildrules' `zig_exe` makes neither a shared library nor a program with a run path, and the end-to-end test of a package's own
shared native library (tests/drivers/shared_native_test.zig) needs both. This rule runs the same launcher as `zig_test`
(buildrules rules/zig/zig_launch.zig, mode `test`: scratch directory, no shell) with another zig command:

  kind = "lib"   zig build-lib -dynamic: `lib<name>.so` (linux) or `lib<name>.dylib` (macOS, with `install_name`); `out` names the file.
  kind = "exe"   zig build-exe -lc with `-rpath <rpath>`: a program whose run path is the one a program in `<env>/bin` needs
                 to find a library in `<env>/lib` by its bare name. With `link`, the shared library that target makes is
                 an input of the link, so the program needs it when it starts.

`target` is zig's -target; the action runs on the linux execution platform whatever it says.
"""

def _impl(ctx):
    out = ctx.actions.declare_output(ctx.attrs.out)
    built = ctx.actions.declare_output(ctx.label.name + ".built")
    emit = cmd_args(out.as_output(), format = "-femit-bin={}")
    if ctx.attrs.kind == "lib":
        zig_args = ["build-lib", "-dynamic", "-OReleaseSafe", "-target", ctx.attrs.target, "--name", ctx.attrs.lib_name, ctx.attrs.src, emit]
        if ctx.attrs.install_name:
            zig_args += ["-install_name", ctx.attrs.install_name]
    elif ctx.attrs.kind == "exe":
        zig_args = ["build-exe", "-OReleaseSafe", "-target", ctx.attrs.target, "-lc", "-rpath", ctx.attrs.rpath, ctx.attrs.src, emit]
        if ctx.attrs.link:
            zig_args.append(ctx.attrs.link[DefaultInfo].default_outputs[0])
    else:
        fail("kind is lib or exe, not " + ctx.attrs.kind)
    cmd = cmd_args(
        ctx.attrs._launcher[RunInfo],
        "test",
        "--busybox",
        ctx.attrs.busybox[DefaultInfo].default_outputs[0],
        "--zig",
        ctx.attrs.zig[DefaultInfo].default_outputs[0],
        "--out",
        built.as_output(),
        "--stamp",
        "built\n",
        "--",
        zig_args,
    )
    ctx.actions.run(cmd, category = "shared_native_" + ctx.attrs.kind)
    return [DefaultInfo(default_output = out, other_outputs = [built]), RunInfo(args = cmd_args(out))]

shared_native_build = rule(
    impl = _impl,
    attrs = {
        "busybox": attrs.dep(default = "buildrules//rules/pins:busybox"),
        "kind": attrs.string(),
        # `lib`: the library's name (`--name`); the file is lib<lib_name>.so or .dylib.
        "lib_name": attrs.string(default = ""),
        # `lib` on macOS: the dylib's install name (`@rpath/lib<name>.dylib`), which a program linked against it records, so that
        # dyld looks for it on that program's run path; std.Build gives every dynamic library the same.
        "install_name": attrs.string(default = ""),
        # `exe`: a `lib` target of this rule whose library the program is linked against.
        "link": attrs.option(attrs.dep(), default = None),
        # The file name of the output (libanswer.so, libanswer.dylib, answer_probe).
        "out": attrs.string(),
        # `exe`: the run path, as the linker is given it (`$ORIGIN/../lib`, `@executable_path/../lib`).
        "rpath": attrs.string(default = ""),
        "src": attrs.source(),
        "target": attrs.string(),
        "zig": attrs.dep(default = "buildrules//rules/pins:zig"),
        "_launcher": attrs.exec_dep(default = "buildrules//rules/zig:zig_launch", providers = [RunInfo]),
    },
)
