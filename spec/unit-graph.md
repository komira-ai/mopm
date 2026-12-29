# The unit graph

`mopm plan --unit-graph --locked` prints the build of a project as JSON: every
unit that must be built or fetched, what each reads, and a key that changes
exactly when a unit's result can change. A build system runs the units as
cached, remote actions; `mopm unit build` and `mopm unit test` are what such an
action executes. mopm owns what "build Mojo" means; the build system only
schedules and caches. This file is the format of the graph, the Mojo
versions it names, and the two unit commands. The lock it is made from is
`lock.md`, the manifest is `mopm-toml.md`.

Everything here is offline. `plan` reads `mopm.toml`, `mopm.lock`, the member
sources and mopm's own pins; it never resolves, fetches or runs a program. A
unit is built from the inputs the graph declares and nothing else.

## Mojo versions

A `.mojoc` is tied to one Mojo version: output of 1.0 does not load in 1.1.
So the Mojo version is part of what a unit is.

- `mopm.toml` lists the exact compiler versions a package builds for:
  `[package] mojo = ["1.0.0", "1.1.0"]` (a string is one version). A package
  version on the registry has one build per Mojo version (`channel.md`,
  "Package naming"): `mopm stage` takes one `.mojoc` for each compiler and
  stages them as the builds of one version (`staged-set.md`), and a build for
  another Mojo can be added later to a published version, from the same
  source (a version that a group published takes it through `mopm stage`;
  `mopm publish` takes one `--compiler` for each run and adds only to a version
  that a single publish made).
  The older `[toolchain] mojo` is read too, as
  alternatives (a lock is made for the first that resolves); setting both is an
  error.
- A **unit id** is `<full name>@<version>#mojo<M>/<mode>[:<file>]`, for example
  `komira-ai/json@0.1.0#mojo1.0.0/lib`. The full name is `<namespace>/<name>`
  (see "Names" below). A reader splits the id at the first `@`: a full name has
  none, and a test file may. One package built for two Mojo versions is
  two units, two actions, two cache entries. `<mode>` is `lib`, `test` (then
  `:<test file>` follows, relative to the workspace) or `bin` (then
  `:<binary name>`).
- A graph is made for one **consumer Mojo version** `M`: `--mojo <M>`, or the
  one version `mopm.toml` lists. Every `lib`, `test`, `bin` and `prebuilt` unit id in it names `M`; the ids of `native` and `generate` units do not. The graph says
  so in its top-level `mojo`.
- The lock is `lock_version` 3 (`lock.md`). It holds,
  per package version, one artifact for each Mojo version it was published
  for, and mopm's toolchain closure hash for each Mojo version it locks and each platform mopm pins (`linux-64`, `linux-aarch64`, `osx-arm64`); a lock that records `linux-64` only still reads. A lock written before namespaces (version 1 or 2) is stale: `plan` refuses it with `mopm.lock predates namespaces (lock_version <n>); run 'mopm lock'`.
- `mopm lock` resolves once for each listed Mojo version and takes, for each
  dependency, the newest version in range that has a build for that Mojo. A
  version mopm pins no toolchain for cannot be listed: `mopm lock` stops with
  `mopm has no pinned toolchain for mojo <M> on <subdir> (it pins <list>)`;
  this mopm pins Mojo 1.0.0, 1.1.0, 1.2.0 and 1.3.0, so `<list>` is
  `mojo 1.0.0, 1.1.0, 1.2.0, 1.3.0 on linux-64, linux-aarch64 and osx-arm64`.
  If no acceptable version has a build for `M`, it stops, writing no lock,
  with

      error: example/http_core 1.2.0 has no .mojoc for Mojo 1.1.0 (published for: 1.0.0). Build with mojo 1.0.0, ask the publisher for a 1.1.0 build, or pin a version that has one.

  `<full name> <version>` is the newest version that matches the requirements;
  `published for` lists the Mojo versions that version has builds for. `plan`
  gives the same line when the lock has no artifact for `M`, and nothing falls
  back to another Mojo.

## Names

Everything in the graph that names a package names it by its **full name**,
`<namespace>/<name>` (`komira-ai/json`): the unit ids, a unit's `package`, the
`package` of a native entry, `native:<full name>/<id>`, `generate:<full name>/<id>` and the root `package`.
The part after the `/` is the package's **import name** (`json`): what Mojo code
imports, the name of the library directory (`src/json`), of the `.mojoc`
(`json.mojoc`, `lib/mojo/json.mojoc` in a conda package) and of the directory
the sources are staged in. A unit's `import` is its package's import name. Two
packages of one import name never meet in one graph (below), so the import
name alone is enough to stage and import a library.

## The graph

```json
{
  "unit_graph": 6,
  "package": "example/app@1.0.0",
  "mojo": "1.0.0",
  "toolchain": { ... },
  "system_libs": [ { ... }, ... ],
  "units": [ { ... }, ... ]
}
```

