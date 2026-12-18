"""`mojo_compiler`: an unpacked Mojo compiler for the farm's end-to-end drivers, made from mopm's own pinned closure.

The drivers' real Mojo (`MOJO_TOOLCHAIN`, tests/drivers/mojo_env.zig) is the closure mopm pins for one Mojo version on linux-64
(src/core/toolchain/mojo-<version>-linux-64.json, the file `mopm sync` installs from): its `mojo-compiler`, `libgcc` and
`libstdcxx` packages are downloaded by url, sha256 and size as that file states them and unpacked by buildrules' Mojo closure
rule, the one buildrules' own Mojo toolchains use (rules/mojo/toolchain.bzl). No hash is written here: a closure file that
changes moves this target with it.
"""

load("@buildrules//rules/core:pinned_file.bzl", "pinned_file")
load("@buildrules//rules/core:platform.bzl", "LINUX_X86_64")
load("@buildrules//rules/mojo:mojo.bzl", "mojo_closure_rule")

# The members of the two runtime packages the compiler needs next to it (a worker supplies glibc and nothing else).
_RUNTIME_MEMBERS = {
    "libgcc": "lib/libgcc_s.so.1",
    "libstdcxx": "lib/libstdc++.so.6",
}

def mojo_compiler(name, closure):
    """`name`: the unpacked compiler of `closure` (a linux-64 closure file, loaded as JSON), with its C++ runtime libraries.

    Fails at load when the closure is not one for linux-64, or lacks mojo-compiler, libgcc or libstdcxx."""
    if closure["subdir"] != "linux-64":
        fail("{}: the closure is for {}, not linux-64".format(name, closure["subdir"]))
    channels = {c["name"]: c["url"] for c in closure["channels"]}
    compiler = None
    libs = {}
    for p in closure["packages"]:
        if p["name"] != "mojo-compiler" and p["name"] not in _RUNTIME_MEMBERS:
            continue
        file = "{}-{}".format(name, p["path"].split("/")[-1])
        pinned_file(name = file, url = channels[p["channel"]] + p["path"], sha256 = p["sha256"], size_bytes = p["size"])
        if p["name"] == "mojo-compiler":
            if p["version"] != closure["mojo"]:
                fail("{}: the closure of mojo {} holds mojo-compiler {}".format(name, closure["mojo"], p["version"]))
            compiler = ":" + file
        else:
            libs[_RUNTIME_MEMBERS[p["name"]]] = ":" + file
    if compiler == None or len(libs) != len(_RUNTIME_MEMBERS):
        fail("{}: the closure of mojo {} must hold mojo-compiler, libgcc and libstdcxx".format(name, closure["mojo"]))
    mojo_closure_rule(
        name = name,
        libs = libs,
        package = compiler,
        unpacker = "buildrules//rules/mojo:conda_unpack",
        exec_compatible_with = LINUX_X86_64,
        visibility = ["PUBLIC"],
    )
