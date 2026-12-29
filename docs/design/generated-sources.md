# A library built from a generator's output that is not committed

Status: approved. The decisions it carries out: generated code is not checked in (2026-11-28), and the committed
lock records each generator and its inputs, not the bytes it writes (2026-11-29).

Facts below are at mopm `f562584`, buildrules `777bb5f` and komira `824f7d2` (each repository's main when this was
written); komira's counts were checked again at `c39b5f2` and have not changed. komira pins an older buildrules
(`.buckconfig`, `commit_hash`), which reads the same graph format.

Scope: generated Mojo library sources. Other generated files that komira commits stay committed: the check-set root
files under `ci/roots/` and `ci/test_roots/` (written by `tools/build/ci/targets.bxl`) and each package's
`buildrules.mojo.lock.bzl` (written by `buildrules mojo sync`), and so do the generator's own expected-output
goldens (section 3).

## The decision and why

komira commits the output of its code generators: 57 directories named `generated`, 692 files, 11,436,299 bytes
(`git ls-tree -r -l` at komira `824f7d2`). Its design `docs/design/generated_sources.md` chose to commit them (with a
gate that fails when the commit is not what the generator writes) for four reasons: mopm's unit graph lists a
library's sources by hashing the files in the tree, offline, without running a program, so a source that is not a
committed file cannot be in it; a reviewer sees the output in the diff; no format had to change; and a test cannot
pass on a stale file, because the freshness gate fails first. This design answers the first and third with a new
source kind, keeps the fourth (a library is compiled from the generator's output of the same build, so nothing
compiled is stale), and gives up the second by the owner's decision. Python in the same repository already works
the other way: `python/BUCK` generates `plan_pb2` and `plan_vocabulary_pb2` at build time and commits neither.

Committing has a cost that is now measured. komira-ai/komira#2509 found that six open pull requests, each adding a
member to the plan vocabulary, conflict with one another in every pair, in the generated files (105 conflicted files
over 15 pairs) and in the lock. The owner decided that generated code is not checked in.

So mopm gains a second kind of library source: **a generated source**. The package declares which of its files a
generator reads and where its output goes; the unit graph names each generator by its name, version and the sha256
of its inputs; the build system runs the generator and compiles what it writes. The lock names the generator and its
inputs, not the output bytes; `plan` still runs no program, and the generation becomes an ordinary build action.
Section 5 records that choice and what it costs.

This is the option komira's design called "a generated-source input in the package graph" and said needed its own
design first. Generating only when a package set is staged stays rejected: it leaves the generated libraries out of
the graph, so the build could neither compile nor test them; here the graph names each generator and its inputs,
and every build generates.

## What changes, and what does not

- **A package without generated sources:** nothing. Its manifest, lock, unit graph (byte for byte, still format 6, or 7 when it has a build setting),
  keys and builds are what they are today.
- **A package with them:** its manifest has a `[generated.<id>]` table, and the generated directory is no longer in
  the tree. Its graph, and the graph of every package that has it as a path dependency, is format 8.
- **An installer:** nothing (section 4). A published package holds the compiled `.mojoc`, never library sources.
- **A person without Buck2:** `mopm build` and `mopm test` take the generator's output by hand (`--generated`,
  section 1) and mopm compiles it.
- **A person changing a `.proto`:** the diff is the `.proto` and its changed input hash in
  `buildrules.mojo.lock.bzl` (section 5), remade by `buildrules mojo sync`, which `buildrules mojo check` asks for
  when the input hash is stale.

## 1. mopm: the manifest and the graph

### The manifest

```toml
[targets]
lib = { path = "generated/plan_proto" }

[generated.plan_proto]
generator = "protoc-gen-mojo 2"
inputs = ["*.proto"]
out = "generated/plan_proto"
```

(The values are an example: `src/plan_proto` holds four `.proto` files, and the version text is whatever the
generator's own version is.)

- `<id>` names the generated source within the package (the same rules as a native's id).
- `generator`, required: the generator's name and version, as text. mopm puts it in the graph, where it moves the
  key of the `generate` unit and of the library; it never runs or fetches it. A generator whose output changes for
  the same inputs bumps its version, so that the text, and the keys, move with it.
- `inputs`, required: the package's own files the generator reads, as globs with the rules of a native's `srcs`
  (relative, no `..`, no symbolic links, a pattern that matches nothing is refused). `plan` hashes them into the
  `generate` unit, so an input edit moves the library's key.
- `out`, required: the directory the generator's output becomes, relative to the package. It must be the library
  directory (`[targets] lib`, else `src/<import name>`) or below it, because `mopm unit build` stages a library from
  below its root. Two tables may not have overlapping `out`, and an input may not lie under any `out`.

The generator's arguments, and inputs from outside the package (komira's AWS clients read a pinned botocore
archive), stay in the build system's rule: mopm never runs the generator, so it has nothing to pass them to. Their
effect reaches mopm as output bytes, which the build makes.

The manifest refuses unknown tables (`src/core/manifest.zig`), so a mopm older than this one refuses a manifest
with `[generated]` in every command: `unknown key 'generated' in mopm.toml`. That is the old reader's refusal, and
it is the right one: an older mopm would otherwise plan the library without its generated sources.

`mopm.lock` does not change (`lock_version` stays 3), and there is no other lock file: what a lock records of a
generated source is in the unit graph, which `buildrules.mojo.lock.bzl` holds.

### `plan`: offline, running nothing

`mopm plan --unit-graph --locked` hashes each table's inputs from the tree, as it hashes any source. Before it prints
a graph it refuses (exit 4) a file in the tree below an `out`: `generated/plan_proto/plan.mojo is in the tree, but
generated/plan_proto is the output of [generated.plan_proto]; generated sources are not committed: delete it`. A
committed copy and a generated one can never both be a source.

A library's sources are then the `.mojo` files of its directory, walked as today (`libSrcs`,
`src/core/unit_graph.zig`) but not below an `out`; the outputs are not listed. The library directory may be
missing when an `out` covers it. Today a missing default library directory means the root package has no library
(`defaultLib` in `src/core/unit_graph.zig` adds no `lib` unit) and is an error for a path dependency
(`src/core/unit_graph.zig`, `has no library directory`); in both places a directory an `out` covers counts as
present.

