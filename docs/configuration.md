# Configuration

This page lists every setting mopm reads, in `mopm.toml`, in `mopm.lock` and in the configuration of the user, with its type, its default, the values it allows and an example. It is part three of the documentation, after [why mopm exists and how it is built](why-and-design.md) and [getting started](getting-started.md), and it is derived from the parsers in `src/core/manifest.zig`, `src/core/toml.zig`, `src/core/lock.zig` and `src/core/credentials.zig`, not from the plan. Where [the mopm.toml draft](../spec/mopm-toml.md) and the code disagree, this page says what the code does today. Every file named in [the worked examples](examples.md) is a real package that the CI of this repository reads with the built `mopm`.

## Where each setting lives

| setting | file or flag | written by | read by |
|---|---|---|---|
| the package: name, version, dependencies, targets | `mopm.toml`, in the package's root | you, and `mopm new`, `mopm init`, `mopm add`, `mopm remove` | `metadata`, `lock`, `update`, `tree`, `sync`, `add`, `remove`, `plan`, `pack`, `publish` |
| the exact packages and bytes | `mopm.lock`, beside `mopm.toml` | `mopm lock`, `update`, `add`, `remove`, `sync` | `tree`, `sync`, `plan`, `lock` |
| an account on a registry | `credentials.json`, in the config directory | `mopm login`, `logout` | `publish`, `whoami`, `logout` |
| which registry | `--registry prod, gamma, beta or a URL` | the command line | the commands that talk to a registry |
| which Mojo environment | `--prefix`, `CONDA_PREFIX`, `MODULAR_HOME` | the command line, your shell | `build`, `run`, `repl`, `test` |

There is no other file. `mopm run`, `repl` and `test` read `mopm.toml` only for `[generated.<id>]` tables (see below) and, for `test`, `[build]`: a test is found by its path, `tests/**/test_*.mojo` and `src/**/tests/test_*.mojo`. `mopm build` reads it for the `[targets]` it builds when you name no program, `[build]`, the path dependencies whose source directories it makes importable (see [getting started](getting-started.md)), and the `[generated.<id>]` tables of the package and of those path dependencies, each of which then needs `--generated <package name>/<id>=<dir>` (see below). mopm does not read a global or a per-user settings file besides `credentials.json`, and the Mojo toolchain that a build system gets from `mopm plan` is pinned in mopm's own source (`src/core/toolchain/`), not in a file you edit. Two directories are made for you and are not settings: `.mopm/` (the environment `mopm sync` makes, and `.mopm/generated/`, the copies of libraries that `--generated` compiles) and `target/` (`target/mopm/` is what `mopm test` builds; `target/build/` is where `mopm build` with no program writes the library and the programs).

## mopm.toml

`mopm.toml` is read from the current directory; `mopm metadata <path>` and `--manifest <file>` of `pack` and `publish` name another. The file is UTF-8 text of at most 1 MiB. mopm reads it with a strict subset of TOML 1.0, and refuses any key or table it does not know, so a typo is an error with a line and column and not a setting that silently does nothing. `mopm metadata` prints how the file was read, as JSON.

### The TOML subset

| accepted | refused, with a message that says so |
|---|---|
| tables `[a.b]`, dotted keys, bare and quoted keys | arrays of tables `[[x]]` (write an inline array of tables) |
| basic strings with the escapes `\b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX`, literal strings `'...'` | multi-line strings, `"""` and `'''` |
| decimal integers that fit 64 bits, without a leading zero | floats, dates and times, `_` in integers, hexadecimal, octal and binary integers |
| booleans, arrays (over several lines, with comments), inline tables | an inline table extended after it is closed, a key or a table defined twice |

Comments run from `#` to the end of the line. Integers and booleans are read, but only a value inside `[package.metadata]` may be one: every key of mopm itself takes a string, an array of strings or a table, and refuses anything else (`'name' in [package] must be a string, not an integer`).

### Top level

Any key other than these is refused, including `workspace`, `tool` and `profile`. There is no `[workspace]` table: the packages of one repository are path dependencies of each other (see the workspace example).

| key | type | default | allowed | example |
|---|---|---|---|---|
| `package` | table | none, required | see `[package]` | `[package]` |
| `toolchain` | table | none | see `[toolchain]`; not together with `[package] mojo` | `[toolchain]` |
| `build` | table | none | see `[build]`; only in a package with programs | `[build]` |
| `dependencies` | table | empty | see Dependencies | `[dependencies]` |
| `dev-dependencies` | table | empty | see Dependencies | `[dev-dependencies]` |
| `native-dependencies` | table | empty | see Native dependencies | `[native-dependencies]` |
| `native` | table | empty | one subtable per library, see `[native.<id>]` | `[native.curl_shim]` |
| `generated` | table | empty | one subtable per generated source, see `[generated.<id>]` | `[generated.protos]` |
| `targets` | table | empty | see `[targets]` | `[targets]` |

### `[package]`

