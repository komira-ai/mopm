# The Mojo toolchain closure

`mopm sync` has no solver. The Mojo toolchain it installs (`mojo`, `mojo-compiler`
and everything they need) is a fixed list per Mojo version and platform:

| file | what it is | made by |
|---|---|---|
| `versions.txt` | the Mojo versions mopm can install | a person |
| `mojo-<version>.pixi.lock` | the solver's answer for that version, all platforms | the `toolchain` job of `.github/workflows/kpin-update.yml` (pixi, on GitHub) |
| `../src/core/toolchain/mojo-<version>-<subdir>.json` | the closure of one platform: url, sha256, size and conda-meta fields of every package | `mopm-closure`, from the lock |
| `mojo-<version>.std-modules.txt` | the top-level modules of that version's standard library, one per line (below) | `mopm-closure --std-modules`, from the pinned `mojo-compiler` (the same job) |
| `natives.txt` | the conda names of the native libraries a package may load (the allow-list), one per line | a person |
| `natives.libs` | the shared libraries each catalog package holds, read from the package files (below) | `mopm-closure --natives-libs`, from the catalog (the same job) |
| `natives.pixi.lock` | the solver's answer for all of `natives.txt` at once, all platforms; independent of the Mojo version | the same job |
| `../src/core/toolchain/natives-<subdir>.json` | the catalog of one platform: every allow-listed native and what it needs to run, minus what the toolchain already supplies (libgcc, libstdcxx, libcxx); url, sha256 and size of each | `mopm-closure --natives`, from the lock |
| `../src/core/toolchain/zig-for-mojo-<version>.json` | the Zig that links for that Mojo version (url, sha256, size, target triple), per platform | a person |

`mopm plan --unit-graph` hashes the closure file and the Zig pin into the toolchain's
`closure_sha256` (spec/unit-graph.md).

The unit test `closure.zig` ("the committed closure files are the ones made from the
committed locks") fails when a lock and its closure files disagree, so a hash is never
edited by hand. To regenerate after changing a lock:

    zig build run-closure -- toolchain/mojo-<version>.pixi.lock src/core/toolchain

pixi is a solver here and nowhere else: it never runs on a user's machine, and no user
installs it. A package is downloaded from its channel's `url` plus its `path`; a mirror
of the same bytes is one `url` change per channel in each closure file (the sha256 of
every file is unchanged).

The solver is given `python = 3.12.*` as well as `mojo`: the Mojo packages need any
python >= 3.10, and the one the end-to-end tests use is pinned the same way.

The native catalog (src/core/native_catalog.zig) is made and checked the same way. To regenerate after
changing `natives.txt` or its lock:

    zig build run-closure -- --natives toolchain/natives.pixi.lock toolchain/natives.txt src/core/toolchain

It fails, and the weekly job with it, when a native needs a package the lock lacks (the catalog is
closed), or when a native asks for a newer `libgcc` or `libstdcxx` than the Mojo closures stage. The
unit test "the committed catalog files are the ones made from the committed lock" fails when the lock,
`natives.txt`, the Mojo closures and the catalog files disagree. A pin moves only with a mopm release,
so a test runs against the version the catalog pins while `mopm sync` may install a newer one inside the
same range.

Each package of the catalog must hold a runtime shared library, and every `lib/` link of it must end at a
file of the same package: conda-forge's `xz` is a metapackage and its `liblzma-devel` links to a library only
`liblzma` holds, so the root is `liblzma`. `natives.libs` records those files, read from the package files
(`unzip -p <file>.conda 'pkg-*' | zstd -dc | tar -tv`), with the sha256 of the package file each line was read
from; the unit test "every package of the native catalog holds a shared library ..." fails for a catalog package
with no regular shared library, a link that leaves its package, a line for a package the catalog does not pin, and a
pin that moved without its lines being read again. Update it with the lock.

`natives.libs` is made by `mopm-closure --natives-libs src/core/toolchain toolchain/natives.libs`, which the weekly
`toolchain` job runs after `--natives`: the lines of a package already there for its pinned sha256 are kept, a new
package is downloaded from its catalog url, checked against its pinned sha256 (a mismatch fails the run, naming both)
and its `lib/*.so*` and `lib/*.dylib` entries are listed, and the lines of packages the catalog no longer pins are
dropped. Only `.conda` packages are read. By hand, after changing a lock, run the same command.

## The standard library modules

`mojo-<version>.std-modules.txt` lists the top-level modules of the Mojo standard library of that version, one per
line; no package's import name may be one (`src/core/names.zig`: Mojo code writes both `import std.collections` and
`import collections`). `../src/core/toolchain/std-modules.txt`, which mopm embeds, is the union over every version of
`versions.txt`. Both are made, never by hand, by

    zig build run-closure -- --std-modules src/core/toolchain toolchain

which the weekly `toolchain` job runs after `--natives-libs`. For each version it downloads the linux-64
`mojo-compiler` of `../src/core/toolchain/mojo-<version>-linux-64.json`, checks its pinned size and sha256 (a mismatch
fails the run, naming both), and reads `lib/mojo/std.mojoc`: after its header the file is one zstd frame, whose content
records the source path of each file of the library, `mojo/stdlib/std/<module>/...` or `mojo/stdlib/std/<module>.mojo`
(1.0.0 writes `oss/modular/mojo/...`, 1.1.0, 1.2.0 and 1.3.0 `Mojo/...`; the `mojo` component is matched in any case)
(`src/core/std_modules.zig`). The modules are those `<module>` names, except those starting with `_`. The standard
library is the same Mojo source on every platform of one version, so one platform is read.

The unit test "the embedded list is the union of the list of every version of toolchain/versions.txt" fails when
`../src/core/toolchain/std-modules.txt` is not the union of the files here, and reading a version's file fails when
`versions.txt` names a version that has none, so adding a Mojo version needs the command above.