### The graph: format 8

Each table is a unit of kind `generate`, `generate:<full name>/<id>` (like a native unit, it has no
`#mojo<version>`: generating does not depend on the Mojo version):

```json
{
  "id": "generate:komira-ai/plan_proto/plan_proto",
  "package": "komira-ai/plan_proto",
  "import": "plan_proto",
  "version": "0.1.0",
  "kind": "generate",
  "generator": "protoc-gen-mojo 2",
  "out": "src/plan_proto/generated/plan_proto",
  "srcs": [{"path": "src/plan_proto/plan.proto", "sha256": "..."}, ...],
  "deps": [],
  "natives": [],
  "key": "..."
}
```

`srcs` are its inputs. The library unit names the units whose output it compiles, and lists no output in `srcs`:

```json
"generated": ["generate:komira-ai/plan_proto/plan_proto"]
```

A library's key hashes the key of each unit it names, as it hashes a built native's (`"\ngenerate " <key>`, after
its natives). The `generate` unit's key covers its declaration, the generator text and the inputs, so an input edit
or a generator version bump moves the library's key and every key above it.

`unit_graph` is 8 for a graph that has a `generate` unit, whatever else it holds (a graph with a generate unit and a
build setting is 8 as well: 8 implies that 7's fields are known), and otherwise 7 for a graph with a build setting and
6 for every other graph, byte for byte as today. This is how formats 3, 4, 5 and 7 were added (`CHANGELOG.md`,
`tests/compat/v0.0.108/core/unit_graph.zig:25-47`): a reader that does not know the new field would build without it,
so a graph that has one says so in its number. Since format 7 the writer picks 6 or 7 by what the graph holds
(`format_version` and `format_setting` in `src/core/unit_graph.zig`); 8 is added the same way (`format_generated`).
mopm's reader today accepts 6 and 7 (`formatProblem`, `src/cli/unit_cmd.zig`), and buildrules' accepts 1 to 6
(`cli/src/mojo_lock.zig:325`, `rules/mojo/system_libs.bzl:33`), so the previous mopm refuses a format 8 graph with
`<file> is unit graph format 8; this mopm reads 6 and 7`, and buildrules with `a newer format needs a newer
buildrules: update buildrules`. This mopm reads 6, 7 and 8 and refuses 9 and above.

The build-settings design (`build-settings.md`) also added a format, for a graph whose program units carry a build
setting. It landed first and took 7, so a graph with a `generate` unit is 8, and a graph with both a `generate` unit and
a build setting is 8.

### Where generation runs: the build, staged by `mopm unit build`

    mopm unit build --unit <id> --graph <file> ... --generated <generate id>=<dir>
    mopm unit test  (the same options)

A `lib` unit with generated sources takes one `--generated` for each `generate` unit it names; `<dir>` is that
generator's output, as the build system made it in this build. Only a `lib` unit has generated sources: a `test` or
`bin` unit's `srcs` are its own file, and it imports the library's `.mojoc`, so `unit test` and the build of a
`test` or `bin` unit refuse every `--generated` as an option no unit names. Before anything runs (`verify`,
`verify` in `src/core/unit_run.zig`), mopm refuses a missing `--generated`, one the unit does not name, and in `<dir>` a
symbolic link, anything that is not a regular file or a directory, a name starting with `.`, a file that is not
`.mojo` (a library source is Mojo), a name `plan` would take for a test file and leave out of a library
(`test_harness.isTestPath`, `src/core/test_harness.zig`: on the path from the package directory, a
`test_*.mojo` whose first directory is `tests`, or whose first directory is `src` and whose direct parent is
`tests`; since the graph does not name the package directory, `unit build` checks the path from every directory above
the library root, a superset of that test), and an empty directory. No hash of the output is checked. Then it stages every `.mojo` file of `<dir>`
below the library root at `out` with the other sources (`stage`, `src/core/unit_run.zig`). A `generate` unit
given to `mopm unit build` is refused, as a native unit is: the build system runs the generator.

### The other mopm commands

- `source_sha256` (`src/core/source_digest.zig`) is computed by `mopm stage` (`src/cli/stage_cmd.zig:493`) and by
  `mopm publish` and `pack` (`src/cli/publish_cmd.zig:289`, in `prepare`, which both use) from the package directory
  in the tree. It already hashes the manifest, which holds each table's generator text; for each table it adds the
  lines of the inputs (`<sha256> <path>`) that lie outside the library directory, and the generated bytes are not in
  it. A file in the tree below an `out` is refused, as `plan` refuses it. Adding the table changes a package's digest
  once, like any edit of its sources. In komira the published versions' digest comes from the release's `mopm stage`
  job, which reads the tree; buildrules' `mojo_conda` stages no library directory (`rules/mojo/pack.bzl:37-87`,
  `workspace_tree`: "Nothing else of the package is staged"), so the packages it packs carry no digest today
  (`source_digest.zig:96-110`), and this does not change that.
- The commands that compile from the tree themselves, `mopm build`, `mopm build <file>`, `mopm run`, `mopm repl` and
  `mopm test`, take `--generated <full name>/<id>=<dir>` for each table of the package in the current directory and of
  its path dependencies, with the refusals of `mopm unit build` (the test-file name is checked against the exact
  package directory). mopm copies each library that has tables (its hand-written files, nothing below an `out`) with
  the `.mojo` files of each `<dir>` below its `out` into a scratch tree, `.mopm/generated/<namespace>/<name>/<name>/`,
  and puts `-I .mopm/generated/<namespace>/<name>` first among the import directories, so that it shadows the tree's
  copy; `mopm build` precompiles the scratch copy for the root library. Mojo searches a program's own directory before
  every `-I`, so a program in the directory of the tree that holds a library directory with a copy (`src/main.mojo` beside
  `src/<name>`) would still import the tree's library: such a program is compiled from a copy of it in
  `.mopm/generated/<namespace>/<name>/`, beside the library's copy, with its own directory as an import directory after the
  copies (`generated_tree.program`); a path relative to the program then names one relative to its copy. Today only
  `mopm build` and `mopm build <file>` put the path dependencies' directories on the import path
  (`build_cmd.importDirsHere`), `mopm test` passes `-I <root>/src`, and `mopm run` and `repl` pass no import directory;
  they gain the scratch `-I` only when a package has tables, and `mopm run` the program's own directory too when it
  compiles the program's copy. Without a `--generated` for a table, the command refuses naming the table and the option (exit 1 for `build`,
  `run` and `repl`, exit 2 for `test`), and a `--generated` that names no table is refused too. With `--print-cmd` the
  directories are checked and the commands printed, but nothing is written. `mopm test --list` without `--check` compiles nothing and
  needs no `--generated`; `--list --check` compiles, so it takes `--generated` and refuses without it (exit 2). A project with no tables and no `--generated` has every command line unchanged. A person
  without a build system runs the generator by hand and mopm compiles what it wrote; mopm still runs no generator.