| key | type | default | allowed | example |
|---|---|---|---|---|
| `name` | string | none, required | a full name, `<namespace>/<name>`: the namespace is a GitHub login in lower case (letters, digits and single hyphens, 1 to 39 characters; not a conda subdir such as `linux-64`, nor `index`, `quarantine`, `native-mirror` or `poll`); the name, which Mojo code imports, is a lowercase letter, then lowercase letters, digits and `_`, 2 to 64 characters in all, and not a Mojo keyword (`for`, `fn`, `struct`, ...), a builtin it would shadow (`len`, `print`, `range`, ...), a top-level module of the Mojo standard library (`collections`, `memory`, `os`, ...) or `mopm`, `mojo`, `max`, `modular`, `std`, `stdlib`. A name without a namespace is refused with the full form in the message | `name = "example/http_client"` |
| `version` | string | none, required | semantic versioning: `MAJOR.MINOR.PATCH` with an optional `-pre.release` and `+build`. `pack` and `publish` accept exactly `MAJOR.MINOR.PATCH` | `version = "0.4.0"` |
| `description` | string | none | any string; mopm checks only that it is a string | `description = "HTTP/1.1 client"` |
| `license` | string | none | any string; mopm checks only that it is a string | `license = "Apache-2.0"` |
| `repository` | string | none | any string; mopm checks only that it is a string | `repository = "https://github.com/example/http_client"` |
| `readme` | string | none; `publish` uses `README.md` beside the manifest when it exists | a path, relative to the directory of `mopm.toml`, of a UTF-8 file of at most 64 KiB (65,536 bytes) | `readme = "README.md"` |
| `publish` | boolean | `true` | `false` marks a package that is never published, such as a test-support helper that other members use by `path` (in `[dependencies]` or `[dev-dependencies]`). `pack`, `publish` and `mopm stage` refuse it; `mopm stage` with no package names leaves it out and prints a line for it. A package that is published may not have one in `[dependencies]` (a `[dev-dependencies]` entry is fine). `lock`, `sync`, `build`, `test` and `plan` treat it like any other package | `publish = false` |
| `mojo` | string or array of strings | none | exact compiler versions, such as `"1.0.0"`: at least one, none empty, none repeated; not together with `[toolchain]` | `mojo = ["1.0.0", "1.1.0"]` |
| `metadata` | table | none | any keys and values the TOML subset reads | `[package.metadata.some_tool]` |

The part of the name after `/` is the import name (`import http_client`). It is also the name of the package's directory under `src/` that `mopm new` makes, and of the directory `[targets] lib` names; the lock keys a package by its full name, and the registry names its conda package `mojo-<namespace>.<name>` (`komira-ai/json` is `mojo-komira-ai.json`). Two packages of one dependency closure may not have the same import name. `homepage` and `keywords`, which [the mopm.toml draft](../spec/mopm-toml.md) lists, are not keys of the parser today: `unknown key 'homepage' in [package]`.

`mojo` in `[package]` makes a lock (below) for every version listed, and a unit graph for one of them. `[package.metadata]` is the one place for the settings of other tools: mopm neither reads nor checks it, and `mopm metadata` prints it under `package.metadata`, in file order, only when the file has it.

### `[toolchain]`

The older spelling of the compiler pin, and what `mopm new` writes. The lock is the same as for `[package] mojo`, with one Mojo version: the first in the list that resolves.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `mojo` | string or array of strings | none, required when the table is there | the same as `[package]` `mojo`; a list is read as alternatives, not as all of them | `mojo = "1.0.0"` |

`mopm lock`, `update`, `add`, `remove` and `sync` stop with `mopm.toml has no [toolchain] mojo` when the file names no compiler in either place. `mopm plan` makes a unit graph for one compiler: with several versions listed it asks for `--mojo <version>`.

### Dependencies: `[dependencies]` and `[dev-dependencies]`

Each entry is `"<namespace>/<name>" = <requirement>` or `"<namespace>/<name>" = { version = <requirement> }` or `"<namespace>/<name>" = { path = <directory> }`. The key is a full name and follows the rules of a package name, except that an import name which is a module of the Mojo standard library is read with a warning instead of refused; TOML needs the quotes because it holds `/`. A path dependency's key is the `[package] name` of the `mopm.toml` at the path. `[dev-dependencies]` has the same entries; they are locked and shown in `mopm tree`, and they are dependencies of the test units of `mopm plan`, but they are not part of a packed package.

The keys of the table form:

| key | type | default | allowed | example |
|---|---|---|---|---|
| `version` | string | none | a version requirement (below); beside a `path` it is the requirement that `pack` and `publish` write in place of the path | `{ version = "0.9" }` |
| `path` | string | none | a non-empty directory with its own `mopm.toml` that names the same package; relative to the directory of the manifest that names it | `{ path = "../util" }` |

An entry needs a `version`, a `path`, or both. With both, `{ path = "../util", version = "0.3" }`, the path is what `mopm lock`, `tree`, `plan`, `build` and `sync` use (the package is built from that directory, and the lock records it as a path), and the version is not looked up in the registry. `mopm pack` and `mopm publish` do the opposite: they write the version into the package they make and never the path, so a consumer of the package asks the registry for `util` 0.3 and gets the registry's copy. The `version` is a version requirement like any other, and a requirement that is not one is refused when the file is read.

Two rules apply when you pack, each refused before any file is made or request is sent, with exit status 1:

- A path dependency with no `version` cannot be packed: `dependency 'x' is a path dependency with no version; add 'version' beside its 'path'`, because a consumer has no checkout to read the path from and nothing says which versions work.
- The package at the `path` must satisfy the `version`: `mopm pack` reads the `mopm.toml` of that directory and refuses with `dependency 'x' requires version "0.4", but the package at '../util' is version 0.3.4; change the requirement or the version of that package` when its `[package] version` is outside the requirement.

A version requirement is a comma-separated list of comparators that must all hold, or `*`:

| form | meaning |
|---|---|
| `"1.2"`, `"^1.2"`, `"1.2.3"` | caret: compatible versions, as cargo reads them (`"1.2"` is at least 1.2.0 and below 2.0.0) |
| `"~1.2"` | tilde: at least 1.2.0 and below 1.3.0 |
| `"=1.2.3"`, `">1.2"`, `">=1.2"`, `"<2"`, `"<=1.5.0"` | an operator and one to three parts |
| `"1.*"`, `"1.2.*"` (also `x` and `X`) | a wildcard, with no operator |
| `">=1.2, <1.5"` | several comparators, joined by commas |
| `"*"` | any version, on its own |

A requirement is refused when it is empty, has an empty comparator, names build metadata (`+...`), has more than three parts, or puts a pre-release on a partial version. A requirement with a pre-release is accepted by the reader, and `pack` refuses it ("a pre-release in a requirement has no conda spelling"). `mopm add <name>` writes `^X.Y.Z`; `mopm add <name>@<requirement>` writes what you gave.

### Native dependencies: `[native-dependencies]`

One entry per library, `name = "1.6"` or `name = { version = ..., kind = ..., mode = ... }`. The name starts with a letter or digit and holds letters, digits and `_ - . +`.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `version` | string | none | a version requirement as for a dependency; `pack` writes it in the conda spelling after the package name, and refuses one with a pre-release; every other command leaves it alone | `version = ">=1.2"` |
| `kind` | string | none | `"shared"` or `"static"` | `kind = "shared"` |
| `mode` | string | `"link"` | `"link"`: mopm computes the linker flags; `"load"`: the package opens the library itself | `mode = "load"` |

