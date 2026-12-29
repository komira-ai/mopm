# mopm.toml (draft)

`mopm.toml` sits at the root of a package. This is a draft; `mopm metadata`
reads and checks it.

```toml
[package]
name = "example/http_client"  # a full name, <namespace>/<name>; Mojo code imports "http_client"
version = "0.4.0"           # MAJOR.MINOR.PATCH, see Package versions
description = "HTTP/1.1 client"
license = "Apache-2.0"
repository = "https://github.com/example/http_client"
homepage = "https://example.com/http_client"
keywords = ["http", "client"]
readme = "README.md"
publish = true                # false: never staged, packed or published (a test-support helper); default true
mojo = ["1.0.0", "1.1.0"]     # exact compiler versions it builds for, one .mojoc each (a .mojoc is tied to one)

[dependencies]                # Mojo packages, by full name; a key holding "/" is quoted
"example/http_core" = "1.2"
"example/tls" = { version = "0.9" }
"example/local_util" = { path = "../local_util", version = "0.2" }   # a path needs a version to be published

[native-dependencies]         # non-Mojo libraries the package links
zlib = { version = ">=1.2", kind = "shared", mode = "link" }

[dev-dependencies]            # only for tests and tooling
"example/mopm_test" = "0.1"

[native.curl_shim]            # a native library this package ships
kind = "shared"               # shared | static | both
mode = "link"                 # link (mopm computes flags) | load (self-loads)
build = "cmake -S native -B out && cmake --build out"
outputs = ["out/libcurl_shim.so.1"]

[targets]                     # what to build
lib = { path = "src/http_client" }  # the directory is the import name
bins = [{ name = "fetch", path = "src/fetch.mojo" }]
tests = ["tests"]
```

## Names

A package's name is a full name, `<namespace>/<name>`, such as `komira-ai/json`.

| part | grammar | example |
|---|---|---|
| namespace | a GitHub login in lower case: `^[a-z0-9]+(-[a-z0-9]+)*$`, 1 to 39 characters | `komira-ai` |
| name | `^[a-z][a-z0-9_]{1,63}$` | `json` |
| full name | `<namespace>/<name>` | `komira-ai/json` |
| import name | the name, the part after `/` | `json` |

- `[package] name` and every key of `[dependencies]` and `[dev-dependencies]`
  are full names. TOML needs quotes around a key that holds `/`:
  `"komira-ai/json" = "0.1"`. `[native-dependencies]` keys are conda names and
  are not full names.
- A name without a namespace is refused, naming the key and giving the full
  form: `dependency 'json' has no namespace: write it "<namespace>/json" =
  "0.1"`, `package name 'json' has no namespace: write name =
  "<namespace>/json"`. In the commands that read a `mopm.toml` with a registry
  (`lock`, `update`, `sync`, `tree`, `add`, `remove`), a bare `[package]` name is
  refused with the namespace `mopm login` stored for the registry, when there is
  one: `package name 'json' has no namespace: write name = "alice/json" (alice
  is your namespace), or another namespace you publish in`. Without a login,
  or when the stored entry has no namespace, the first wording is used.
- One spelling, lower case: `Komira-AI/json` is refused with a message that
  gives `komira-ai/json`. Nothing normalises a name.
- The import name is what Mojo code imports (`import json`). It is never a Mojo
  keyword or builtin, never `mopm`, `mojo`, `max`, `modular`, `std` or `stdlib`,
  and never a top-level module of the Mojo standard library (`collections`,
  `memory`, `os`, ...: the union of mopm's
  `toolchain/mojo-<version>.std-modules.txt`), since Mojo code imports those
  both as `std.<module>` and by the bare name: `package name
  'example/collections': the import name 'collections' is a module of the Mojo
  standard library (std.collections); choose another name`. A dependency key
  whose import name is such a module is read with a warning naming the module
  and the dependency, so a project that depends on a package published before
  its name joined the list keeps building.
- Reserved namespaces, which no package has: the shape of a conda subdir,
  `^(noarch|(linux|osx|win|freebsd|zos|wasi|emscripten)-[a-z0-9]+)$`, and
  `index`, `quarantine`, `native-mirror` and `poll`.
- A path dependency's key must equal the `[package] name` of the `mopm.toml` at
  the path; a path package in another namespace is fine.

## Sections

- `[package]`: identity. `name` is the full name (see Names). Only its owner
  can publish versions of it, and a published version is immutable.
  All of `description`, `license`, `repository`, `homepage`, `keywords` and
  `readme` are optional. When present they are checked as below and served by
  the registry's read API (`description`, `license`, `repository`, `homepage`,
  `keywords` and `readme` of a version; spec/api/openapi.yaml). The publish
  pipeline copies them from the file at publish time.