- `mopm lock`, `update`, `sync`, `add`, `remove`, `tree` and `metadata` parse the table (the manifest must parse) and
  ignore it; `pack` reads it for the digest (above). `link-plan` reads installed packages' `.mopm.json` and no
  manifest.

### Every reader of the graph format, and what each must learn

| reader | code | what it learns |
|---|---|---|
| mopm, writer | `src/core/unit_graph.zig` (`build`, `render`, `keyOf`, `libSrcs`, `defaultLib`, the path-dependency branch, `has no library directory`), `src/cli/plan_cmd.zig` | hash the inputs; print `generate` units, `generated` on the library, format 8; the exit 4 above |
| mopm, `unit build` / `unit test` | `src/cli/unit_cmd.zig` (`formatProblem`), `src/core/unit_run.zig` (`verify`, `stage`) | read 6, 7 and 8; `--generated`; refuse a `generate` unit |
| mopm tests and goldens | `src/core/unit_graph_*_test.zig`, the in-source graph texts of `unit_graph.zig`, `tests/drivers/{resolve_e2e,examples,native_static,native_workspace}_test.zig` | unchanged for format 6; new cases for 8 |
| mopm site | `site/test/docs-values.test.ts:172` pins the library-directory expression of `unit_graph.zig` | keeps passing if that expression stays |
| buildrules, the table | `cli/src/mojo_lock.zig` (`parseGraph`, `newest_format`), `cli/src/mojo_cmd.zig` (`sync`, `check`), `cli/src/mojo_plan.zig`, `cli/src/mojo_versions.zig` | read 8; `generate` units; a library's `generated` (section 2) |
| buildrules, committed form | `rules/mojo/tools/graph_norm.zig` (`identityOnly`, which edits mopm's text by its line layout) | drop the `srcs` and `key` of a path dependency's `generate` unit, as it drops them from that dependency's `lib` unit, and keep the unit, which the dependent's `generated` check needs |
| buildrules, checks | `rules/mojo/tools/table_check.zig` (`:table`), `rules/mojo/tools/files_check.zig` (`:check`), `ci/lock_hashes_check.zig` | nothing new: a `generate` unit's inputs are files of the tree, with a path and a sha256 like any source |
| buildrules, rules | `rules/mojo/defs.bzl` (`mojo_package` :414, `unit_slice` :158), `unit.bzl`, `system_libs.bzl` (`NEWEST_FORMAT`, `compile_format`), `link.bzl`, `names.bzl`, `subdirs.bzl`, `versions.bzl`, `check.bzl` | format 8; the `generated` attribute (section 2) |
| buildrules, its own checks | `ci/native_library.bzl`, `ci/negative.bzl`, `ci/subdirs.bzl`, `ci/system_libs.bzl`, `ci/mojo_versions.bzl` | unchanged for their format 6 graphs |
| komira | every `src/<package>/buildrules.mojo.lock.bzl` (written by `buildrules mojo sync`, loaded by its `buildrules.mojo.bzl` for buildrules' rules) | nothing in komira's own code parses them |
| komira | `release/mopm_native_ids.bzl` (loads each `GRAPH`; reads `units`, `id`, `package`, and `kind == "native"` at :90) | nothing: a `generate` unit fails the kind test |
| komira | `tools/build/ci/lock_graphs.zig`, run by `tools/build/ci/lock_graphs.bxl` | nothing: it reads `mopm.lock` and which graphs a table holds, not their units |
| komira | `tools/build/mopm_migrate` (`plan.zig:632` writes `GRAPH` load lines) | nothing: it writes loads and parses no graph |

Nothing else reads the graph: `mopm build` and `mopm test` compile the tree themselves (`src/core/mojo_cmd.zig`),
and mopm's `rules/buck2` and `rules/bazel` are placeholders.

### Older and newer readers

| reader | data | result |
|---|---|---|
| this mopm and buildrules | a package without generated sources | the same graph and table, byte for byte |
| an older mopm | a manifest with `[generated]` | refused: `unknown key 'generated' in mopm.toml` |
| an older mopm | a format 8 graph | refused by `mopm unit` with its format message |
| an older buildrules | a format 8 graph | refused by `sync`, `check` and the rules: update buildrules |
| this mopm | a format 6 graph, or a lock from an older mopm | read as today |

The test that runs the previous release on new data is new, `//:compat_generated`: it vendors the `src/core`
readers of the release before this change under `tests/compat/v0.0.<n>/`, as `tests/compat/v0.0.108/` is vendored
(its README: the core only, since `src/cli` imports the core as `mopm_core`), and asserts the second row with the old
manifest reader, that the old `unit_graph.parse` reads a format 8 graph only as far as its number (the third row's
refusal text is in `src/cli/unit_cmd.zig`, held by that file's own test of format 8), and the last row with these
readers on the previous release's data. The fourth row is buildrules' own: its existing test that a format above
`newest_format` is refused holds it today, and brief 4 keeps that test for format 9.

## 2. buildrules

**A target's output as a source.** `mojo_package` takes `generated = {"<generate unit id>": "<target>"}`, the
target whose default output is the directory the generator writes, as it takes `natives` for a provided native
today. The key is the unit's full id, so two packages that use one table name never collide in a dependent. Each
`generate` unit of the package's graph, its own and its path dependencies', must have an entry and each entry a
unit; a dependent names the declaring package's alias. Unlike `check_provided_native` (`rules/mojo/defs.bzl:379`),
which fails when the package loads, this check is a validation of the build (with `:check`), so that a package whose
table does not yet have the unit still loads. It declares `generated_<id>`, an alias of the target, for each entry
the package's own tables name, from the attribute alone and not from the graph. The library's compile,
`:lib_ungated`, the one `mopm unit build` of the library unit (`rules/mojo/defs.bzl:798`; `:lib` is the same
`.mojoc` held until the tests pass, `defs.bzl:10`), will take the directories as inputs and pass
`--generated <generate id>=<dir>`. The test, coverage, profile and bitcode builds (`defs.bzl:831`, `:870`,
`unit.bzl:537`) are builds of test units, which import the library's `.mojoc` and take no `--generated`. The coverage
tree, which stages the library's sources at the names its line tables use (`_coverage_tree`, `unit.bzl:438`), will
take the generated files among its inputs.

**The first conversion of a package.** One pull request adds the table and the `generated` entry, deletes the
directory and runs `buildrules mojo sync`, which plans as today and builds no generator. Before the sync, the
package's old table still names the deleted files. Today `mojo_package` passes each source of the graph to the unit
as a path string (`defs.bzl:613`), and a path that names no file can stop the package from loading; buildrules'
pull request makes `mojo_package` take a unit's sources through a `glob` of the graph's paths, so a missing file is
refused when the unit is built, by the check at `unit.bzl:112` (`the graph names the source ... but the target's
srcs do not include it`), and the package loads. Adding, renaming or removing a table later is the same.

**One execution platform, and the same bytes on Linux and macOS.** The generate action runs on Linux x86_64 whatever
the target platform. komira's generator actions name no execution platform today (only `attrs.exec_dep`, so Buck2
picks one, and the farm has Mac workers); komira's first pull request pins them (section 3, step 1), as buildrules'
`TOOL_EXEC` does for `:check` and `:table`, which is Linux x86_64 on a farm and the Mac only in local mode
(`rules/core/platform.bzl:107`). One output then serves the Linux and macOS builds of a library. Because the lock
names no output bytes, nothing in a build would notice a generator that writes other bytes on another host, so the
same pull request adds the check this choice relies on: `//tools/build/gen:same_bytes` builds every generator's
output once on Linux x86_64 and once on macOS arm64 and compares the two trees file for file and byte for byte,
naming the first file that differs. komira's rules allow no new macOS target in the pull request check (its
`AGENTS.md`, "The macOS part of the pull request check"), so the check runs after the merge in
`release-macos.yml`, which builds the macOS set on the farm's macOS workers; a difference fails that run and is
fixed in the generator, while every build keeps using the Linux output.

**The sync.** `buildrules mojo sync` plans as today: mopm hashes the inputs from the tree, so the sync builds no
generator and runs nothing new.

**No freshness proof is needed:** a library is compiled from the generator's output of the same build. The offline
checks keep what they have: `buildrules mojo check` verifies every graph source on disk, which now includes each
`generate` unit's inputs, and so asks for a sync when an input changed; `//ci:lock_hashes` reads those inputs as
ordinary `{"path", "sha256"}` entries of files that exist. buildrules' own coverage rule already leaves out a source
whose first line is `# @generated` (`rules/coverage/README.md`), so generated sources stay unmeasured there too.

**Cache and farm.** The generator is an action like any other: cached by its inputs, run on the farm, and its
output directory is an input of the library's compile, so an unchanged output is a cache hit for everything after
it. komira already runs every generator in every build of a generated library, for its `<name>_fresh` gate, so the
farm does the same generating and one comparison fewer. The repository loses the committed bytes, and a clone and a
checkout with it.

## 3. komira

**What is committed today.** 42 `generated` directories under `src/` (469 files) and 15 under `tools/build/` (223
files); every file is Mojo except one hand-written fixture. Only nine are libraries of mopm packages, the `[targets]
lib` of `broker_proto`, `calendar_proto`, `chat_proto`, `contacts_proto`, `crm_proto`, `job_report_proto`,
`managed_mail_proto`, `plan_proto` and `supervisor_proto` (57 files). The other 33 under `src/` (17 AWS clients, 13
Google Cloud clients, `db_sqlite`, and the test protos of `proto_codec` and `wkt`) and the 14 generated ones under
`tools/build/` are built by komira's own `mojo_library`, which can already compile a generator's output: every one
of its four generating macros keeps the branch that builds from the generator for a library of the transition
ledger (`tools/build/cloud/aws.bzl:680`, `gcp.bzl:346`, `tools/build/mojo/proto.bzl:510` and `:638`). Those need no
change in mopm or buildrules. That branch has no green user on main: the ledger holds only two negative tests
(`tools/build/gen/transition.bzl`), so komira's first pull request is its first real use, for 47 libraries at once;
each `<name>_fresh` already runs the generator in every build, so the generator action is exercised, and the
compile from its output is what is new.

Kept on purpose: the 18 `.mojo` files under `tools/build/tests/functional/aws_codegen/golden/` (`git ls-tree` at
`c39b5f2`), the generator's expected output, which its golden test compares byte for byte, header included
(`golden/logs_pure_probe.mojo` begins `# @generated by aws-client-gen`), and the 38 `.golden` files of
`tools/build/tests/functional/proto_codegen/golden/` and `tools/build/proto-codegen/routes/golden/`, the same for
the proto generators. They are test data, not library sources, and stay committed with their header. The coverage
gate reads only `.mojo` files, so its rule below names the `aws_codegen` directory as its one exemption.

**The order.**

1. The libraries komira builds itself stop being committed, at once: the four macros build from `<name>_gen`, and
   the 33 directories under `src/` and the 14 under `tools/build/` are deleted with their `<name>_fresh`. The
   `generated` lines of their `coverage_census.tsv` (in `aws_secretsmanager` and `gcp_secretmanager`) go with them.
   The generator actions of the four macros name no execution platform today (only `attrs.exec_dep`, as in
   `tools/build/mojo/proto.bzl:124-150` and `tools/build/cloud/aws.bzl:610-611`); this step pins them to Linux x86_64
   (section 2) and adds the check that each generator writes the same bytes on Linux and on macOS (section 2,
   "One execution platform"). The macros keep building the nine mopm packages from their committed directory, by a list of the
   nine that is temporary: it shrinks by one package in step 4 and is removed in step 5. The header is not changed
   here, so what this step compares is exact (section 4); until step 2 the 47 libraries' outputs, which are build
   outputs now, still carry the clause that names `regen`, which does not apply to them for that window.
2. The generated header's regeneration clause is deleted, in its own pull request, so that steps 4 and 5 convert
   under the final header. The clause is spelled in three emitters,
   `tools/build/proto-codegen/src/header.rs:25`, `tools/build/cloud/aws_act.zig:39` and
   `tools/build/mojo/tools/proto_gen.zig:39`. The line stays and loses only the clause, which reads, backticks
   included, ``Regenerate with `./buck2 run komira//tools/build/gen:regen -- <library target>`.``; what is left,
   `DO NOT EDIT. Generated by ...`, is true of a committed file and of a build output alike, and no line of any
   generated file moves.
   The generator versions are bumped, as `header.rs` asks when the text emitted for the same inputs changes:
   `PLUGIN_GENERATOR_VERSION` 1 to 2, `emit_aws::AWS_GENERATOR_VERSION` 15 to 16
   (`tools/build/proto-codegen/src/emit_aws/mod.rs:121`), and the `version 1` of the two Zig emitters to 2, in both
   texts each writes, `init_text` and `parts_init_text` (`aws_act.zig:38` and `:44`, `proto_gen.zig:38` and `:44`); the manifests of steps 4 and 5 then say `protoc-gen-mojo 2`. `tools/build/gen:command_agreement` keeps
   holding the command where it is still spelled (`tools/build/gen/defs.bzl`, `regen.zig`) and no longer the
   emitters, and `tools/build/gen/README.md:71-73`, which says the header of every generated file spells the command
   and that `:command_agreement` holds four spellings, changes in this pull request to say the same (it is the one
   README that names `:command_agreement`). What the pull request updates, each the way it is updated today:
   - the nine committed directories, with `regen`, which acts on the `<name>_fresh` libraries only;
   - the 18 goldens of `tools/build/tests/functional/aws_codegen/golden/`, by building each test's `[gen]` output
     and copying it over the golden (`tools/build/tests/functional/aws_codegen/defs.bzl:12-13`);
   - the 38 `.golden` files of `tools/build/tests/functional/proto_codegen/golden/` and
     `tools/build/proto-codegen/routes/golden/`, the same way (`tools/build/proto-codegen/routes/BUCK:11`);
   - the tests that hold the header text: `generated_header_tests.rs`, `routes/tests.rs`,
     `main_aws_conformance_gen_test.rs`, `emit_aws/endpoint.rs`, `emit_dbstorable.rs` (under
     `tools/build/proto-codegen/src/`), `tools/build/cloud/aws_act_test.zig`,
     `tools/build/mojo/tools/proto_gen_test.zig`, `tools/build/tests/functional/aws_act/driver_test.zig`,
     `tools/build/gen/command_agreement_test.zig`, `tools/build/gen/fresh_test.zig` and
     `tools/build/tests/functional/gen_tools/fresh_driver_test.zig` (by `git grep` for `gen:regen`).
   It also runs `buildrules mojo sync` for the nine packages and commits their `buildrules.mojo.lock.bzl` (until
   they are converted, the nine directories are committed sources, hashed in their tables like any other), so it is
   green by itself: `:check`, `:table` and `<name>_fresh` of the nine pass on it. The three packages that plan one of
   them (below) list no source of it, because `graph_norm` drops a path dependency's sources, and their tables do
   not change.
3. When mopm and buildrules have released the generated source: komira pins them.
4. `plan_proto` first: its `[generated.plan_proto]`, `mojo_package(generated = ...)`, its
   adopted library's `srcs` from the generator's output instead of `glob(["generated/plan_proto/**/*.mojo"])`,
   `mojo_conda`'s `dir` the package directory, `src/plan_proto` (buildrules resolves `members` such as
   `../proto_codec` against `dir`, `rules/mojo/pack.bzl:58-62`, so the empty default would fail with "leaves the
   repository"), `plan_proto` out of the macros' list, its census `generated` lines, and the directory deleted, then `buildrules mojo sync`
   (section 2, "The first conversion of a package").
5. The other eight proto packages the same way. The three packages that plan one of them as a path dependency
   (`calendar` and `calendar_ics` plan `calendar_proto`, `supervisor_proto` plans `broker_proto`) gain the
   `generated` entry for it in their `mojo_package` and are synced in the same pull request; no mopm package plans
   `plan_proto`. The macros' list goes.
6. What served committed sources is deleted: `tools/build/gen:regen`, `fresh.zig`, the `gen_fresh` rule,
   `transition.bzl` and its lint, `:command_agreement`, `tools/build/gen/*_test.zig` but the test of `same_bytes`, the whole of
   `tools/build/tests/functional/gen_tools` (`fresh_driver_test.zig`, `regen_driver_test.zig`,
   `committed_data_test.zig`, `fake_buck2.zig`, its `BUCK` and its hand-written fixture),
   `tools/build/tests/negative/gen_commit`, and the uses in `tools/build/mojo/defs.bzl:395-399` (`fresh_gate`) and
   `tools/build/tests/functional/mojo_gcp_client/defs.bzl`. (`tools/build/mojo/readme.bzl:205`, the README examples'
   `_fresh.passed`, is another thing and stays.) The two negative tests of the ledger
   (`tests//negative/mojo_gcp_client:rest_reaches_plugin`, `tests//negative/proto:tasks_db_wrong_outs`) build from
   their generator, now the only way, and stay red as before. `tools/build/mopm_migrate` refuses a package with a
   `generated/` directory (`plan.zig:359`); with none left, the refusal and its case (`mopm_migrate_test.zig:857`)
   become a package whose manifest has `[generated]`. The code that built from a committed directory goes with it:
   the committed branch of each macro (`_committed_client` in `tools/build/cloud/aws.bzl`, the branch at
   `gcp.bzl:346`, `_committed_proto_library` and the branches at `tools/build/mojo/proto.bzl:510` and `:638`), and the
   helpers of `tools/build/gen/defs.bzl` (`generated_state`, `committed_sources`, `committed_data`, `declare_fresh`,
   `declare_unmigrated`, `declare_uncommitted`, `_in_transition`; `same_bytes` stays), so each macro has one path, from `<name>_gen`.

**What replaces the freshness gate and `regen`.** For the libraries komira builds itself, nothing is needed: the
library is compiled from the generator's output, so there is nothing to be stale. For the nine mopm packages,
nothing either: a library is compiled from the generator's output of the same build, and `buildrules mojo sync`
remakes the table when an input changes, which `buildrules mojo check` asks for when an input's hash is stale.

**Coverage.** A generated source that is not a committed file is not staged for the coverage gate
(`tools/build/coverage/README.md`, "Generated sources"), and generated files are not measured today, so no floor
moves. Once no committed library source is generated, the rule that sets aside a committed file whose line 1 is
`# @generated` only lets a hand-written file leave measurement by gaining the header; the last komira pull request
makes the gate refuse such a file instead, except below `tools/build/tests/functional/aws_codegen/golden/`, the one
directory named as exempt (the goldens above; a test holds the list to that one entry), and removes
`generated_paths` and the census's `generated` lines. komira's coverage reader of `mopm.toml`
(`tools/build/coverage/covcheck/manifest.mojo`) parses the manifest strictly and accepts a dotted table name such
as `generated.plan_proto` (line 263), so the new table needs no change there.

**`generated_sources.md`.** Step 1 changes its status to "decided: a generated-source input in the package graph
(2026-11-28; the lock records the generator and its inputs, 2026-11-29), because generated code is not checked in",
and opens its body with a paragraph saying that the
sections below describe how the nine mopm packages are still built, committed, with their gate and `regen`, until
steps 4 and 5, so that the status and the body agree in that window. Step 6, when the machinery is gone, changes its
sections so:

- the line limit: a generated file is no longer a file of the repository, but Mojo still hangs on very large files,
  so the generator keeps splitting a large module into `_parts/`;
- coverage: as above;
- third-party text: neither the botocore and googleapis inputs nor the text derived from them is committed; the
  `NOTICE` entry stays, because the build still compiles code derived from them;
- the transition ledger, the single-path rule and the size projection: removed, with the machinery they describe.

The other documents that describe committed generated sources (by `git grep` for `gen:regen`) change with the step
that makes them false: the READMEs of `wkt` (`src/wkt/README.md:160-163`) and `proto_codec`
(`src/proto_codec/README.md:169-170`), whose test protos step 1 stops committing; the README of each of the nine
proto packages, and the comment in its `BUCK` that names `gen:regen` (all nine have one), with the step that
converts it (4 or 5); `tools/build/gen/README.md:71-73` with step 2 (above); and `tools/build/README.md:20`, the rest
of `tools/build/gen/README.md`, `tools/build/mojo/README.md` ("Committed generated sources") and
`tools/build/ns_rename/README.md`, with step 6.

**The root files of the check set.** Every pull request that adds or deletes a target (steps 1, 4, 5 and 6: the
`<name>_fresh` targets, the generator aliases, the machinery of step 6) rewrites `ci/roots/` and `ci/test_roots/` with the command in
`tools/build/ci/README.md` (`tools/build/ci/targets.bxl:generate`), which the guard names when they are out of date.

**Repositories that use komira as a cell.** A mopm pin bump edits komira's own `BUCK` files where they name the
mopm (each `mojo_conda(mopm = ...)`, brief 5), but not the toolchains cell's `tools/build/cells/toolchains/BUCK`:
that file reads the version from buildrules' table (`rules/mopm/pins.bzl`, which buildrules' pull request extends)
and from `mojo_pins.bzl` and `mopm_pins.bzl` beside it, which `buildrules mojo sync` writes. A repository that copies
that `BUCK` (its header asks a repository using komira as a cell to copy it) keeps the two `.bzl` files beside its
copy and needs no edit to the copy itself; after step 3 it moves its pointer to komira and its buildrules pin, and
syncs, as a step of its own.