`mopm pack`, `mopm publish` and `mopm stage` record each library with `mode = "load"` (and `kind` shared or not set) in `depends` of `info/index.json`, after the compiler and the Mojo dependencies, so that installing the package installs the library: `lz4 = { version = ">=1.9.3", mode = "load" }` becomes `lz4-c >=1.9.3`. The name is the conda package name, except for these libraries, which are mapped from their name, their library name (`lib` before it) or their file name (`liblz4.so.1`): `lz4` to `lz4-c`, `z` and `zlib` to `libzlib`, `bz2` to `bzip2`, `lzma` and `xz` to `liblzma` (the package of the runtime library `liblzma.so.5`; conda-forge's `xz` is a metapackage of command line tools and a development package, with no library to load, and is not written any more, but a package that names it is still accepted by the registry), `zstd` to `zstd`, `snappy` to `snappy`, `brotlidec` to `libbrotlidec` (the decoder only; the encoder and the `brotli` command are other packages and are not mapped), and `sqlite3` and `sqlite` to `libsqlite` (the library; the `sqlite` package is the command line tool and is not mapped). Two entries for one conda package, a name with an upper case letter and a name starting with `mojo-` are refused. The registry accepts a package that names any conda package here. It warns, and still publishes, when conda-forge does not list the name (a likely typo), and `mopm publish` prints the warning (spec/channel.md). A library with `mode = "link"` is not packed yet: `pack` says `only mode = "load" is packed`.

### Native libraries: `[native.<id>]`

A native library that the package builds and ships. The id is a lowercase identifier.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `kind` | string | `"shared"` | `"shared"`, `"static"` or `"both"` | `kind = "shared"` |
| `mode` | string | `"link"` | `"link"` or `"load"` | `mode = "link"` |
| `build` | string | none | any string; mopm does not run it | `build = "cmake -S native -B out"` |
| `outputs` | array of strings | empty | any strings | `outputs = ["out/libcurl_shim.so.1"]` |
| `needs` | array of strings | empty | sonames (`lib<name>.<suffix>`) of native libraries of other packages that this one needs; for a static archive they fix its place on the link line (an archive comes before the archives it needs) | `needs = ["libcrypto_sys.a"]` |
| `exclusive` | string | none | a group name, not empty, with no leading or trailing whitespace and no control character; recorded in the lock and the unit graph; a closure holds one library of a group: `mopm plan --unit-graph` refuses a unit whose closure has two, and the link plan reports `exclusive_conflict`, each naming both libraries; the lock itself may hold several (units that do not share a closure may each use one); group names are compared exactly, case included, so a name with a space at either end or a control character is refused (by `mopm.toml` and by the registry) | `exclusive = "libcrypto"` |
| `soname` | string | `lib<id>.a` | for `kind = "static"` only (a shared library may not set it): an archive name `lib<name>.a` with no other dot; the file name of the archive of a native built from `srcs` | `soname = "libz_sys.a"` |
| `srcs` | array of strings | empty | paths or globs of the C sources, relative to the package directory; `*`, `?` and `[abc]` match within a path segment and a `**` segment matches any number of directories; not absolute, no `..`, no names starting with `.`; a glob skips symbolic links and a literal path may not be one or pass through one; each must match a file, and no file is in both `srcs` and `hdrs`; required for a native in a unit graph | `srcs = ["native/*.c"]` |
| `hdrs` | array of strings | empty | headers, as `srcs` | `hdrs = ["native/*.h"]` |
| `cflags` | array of strings | empty | compiler flags for every platform | `cflags = ["-O2"]` |
| `cflags_by_os` | table | empty | `linux` and/or `macos`, each an array of strings appended after `cflags` on that OS; any other key is refused | `cflags_by_os = { linux = ["-DLINUX"] }` |
| `includes` | array of strings | the directories holding `hdrs` files | include directories relative to the package directory, as `srcs` paths; `"."` is the package directory | `includes = ["native"]` |
| `link` | array of strings | empty | system libraries the final link of any consumer of this static archive adds, each as `-l<name>`, once, after every archive, in the order `c++`, `dl`, `m`, `pthread`; for an archive that leaves symbols to the platform (a C++ archive names `"c++"`). Only `"c++"`, `"dl"`, `"m"` and `"pthread"`, none twice; needs `kind = "static"` and `mode = "link"`; works with `provided = true` and without | `link = ["c++"]` |
| `provided` | boolean | `false` | the library is built by something else (a build system's rule); mopm compiles nothing for it. A static archive (`kind = "static"`, `mode = "link"`) is packed as `lib<id>.a` (or its `soname`); a shared library (`kind = "shared"`, `mode = "link"` or `"load"`) as `lib<id>.so` on Linux and `lib<id>.dylib` on macOS, and may not set `soname`. Needs `kind` written out (`"static"` or `"shared"`; `"both"` is refused), and refuses `srcs`, `hdrs`, `cflags`, `cflags_by_os`, `includes`, `build` and `outputs` | `provided = true` |

`mopm plan --unit-graph` makes each native of a workspace member (the root package or a path dependency) with `srcs` a `native` unit that the build system compiles into the archive (spec/unit-graph.md, "Member natives"). A `provided` native is a `native` unit with no sources, whose file the build system supplies: a static archive, or a shared library named for the graph's subdir, `lib<id>.so` for `linux-64` and `linux-aarch64` and `lib<id>.dylib` for `osx-arm64` (spec/unit-graph.md, "Provided natives"); `mopm unit build` links a shared one with `mode = "link"` and puts every shared one beside the binary it builds, where the binary's run path finds it. The graph refuses a static native with `mode = "load"`, a shared one that is not `provided`, `kind = "both"`, and a static one with no `srcs` unless it is `provided`. A unit that links archives naming `link` libraries lists them in its own `link` (each once, in link order of the archives) (spec/unit-graph.md, "System libraries of a native"). A manifest has no CPU level: the build system compiles at the platform baseline.

`mopm pack` and `mopm publish` pack a library with `kind = "static"` and `mode = "link"`, or with `kind = "shared"` and `mode = "link"` or `mode = "load"` (`load`: the package opens the library itself, by its bare name, such as `libanswer.so` on Linux and `libanswer.dylib` on macOS); `kind = "both"` and a static library with `mode = "load"` are refused. The library is not built by mopm (`build` and `outputs` are descriptive), it is the file named for each subdir with `--native <id>=<subdir>:<file>`. The file name is `lib<stem>.a` for a static archive, and for a shared library `lib<stem>.so` in `linux-64` and `linux-aarch64` and `lib<stem>.dylib` in `osx-arm64`: the name must be the subdir's, `<stem>` has no `.` or `/` and is the same in every subdir, and a versioned name such as `libx.so.1` is not packed. mopm checks the contents against the subdir: an `ar` archive for a static library; for a shared one an ELF64 little-endian shared object for x86_64 (`linux-64`) or aarch64 (`linux-aarch64`), or a thin 64-bit arm64 Mach-O dynamic library (`osx-arm64`; a fat file is refused). A shared library may not set `soname`, which names a static archive. The `soname` of an archive's file is its name; a shared library's soname is its Linux name, and its macOS name is recorded under `macos` in the metadata (`spec/channel.md`). A package that declares a native library has no `noarch` file, and every subdir it packs needs a file for every library it declares. The `.mopm.json` that `pack` writes is the same bytes in every subdir's file; what differs between platforms (the archive's sha256 and size) is in `info/about.json` of each file, under `mopm_native`, which nothing reads back.

`mopm pack`, `mopm publish` and `mopm stage` also write `source_sha256` into the `.mopm.json` whenever the library directory exists or the package has a `[generated.<id>]` table: the sha256 of a text with one line `<sha256 of the file> <path>` and a newline for each of the package's `mopm.toml`, every file under its library directory (`[targets] lib`) and the source of each program in `[targets] bins`, sorted by path (as bytes), the paths relative to the package directory and written with `/`. A package with `[generated.<id>]` tables also has a line for each file its `inputs` match outside the library directory, and is refused when a file is committed at or below an `out`; the bytes a generator writes are in no line. Because the file is the same bytes for every compiler, the files of all the builds of a version carry the same `source_sha256`; the registry compares the metadata of a build to the version's to decide whether a build for another Mojo may be added to a published version (see [publishing a workspace](publishing-a-workspace.md)).

### `[targets]`

| key | type | default | allowed | example |
|---|---|---|---|---|
| `lib` | table | `src/<name>` (the import name), when that directory exists | a table with the keys below, whose `path`'s last component is the import name: Mojo imports a package by its directory's name | `lib = { path = "src/http_client" }` |
| `bins` | array of tables | empty | tables with `name` and `path` (below) | `bins = [{ name = "fetch", path = "src/fetch.mojo" }]` |
| `tests` | array of strings | empty | any strings | `tests = ["tests"]` |

The keys of `lib` and of each entry of `bins`:

| key | type | default | allowed | example |
|---|---|---|---|---|
| `path` | string | none, required | the package directory (`lib`) or the Mojo file with the `main` (`bins`), relative to the manifest; for `mopm plan`, below the root project | `path = "src/main.mojo"` |
| `name` | string | none, required (`bins` only) | the file name of the program that unit makes | `name = "fetch"` |
| `entry` | boolean | `false` | `lib` only. `true` declares an entry library, which turns the build setting into a concrete runtime and request entry: its sources may read `MOPM_RUNS_ON` and `MOPM_HOST` inside a function body (see `[build]`) | `lib = { path = "src/app_entry", entry = true }` |

### Programs in a published package

A package can publish programs, for example benchmarks users run on their own machine. List each one in `[targets] bins`, with a `name` of lower case letters, digits and underscores and the `path` of the `.mojo` file with the `main`. `mopm pack`, `mopm publish` and `mopm stage` put that file in the package of every subdir, at `lib/mojo/<package>.bins/<name>.mojo`, and refuse a name the registry would refuse, a name listed twice, a path outside the package directory or not ending in `.mojo`, and a file that is missing or empty. What is published is source, never an executable (the registry refuses one): the program is built by the Mojo of the machine that runs it, so it is the same program everywhere and its numbers are that machine's.

`mopm sync` installs the file with the rest of the package. `mopm run --bin <package>:<program>` runs it with the environment's packages importable, as `mopm run <file.mojo>` would run a file; it refuses a package that is not installed and a program the package does not ship (and says which it ships). A program is one file: it imports the package's library and its dependencies, not other files of its source tree. Arguments for the program go after `--` and reach it verbatim, even ones that look like options (`mopm run --bin benchy:agg_state_bench -- --iters 1000`); with no `--` the program gets none. `mopm run` builds with mojo's own default optimisation level unless you choose one: `--opt-level <0-3>` passes `--optimization-level <n>` to `mojo run`, so a benchmark that must be optimised and reproducible names it (`--opt-level 3`). The choice is a flag of the run, not a key of `[targets]` or an environment variable.

### Generated sources: `[generated.<id>]`

A library source that a generator writes and that is not committed. The id is a lowercase identifier. mopm never runs the generator: a build system runs it and gives the output to `mopm unit build` (spec/unit-graph.md, "Generated sources"), and without a build system you run it yourself and pass the output directory to `mopm build`, `mopm build <file>`, `mopm run`, `mopm repl` or `mopm test` as `--generated <package name>/<id>=<dir>`, once for each table of the package in the current directory and of its path dependencies. mopm copies the library and the `.mojo` files of `<dir>` into `.mopm/generated/` and compiles that copy (a program in the directory that holds the library directory, such as `src/main.mojo`, is compiled from a copy of it beside the library's copy, because Mojo searches a program's own directory before every `-I`; its own directory stays importable after the copies, and a path relative to the program names one relative to its copy); `<dir>` holds only `.mojo` files (no link, no name starting with `.`, no test-file name, not empty). A command run without the option for a table refuses, naming the table and the option; `--print-cmd` checks the directories and writes nothing; `mopm test --list` needs none, but `mopm test --list --check` builds the tests, so it takes `--generated` and refuses without it like a run. Nothing changes for a package without the table.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `generator` | string | none, required | the generator's name and version as text, not empty; it moves the unit graph's keys, so a generator whose output changes for the same inputs bumps it | `generator = "protoc-gen-mojo 2"` |
| `inputs` | array of strings | none, required | paths or globs of the package's own files the generator reads, not empty; relative, no `..`, no `.` or empty segment, none under an `out`; a pattern that matches no file, or a link, is refused by `mopm plan` | `inputs = ["*.proto"]` |
| `out` | string | none, required | the directory the output becomes, relative to the package: the library directory or below it, not overlapping another table's `out`; a file committed there is refused by `mopm plan`, `pack`, `publish` and `stage`, and left out of the copy that `--generated` compiles | `out = "src/app/messages"` |

```toml
[generated.protos]
generator = "protoc-gen-mojo 2"
inputs = ["src/app/*.proto"]
out = "src/app/messages"
```

`mopm metadata` does not print the table, and `mopm.lock` does not change. An older mopm refuses the file with `unknown key 'generated' in mopm.toml`.

### `[build]`

Where the package's programs run ([the build settings design](design/build-settings.md)). Only a package with programs (`[targets] bins`) may have the table: a library reads the setting and never sets it. mopm checks it when it reads the file, and `mopm metadata` prints it under `build` (only when the file has the table).

`mopm build` (with no program) and `mopm test` compile with it: each program's and each test's `mojo build` gets `-D MOPM_RUNS_ON=<runs-on>` and, for `machine`, `-D MOPM_HOST=<host>`; the library's `mojo precompile` never does, so its `.mojoc` is the same for every setting. A package without `[build]` compiles with the same commands as before. The flags `--runs-on <aws-lambda|cloud-run|machine>` and `--host <shared|owned>` of `mopm build`, `mopm run` and `mopm test` win over the table for one command: `--runs-on` replaces both keys, so `host` then comes from `--host` alone (a manifest with `runs-on = "machine"` and `host = "owned"`, built with `--runs-on aws-lambda`, builds for Lambda), and `--host` alone keeps the table's `runs-on`. `mopm build <file.mojo>` and `mopm run` take the setting from the flags only. `mopm build` and `mopm run` refuse `aws-lambda` and `cloud-run` for macOS, where those places' Linux programs cannot be built. Every input with its defines or its message is in [spec/build-settings.md](../spec/build-settings.md).

| key | type | default | allowed | example |
|---|---|---|---|---|
| `runs-on` | string | none, required when the table is there | `"aws-lambda"`, `"cloud-run"` or `"machine"`: where the program runs | `runs-on = "cloud-run"` |
| `host` | string | none | `"shared"` or `"owned"`, whether the program shares the machine with other programs or owns it; required with `runs-on = "machine"`, refused with any other place | `host = "owned"` |

```toml
[build]
runs-on = "machine"
host = "owned"          # a database server on its own machine: one worker per core
```

What is refused, with the message after `mopm.toml:<line>:<column>:`:

| input | message |
|---|---|
| `runs-on = "lambda"` | `[build] runs-on = "lambda" is not a place mopm knows; use "aws-lambda", "cloud-run" or "machine"` |
| `runs-on = "aws-lambda"` and `host = "owned"` | `[build] host is only for runs-on = "machine"; a Lambda function does not own its host (remove host)` |
| `runs-on = "cloud-run"` and a `host` | `[build] host is only for runs-on = "machine"; a Cloud Run service does not own its host (remove host)` |
| `runs-on = "machine"`, no `host` | `[build] runs-on = "machine" needs host = "shared" or host = "owned"` |
| `host = "dedicated"` | `[build] host = "dedicated" is not a host mopm knows; use "shared" or "owned"` |
| no `runs-on` | `[build] is missing 'runs-on'` |
| `[build]` in a package with no programs (`[targets] bins` empty) | `[build] is for a package with programs; a library reads the setting and never sets it` |
| an unknown key in `[build]` | `unknown key '<key>' in [build]` |

Only an entry reads the setting, so a library's `.mojoc` is the same for every setting. `mopm plan`, `mopm build` (with no program), `mopm pack`, `mopm publish` and `mopm stage` refuse a library source that names `MOPM_RUNS_ON` or `MOPM_HOST`, unless `[targets] lib` says `entry = true`; in an entry library they refuse such a line at the left margin (a module-level `comptime`), because the setting is read inside a function body. The sources are the `.mojo` files below the library directory that are not tests and not under a name starting with `.`; a name counts where it stands alone (`MOPM_HOSTNAME` is not `MOPM_HOST`), and a line whose first character other than a space or a tab is `#` is a comment. The check is a text search and compiles nothing. The messages name the file, relative to the package (to the workspace for `mopm plan`), and the line:

```
src/app_cache/pool.mojo:12: a library reads MOPM_RUNS_ON; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }
src/app_entry/serve.mojo:3: an entry library reads MOPM_HOST outside a function body; read the build setting inside the function that uses it
```

### What reads each key

Accepted does not mean used. This table says, for every table and key, which commands act on it today; "metadata only" means that the key is checked and printed by `mopm metadata` and no other command reads it.

| key | what reads it |
|---|---|
| `package.name`, `package.version` | `lock`, `tree`, `plan`, `pack`, `publish`, and the lock entry of a path dependency |
| `package.description`, `package.license`, `package.repository` | metadata only: `pack` and `publish` do not send them |
| `package.readme` | `publish`, which sends the file's text; `--readme <file>` overrides it |
| `package.publish` | `pack`, `publish` and `stage`, which refuse a package with `publish = false` (`stage` with no names leaves it out); no other command reads it, so `lock`, `sync`, `build`, `test` and `plan` treat the package like any other |
| `package.mojo`, `toolchain.mojo` | `lock`, `update`, `add`, `remove`, `sync`, `plan` |
| `build.runs-on`, `build.host` | `build` (with no program) and `test`, which pass them to each program's and test's compile as `-D MOPM_RUNS_ON` and `-D MOPM_HOST` (see `[build]`) |
| `package.metadata` | metadata only |
| `dependencies` | `lock`, `update`, `tree`, `sync`, `plan`; `pack` writes them as the package's conda dependencies |
| `dev-dependencies` | `lock`, `tree`, `plan`; not packed |
| `native-dependencies` | `pack`, `publish` and `stage` write each one with `mode = "load"` as a conda dependency (see Native dependencies) and refuse one with `mode = "link"` or `kind = "static"` |
| `generated.<id>.generator`, `.inputs`, `.out` | `plan` (a `generate` unit and the library's `generated` list), `unit build`, `build`, `run`, `repl` and `test` (with `--generated`), and `pack`, `publish` and `stage` (the digest); `metadata` does not print them |
| `native` | `pack`, `publish` and `stage` pack a library with `kind = "static"` and `mode = "link"`, or with `kind = "shared"` and `mode = "link"` or `"load"` (`needs` and `exclusive` go into the package's metadata), and refuse `kind = "both"` and a static library with `mode = "load"`; `metadata` shows it |
| `targets.lib` | `plan`, which makes a unit of it |
| `targets.lib.entry` | `plan`, `build`, `pack`, `publish` and `stage`, which refuse a library source that reads the build setting unless it is `true` (see `[build]`) |
| `targets.bins` | `build` and `plan` (a unit of each program); `pack`, `publish` and `stage` ship each program's source in the package, and `mopm run --bin <package>:<program>` runs it from an installed package (see Programs in a published package) |
| `targets.tests` | metadata only: `mopm test` and `mopm plan` find the tests by their path |

### What pack and publish refuse

`mopm pack` and `mopm publish` read the manifest first and refuse, before any request: a version that is not exactly `MAJOR.MINOR.PATCH` ("digits, no leading zeros, no pre-release or build part"), a path dependency with no version or one whose package is outside its version, a requirement with a pre-release, a `[native-dependencies]` entry that is not `mode = "load"` and `kind = "shared"`, a `[native.<id>]` of `kind = "both"`, a static one with `mode = "load"` or a shared one that sets `soname`, a native library without a file for a subdir it packs (or any native library in a `noarch` file), a static archive that does not begin with `!<arch>` or is not named `lib<name>.a`, a shared library that is not the subdir's form (an ELF64 shared object for the subdir's machine, or a thin arm64 Mach-O dynamic library) or not named `lib<stem>.so` (Linux) or `lib<stem>.dylib` (`osx-arm64`) with one stem in every subdir, a compiler that is not digits and dots, and an empty `.mojoc` file. `mopm publish` also refuses a readme over 64 KiB or not UTF-8, a package file over 100 MB, and more than 20 files for one version. The registry has its own limits, which [getting started](getting-started.md) lists.

They also refuse a library source that reads the build setting, unless the library is an entry library (see `[build]`).

## mopm.lock

`mopm.lock` is JSON that mopm writes beside `mopm.toml`: commit it, and do not edit it. It is written in one fixed layout (two-space indent, the key order below, `deps` and `native` left out when empty, a final newline), so the same lock is always the same bytes. mopm reads a lock of at most 64 MiB and checks it on every read; a lock that breaks a rule is an error, not a warning. Keys that mopm does not know are ignored, except that a path entry may not carry the keys of a registry entry. mopm writes `lock_version` 3, for every project. A lock of version 1 or 2 (written before packages had namespaces) is not read: `mopm lock`, `update`, `add`, `remove` and `sync` without `--locked` write a new one, and `sync --locked`, `tree`, `plan`, `build` and `test` stop with `mopm.lock predates namespaces (lock_version <n>); run 'mopm lock'`. A lock with a number above 3 is refused with "Update mopm.".

### The top level

| key | type | default | allowed | example |
|---|---|---|---|---|
| `lock_version` | integer | none, required | `3` | `"lock_version": 3` |
| `mojo` | array of strings | none, required | the locked Mojo versions, sorted as byte strings, none repeated, at least one; it equals the set of `mopm.toml` | `"mojo": ["1.0.0"]` |
| `toolchain` | object | none, required | for each locked Mojo version that mopm pins a toolchain for, an object from a subdir to the 64 lowercase hex digits of mopm's toolchain closure hash; a locked version mopm pins nothing for has no entry, and a version that is not in `mojo` is refused | `"toolchain": {"1.0.0": {"linux-64": "<sha256>"}}` |
| `channels` | array of strings | none, required | at least one URL, ending in `/`: `https://`, or `http://` only to `127.0.0.1`, `[::1]` or `localhost` with a port | `"channels": ["https://conda.mopm.dev/"]` |
| `packages` | array of objects | none, required | sorted by full name, then version, then subdir (plain byte order), no two equal in all three | `"packages": []` |

### A package entry

A registry entry has no `source` key; its files are under `artifacts`, one per Mojo version. A path entry (a path dependency, at any depth) has `"source": "path"` and nothing that names a file.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `name` | string | none, required | the full name, `<namespace>/<name>`; the conda name is `mojo-<namespace>.<name>` | `"name": "komira-ai/http_core"` |
| `version` | string | none, required | the locked version | `"version": "1.2.5"` |
| `source` | string | absent: a registry entry | `"path"` | `"source": "path"` |
| `path` | string | none, required with `source` | the directory, relative to the project; a name locked as a path has no other entry | `"path": "../util"` |
| `subdir` | string | none, required for a registry entry | any string; mopm writes the platform of the file: `noarch`, `linux-64`, `linux-aarch64` or `osx-arm64` | `"subdir": "linux-64"` |
| `channel` | string | none, required for a registry entry | a root listed in `channels` followed by the package's namespace and `/`; one full name comes from one root only | `"channel": "https://conda.mopm.dev/komira-ai/"` |
| `artifacts` | object | none, required for a registry entry | from each Mojo version to the object below; the versions are in the lock's `mojo` | `"artifacts": {"1.0.0": {}}` |
| `deps` | array of strings | empty | full names of direct dependencies, each present in `packages` | `"deps": ["komira-ai/http_core"]` |
| `native` | array of objects | empty | the native libraries the package ships, below | `"native": [{"id": "z", "soname": "libz.so.1", "sha256": "<sha256>"}]` |

Each entry of `artifacts` has these keys:

| key | type | default | allowed | example |
|---|---|---|---|---|
| `build` | string | none, required | the build string | `"build": "mojo1.0.0_0"` |
| `url` | string | none, required | exactly `<channel><subdir>/mojo-<namespace>.<name>-<version>-<build>.conda` | `"url": "https://conda.mopm.dev/komira-ai/linux-64/mojo-komira-ai.http_core-1.2.5-mojo1.0.0_0.conda"` |
| `sha256` | string | none, required | 64 lowercase hex digits | `"sha256": "<sha256>"` |
| `size` | integer | none, required | at least 1 | `"size": 1100` |

Each entry of `native` describes a library the package ships. No two packages may ship the same soname, and `mopm plan` refuses a library that has no `sha256`. `mopm lock` writes the `sha256`: for a version that ships natives it downloads the package file once (checking its size and sha256 against the channel's repodata first), reads `<import name>.mopm.json` and the library file out of it, and hashes the library; a version whose file the old lock already pins (same name, version, subdir and file sha256, every native hashed) is not downloaded again, and `mopm sync --locked` downloads nothing for this. The file read is the one the package's metadata names, which must be `lib/<soname>`. The package file is held in memory, up to 100 MB (the most `mopm publish` sends); a longer one is refused as too large, and a package whose files decompress to more than 512 MiB (or one file of more than 128 MiB) is refused, as the registry would.

| key | type | default | allowed | example |
|---|---|---|---|---|
| `id` | string | none, required | the library's id in its package's metadata | `"id": "crypto"` |
| `soname` | string | none, required | the file name of the library in the entry's own subdir (for a shared library packed by `mopm pack`, `lib<stem>.so` on Linux and `lib<stem>.dylib` on macOS) | `"soname": "libcrypto_native.so.1"` |
| `sha256` | string | none, written by `mopm lock`; optional when read | 64 lowercase hex digits: the sha256 of the library file of that entry's subdir (not of the package file) | `"sha256": "<sha256>"` |
| `kind` | string | `"shared"`; left out when it is | `"shared"`, `"static"` or `"both"`, as the package's metadata says | `"kind": "static"` |
| `needs` | array of strings | empty; left out when empty | the sonames the library needs, as the package's metadata says | `"needs": ["libcrypto_sys.a"]` |
| `exclusive` | string | none; left out when none | the exclusivity group, as the package's metadata says | `"exclusive": "libcrypto"` |
| `link` | array of strings | empty; left out when empty | the system libraries the final link of a consumer adds (`"c++"`, `"dl"`, `"m"`, `"pthread"`), as the package's metadata says; a static library only | `"link": ["c++"]` |

## The user's configuration

mopm keeps one file for the user, the login, and takes the rest from flags and from the environment.

### credentials.json

`credentials.json` is in the config directory: the one `--config-dir <dir>` names (on `login`, `logout`, `whoami`, `org`, `publish`, `new` and `init`), else `$XDG_CONFIG_HOME/mopm` when `XDG_CONFIG_HOME` is set and not empty, else `$HOME/.config/mopm`. It is written by `mopm login`, to a temporary name with mode 0600 and then renamed, so it is never readable by others; `mopm logout` removes the entry. mopm never prints the token. The file is a JSON object from a registry's API URL (the `api_url` of the registry's index configuration, which is how `--registry` is told apart) to its entry:

| key | type | default | allowed | example |
|---|---|---|---|---|
| `token` | string | none, required | the session token of `mopm login`, the same whichever sign-in the registry ran: it lasts 30 days after a sign-in through GitHub and 14 days after one through the environment's login service ([getting started](getting-started.md#6-publish)) | `"token": "<token>"` |
| `handle` | string | empty | the account name | `"handle": "octocat"` |
| `namespace` | string | left out | the user namespace the registry gave this login, which `mopm login` reads from `GET <api_v2_url>/me` (the namespace of kind `user` equal to the handle in lower case, else the first of kind `user`); `mopm new` and `mopm init` default to it, and a refusal of a name without a namespace names it. Left out when the registry has none for the account or could not be asked; `mopm whoami` shows it | `"namespace": "octocat"` |

```json
{
  "http://127.0.0.1:8080/api/v1": {
    "handle": "octocat",
    "namespace": "octocat",
    "token": "<token>"
  }
}
```

### Registries

`--registry` takes `prod` (the default, `https://api.mopm.dev`), `gamma` (`https://api.gamma.mopm.dev`), `beta` (`https://api.beta.mopm.dev`) or a URL. A URL is `https://`, or `http://` only to `127.0.0.1`, `[::1]` or `localhost` with a port, for a local registry. It is accepted by `login`, `logout`, `whoami`, `org`, `publish`, `new`, `init`, `lock`, `update`, `sync`, `add` and `remove`. A project with no registry dependency is locked without contacting the registry at all, and the channel its lock lists is `https://conda.mopm.dev/`.

The registry's `config.json` must list index version 2 in `index_versions` and give an `api_v2_url`; otherwise mopm stops with `the registry at <url> serves no namespaced packages (index version 2); it is older than this mopm`. mopm reads the index at `/index/v2/<aa>/<bb>/<namespace>/<name>` and sends every request that names a package (publish, groups, yank, the CI identity exchange) to `api_v2_url`, with `/packages/<namespace>/<name>/...`. `login`, `logout`, `whoami` and tokens use the registry's `api_url`; `mopm org` uses `api_v2_url`, with `/namespaces`. `mopm login` sends `"sign_in": ["login_service"]` in its device start (`POST <api_url>/auth/device`): a registry whose stage has sign-in through the login service turned on runs that flow, with the link step the first time; every other registry ignores the member and runs GitHub's device flow. No flag or setting changes this; the registry decides.

### Environment variables

| variable | meaning |
|---|---|
| `MOPM_TOKEN` | the token `publish` sends, when set and not empty; it wins over a stored login |
| `CONDA_PREFIX`, `MODULAR_HOME` | the Mojo environment, when `--prefix` is not given; `MODULAR_HOME` must end in `/share/max` |
| `XDG_CONFIG_HOME`, `HOME` | where `credentials.json` lives |

Everything else is a flag. `MOPM_VERSION`, `MOPM_HOME` and `MOPM_RELEASES_URL` belong to the install script (`site/static/install.sh`), not to `mopm`.