- `publish` (in `[package]`): a boolean, default true. `publish = false` marks a
  package that is a member of a workspace but is never published, such as a
  helper that is only a path `[dev-dependencies]` target of other members. It
  still needs a `name` and `version` and is read like any other package by
  `lock`, `sync`, `build`, `test` and `plan`. `pack`, `publish` and `stage`
  refuse it (`stage` with no package names leaves it out), and a package that is
  published may not list one in `[dependencies]`; `[dev-dependencies]` may.
  Anything but `true` or `false` is refused, naming the key.
- `[dependencies]`: Mojo packages with version requirements. A dependency may
  also have a `path`, for co-development against a local checkout; see
  Dependencies with a path.
- `[native-dependencies]`: native libraries from outside the Mojo ecosystem.
  `kind` (shared | static) is what the package asks for; `mode` (link | load,
  default link) is how consumers' tooling uses it: link means mopm computes the
  link and load flags, load means the package opens the library itself.
- `[dev-dependencies]`: not installed for consumers.
- `mojo` (in `[package]`): the exact Mojo compiler versions the package builds
  for, a string or an array of strings, none repeated. A published package
  version carries one build per Mojo version (`channel.md`, "Package naming"):
  `mopm stage` takes one `.mojoc` per version listed and stages them as the
  builds of one package version, and `mopm publish` of one compiler adds that
  build to a version that a single publish made, when it is built from the same
  source (a version made by `mopm publish --staged` takes added builds through
  `mopm stage` and `mopm publish --staged` only). A lock covers every version listed (`lock.md`, "Version 2"), and a
  build system makes one unit per version (`unit-graph.md`). Tools normalise it
  to an array.
- `[toolchain]` (older form): `mojo = <version or array>` read as
  alternatives: a lock is made for the first that resolves. Setting `mojo` in
  `[package]` and `[toolchain]` is an error.