## 4. Package publication

A published package holds no library source today, and this changes nothing in it:

- `mopm pack` writes exactly `lib/mojo/<import>.mojoc`, `lib/mojo/<import>.mopm.json`, one `lib/<soname>` per native
  archive and `lib/mojo/<import>.bins/<name>.mojo` per program (`src/core/conda.zig:543-546`). The library's `.mojo`
  files are never packed.
- `mojo_conda_holds(sole = True)` (buildrules `rules/mojo/pack.bzl`, `rules/mojo/tools/prebuilt_unpack.zig`) refuses
  a package with anything under `lib/mojo/` but its own `.mojoc`, `.mopm.json` and programs; every komira package
  with generated sources sets it on its `conda_holds` target (39 of the 41 `mojo_conda_holds` calls in
  `src/*/BUCK` set it, by `git grep`; the two that do not, `awslc` and `libc`, have no generated sources).
- Of komira's 66 published packages (`release/readme_e2e/packages.bzl`), only `bench` has a program
  (`bins/run_spsc_ring.mojo`, hand-written). Eleven published packages have a `generated` directory: the nine above,
  which ship the `.mojoc` compiled from it, and `proto_codec` and `wkt`, whose `generated` holds test protos outside
  their library. The AWS and Google Cloud clients and `db_sqlite` are not mopm packages.