`unit_graph` is the format version: 8 for a graph that has a `generate` unit
("Generated sources", below), whatever else it holds; 7 for a graph without
one in which a `bin` or `test` unit's profile has `runs_on` ("Build setting",
below); and 6 for every other graph, byte for byte what mopm wrote before
either. A reader refuses another format (`mopm unit`: `<file> is unit graph
format <n>; this mopm reads 6, 7 and 8`). Format 6
is the first with full names: the unit ids and `package` carry the full name,
and each unit has `import`. It includes the `native` unit and the `built` native
entry ("Member natives", below), `system_libs` and the `loads` of a unit
("System libraries", below), `provided` on a `native` unit and `mode` on a built shared entry ("Provided natives",
below) and `link` on the units that link archives ("System libraries of a
native", below); each of these is left out of a graph that has none. `package`
is the root package, `<full name>@<version>`. `units` are sorted by `id`, and the
text is one fixed layout, so the same inputs give the same bytes.

### toolchain

mopm's own pin for `M`, never read from the environment:

| field | meaning |
|---|---|
| `mojo`, `subdir` | the compiler version and platform (`linux-64`, `linux-aarch64` or `osx-arm64`) |
| `cc_target` | the target triple the pinned Zig links for |
| `zig` | `version`, `url`, `sha256`, `size` of the Zig that serves as the C compiler and linker |
| `components` | `name`, `version`, `url`, `sha256`, `size` of the compiler package and, on Linux, the C++ runtime packages it needs (the macOS closure has no such packages) |
| `closure_sha256` | a hash of the whole closure: the Mojo packages (name, version, build, sha256 of each, in order), then the Zig and `cc_target` |

The pins are files in mopm's source, `src/core/toolchain/mojo-<M>-<subdir>.json`
(the closure, made from a pixi lock, `toolchain/README.md`) and
`zig-for-mojo-<M>.json`. A different mopm may pin different bytes for the same
version; that is why the lock records `closure_sha256` and `plan` refuses a
lock whose recorded hash is not the one this mopm computes.

### units

| field | meaning |
|---|---|
| `id` | the unit id above |
| `package`, `import`, `version` | the package's full name, its import name, and its version |
| `kind` | `lib`, `test`, `bin`, `prebuilt`, `native` or `generate` |
| `root` | `lib`: the package directory, relative to the workspace (never containing `..`) |
| `srcs` | `path` (relative to the workspace, never containing `..`) and `sha256` of each source, sorted by path (for a `native` unit: its C sources; for a `generate` unit: its inputs; a `lib`'s `srcs` hold only hand-written files) |
| `generator`, `out` | `generate`: the generator's name and version as text, and the directory its output becomes, relative to the workspace: see "Generated sources" |
| `generated` | `lib`: the ids of the `generate` units whose output it compiles, sorted (left out when none) |
| `soname`, `hdrs`, `cflags`, `cflags_by_os`, `includes`, `needs` | `native`: see "Member natives" |
| `deps` | ids of the units this one imports, in the order `mopm.toml` lists them (order is significant) |
| `natives` | `id`, `soname`, `sha256`, `package` (a full name) of every prebuilt native library in the unit's dependency closure, and `kind`, `needs`, `exclusive` when the lock gives them (left out when `shared`, empty, none); a workspace member's own native library is listed with `id`, `soname`, `package`, `kind`, `mode` (`load` only; left out for `link`), `needs`, `exclusive` (the same omissions) and `built`, the id of the `native` unit that builds or supplies it, and no `sha256`. They are in link order: a library before every library it `needs`, the sonames' order between libraries that do not constrain one another. A closure holding two libraries of one `exclusive` group is refused, naming both (group names are compared exactly: `libcrypto` and `LibCrypto` are two groups; `mopm.toml` refuses a name with leading or trailing whitespace or a control character). The refusal is graph-wide: one unit with a clash refuses the whole graph, so a clash reached only through a dev-only dependency, and so only by the `test:` unit, blocks the build |
| `loads` | `test` and `bin`: the conda names of the system libraries the unit loads at run time, sorted, run dependencies included; each is an entry of the graph's `system_libs` (left out when empty, see "System libraries") |
| `artifact` | `prebuilt`: `url`, `sha256`, `size` of the `.conda` for `M` (from the lock) |
| `mojoc` | `prebuilt`: the `.mojoc` inside that package |
| `profile` | `opt`, `assert`, `debug`: the compiler profile of a `lib`, `test` or `bin`; and `runs_on`, `host` of a `test` or `bin` whose package has `[build]` (left out otherwise, see "Build setting") |
| `outputs` | the file names the unit produces: `<import>.mojoc`, `<test stem>.pass`, a binary's name |
| `key` | see below |

A unit is one package (a `lib`), one test file or one binary of a workspace
member; `mojo precompile` takes a whole package, so nothing is finer. A
registry dependency is a `prebuilt` unit: a `.conda` holding a `.mojoc`, fetched
by url and checked by sha256, never compiled. Workspace members (path
dependencies at any depth) compile from the tree; each must list `M` in its own
`mojo`, and each must be below the workspace directory (see "The workspace"). Two packages of one
import name in the closure are refused before anything is read, each named with
its shortest dependency path from the root (spec/mopm-toml.md, "Rules"): a
package is imported by its import name.

The prebuilt `natives` of a package are declared inputs. A lock
entry whose native library has no `sha256` is refused. A static library
(`kind` static) whose `needs` names a soname that no package in the unit's
closure ships is refused, and so are libraries that need each other, because no
link order puts one before the other; a shared library resolves its needs when
the loader runs, so a need it names that the closure lacks is not judged here.

### System libraries

A package can open a system library at run time: `[native-dependencies] libsqlite = { version = ">=3.40", mode = "load" }`
in its `mopm.toml`, or the same in a registry package, which says so in the
`depends` of its repodata entry. A test that loads such a library must find the
one the lock pins, not whichever the machine has, so the lock names it
(`lock.md`, "System libraries") and the graph passes the pin on.

- `system_libs`: the lock's pins for this graph's `subdir`, sorted by
  `name`, each `name`, `version`, `build`, `url`, `sha256`, `size`: a conda
  package of the library or of something it needs to run. Present when some unit
  has `loads`.
- `loads` of a `test` or `bin` unit: the names of the system libraries of the
  unit's closure (its own package, its dependencies, and for a test the
  dev-dependencies) and, with them, the libraries those need. The library of a
  package that is not in a unit's closure is not in its `loads`. A library is
  loaded by its conda name; names the build system must match against
  `system_libs`. The libraries are loaded, never linked: they are not in
  `natives`.
- A build system puts the unpacked libraries of `loads` on the loader path of
  the run of that unit and of no other action. A rules version that does not know
  `loads` must not read a graph (it would run the test against the machine's
  libraries).
- A lock with no `system_libs` at all gives no `loads` and the graph no
  `system_libs`: the run is not hermetic. A lock that
  has `system_libs`, with a manifest or registry package that loads a library the
  lock does not pin for the graph's subdir, is stale: `plan` refuses with
  `mopm.lock has no system library <name> for <subdir>; run 'mopm lock'`.

### key

`key` is the lower-case hex sha256 of

    "toolchain " <closure_sha256> "\n"
    <the unit as printed, at four spaces of indent, without key>
    { "\n" <key of dependency> }    for each of deps, in order
    { "\nnative " <key of the native unit> }    for each built native of the unit, in link order
    { "\nsystem_lib " <name> " " <sha256> }    for each of the unit's loads, in order

It changes when the unit's id (so `M`), sources, dependency list or order,
natives, profile or outputs change, when the toolchain closure changes, and,
through the dependency keys, when anything it imports changes. A built native
adds the key of its `native` unit, so a unit that links an archive changes
when that archive's sources, headers or flags do. A `generate` unit's key is the
sha256 of its rendering without the key (no toolchain closure: generating does
not depend on the Mojo version or the platform), and a `lib` with `generated`
adds `"\ngenerate " <key of the generate unit>` for each id of `generated`,
after its natives; so an input edit or a change of the generator text moves the
library's key and every key above it, and the bytes the generator writes are in
no key. A unit that loads a system
library changes when the pinned bytes of that library do, not only when its name
does. A build system
adds the hash of the mopm binary that runs the unit to its action key. Editing
one package re-runs it and its dependents; unchanged `.mojoc` bytes stop the
cascade there.

### example

Two packages for Mojo 1.0.0 (the layout is the exact output; hashes shortened):

```json
{
  "id": "example/http_core@1.2.5#mojo1.0.0/lib",
  "package": "example/http_core",
  "import": "http_core",
  "version": "1.2.5",
  "kind": "prebuilt",
  "artifact": {"url": "https://conda.mopm.dev/example/linux-64/mojo-example.http_core-1.2.5-mojo1.0.0_0.conda", "sha256": "aaaa...", "size": 1000},
  "mojoc": "lib/mojo/http_core.mojoc",
  "deps": [],
  "natives": [
    {"id": "z", "soname": "libz_native.so.1", "sha256": "348e...", "package": "example/http_core"}
  ],
  "key": "b6bc..."
}
```

For the same package at Mojo 1.1.0 the unit is `example/http_core@1.2.5#mojo1.1.0/lib`
and its `artifact` is the 1.1.0 build. `tests/` holds the full output for a
workspace built for both (`src/core/unit_graph.zig`, "golden").

## Member natives

A workspace member (the root package, or a path dependency at any depth) can
build a native library of its own: a static archive made from C sources. (A
library another rule builds, static or shared, is `provided`, below.)

```toml
[native.shim]
kind = "static"                    # the only kind a unit graph builds from srcs
srcs = ["native/*.c"]              # globs, relative to the member; required
hdrs = ["native/*.h"]              # optional
cflags = ["-O2"]                   # optional, for every platform
cflags_by_os = { linux = ["-DLINUX"], macos = ["-DMACOS"] }   # optional, appended after cflags on that OS
includes = ["native"]              # optional; default: every directory holding a hdrs file
needs = ["libother.a"]             # sonames of other packages' libraries this one needs
exclusive = "libshim"              # optional group, as for any native library
soname = "libshim.a"               # optional; default lib<id>.a
```

A glob is a `/`-separated path: `*`, `?` and `[abc]` match within a segment,
a segment of `**` matches any number of directories. Names that start with
`.` are never matched, symbolic links are never followed by a glob, and a
pattern that matches no file is refused (a file an earlier pattern named
counts as matched). A path may not be absolute or contain `..`, and a literal
path may not be a symbolic link or pass through one. A file may not be in both
`srcs` and `hdrs`. `cflags_by_os` knows `linux` and `macos`;
any other key is refused. There is no CPU level in a manifest: the build system
compiles at the platform's baseline.

A `both` native, a `shared` one that is not `provided`, a static one with
`mode = "load"`, and a static one with no `srcs` (unless it is `provided`,
below) are refused when the graph is made, naming the manifest and the native.

Each such native is one **`native` unit**, `native:<full name>/<id>` (the id follows
the last `/`, and is not followed by `#mojo<M>`: C code does not depend on the
Mojo version):

| field | meaning |
|---|---|
| `id`, `package`, `import`, `version`, `kind` | the unit id, the member's full name and import name, its version, and `native` |
| `soname` | the archive's file name |
| `srcs`, `hdrs` | `path` (relative to the workspace) and `sha256`, sorted by path |
| `cflags`, `cflags_by_os`, `includes`, `needs` | as the manifest gives them (`includes` relative to the member, and the directories of `hdrs` when the manifest gives none; each left out when empty) |
| `deps`, `natives` | always empty |
| `outputs` | `[soname]` |
| `key` | as for any unit: sources, headers, flags and the toolchain closure |

The unit has no `artifact`: the build system compiles the sources and archives
the objects. Every `lib`, `test` and `bin` unit of the member, and of every
package that depends on it, lists it in `natives` as a **built** entry:

    {"id": "shim", "soname": "libshim.a", "package": "example/app", "kind": "static", "built": "native:example/app/shim"}

It has no `sha256`: the archive is a product of the build. It stands in the
link order like any other native, so a member's archive comes before the
archives it `needs`, whether those are another member's or a prebuilt package's.
The `exclusive` rule and the rule that two natives of one soname may not meet
in a unit apply to built and prebuilt libraries alike.

`mopm pack` and `mopm publish` pack a member's static native from the archive
the build system gives (`--native <id>=<subdir>:<file>`), as they pack any
static native; its file name must be the `soname` of the unit. `mopm lock` of
a project that depends on the published package pins the archive's sha256, so
consumers get a prebuilt entry.

With `--workspace-root` (see "The workspace") a native is named, as any unit of
the member is, by the package and not by where the package sits: a member at
`src/app` that builds `[native.shim]` gives the unit `native:example/app/shim`, whose
`srcs` and `hdrs` are paths from the workspace (`src/app/native/shim.c`), while
its `includes` stay relative to the member. This holds for the root package
and for a path dependency at any depth.

## Provided natives

A native can be built by something other than mopm: `[native.<id>]` with
`provided = true` (and no `srcs`, `hdrs`, `cflags`, `cflags_by_os`, `includes`,
`build` or `outputs`; `mopm.toml` refuses them with `provided`), and `kind`
written out:

- `kind = "static"` (with `mode = "link"`): an archive, which the build system
  packs as `lib<id>.a` (or its `soname`) into the conda artifact; `needs`,
  `exclusive`, `soname` and `link` are read as for any native.
- `kind = "shared"`, with `mode = "link"` (programs link it) or `mode = "load"`
  (the package opens it itself, by its bare name): one shared library per
  platform, `lib<id>.so` in a graph for `linux-64` or `linux-aarch64` and
  `lib<id>.dylib` in one for `osx-arm64`, and no versioned siblings. It may not
  set `soname` or `link`; `needs` and `exclusive` are read as for any native,
  and a shared library's `needs` are resolved by the loader, so a need that is
  not in the closure is not refused.

```toml
[native.sdk]
kind = "shared"
mode = "load"
provided = true
```

The graph has a `native` unit for it, as for a built native, with `"provided":
true`, the `soname` and `outputs`, and no `srcs`, `hdrs`, `cflags` or
`includes`. The build system does not compile it: it supplies the archive or
shared library of that name. The `lib`, `test` and `bin` units that link it list
it in `natives` as built, in the link order of "Member natives" (a library
before every library it `needs`). A shared library's entry has no `kind` (it is
`shared`, the default) and has `"mode": "load"` when the package opens it
itself (left out for `link`):

    {"id": "sdk", "soname": "libsdk.so", "package": "example/sdk", "mode": "load", "built": "native:example/sdk/sdk"}