- `[native.<id>]`: a native library the package builds and ships. Its entry in
  the installed `<name>.mopm.json` (see `package-metadata.schema.json`) is what
  consumers' tooling reads. `needs` (sonames of other packages' libraries this
  one needs) and `exclusive` (a group name) are copied into that entry. `mopm
  pack` packs a library with `kind = "static"` (`mode = "link"`) or `kind =
  "shared"` (`mode = "link"` or `"load"`); `kind = "both"` and a static library
  with `mode = "load"` are refused. The file is given per subdir
  (`--native <id>=<subdir>:<file>`): its name is `lib<stem>.a` for a static
  archive, `lib<stem>.so` in `linux-64` and `linux-aarch64` and
  `lib<stem>.dylib` in `osx-arm64` for a shared library (`<stem>` has no `.` or
  `/`, and is the same in every subdir; versioned names such as `libx.so.1` are
  not packed). Its contents are checked against the subdir: an `ar` archive; an
  ELF64 little-endian shared object for x86_64 (`linux-64`) or aarch64
  (`linux-aarch64`); a thin 64-bit arm64 Mach-O dynamic library (`osx-arm64`;
  a fat file is refused). A shared library may not set `soname` (that key names
  a static archive). Its metadata entry names both platforms' files, whatever
  subdirs were packed: `soname` and `file` for Linux, and `macos` (`soname` and
  `file`) for macOS, so the metadata is the same bytes in every subdir's file. A
  package that declares one has no `noarch` file. A static library can also give `srcs`,
  `hdrs`, `cflags`, `cflags_by_os`, `includes` and `soname`: the C sources a
  build system compiles into its archive (`unit-graph.md`, "Member natives").
  `provided = true` says the library is built by something else: a static
  archive (`kind = "static"`, `mode = "link"`), packed as `lib<id>.a` (or its
  `soname`), or a shared library (`kind = "shared"`, `mode = "link"` or
  `"load"`), packed as `lib<id>.so` on Linux and `lib<id>.dylib` on macOS, which
  may not set `soname`. `kind` must be written out, and `kind = "both"` is
  refused. mopm compiles nothing for it, so `srcs`, `hdrs`, `cflags`,
  `cflags_by_os`, `includes`, `build` and `outputs` are refused (`unit-graph.md`,
  "Provided natives").
  `link = ["c++"]` names the system libraries the final link of every consumer
  of the static archive adds, as `-l<name>`, once each, after all archives. The
  names are `c++`, `dl`, `m` and `pthread` (a closed list: the names of a
  published package reach its consumers' linker command lines), none twice, and
  the library must be `kind = "static"` with `mode = "link"`. It applies with and
  without `provided = true`, and is carried into `<name>.mopm.json`, the lock and
  the unit graph (`unit-graph.md`, "System libraries of a native").
- `[targets]`: the library, executables and tests to build. `lib` defaults to
  `src/<import name>`. Mojo imports a package by its directory's name, so a
  `lib` path whose last component is not the import name is refused, naming
  both.
- `entry` (in `[targets] lib`): a boolean, default false. `entry = true` declares
  an entry library, the one kind of library whose sources may read the build
  setting (`MOPM_RUNS_ON`, `MOPM_HOST`), and only inside a function body
  (`../docs/design/build-settings.md`, section 1).
- `[build]`: where the package's programs run. `runs-on` is `"aws-lambda"`,
  `"cloud-run"` or `"machine"`; `host` (`"shared"` or `"owned"`) is required
  with `"machine"` and refused with any other place. Only a package with
  programs (`[targets] bins`) may have the table.
- `[generated.<id>]`: a library source that a generator writes and that is not
  committed. `<id>` is a lower-case identifier, as a native's id. `generator`
  (required, a non-empty string) is the generator's name and version as text;
  mopm never runs or fetches it, and a generator whose output changes for the
  same inputs bumps the text. `inputs` (required, a non-empty array) are globs of
  the package's own files that the generator reads, with the rules of a native's
  `srcs`: relative, no `..`, no `.` or empty segment. `out` (required) is the
  directory the output becomes, relative to the package, with the same path
  rules. The table has no other key: an unknown key is refused. `mopm plan`
  hashes the inputs into a `generate` unit, and a build system runs the generator
  and gives its output to `mopm unit build` with `--generated generate:<full name>/<id>=<dir>` or, with no build system, to `mopm
  build`, `run`, `repl` and `test` with `--generated <full name>/<id>=<dir>`
  (`unit-graph.md`, "Generated sources"). `mopm metadata` does not print the
  table. `mopm.lock` does not change.

## Other tools' settings: `[package.metadata]`

mopm refuses a key or table it does not know, so a typo is an error. One place
is left for the settings of other tools, as in cargo's `package.metadata`:
`[package.metadata]`, with one subtable per tool by convention
(`[package.metadata.<tool>]`).

```toml
[package.metadata.buildrules]
visibility = ["PUBLIC"]
```

- mopm reads nothing in it and checks nothing in it: any keys, nesting and
  values the TOML subset mopm reads (strings, integers, booleans, arrays,
  tables) are accepted. It must be a table; `metadata = "x"` is an error.
- mopm preserves it. `mopm metadata` prints it, as JSON in file order, under
  `package.metadata`; the key is there only when the file has the table, so
  every other output is unchanged. It does not change a lock, a unit graph or
  a unit's key, and `mopm pack` and `mopm publish` ignore it.
- There is no other such table: `[tool.*]` or any other top-level table is
  still refused.

## Version requirements

Dependency versions follow cargo's rules:

- A bare version is a caret requirement: `"1.2"` means `>=1.2.0, <2.0.0`;
  `"0.4"` means `>=0.4.0, <0.5.0`; `"0.0.3"` means `=0.0.3`.
- Operators: `^`, `~` (`~1.2` means `>=1.2.0, <1.3.0`), `=`, `>`, `>=`, `<`,
  `<=`, and `*` (any version). Several comparators are joined with commas and
  all must hold: `">=1.2, <1.5"`.
- There are no pre-release versions (see Package versions), so a requirement
  never needs to name one.
- Native dependency versions are passed to the native package's ecosystem as
  written (they follow its version scheme, not semver).

## Package versions

`version` is `MAJOR.MINOR.PATCH`: exactly three numbers separated by dots,
each without leading zeros (`0.4.0`, `1.12.3`). There is no pre-release,
post-release, dev or build-metadata suffix and no short form: `1.0`,
`1.0.0.0`, `1.0rc1`, `1.0.0-rc.1`, `1.0.0+local` and `01.0.0` are all invalid.
The registry refuses them at publish (and in any path) with
`invalid_version`, and the grammar is the one in `api/openapi.yaml`
(`Version`). A version has one spelling, so two versions are the same version
exactly when their text is the same. Versions order numerically by major, then
minor, then patch.

## Dependencies with a path

A dependency may name a `path` as well as a `version`. The path is used only
while developing in a checkout: `mopm lock`, `tree`, `plan`, `build` and `sync`
use the path, not the registry. Following cargo, a dependency that has a
`path` and no `version` cannot be packed: `mopm pack` and `mopm publish` refuse
it before any file is made, because a consumer has no checkout to read the path
from and nothing says which versions work. With both, `mopm pack` and
`mopm publish` write the version requirement into the package and never the
path, so the registry only ever sees a requirement. `mopm pack` checks the path package's version: it reads the `mopm.toml` at the path and refuses a package whose own version does not satisfy that requirement.
The version of such a dependency must be a valid version requirement. The
generated `<name>.mopm.json` therefore has a `range` and no `path` for it;
`package-metadata.schema.json` still says `dependentRequired` `path` needs
`range`, so metadata made by hand with a path and no range is refused.

The requirement string of a dependency is recorded exactly as written in
`mopm.toml`. It is the cargo-syntax requirement that mopm's own resolver reads
from the sparse index (`deps[].range`, `index.md`); it is not translated into
conda syntax anywhere that a resolver reads it.

## `[package]` display fields

| field | type | rule |
|---|---|---|
| `description` | string | one line, 1 to 512 characters, no line breaks |
| `license` | string | an SPDX license expression, such as `Apache-2.0` or `MIT OR Apache-2.0`, at most 128 characters |
| `repository` | string | an `https://` URL, at most 2048 characters |
| `homepage` | string | an `https://` URL, at most 2048 characters |
| `keywords` | array of strings | at most 10, unique, each 1 to 32 characters of letters, digits, `-`, `_`, `.` or `+` |
| `readme` | string | path of a Markdown file inside the package, relative to `mopm.toml`; at most 64 KiB (65,536 bytes) of UTF-8 |

A value that breaks its rule is an error, not a warning; the publish pipeline
refuses it. The
registry serves the readme's text, not its path.

These fields are untrusted input. The registry stores the readme, `description`
and `license` verbatim and does not sanitize them. A consumer that renders the
readme must sanitize the Markdown, disable raw HTML and treat its links as
untrusted; `description` and `license` are plain text to escape, never markup.

## Rules

- A native library has one owner: two packages in one dependency closure may
  not ship the same soname.
- An import name has one package: two packages in one dependency closure (the
  root with its `[dependencies]` and `[dev-dependencies]`, and every path and
  registry package with its `[dependencies]`, at any depth) may not have the same import
  name. There is no rename. `mopm lock` refuses such a closure before it writes
  anything (exit 1), and so does every command that reads `mopm.toml` or
  `mopm.lock` (`tree`, `sync`, `plan`) and `mopm plan` when it makes the unit
  graph. The error lists every clashing import name, sorted, and under each
  the packages that have it, sorted by full name, each with the shortest
  dependency path from the root (ties broken by comparing the full names
  along the path as bytes; the root's own path is the root alone; a path that
  starts in `[dev-dependencies]` ends in `(dev)` and loses a tie to one that
  does not):

  ```text
  2 packages in the dependency closure have the import name 'json'; Mojo imports a package by the part after '/', so a closure holds one package per import name:
    alice/json 1.4.2         alice/app -> alice/http 0.3.0 -> alice/json 1.4.2
    komira-ai/json 0.1.0     alice/app -> komira-ai/parquet 0.2.0 -> komira-ai/json 0.1.0
  There is no rename: drop one of the dependencies that brings them in.
  ```

  Until the lock and the index name packages by full name, a registry package
  is known by the full name a manifest of the closure gives it (one that no
  manifest names is shown by its bare name; a lock dependency that the
  manifests name in several namespaces gives no path through it), and a clash found before
  resolution shows a registry package's requirement in quotes in place of its
  version.
- A generated source stays out of the tree and out of its own inputs. `out` is
  the library directory (`[targets] lib`, else `src/<import name>`) or below it.
  No two tables have `out`s that are equal or one below the other. An input
  never lies under an `out`: the part of its pattern before any wildcard
  segment (the whole pattern when it has none) is not an `out` and is not below
  one. These are refused when `mopm.toml` is read. An input that matches no file,
  or whose literal path is or passes through a symbolic link, is refused when
  `mopm plan` hashes it, and a file in the tree below an `out` is refused by
  `plan`, `stage`, `publish` and `pack` (the generated directory is not
  committed: delete it). A mopm older than this table refuses the manifest in
  every command with `unknown key 'generated' in mopm.toml`.
- A package that links natives lists, in its generated metadata, every native
  library it needs from other packages.