- The release also builds a second set of packages with komira's `conda_package` (`release/artifacts.textproto`,
  `tools/build/package/release_set.txt`). It holds three Google Cloud clients that step 1 converts,
  `gcp_cloudresourcemanager`, `gcp_iam` and `gcp_run`, and eight of the nine proto packages (not `crm_proto`). That
  packer also writes only the `.mojoc`, native archives, `LICENSE` and `README` (`tools/build/package/conda.bzl:380-416`;
  it passes the sources only to its load check), but no `sole` check guards it.

**What a conversion compares, and why it is exact.** Steps 1, 4 and 5 change where a library's sources come from and
not their bytes: the header is changed in step 2, on its own, before the nine are converted, and step 1 converts
under the header it found. Each conversion pull request shows:

- the generator's output equal, file for file and byte for byte, to the directory it deletes (what `<name>_fresh`
  held on main);
- the `.conda` files of the converted packages that a release builds (both sets), compared with the ones main
  builds: the same members and `info/index.json`, and the `.mojoc` bytes. The `.mojoc` is expected to be equal,
  since the compiler gets the same source bytes in the same package layout; a difference is shown in the pull
  request with its cause before it merges, not taken as given.

Step 2 changes the bytes of every generated file and so of every `.mojoc` built from one; that pull request claims
no equality. A dependent's lock pins the `.conda` by sha256 and never needs the sources.