`mopm unit build` gives a linked shared library to the linker, as it does a
prebuilt one, and puts every shared library of a `test` or `bin` unit, linked or
loaded, in `<out>/lib/` beside the binary, where its run path finds it ("Running
a unit"). The unit's `key` covers the declaration, not the file's bytes,
so a build system that caches by `key` adds the file's digest to the provided unit's key and to the key of every unit that links it: a dependent's `key` hashes the key of the provided unit, never the file. The `mode` of an entry is in the key of the unit that lists it. A consumer
that depends on the published package gets a prebuilt entry from its lock, as
for any native it ships (a lock records no `mode`, so a prebuilt shared library
is linked). A reader that does not know `provided` would make an
empty archive of a unit with no sources; one that does not know `mode` links a
library its package means to load, and one that takes every built entry for an
archive refuses a shared one (`mopm unit` before this: `is not a static archive`).

## System libraries of a native

An archive can leave symbols to the platform: C++ code leaves `std::__1::...`,
`operator new[]` and `__cxa_pure_virtual` to libc++. `[native.<id>] link =
["c++"]` in `mopm.toml` names the system libraries the final link of any
consumer adds. The names are `c++`, `dl`, `m` and `pthread`, a closed list
(they come from published packages and reach linker command lines), none twice;
the native must be `kind = "static"` with `mode = "link"`, and may be `provided`.
`mopm pack`, `publish` and `stage` write `link` into the `<name>.mopm.json` of
the package, `mopm lock` copies it into the lock, and `mopm build` adds it to
the `mojo build` line (`-lc++` after every archive).

A unit with `natives` (`lib`, `test`, `bin` and `prebuilt`) has **`link`**: the
`link` of its natives, each name once, in the order `c++`, `dl`, `m`, `pthread`
(whatever order the natives, or the names in a manifest, were in; libc++ comes
before the libraries it needs). It is the list a build system adds to the final link,
as `-l<name>`, after every archive: the final link of a `test` or `bin` unit,
and the link of anything that links this unit's archives. It is absent when
empty. The `native` units themselves have none: an archive is not linked. A
build system reads the unit's `link` and does not collect the names of the
natives itself; `mopm build` orders the same names the same way, so both give
one list. `mopm unit` refuses a graph file whose `link` has a name outside the
list or a repeated name.

A reader that does not know `link` would link without the libraries and fail on
the undefined symbols. The unit's `key` covers its `link`, so adding a name moves
the key of every unit that links the archive.

## Generated sources

A package whose `mopm.toml` has `[generated.<id>]` (`mopm-toml.md`) has a
library source that a generator writes and that is not committed. Each table is
a unit of kind `generate`, `generate:<full name>/<id>`; like a native unit it
has no `#mojo<M>`, because generating does not depend on the Mojo version:

```json
{
  "id": "generate:example/app/protos",
  "package": "example/app",
  "import": "app",
  "version": "1.0.0",
  "kind": "generate",
  "generator": "protoc-gen-mojo 2",
  "out": "src/app/messages",
  "srcs": [{"path": "src/app/api.proto", "sha256": "aaaa..."}],
  "deps": [],
  "natives": [],
  "key": "bbbb..."
}
```

`srcs` are the table's inputs, relative to the workspace and sorted; `out` is
the directory the output becomes. A `generate` unit has no `root`, `profile` or
`outputs`. The library unit that compiles the output names the unit, right after
its `srcs` and before its `deps`:

```json
"generated": ["generate:example/app/protos"]
```

The library's `srcs` list only its hand-written `.mojo` files, none below an
`out`, and may be empty (it is then left out) when the library directory is all
output. A library directory counts as present when it exists or when an `out`
lies at or below it, so a library that is all generated output need not be in
the tree. A package that has a path dependency with a table has that
dependency's `generate` unit in its graph too. The key rule is in "key".

`mopm plan` runs no generator. It hashes the inputs from the tree, and refuses
with exit status 4:

- a file in the tree below an `out`: `<path> is in the tree, but <out> is the
  output of [generated.<id>]; generated sources are not committed: delete it`
  (paths relative to the workspace);
- an input pattern that matches no file: `<manifest path>: input "<pattern>" of
  [generated.<id>] matches no file`;
- an input whose literal path is, or passes through, a symbolic link:
  `<manifest path>: input "<pattern>" of [generated.<id>] is a symbolic link or
  passes through one; a unit graph reads the files of the member itself`.

The build system runs the generator and gives the output to the library's `mopm
unit build` with `--generated` ("Running a unit"). Nothing here fetches or
runs a generator.

## The workspace

Every path in the graph (`root`, the `path` of each source, the `out` of a `generate` unit, the file named by a
`test:` unit id) is relative to one directory, the **workspace**, and a path
never contains `..`. By default the workspace is the directory `mopm plan` runs
in, so every member is below the package: a path dependency written `../util`
is refused.

    mopm plan --unit-graph --locked --workspace-root <dir>

makes `<dir>` the workspace, for packages that sit beside their dependencies in
one repository (a repository's `src/` holding a directory per package, each
with `{ path = "../other" }`). `<dir>` is relative to the current directory or
absolute, and must be an existing directory that contains the package's
directory (compared after resolving links). Then:

- the paths in the graph are relative to `<dir>`: a package at `<dir>/src/app`
  with the sibling `<dir>/src/util` has the units' roots `src/app/src/app` and
  `src/util/src/util`, and the package's tests are `src/app/tests/...`;
- every path dependency, at any depth, must be below `<dir>` (its path is
  resolved from the package's directory, as `mopm.lock` records it, whichever
  member names it); one that is not is refused, naming the member and `<dir>`.
  A member two others share, or that is reached through another member, is one
  unit;
- the package's own library, binaries and tests are found in its directory, as
  they are without the flag; a library or binary the manifest points at outside
  the package is refused. Tests of members are not planned;
- the "below `<dir>`" check is lexical: `.` and `..` in the paths of `mopm.toml`
  and `mopm.lock` are resolved as text, and symlinks inside `<dir>` are neither
  followed nor checked. A member that is a symlink pointing outside `<dir>` is
  accepted, as it is without the flag. A refusal shows the path as written and,
  when it differs, the resolved one (`.` for `<dir>` itself);
- a unit's `key` hashes its rendering, so it depends on the path from `<dir>`
  and not on where `<dir>` is on disk: the same repository checked out
  elsewhere gives the same graph.

Without the flag the workspace is the current directory and the output is what
it was before the flag existed. The flag is valid only with `--unit-graph`.

## Exit status of `mopm plan`

| status | meaning |
|---|---|
| 0 | the graph was printed |
| 1 | any other failure |
| 2 | a usage error: `--unit-graph` and `--locked` are both required; `--mojo` is required when `mopm.toml` lists several versions; `--workspace-root` needs a directory and is valid only with `--unit-graph` |
| 3 | there is no usable lock, or it is out of date with `mopm.toml` (a requirement, a path dependency or the Mojo versions changed), or it predates namespaces (`lock_version` 1 or 2). Run `mopm lock`; `plan` never repairs |
| 4 | the graph cannot be made from this project and lock: no toolchain pinned for `M`, a lock that does not lock `M` or records another closure, no `.mojoc` for `M`, a native library without sha256, a member outside the workspace or not listing `M`, a missing source, a `--workspace-root` that is not an existing directory or does not contain the package, a file in the tree below the `out` of a `[generated]` table, a generated input that matches no file or is a symbolic link (or passes through one) |

A refusal is one line on standard error, `error: <reason>`.

## Running a unit

    mopm unit build --unit <id> --graph <file> --out <dir> --toolchain <dir>
                    [--src <dir>] [--deps <dir>] [--natives <dir>] [--stage <dir>]
                    [--target-cpu <level>] [--runs-on <place>] [--host <host>]
                    [--generated <generate unit id>=<dir>]...
    mopm unit test  (the same options)

`unit build` builds one `lib`, `test` or `bin` unit. A `native` unit is the build system's to compile and is refused, like a `prebuilt` one. A `generate` unit is refused too, with `<id> is a generate unit: the build system runs its generator and gives its output to the library with --generated; 'mopm unit build' builds Mojo units`. `unit test` builds one
`test` unit and runs the binary; a pass leaves `<test stem>.pass` in `--out`.

| option | the directory holds |
|---|---|
| `--src` (`.`) | the member sources; the graph's `srcs` paths are relative to it |
| `--deps` (`deps`) | `<import>.mojoc` of every unit in the transitive closure of `deps`, flat. A `prebuilt` unit's file is the `.mojoc` unpacked from its `.conda` |
| `--natives` (`natives`) | the native libraries, flat, by `soname`. A prebuilt one is checked against the graph's sha256; a `built` one has no hash to match, and must exist and be, for a static one, an archive (it begins with `!<arch>` followed by a newline), and for a shared one a shared library of the graph's subdir (an ELF64 little-endian shared object for x86_64 or aarch64, a thin 64-bit arm64 Mach-O dynamic library for `osx-arm64`) |
| `--toolchain` | `mojo_compile`, the pinned hermetic wrapper, and `CLOSURE_SHA256`, one line naming the closure it is |
| `--stage` (`<out>.stage`) | scratch: the tree the compiler sees |
| `--out` | the outputs |
| `--target-cpu` (none) | the CPU level, see "Target CPU" below |
| `--runs-on`, `--host` (none) | the build setting over the unit's profile, see "Build setting" below |
| `--generated <id>=<dir>` (none, repeatable) | `<dir>` is the output of the `generate` unit `<id>`, as the build system made it; see below |

Before any program runs, mopm checks every declared input and stops with exit
status 4 and `error: <reason>` on the first that fails: the toolchain's
`CLOSURE_SHA256` is not the graph's `closure_sha256`; `mojo_compile` is
missing; a source is missing or its sha256 is not the graph's; a dependency's
`.mojoc` is missing or empty; a native library is missing or its sha256 is
not the graph's (a built one: missing, or not an archive or a shared library of the subdir, as its `kind` says). A `prebuilt` unit is refused (it is fetched, not built), and
so is `unit test` on a unit that is not a test. Nothing is resolved or
fetched, and nothing but the declared inputs is read.

`--generated` gives a `lib` unit the output of each `generate` unit its `generated` names; the build system runs the generator and mopm never does. A value without `=`, or with an empty side, is a usage error (exit status 2). Exit status 4, before any program runs: a `lib` unit with no `--generated` for a `generate` unit it names; a `--generated` for a unit the unit does not name (for a `test` or `bin` unit every one: it compiles its own file and imports the library's `.mojoc`); the same id twice; and in `<dir>`: a missing or non-directory `<dir>`, a symbolic link, anything that is not a regular file or a directory, a name starting with `.`, a file that is not `.mojo`, a name `plan` would take for a test file (`mopm unit build` checks the path from every directory above the library root, since the graph does not name the package directory, so it refuses a superset), and an empty directory (`<dir>` with no file, or an empty directory inside it). No hash of the output is checked. Every `.mojo` file of `<dir>` is staged below the library root at the unit's `out`, with the other sources.

Then mopm stages the sources and each dependency's `.mojoc` (alone in its own
`-I` directory: a directory given to the compiler holds one `.mojoc`) and
executes `<toolchain>/mojo_compile` with an **empty environment**. mopm does
not set up the compiler: the wrapper owns the closure check, the environment
it builds, zig as `cc`, the runpath rules and the watchdog (exit status 124
when it kills a hung compiler), and mopm passes its exit status on. The
arguments are

    [--runpath=$ORIGIN/lib]  --source-root=<root>  --  <mojo arguments>

- a `lib`: `<root>` is `<stage>/src/<import>`, the package directory, and the command is `precompile -I<dep dir>... <stage>/src/<import> -o <out>/<import>.mojoc`. The wrapper runs the compiler from the parent of the root and names the package by its basename, so the `.mojoc` records `<import>/<file>.mojo` and no staged path: one package staged at two paths gives the same bytes
- a `test` or `bin`: `<root>` is `<stage>/src`, and the command is `build -D ASSERT=<assert> [-D MOPM_RUNS_ON=<place> [-D MOPM_HOST=<host>]] --optimization-level <opt> [-g]
  -I<dep dir>... <stage>/src/<file> -o <out>/<name> [-Xlinker <natives>/<soname>]...`,
  with the shared libraries also copied to `<out>/lib/` beside the binary
  (`--runpath=$ORIGIN/lib`: no absolute path is baked in); a static archive is
  linked into the binary and is not copied. The `-Xlinker` operands are in the
  unit's `natives` order; an entry with `"mode": "load"` is copied and is not
  an operand (its package opens it by its bare name)

A native library reaches the linker as `-Xlinker <path>`. The wrapper's `cc` must hand that
operand to the C driver as an input file: zig's own driver refuses a bare operand given to `-Xlinker` ("unsupported
linker arg"), and buildrules' `cc` shim for `mojo_compile` rewrites it into one. On the pinned compiler and zig (tests/drivers/native_static_test.zig) archives are found whatever their
order (lld does not care), and the order of `natives` is kept for a linker that does.

The `precompile` arguments are those the Mojo build rules that run this
compiler use. The `build` arguments (`-D ASSERT`, `--optimization-level`,
`-Xlinker`) are what `mopm test` and `mopm build` already pass; mopm has not run
them through this wrapper against a real Mojo.

`unit test` runs the binary it built with an environment that holds one
variable, `LD_LIBRARY_PATH=<toolchain>/lib`, when `--toolchain` has a `lib/`
directory, and nothing else: no `HOME`, no `PATH`, nothing of the host's. That
directory is where the compiler's runtime (`libKGENCompilerRTShared.so`) is,
a part of the closure `CLOSURE_SHA256` names, so a test that needs the runtime
can load it and the run still reads only declared inputs. With no `lib/` the
environment is empty. (`unit build` runs only the wrapper, with an empty
environment: the wrapper makes the compiler's own.)

When the wrapper exits 0, the output must exist and not be empty, or the unit
fails. Not done yet: the test supervisor (`mopm test` runs each test file under
timeouts and a group kill; `unit test` runs the binary directly), coverage, and
ISA levels in the graph's profile (the level is an option of the command, below). A workspace member's own native libraries (`[native.<id>]`) are in the graph as `native` units that the build system builds ("Member natives"); mopm does not compile C.

## Target CPU

    mopm unit build ... --target-cpu <level>
    mopm unit test  ... --target-cpu <level>

The level is the CPU a test or binary is compiled for. The caller gives it;
mopm does not read it from the graph, a profile or the environment, and does
not default it. mopm maps it to the compiler's option and nothing else:

| level | passed to `mojo build` |
|---|---|
| `x86-64` | `--target-cpu x86-64` |
| `x86-64-v2` | `--target-cpu x86-64-v2` |
| `x86-64-v3` | `--target-cpu x86-64-v3` |
| `x86-64-v4` | `--target-cpu x86-64-v4` |
| `armv8.0-a` .. `armv8.4-a` | refused: no verified Mojo spelling |
| no `--target-cpu` | no CPU argument: the compiler's own default |

The two arguments are placed right after `build`. Any other value, and an Arm
level, is a usage error (exit status 2, `mopm unit: <reason>` on standard
error) before any input is read or program run. An Arm level is named in the
refusal so the caller can tell "not supported yet" from "misspelt"; it is
accepted the day its spelling has been run against `mojo build`, not before.
(`x86-64` is the lowest x86 level, called v1 elsewhere.)

A `lib` unit gets no CPU argument at any level, because `mojo precompile`
rejects the option and a `.mojoc` holds no machine code: the same library
bytes serve every level, and the level is accepted and ignored for a `lib`.
Only a `test` or `bin` unit, which generates code, differs by level.

**Identity.** The level is not in the unit graph and mopm writes no manifest of
the outputs, so the level is part of the output identity only if the caller
puts it in its cache key. It must: the same unit at two levels is two different
binaries, and nothing in the unit's declared inputs tells them apart. In a Buck2
build the level is an argument of the action, so it is in the action key and in
the output path of the configuration that chose it. We did not add it to the
graph because the graph describes what a unit reads and is meant to be the same
for every level (a `lib` and its key do not change), and we did not write a
manifest because the outputs are the files the graph names, and a new file
would change the set that a caller declares and verifies. A caller that
does not pass the level through its key will reuse a v1 binary for a v3 request.

## Build setting

    mopm unit build ... [--runs-on <aws-lambda|cloud-run|machine>] [--host <shared|owned>]
    mopm unit test  ... (the same)

Where a program runs (docs/design/build-settings.md). `mopm plan --unit-graph`
writes the root package's `[build]` into the profile of each of its `bin` and
`test` units, as written: `"runs_on": "machine", "host": "owned"`, or
`"runs_on": "aws-lambda"` with no `host` off a machine. A `lib` unit never has
them, and a package without `[build]` and without `[generated]` has neither, so its graph is format 6 and
its keys do not move. The profile is part of the unit's text, so the setting is
part of a `bin` or `test` unit's `key`; a graph with it is format 7 (8 when it also has a `generate` unit).

`--runs-on` and `--host` are the per-build choice, and win over the profile with
the rules of `mopm build`: `--runs-on` replaces the profile's whole setting (its
`host` goes with it), and `--host` alone keeps the profile's `runs_on`. The
merged setting is checked by the same resolver and gives the same defines
(`spec/build-settings.md`): `-D MOPM_RUNS_ON=<place>` and, on a machine,
`-D MOPM_HOST=<host>`, right after `-D ASSERT` on the unit's `build`. A `lib`
unit gets none whatever the flags, as `mojo precompile` gets no define. No
setting in the profile and no flag is no define: the command is the one above.

- An unknown place or host, `--host` with a `--runs-on` other than `machine`,
  or `--runs-on machine` without `--host` is a usage error (exit status 2,
  `mopm unit: <reason>`) before any input is read.
- A profile mopm would not write (an unknown `runs_on` or `host`, a `host` off a
  machine, `machine` with no `host`) is refused, naming the unit, whatever the
  flags; so is a merged setting the resolver refuses, such as `--host owned` on a
  unit whose profile says `aws-lambda`, or a program for `aws-lambda` or
  `cloud-run` in a graph of `osx-arm64` (the graph's subdir is the system the
  unit is built for; a test is not refused for it). Exit status 4, `error:
  <reason>`, after the graph and the unit are found and before any source,
  dependency or toolchain file is read or any program run.

The flags are not in the graph. As with `--target-cpu`, a caller that builds one
unit with two settings must keep the flags in its own action key and name the
outputs by the action, not by the unit `key`.