## 5. What the committed lock records

Decided by the owner on 2026-11-29: the lock records each generator (its name and version, in the manifest and
the graph) and the sha256 of its inputs, and no fingerprint of the bytes it writes. Two ways were weighed; this is
the second.

What it costs and what it saves:

- Conflicts: when two pull requests change one `.proto`, `buildrules.mojo.lock.bzl` still conflicts on two lines
  once per platform, the input's line in the `generate` unit and that unit's `key` line (`graph_norm` drops
  `srcs` and `key` only from a path dependency's `generate` unit, so the package's own unit keeps its key, which
  covers the inputs; inferred from `graph_norm.zig`, since no committed
  lock has a `generate` unit yet). The second pull request takes main's file and runs `buildrules mojo sync`. The
  design of komira-ai/komira#2509 expects a member pull request to change only the `.proto` and its claim; that
  holds for the files a person edits, not for those two lines.
- A generator change: nothing to sync; the build regenerates and recompiles.
- Reproducibility: the lock does not name the bytes compiled. A generator that changes without a version bump gives
  other bytes under the same graph and key: the build system's own keys still rebuild what changed, but mopm's key
  does not move. A generator that writes other bytes on another host would go unnoticed, which is why the generator
  runs on one execution platform and `//tools/build/gen:same_bytes` compares its Linux and macOS output (section 2).
- The digest: `source_sha256` pins the generator's name and version and the inputs, not the generated bytes; when
  the generator changes without a version bump, a build added later to a published version for another Mojo
  compiler carries the same digest over other generated code.
- mopm without a build system: `mopm build --generated` compiles whatever a person generated.
- What it saves: no record file and no command to write one, no generator build in `buildrules mojo sync`, and no
  record to be made before a package's first conversion can build.

The way not taken recorded the sha256 of every output in a lock file beside the manifest. It named every byte a
build compiles, so the compile refused a generator that changed without a version bump or wrote other bytes on
another host, and the digest pinned the generated bytes. It cost more conflicting lines (the changed outputs', in
two files), a sync of every record of a generator, up to all nine, whenever the generator's output changed, a
generator build in every sync, and an order for the first conversion.

## 6. The pull requests, in order

Each lands alone. Pull requests 1 and 2 can start at once, in parallel.

1. **mopm: the generated source.** The manifest table, format 8, `--generated` for `unit build`, `build`, `test`,
   `run` and `repl`, the digest with the inputs, the specs, and `//:compat_generated`. After it: mopm can plan and
   build a library from uncommitted generator output; every other project is unchanged. Its merge releases mopm by
   itself (`RELEASING.md`: releases are automatic from main once every stage is green); nobody cuts it. Pull request
   4 waits for that release's tag, and a red beta stage delays it until the next green push to main releases.
2. **komira: komira's own generated libraries are not committed** (section 3, step 1). After it: 47 of the 57
   directories are gone; the nine proto packages are still committed and gated; the generators run on Linux x86_64,
   and `release-macos.yml` compares their macOS output with it.
3. **komira: the generated header's regeneration clause deleted** (step 2). After 2. After it: the nine committed
   directories, their tables and the goldens carry the final header.
4. **buildrules: build a package with generated sources.** After mopm's release. Format 8, `generated` in
   `mojo_package`, a unit's sources through a `glob`, the new mopm pin, and `examples/mojo/generated` converted.
   After it: buildrules builds such a package; every other package is unchanged.
5. **komira: pin that mopm and buildrules** (step 3). After 4. After it: no behaviour changes; the tables name the
   new mopm.
6. **komira: `plan_proto` is not committed** (step 4). After 3 and 5. After it: a plan vocabulary pull request
   changes the `.proto` and its input's lines in the table only.
7. **komira: the other eight proto packages are not committed** (step 5). After 6. After it: no library source is
   committed.
8. **komira: remove the committed-source machinery** (step 6). After 7. After it: one way to build a generated
   library, and the coverage gate refuses a committed generated file outside the goldens' directory.

## 7. Briefs

**1. mopm (komira-ai/mopm): a library source generated by the build.** Add `[generated.<id>]` (`generator`, `inputs`,
`out`) to the manifest with the rules of section 1; in `plan`, hash each table's inputs, refuse (exit 4) a file
below an `out`, and print `generate` units, a library's `generated` and format 8 only when there is one, with the
library's key hashing each `generate` unit's key; `mopm unit build` and `unit test` read formats 6, 7 and 8, and
`unit build` of a `lib` unit takes `--generated` and stages it with the refusals of section 1; `source_sha256`
with the inputs' lines in `stage`, `publish` and `pack`; `mopm build`, `test`, `run` and `repl` take `--generated`
and refuse such a package, or a path dependency with a table, without it. Update `spec/unit-graph.md`,
`spec/mopm-toml.md` and the changelog. Tests: graph goldens for a package with a generated source alone, below
hand-written files, and as a path dependency; the key moving with an input edit and with the generator text, and
not with the bytes the generator writes (no key covers them); the committed-copy refusal with its exact message; `unit build` with a missing
and an unused `--generated`, `--generated` on a `test` unit, and each refusal in `<dir>` (symbolic link, a file that
is not `.mojo`, a test-file name, a name starting with `.`, empty directory); `mopm build` and `test` with a missing
and an unused `--generated`, and without the option; `mopm run` and `mopm build <file>` with a path dependency that
has a table, with and without the option; a path dependency whose library directory is an `out`; a format 6 graph
read unchanged; the digest equal to one made from the manifest, the hand-written files and the inputs' lines,
whatever the generated bytes; `//:compat_generated` (the previous release's core readers on new data, and these
readers on the previous release's); `unit_cmd`'s format test (6, 7 and 8 read, 9 refused); a `generate` unit given to `unit build`
refused; an `out` outside the library directory, overlapping `out`s and an input below an `out` refused by the
manifest; `stage`, `publish` and `pack` refusing a file below an `out`.

**2. komira (komira-ai/komira): stop committing the generated libraries komira builds itself.** Make the four
generating macros build from `<name>_gen` when a library is not one of the nine mopm packages (a list of the nine,
temporary: briefs 6 and 7 shrink and remove it), with `exec_compatible_with` Linux x86_64 on their generator
actions, which name no execution platform today; add `//tools/build/gen:same_bytes` and run it in
`release-macos.yml` (section 2); delete the 33 directories under `src/` and the 14 generated ones under
`tools/build/` (not the hand-written fixture of `tools/build/tests/functional/gen_tools`, nor the 18 goldens of
`aws_codegen`), their `<name>_fresh` targets and their census `generated` lines; leave the header as it is; rewrite
the root files of the check set (`tools/build/ci/targets.bxl:generate`); change the status of
`docs/design/generated_sources.md` and the READMEs of `wkt` and `proto_codec` as section 3 says. Tests: each
library's existing tests, now on the generator's output; the build of every deleted library's dependents; the
comparisons of section 4 for every deleted directory and for the `.conda` of `gcp_cloudresourcemanager`, `gcp_iam`
and `gcp_run` in the release's second set; `same_bytes` red on two trees that differ in one byte, in a file's
presence and in a name, and green on equal trees.

**3. komira (komira-ai/komira): delete the generated header's regeneration clause.** In `header.rs`, `aws_act.zig`
and `proto_gen.zig`, delete the clause and keep the line, and bump the generator versions (section 3, step 2);
regenerate the nine committed directories with `regen`; update the 18 `aws_codegen` goldens and the 38 proto
`.golden` files by building their `[gen]` outputs and copying them; run `buildrules mojo sync` for the nine packages
and commit their `buildrules.mojo.lock.bzl`; change `tools/build/gen/README.md:71-73` to match. Tests: the tests
section 3 lists, on the new text and versions; the golden tests on the copied goldens; `:check`, `:table` and
`<name>_fresh` of the nine green on the pull request; `:command_agreement` holding the command where it is still
spelled; no change to the tables of `calendar`, `calendar_ics` and `supervisor_proto`.

**4. buildrules (komira-ai/buildrules): build a mopm package that has generated sources.** Read format 8 in the CLI
(`mojo_lock.zig`, `graph_norm.zig`, `mojo_cmd.zig`) and the rules (`NEWEST_FORMAT`, `compile_format`,
`unit_slice`); `graph_norm.zig` drops a path dependency's `generate` unit's `srcs` and `key` and keeps the unit; add
`generated = {id: target}` to `mojo_package` with the checks both ways as a validation (not a load failure), the
`generated_<id>` aliases declared from the attribute, a unit's sources taken through a `glob` of the graph's paths
(so a missing file is refused at `unit.bzl:112`, not at load), `--generated` on the `:lib_ungated` compile, and the
generated files among the inputs of the coverage tree; pin the mopm release; convert `examples/mojo/generated` to a
generator that is a build target. Tests: a format 8 fixture through sync, check and the rules; the first conversion
(a package whose `generated` entry its committed table lacks, and whose table names a deleted file, loads, fails at
`unit.bzl:112` and the validation, and builds after a sync); a missing and an extra `generated` entry; a changed
input through `check`; a package with a coverage floor and a generated source through `:coverage`; `lock_hashes` on
a table with a `generate` unit; the existing refusal of a format above `newest_format`, for 9; format 6 fixtures
unchanged.

**5. komira (komira-ai/komira): pin the new mopm and buildrules.** Bump `.buckconfig`'s buildrules commit, the
mopm version of every `src/*/mopm-toolchain.toml`, the mopm label of `release/readme_e2e/packages.bzl` and of each
`mojo_conda(mopm = ...)`, and run `buildrules mojo sync`. The bump spans every release between the pins: komira
pins mopm 0.0.138 and a buildrules commit 10 commits behind buildrules' main at this writing (mopm is at 0.0.149).
Tests: the existing build; the tables unchanged but the `MOPM` line, which is all the pull request holds unchanged.

**6. komira (komira-ai/komira): `plan_proto` builds from its generator.** Section 3, step 4; delete its census
`generated` lines; update its README and the `gen:regen` comment of its `BUCK`; rewrite the root files of the check
set. Tests: `plan_proto`'s tests and its dependents' builds; the comparisons of section 4 for `plan_proto` (its
output against the deleted directory, its `.conda` in both release sets); a changed `.proto` without a sync failing
`buildrules mojo check`; the darwin part of the check building `plan_proto` from the Linux output.

**7. komira (komira-ai/komira): the other eight proto packages build from their generators.** Section 3, step 5,
with the `generated` entries of `calendar`, `calendar_ics` and `supervisor_proto`; remove the macros' list; update
the eight READMEs and the `gen:regen` comments of their `BUCK` files; rewrite the root files of the check set.
Tests: as for 6, for each package and for those three.

**8. komira (komira-ai/komira): remove what served committed generated sources.** Section 3, step 6, with every
file it names; the coverage gate refuses a committed `.mojo` whose line 1 is the generated header, except below the
one exempt directory of the `aws_codegen` goldens, and `generated_paths` and the census lines go; `mopm_migrate`'s
refusal moves to a manifest with `[generated]`; the macros' committed branches and the helpers of
`tools/build/gen/defs.bzl` go; rewrite the sections of `generated_sources.md` and update the documents section 3
gives to step 6; rewrite the root files of the check set. Tests: the gate's refusal, the exemption held to that one directory, and that a file with the token
elsewhere is measured; the two ledger negative tests still red, built from their generator; `mopm_migrate`'s new
case.
