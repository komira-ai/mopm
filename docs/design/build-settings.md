# Build settings: say where a program runs, and build it for that place

Status: proposed. Docs only; no code changes with this document.

Facts below are at mopm `be71f1f` and komira `1a69782` (each repository's main when this was written). Counts name the
command that produced them.

## The short version

A program says in one place where it runs. mopm compiles it for that place. The program's `main` is the same for
every place.

```toml
# mopm.toml of a program
[build]
runs-on = "aws-lambda"
```

```mojo
# src/main.mojo: the same file for every place
from app_entry import serve
from my_app import build_app_router

def main() raises:
    serve(build_app_router())
```

Build it for Lambda, for Cloud Run, or for a machine you manage. Change one line, or give one flag. Nothing else
changes:

```sh
mopm build                         # uses [build] in mopm.toml
mopm build --runs-on cloud-run     # this build only; the flag wins
mopm build --runs-on machine --host owned
```

Only the runtime and the request entry of that place are compiled into the program. The code for the other places
is not generated. A program built for one place refuses to start in another, with a message that says why.

There were two ways to get "build once, deploy anywhere":

- **A.** One binary with every runtime compiled in. It checks where it is when it starts.
- **B.** One setting. Only the matching runtime is compiled in.

This design is B. Section 7 names the measurement that records what A would cost, and it is the first step of the
order of work.

## 1. What the user writes

### The setting

A new table, `[build]`, in a program's `mopm.toml`. It has two keys.

| key | values | default | meaning |
|---|---|---|---|
| `runs-on` | `"aws-lambda"`, `"cloud-run"`, `"machine"` | none | where the program runs |
| `host` | `"shared"`, `"owned"` | none | only with `runs-on = "machine"`, and required there: whether the program shares the machine with other programs or owns it |

What each value builds (komira's runtimes are in `src/async_rt/runtime/` of komira):

| `runs-on` | `host` | runtime | request entry (for a request router) |
|---|---|---|---|
| `aws-lambda` | (not allowed) | `AwsLambdaRuntime`: one reactor, no worker threads | the Lambda Runtime API loop: get the next event, dispatch it, post the response (`src/aws_lambda_http/pump.mojo`) |
| `cloud-run` | (not allowed) | `GcpCloudRunRuntime`: one reactor, no worker threads | an HTTP listener (`GcpServerlessEntry`, `src/http_server/serving/serverless_entry.mojo:256`) |
| `machine` | `owned` | `PerCoreAsyncRuntime`: one pinned worker per core | an HTTP listener on the runtime's workers |
| `machine` | `shared` | the work-stealing runtime (in design in komira; `MODEL_WORK_STEALING` is reserved at `src/async_rt/runtime/runtime_trait.mojo:64`); until it lands, `BlockingRuntime`, so a shared server is one thread until then | an HTTP listener |

Examples:

```toml
[build]
runs-on = "cloud-run"
```

```toml
[build]
runs-on = "machine"
host = "owned"          # a database server on its own machine: one worker per core
```

```toml
[build]
runs-on = "machine"
host = "shared"         # a command-line tool, or a server beside other programs
```

### Why these names

- **`runs-on`, not `platform`.** "Platform" already means OS and CPU: the conda subdir `linux-64`, `linux-aarch64` or
  `osx-arm64` (`spec/unit-graph.md:45`, `docs/why-and-design.md:66`). Where a program runs is a separate axis. One
  Lambda program can be built for `linux-64` and for `linux-aarch64`.
- **`machine`, not `server`.** A command-line tool also runs on a machine, and it is not a server.
- **`host = "shared" | "owned"`.** This is the question a person asks: does this program have the machine to itself?
  "Owned" takes every core. "Shared" leaves cores for the other programs.
- **Values are places, not vendors in the code.** A new place (for example another cloud's container service) is a
  new value. Code reads the value; it does not branch on a vendor anywhere else.

### What is refused, and the messages

mopm checks the setting when it reads the manifest and the flags, before it starts a compiler. Each refusal names
the file or flag and the fix:

| input | message |
|---|---|
| `runs-on = "lambda"` | `mopm.toml: [build] runs-on = "lambda" is not a place mopm knows; use "aws-lambda", "cloud-run" or "machine"` |
| `runs-on = "aws-lambda"` and `host = "owned"` | `mopm.toml: [build] host is only for runs-on = "machine"; a Lambda function does not own its host (remove host)` |
| `runs-on = "machine"`, no `host` | `mopm.toml: [build] runs-on = "machine" needs host = "shared" or host = "owned"` |
| `--host owned` when the setting resolves to `aws-lambda` or `cloud-run` | `--host owned: host is only for runs-on = "machine"; this build runs on "cloud-run"` (the place it resolved to) |
| `[build]` in a package with no programs (`[targets] bins` empty) | `mopm.toml: [build] is for a package with programs; a library reads the setting and never sets it` |
| `mopm build`, `mopm run` or `mopm unit build` of a program for `aws-lambda` or `cloud-run` on macOS | `--runs-on aws-lambda: AWS Lambda runs Linux programs; build this on Linux (linux-64 or linux-aarch64)` (`mopm test` is not refused: tests do not start a place's entry) |
| an unknown key in `[build]` | the manifest's usual `unknown key '<k>' in [build]` (`src/core/manifest.zig:177-181`) |

### A program that is not a request router

A command-line tool, a batch job, or a storage server with its own front ends (komira's `kafka_server`,
`imap_server`, `flight_server`) does not use `serve`. It gets the runtime from the setting, and nothing else:

```mojo
from app_entry import run, Program
from async_rt import Runtime

struct MyProgram(Program):
    def run[RT: Runtime](self, mut rt: RT) raises:
        ...              # the program's own listeners and loops, generic over RT

def main() raises:
    run(MyProgram())     # builds the runtime that [build] names and calls MyProgram.run with it
```

The program is a type, not a function: a function generic over `RT` cannot be passed before `RT` is known.
`app_entry` declares `trait Program` with that one method, and `run[P: Program](var p: P)` calls `p.run(rt)` with
the runtime the setting picks.

komira's libraries are already generic over `[RT: Runtime]` (next section), so such a program's libraries need no
change.

### A library stays runtime-neutral

A library never sets the setting, and a library never reads it. Only an **entry** reads it: the code that the final
build starts from. There are three kinds:

- a program's `main`;
- a shared library's entry (komira's `mojo_binary` `[shared]` sub-target and `mojo_shared_lib`, which build a `.so` or
  `.dylib` with `--emit shared-lib`);
- an entry library: a package whose job is to turn the setting into a concrete runtime and request entry. komira's
  `app_entry` (section 2) is the one entry library this design needs.

Every other library is generic over `[RT: Runtime]`. It branches on `RT.RUNTIME_MODEL` where a place changes what the
code must do, as komira's libraries do today (`src/async_rt/runtime/runtime_trait.mojo:154-159`). 45 komira packages
are already generic this way (measured: `git grep -l -E 'RT: *Runtime' -- src ':!*/tests/*' ':!*.md' | cut -d/ -f1-2 |
sort -u | wc -l` at komira `1a69782`). Only an entry names a concrete runtime. So a library's `.mojoc` is
runtime-neutral: it is the same for every setting, it is built and cached once, and one published file serves every
place.

How the setting is kept out of library builds:

- **mopm** writes the defines only on the final build: `mojo build` of a program or a test (section 2). It never
  writes them on `mojo precompile` (`constructLibrary`, `src/core/mojo_cmd.zig:164-171`), and a `lib` unit of the unit
  graph never has the fields (section 4).
- **komira's Buck2 rules** write them only on `mojo_binary`, its `[shared]` sub-target, `mojo_shared_lib` and
  `mojo_test`. `mojo_library` gets no such attribute, and its `mojo precompile` takes no define today
  (`tools/build/mojo/compile.bzl:79-93`).

How a library that reads it is refused:

- **mopm** refuses, when it plans, builds or packs a package, a library source that names `MOPM_RUNS_ON` or
  `MOPM_HOST`, unless the package declares itself an entry library:

  ```toml
  [targets]
  lib = { path = "src/app_entry", entry = true }
  ```

  The message names the file and line: `src/app_cache/pool.mojo:12: a library reads MOPM_RUNS_ON; only an entry reads
  the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write
  [targets] lib = { ..., entry = true }`. The check is a text search of the sources mopm already hashes, so it costs
  no compile.
- In an entry library, a read outside a function body (a line at the left margin, such as a module-level `comptime`)
  is refused too, because such a read is fixed when the package is precompiled (section 2).
- **komira's rules** run the same check on `mojo_library` sources at analysis, with the same message, and allow it
  only on a target that sets `entry = True`.

komira has code today that names a concrete runtime inside a library: 25 packages besides `async_rt` and the engine
(`engine_runtime`, `sdk_exec`) name `BlockingRuntime[NoopSink]` or `PerCoreAsyncRuntime[NoopSink]` outside their
tests, most as a client that builds a private runtime per call (measured at komira `1a69782`: `git grep -l -E
'(BlockingRuntime|PerCoreAsyncRuntime)\[NoopSink\]' -- src ':!*/tests/*' ':!*.md' ':!src/async_rt'
':!src/engine_runtime' ':!src/sdk_exec' | cut -d/ -f1-2 | sort -u | wc -l`; for example
`src/http_client/http_transport.mojo:461`, `src/aws_core/aws_send.mojo:179`). They do not read the setting, so the check does not refuse them, and they keep
working. Making them generic is komira's work beyond this design (open question 8).

### What runtime-neutral costs

A `.mojoc` holds no machine code (section 2). Every library a program uses is turned into machine code in that
program's final build, for that program's runtime. So:

- **The final build compiles more, and the precompile compiles less.** A library's code is compiled once per program,
  in that program's build, not once when the library is built. This is how Mojo works today with or without this
  design. The setting adds no work to it: one program has one runtime, so each generic library is instantiated once.
- **A program that uses two runtimes pays twice for what both use.** A server on `PerCoreAsyncRuntime` that also calls
  a client built on a private `BlockingRuntime` compiles the shared generic code for each.
- **The alternative for cold paths is a runtime handle passed as a value.** Code that is not on a hot path (setup,
  admin endpoints, error reporting) can take one non-generic handle instead of `[RT: Runtime]`: a value that carries
  the few operations it needs, with the runtime erased behind it. komira already has this shape for dispatch
  (`serve_one_iteration_dispatch_erased`, `src/http_server/server.mojo:1541`; `ErasedHandle`,
  `src/async_rt/runtime/shared_erasure.mojo`). Such code is instantiated once, whatever the runtime, and it can be
  compiled once into a shared library that programs link. It costs an indirect call per operation, so hot paths stay
  generic.
- Step 1 measured the fixture program's own `mojo build` time; the libraries' precompile time, to set against
  it, is not measured yet (section 7).

## 2. How the setting reaches the compiler

### Two defines on the program's compile

mopm turns the resolved setting into two `-D` defines, the way Mojo takes compile-time values
([`mojo build -D`](https://mojolang.org/docs/cli/build); read with
[`std.sys.defines`](https://mojolang.org/docs/std/sys/defines/): `is_defined`, `get_defined_string`):

```
-D MOPM_RUNS_ON=aws-lambda
-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned
```

Names are fixed: `MOPM_RUNS_ON` and, only for `machine`, `MOPM_HOST`. They go on every `mojo build` of the build:
each program and each test. Their place on the command line is fixed too:

- `mopm build` passes no other flags today (`src/cli/build_cmd.zig:88-95`): the defines are the first flags after
  `build`.
- `mopm test` and `mopm unit build|test` pass `-D ASSERT=<level>` (`src/cli/test_cmd.zig:332`,
  `src/core/unit_run.zig:203-217`): the defines come right after it, before `--optimization-level`.
- `-I` and the source always come after them.

With no setting, mopm writes nothing, so a package without `[build]` has the same commands, byte for byte, as today.

### Every package sees it, from one compile (shown by step 2)

Every package of the program's build must see the same setting. In Mojo that should take one place, not one per
package. A `.mojoc` holds no machine code. Its compile-time parameters are settled in the `mojo build` that generates
the program's code, so a `-D` on that command reaches the code of every package compiled into the program. komira's
build rules rely on this for `ASSERT` and test it (`tools/build/mojo/defines.bzl:14-16`;
`tools/build/mojo/README.md:562-577`; the fixtures `tests//functional/assert_level` and
`tests//negative/assert_level`).

So:

- mopm passes no define to `mojo precompile` of a library, as today (`src/core/mojo_cmd.zig:164-171`; komira's
  `mojo_precompile_cmd`, `tools/build/mojo/compile.bzl:79-93`, passes none either).
- A library's `.mojoc` is the same for every setting. It is built once and cached once.
- Only the final build changes with the setting: the compile of a program, a test, or a shared library.

**komira's notes disagree, and this design rests on one of them.** `tools/build/mojo/README.md:575-577` says a define
read in a function body (`get_defined_string`) sees the program's value, in a package's code too. Against it,
`src/simd_ops/src/simd_ops/width_policy.mojo:55-56` says a module-level `comptime` read is fixed when the package is
compiled, and `src/simd_ops/src/simd_ops/fast_copy.mojo:89-92` says `is_defined` in library code of a prebuilt
`.mojoc` is always false. komira's fixtures test `ASSERT` through `debug_assert` only, not `is_defined` or
`get_defined_string` in a library.

Step 2 of the order of work settled it with the real Mojo 1.0.0, on Linux x86_64, Linux arm64 and macOS arm64
(`tests/e2e/define_reach`, `tests/drivers/define_reach_test.zig`). A library is precompiled with no define. A program
built against its `.mojoc` alone, with `-D REACH_X=a` and then `-D REACH_X=b`, sees the program's value in every read:
in a function body (`get_defined_string`), in a module-level `comptime MODULE_READ = get_defined_string[...]()` that a
function body returns, and in a generic function's `is_defined` assert and `comptime if`. So the README holds, and
komira's two notes do not hold for these spellings. The rule stays the narrower one all the same: read `MOPM_RUNS_ON`
and `MOPM_HOST` inside a function body, never in a module-level `comptime`. The module-level spellings of komira's
notes (a typed `comptime X: Bool = is_defined[...]()`) were not part of the test.

Had a read not seen the program's value, the fallback was the one place that always sees it: the program's own file,
with the entry a generic function that the program's `main` calls with the runtime and entry types it names from the
setting. It is not needed.

### komira's entry reads it

A new komira package, `app_entry`, holds what a program calls: `serve(router)`, `run(program)` and the `Program` trait.
It is the one place that reads the setting. It depends on the runtimes and entries of every place (`async_rt`,
`http_server`, `aws_lambda_http`). Their `.mojoc` files are on the import path, but only the branch the setting picks
is elaborated, so only that code is generated:

```mojo
def serve[R: RequestDispatcher](var router: R) raises:
    comptime assert is_defined["MOPM_RUNS_ON"](), (
        "serve() needs the build setting: set [build] runs-on in mopm.toml, or pass --runs-on")
    comptime runs_on = get_defined_string["MOPM_RUNS_ON", ""]()   # the default: see below
    comptime if runs_on == "aws-lambda":
        var api = lambda_runtime_api_or_exit()    # the start check; the value is the Runtime API address
        AwsServerlessEntry(api).serve(router^)
    elif runs_on == "cloud-run":
        check_started_in_cloud_run()
        GcpServerlessEntry(port=port_from_args()).serve(router^)
    elif runs_on == "machine":
        ...                                       # MOPM_HOST picks PerCoreAsyncRuntime or the shared runtime
    else:
        comptime assert False, "unknown MOPM_RUNS_ON; mopm writes aws-lambda, cloud-run or machine"
```

(A sketch. The spelling follows the Mojo of the day; komira uses `comptime if` and `comptime assert` today, for
example `src/agg/agg_fn_agg.mojo:192`.) Step 2's fixture shows, in a precompiled library: the `comptime if` on a
string from `get_defined_string` works; the library's precompile with no define does not check the `comptime assert`
lines; the program's build does, and a value with no arm fails it with the last arm's message. The read after the
assert needs a default (`""`). Without one, a build with no define fails with Mojo's own `define 'MOPM_RUNS_ON' does not
exist, please provide it via -D`, and the assert's message is not shown.

The checks happen twice, on purpose:

- **mopm** refuses a setting that does not make sense before it compiles (section 1). The messages talk about
  `mopm.toml` and flags.
- **`app_entry`** refuses at compile time a value mopm would never write (a hand-written `-D`, a build rule's typo). It
  also refuses a program that calls `serve` with no setting, with the message above.

`AwsServerlessEntry` does not exist yet. It is sketched in the comment of `ServerlessEntry`
(`src/http_server/serving/serverless_entry.mojo:139-160`), and that sketch names a `LambdaRuntime` that is now
`AwsLambdaRuntime`. Building it is step 8 of the order of work (section 8).

### How requests arrive, per place

- **Lambda:** no inbound socket. The entry polls the Lambda Runtime API at `AWS_LAMBDA_RUNTIME_API`, turns each API
  Gateway event into a request (`api_gateway_v2_event_to_request`, `src/aws_lambda_http/apigw_v2.mojo:306`), dispatches
  it and posts the response (`run_api_gateway_pump`, `src/aws_lambda_http/pump.mojo:245`).
- **Cloud Run and a machine:** an HTTP listener. The port is a flag of the program (`--port`, default 8080, which is
  Cloud Run's default), parsed by `parse_serve_port` (`serverless_entry.mojo:181`).
- **The environment.** Only `app_entry` reads it, and only the markers of section 5. It reads
  `AWS_LAMBDA_RUNTIME_API` once: the value is the address the Lambda client dials, and its absence is the start check.
  The libraries keep komira's rule that they read no environment (`src/aws_lambda_http/tests/test_no_env_reads.mojo`).

## 3. The flag, and which wins

Like `cargo build --features` and `--release`, one build can name the place without editing a file:

```
--runs-on <aws-lambda|cloud-run|machine>
--host <shared|owned>
```

The flags are on `mopm build`, `mopm run`, `mopm test` and `mopm unit build|test`. They are flags, not environment
variables. mopm takes configuration as flags, and Cargo's environment layer (`CARGO_*`) is left out (section 6).

**The flag wins.** The order, highest first:

1. `--runs-on`, `--host` on the command line.
2. `[build]` in the `mopm.toml` of the package whose program is built.
3. Nothing: no define is written.

`--runs-on` replaces the whole setting from the manifest, both keys. `--host` then comes only from the flag. This
matters for a deploy: a manifest that says `runs-on = "machine"` and `host = "owned"`, built with
`--runs-on aws-lambda`, builds a Lambda program. It is not refused for a `host` the deploy did not ask for. `--host`
alone keeps the manifest's `runs-on` and replaces only `host`. The resolved setting is checked once, after the merge,
with the table of section 1. One function in `src/core` resolves and checks the setting; `mopm build`, `mopm test`,
`mopm run` and `mopm unit` all call it, so the rules are the same on every path.

A flag applies to every program and test the command builds. In a workspace whose programs run in different places,
each `[build]` applies to its own package's programs; a flag would put them all in one place, so a deploy builds one
program at a time (`mopm build <file.mojo> --runs-on <place>`). A `mopm build <file.mojo>` takes the setting from
the flags only, as it takes nothing else from the manifest today.

mopm prints the resolved setting and where it came from, on the line it already prints for each program
(`src/cli/build_cmd.zig:190`):

```
mopm build: binary hello -> target/build/hello (runs-on = "cloud-run" from --runs-on; mopm.toml says "aws-lambda")
```

**A deploy needs nothing written.** A deploy tool knows its target: a Lambda function, a Cloud Run service, a machine.
It passes `--runs-on` (and `--host`) to `mopm build`, or the matching Buck2 setting (section 4). A program deployed only
through such a tool needs no `[build]` at all. The manifest's `[build]` is for a person who runs `mopm build` by hand,
and it states what the program is meant for.

The deploy tool also names the artifact by the setting. A build is identified by the program, the platform (OS and
CPU) and the setting. Two settings of one program on one platform are two artifacts.

## 4. Both build paths give the same binary

### `mopm build`, `mopm run`, `mopm test`

`mopm build` reads `[build]` and the flags, and adds the defines to each program's `mojo build`. `mopm test` does the
same for each test, so a test of a program's own code compiles the same entry. A library with no `[build]` tests with
no setting, unless the flags give one. `mopm run --bin <package>:<program>` builds a published program from source
(`docs/configuration.md`, "Programs in a published package"); the setting is not published, so `mopm run` takes it
from the flags only.

### The unit graph and `mopm unit build`

The Buck2 path that builds a mopm package runs the unit graph: `mopm plan --unit-graph` writes it, and each build
action runs `mopm unit build|test` (`docs/why-and-design.md:226-244`, `spec/unit-graph.md`). mopm's own
`rules/buck2` is a placeholder (`rules/buck2/README.md`); the Buck2 rules that read the graph are in buildrules.

- **The manifest's setting is in the graph.** A `bin` or `test` unit's `profile` gains two optional fields, `runs_on`
  and `host`, written only when the package has `[build]`. The profile is part of the unit's text, so it moves the
  unit's `key` (`src/core/unit_graph.zig:821-860`). A `lib` unit never has them, so library keys do not move.
- **The per-build override is a flag of `mopm unit build|test`,** `--runs-on` and `--host`, as `--target-cpu` is
  today (`src/cli/unit_cmd.zig`). It is on the action's command line, so the build system's action key moves with it.
  `spec/unit-graph.md` says the same of the CPU level: the graph describes what a unit reads, and a per-build choice
  is the caller's, in its own key. The flag wins over the profile with the rules of section 3: `--runs-on` drops the
  profile's `host`, and `--host` alone keeps the profile's `runs_on`.
- **Outputs.** Two builds of one unit with different flags have one unit `key` and two action keys. A build system
  that names an output by the unit `key` alone would mix them up. buildrules must name outputs by the action (the
  configured target), not by the unit `key`; step 6 checks this before it passes the flags.
- **The format.** A graph whose units have the new fields gets a new unit graph format number. A reader that does not
  know the fields would build without the defines: a program that compiles, then refuses to start, or a `serve` that
  does not compile. That is the case where mopm has always raised the number
  (`tests/compat/v0.0.108/core/unit_graph.zig:31-47`). A graph with no `[build]` anywhere keeps format 6, byte for
  byte, so every package that exists today is unchanged.
- **The number, beside generated sources.** The generated-sources design adds a format for a graph with a
  `generate` unit (`docs/design/generated-sources.md`, "The graph: format 8"). The two features are independent, so
  the number follows the rule formats 3, 4 and 5 used: a graph has the number of the newest feature it uses, and the
  fields of older features exactly when they apply. This design landed first (step 5) and took 7: a graph with the
  setting is format 7 (`format_setting`, `src/core/unit_graph.zig`). Generated sources take 8, so a graph with a
  `generate` unit is 8, and a graph with both a `generate` unit and a build setting is 8 as well.

### komira's own Buck2 rules

komira builds its programs with its own rules, `tools/build/mojo` (`mojo_binary`, `mojo_test`). They already pass
defines to the program's compile and not to `mojo precompile` (`tools/build/mojo/defines.bzl`). They gain:

- Two attributes on `mojo_binary` and `mojo_test`: `runs_on` and `host`. They are written in `BUCK`, beside the
  program, like `optimization_level` (`tools/build/mojo/opt_level.bzl`: "the level belongs to the target that
  compiles"). They are for a program with no `mopm.toml`, which is every komira program today.
- A program in a package with `mopm.toml` is built through buildrules from the unit graph (komira's `mojo_package`,
  `tools/build/mojo/README.md:316-318`). It takes the setting from the graph, and the rule refuses the two attributes
  on it, so there is one source per program.
- A per-build override, `-c mopm.runs_on=<value>` and `-c mopm.host=<value>`, read with `read_root_config`, as komira
  reads `-c komira.test_timeout_s` (`tools/build/mojo/test_limit.bzl:34`) and `-c komira.bench_salt`
  (`tools/build/bench_salt/bench_salt.bzl:14`). It wins over the attribute or the graph, as the flag wins over the
  manifest, with the same rules for `host`. Order: `-c mopm.*`, then the attribute or the graph, then nothing.
- The same check of the pair, at analysis, with the same messages, and the same `-D` text, written by the same
  `define_args` path that writes `ASSERT` today (`defines.bzl:33-53`).

### The same setting gives the same binary

Both paths write the same two defines, in the same place on the command line, from the same table. To keep them the
same:

- The table lives in one file, `spec/build-settings.md` in mopm: each (manifest, flags) input with its defines, or its
  refusal message. mopm's Zig tests read it. komira's Starlark test reads the copy that ships with the mopm version
  komira builds with (buildrules pins that version).
- A fixture program that prints its runtime model (`RT.RUNTIME_MODEL`) and its request entry's type is built for each
  value by `mopm build` and by `mojo_binary`. The two builds of a value print the same two lines.

Other compile flags (`-I` paths, the compile wrapper) differ between the two paths today. This design does not
change that. "The same binary" here means the same runtime and the same request entry for the same setting.

### The lock

The setting is not in `mopm.lock`. The lock records what was resolved: packages, versions, subdirs, Mojo versions and
the toolchain closure hash (`spec/lock.md`). The setting changes no dependency. `app_entry` depends on the runtimes of every place, and the
setting only picks which code is generated. So there is one lock for every setting, and changing the setting never
changes the lock. Cargo's `[target.'cfg(...)'.dependencies]`, which makes dependencies vary, is left out (section 6).

### The cache

mopm has no build cache of its own; the build system caches by unit key (`spec/unit-graph.md:5-6`,
`docs/why-and-design.md:230-243`). With the setting in the profile (the manifest's) and on the command line (the flag's),
two settings of a program are two cache entries. Every library's `.mojoc` is one cache entry for all settings.

`mopm build` writes a program to `target/build/<name>`, as today. A second build with another setting replaces it.
mopm prints the setting it used (above), and a deploy tool writes where it wants with `-o`.

### Publish

A published package is a library: its `.mojoc` and native libraries, one file per subdir
(`docs/why-and-design.md:60-68`). A library never has `[build]`, and its `.mojoc` is the same for every setting. So a
published package is built once, not once per setting. Nothing about the setting is published.

A published package may carry programs as source (`lib/mojo/<package>.bins/<name>.mojo`). They are built on the
user's machine by `mopm run`, with the user's flags. The publishing package's `[build]` is not in the published
metadata.

## 5. The start check

A program built for one place refuses to start in another. `app_entry` checks, before it binds a port or polls an
event:

| built for | refuses to start when | message (stderr, exit status 2) |
|---|---|---|
| `aws-lambda` | `AWS_LAMBDA_RUNTIME_API` is not set | `this program was built for AWS Lambda (runs-on = "aws-lambda"), and AWS_LAMBDA_RUNTIME_API is not set: it is not running in Lambda. Build it for this place with mopm build --runs-on <place>.` |
| `cloud-run`, run as a Cloud Run job | `CLOUD_RUN_JOB` is set | `this program was built for a Cloud Run service (runs-on = "cloud-run"), and CLOUD_RUN_JOB is set: it is running as a Cloud Run job. A job is not a request router; see open question 2.` |
| `cloud-run` | `K_SERVICE` is not set | `this program was built for Cloud Run (runs-on = "cloud-run"), and K_SERVICE is not set: it is not running as a Cloud Run service. Build it for this place with mopm build --runs-on <place>.` |
| `machine` | `AWS_LAMBDA_RUNTIME_API` or `K_SERVICE` is set | `this program was built for a machine (runs-on = "machine"), and AWS_LAMBDA_RUNTIME_API is set: it is running in AWS Lambda. Build it with mopm build --runs-on aws-lambda.` |

- These variables are set by the place itself. They are markers of where a program runs, not configuration, so
  reading them keeps the rule that configuration comes in flags. Lambda's loop must read `AWS_LAMBDA_RUNTIME_API`
  anyway to reach the Runtime API.
- A Cloud Run job may also carry `K_SERVICE`-shaped variables, so the check reads `CLOUD_RUN_JOB` first, as komira's
  `src/http_client/outbound_budget.mojo:134-141` does. A job is not a request router; open question 2 asks what it
  builds.
- The refusals have no override, on purpose. A program built for a machine that finds `K_SERVICE` (Cloud Run, or
  another host that sets it) is in the wrong place: build it for that place.
- To try a Lambda or Cloud Run program on a laptop, build it for the laptop: `mopm build --runs-on machine --host
  shared`. The router and `main` are the same, which is the point of the setting.
- `host = "owned"` on a machine that other programs also use is not refused. It is slower for the neighbours, but it
  works. The program's start line says which runtime and which entry it built (`SERVERLESS_LISTENING ...
  runtime=<type>` as `GcpServerlessEntry` prints today, with `entry=<type>` added), so a person can see the choice.
  The parity fixture of section 4 prints the same two names itself.
- The check reads the environment through a source the tests can replace, as komira's `EnvSource` does
  (`src/gcp_core/sources.mojo`), so the tests set no real environment.
- A program that does not call `serve` or `run` gets no start check. It picked its runtime by hand.

## 6. What mopm copies from Cargo, and what it leaves out

Sources read: Cargo's [features](https://doc.rust-lang.org/cargo/reference/features.html),
[profiles](https://doc.rust-lang.org/cargo/reference/profiles.html),
[configuration](https://doc.rust-lang.org/cargo/reference/config.html),
[platform-specific dependencies](https://doc.rust-lang.org/cargo/reference/specifying-dependencies.html#platform-specific-dependencies),
[build scripts](https://doc.rust-lang.org/cargo/reference/build-scripts.html) and
[build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html); the Rust reference's
[conditional compilation](https://doc.rust-lang.org/reference/conditional-compilation.html); rustc's
[check-cfg](https://doc.rust-lang.org/rustc/check-cfg.html).

**Copied:**

- **Only the root decides.** "Cargo only looks at the profile settings in the `Cargo.toml` manifest at the root of the
  workspace. Profile settings defined in dependencies will be ignored." (profiles). Here: only the program being built
  decides. mopm goes one step further: a library that writes `[build]` is refused, not ignored, as mopm refuses every
  key it does not take (`docs/configuration.md:19`).
- **The command line wins over the file.** Cargo: `--config` wins over environment variables, which win over config
  files (configuration); `--release` picks a profile. Here: `--runs-on` wins over `[build]`.
- **Code reads a value the build sets, and cannot set it.** "It is not possible to set a configuration option
  from within the source code of the crate being compiled." (conditional compilation). Here the value is set once,
  by the build, and read with `get_defined_string["MOPM_RUNS_ON"]()` in a function body. mopm is stricter than Cargo,
  where any crate may read `cfg!(target_os = ...)`: only an entry reads the setting, so libraries stay
  runtime-neutral (section 1).
- **The values are declared up front.** check-cfg declares every expected name and value, so a typo is caught. Cargo
  warns (`unexpected_cfgs`). mopm refuses: a wrong place builds a program that cannot start, and the place is a closed
  list mopm owns.
- **The setting is part of a build's identity.** Cargo keeps a separate output per profile and per target
  (`target/<profile>`, `target/<tuple>/<profile>`, build cache). Here: the setting moves the unit key (section 4).

**Left out:**

- **Features.** Cargo features are additive and unified: "Cargo will use the union of all features enabled on that
  dependency". Where a program runs is one of several exclusive values. A union of "Lambda" and "machine" means
  nothing. Cargo itself says to avoid mutually exclusive features "if at all possible" (features). So the setting is
  one value, set by the root, never merged.
- **`.cargo/config.toml` and its directory walk, and environment variables.** One file (the program's `mopm.toml`) and
  one flag. A second file that can change the build from a parent directory is a second place to look, and mopm takes
  configuration as flags.
- **Dependencies that vary by setting** (`[target.'cfg(...)'.dependencies]`). Every setting has the same
  dependencies, so one lock serves them all (section 4).
- **Build scripts that set values** (`cargo::rustc-cfg`). mopm runs no program to plan a build (`docs/why-and-design.md`,
  the unit graph is offline). The setting comes from the manifest and the flags only.
- **Per-package overrides** (`[profile.dev.package.foo]`). A program has one place. A package cannot run in a
  different place from the program it is in.

## 7. The cost of A, measured first

The choice of B over A is recorded with numbers. Step 1 measured them on komira's build farm, for `linux-64`
(`linux-x86_64`), at the shipped optimization level (`3`). The fixture program is komira's `tests/runs_on_cost`
(komira-ai/komira#2657), and its `README.md` has the commands. The builds ran twice: first at the pull request's
commit `2b48b29`, then at `d029003`, after a review moved the choice of place and the Lambda arm into functions a test
calls and made the Runtime API client keep one HTTP client. Each number below says which commit it is from and whether
it was measured or inferred.

- **Program.** No komira program calls a serverless entry today: `git grep -l "ServerlessEntry\|run_api_gateway_pump" -- src tools`
  finds only files of `src/http_server` and `src/aws_lambda_http` (sources, READMEs, tests) and one comment in
  `src/async_rt/runtime/aws_lambda_runtime.mojo`. So the measurement uses one fixture program in
  komira: a request router with two routes, built two ways.
  - **One place (B):** `GcpServerlessEntry(...).serve(router)`, the Cloud Run entry and runtime only.
  - **Every place (A):** one `main` that reads `AWS_LAMBDA_RUNTIME_API` and `K_SERVICE` at start and calls the Lambda
    pump with `AwsLambdaRuntime`, `GcpServerlessEntry`, or an HTTP listener on `PerCoreAsyncRuntime` or
    `BlockingRuntime`. Every runtime and entry that exists then is compiled in. komira has no Lambda Runtime API
    client, so A also carries the smallest one, over `http_client`.
- **Size (measured).** `stat -L -c %s` of each program, and of a copy made with `strip -o` (GNU strip 2.45):

  | commit | | B | A | A − B |
  |---|---|---|---|---|
  | `2b48b29` | program file, bytes | 4,329,664 | 4,888,192 | +558,528 (+12.9%) |
  | `2b48b29` | stripped copy, bytes | 4,329,648 | 4,888,176 | +558,528 (+12.9%) |
  | `d029003` | program file, bytes | 4,330,880 | 4,887,296 | +556,416 (+12.8%) |
  | `d029003` | stripped copy, bytes | 4,330,864 | 4,887,280 | +556,416 (+12.8%) |

  `strip` removes 16 bytes from each: the program as built has almost nothing left to strip.
- **The program's `mojo build`, cold (measured).** The libraries' `.mojoc` come from the cache and the program's
  compile is new: a one-line comment is appended to the program's main file before each build and removed after it,
  never committed. Every build ran one action remotely and none locally (`Commands: 1 (cached: 0, remote: 1,
  local: 0)`; the first build of each program also read its cached closure, `Commands: 261 (cached: 260, remote: 1,
  local: 0)` and `Commands: 7 (cached: 6, remote: 1, local: 0)`, at `2b48b29`). The duration of the `mojo_build`
  action is read from `buck2 log what-ran --format json`, and it includes the time the action waited in the farm's
  queue:

  | commit | | B | A |
  |---|---|---|---|
  | `2b48b29` | five runs, seconds | 80.5, 156.3, 162.9, 138.0, 92.7 | 98.2, 633.2, 91.9, 104.1, 92.6 |
  | `2b48b29` | median, seconds | 138.0 | 98.2 |
  | `2b48b29` | fastest, seconds | 80.5 | 91.9 |
  | `d029003` | five runs, seconds | 125.9, 66.7, 67.9, 95.6, 138.3 | 85.8, 94.8, 129.5, 190.2, 125.5 |
  | `d029003` | median, seconds | 95.6 | 125.5 |
  | `d029003` | fastest, seconds | 66.7 | 85.8 |

  At `2b48b29`, B's runs are its first, third, fourth, fifth and a sixth: the action log of its second run was
  rotated away before it was read.
- **What the build times show (inferred).** The farm's queue varies more than the two compiles differ: B's median is
  above A's at `2b48b29` and below it at `d029003`. So these runs do not rank the two by median. The fastest run of
  each, the one least delayed, puts A's compile above B's both times: by about 11 seconds (14%) at `2b48b29` and about
  19 seconds (29%) at `d029003`.
- **The libraries (measured).** Walking the `deps` attribute down from each program
  (`./buck2 uquery <target> --output-attribute deps`, repeated for each target found) reaches 37 targets from B and
  41 from A: the same 37, plus `aws_lambda_http`, `http_client`, `json` and `net`. The two programs' `deps` are the
  same at both commits.
- **The libraries' `mojo precompile` time (not measured).** `-c komira.bench_salt=<value>` makes each library's
  precompile new, but a program compiles only against its libraries' gated packages, and a gated package waits for its
  library's tests. So a salted build of either program also builds and runs every test of every library in its
  closure. Ten such builds, five per program, each stopped after 50 minutes, and none finished. The precompile actions
  that did finish took from 7:53 to 28:48 for the same library (`src/arrow`), so in those builds the queue, not the
  compiler, set the time. The summed precompile time against the program's `mojo build` waits for a way to time a
  precompile without its library's tests.
- **What A's libraries cost (inferred).** A's closure is B's plus four libraries, so A adds at most those four
  libraries' precompiles. A library's precompile is cached and shared by every program that uses the same version,
  so it is not paid again on each program build.

The measurement does not change the decision by itself. It records what A costs, so the choice can be checked later.

## 8. The parts, per repository, and the order of work

Each step is one pull request. Each names the tests that fail before its change and pass after. A test marked
"holds" passes before and after: it guards a behaviour the step must not change.

### 1. komira: measure A against B (section 7)

- A fixture program under komira's tests, built both ways; the numbers go into section 7 of this document.
- Tests: none. This is a measurement, not a test, and no test asserts a time or a size.

### 2. mopm: prove where a define takes effect

- A fixture under `tests/e2e` (real Mojo). A library, precompiled to `.mojoc` with no define, has:
  - a function body that reads a define with `get_defined_string`;
  - a module-level `comptime` that reads it;
  - a generic function with `comptime assert is_defined[...]()`, a `comptime if` on the string with two values, and a
    `comptime assert False` in the last arm, as `serve` has.
- A program that uses it is built with `-D X=a`, with `-D X=b`, and with no define.
- Tests that fail first (the fixture is new): the function-body read prints `a`, then `b`; the module-level read
  prints the precompile's answer; with no define, the build fails with the assert's message; the library's own
  precompile with no define succeeds. If a read does not see the program's value, section 2's fallback applies.
- Where it runs: tests against the real Mojo run in mopm's beta stage (`mojo-e2e`, `.github/workflows/ci.yml:6`),
  after the merge, not in the pull-request check. The pull-request check carries step 4's argv tests.

### 3. mopm: `[build]` in the manifest

- `src/core/manifest.zig`: the `build` table, its two keys, the checks of section 1. `docs/configuration.md` gains the
  table and its rows. `mopm new --bin` is unchanged.
- Also `entry = true` on `[targets] lib`, and the check that refuses a library source naming `MOPM_RUNS_ON` or
  `MOPM_HOST` (section 1, "A library stays runtime-neutral").
- Tests that fail first: `tests/manifest/valid/build_*.toml` (today refused: `unknown key 'build' in mopm.toml`); one
  `tests/manifest/invalid/build_*.toml` with its `.err` per row of the refusal table; a library that reads
  `MOPM_RUNS_ON` is refused with the file and line; the same library with `entry = true` is accepted; an entry
  library with a module-level read is refused.
- Holds: every existing manifest fixture parses as before.

### 4. mopm: the flags, the defines, `mopm build|run|test`

- `src/cli/main.zig` and `src/cli/test_cmd.zig`: `--runs-on`, `--host`. The one resolver in `src/core` (section 3).
  The defines on each program's and test's `mojo build`, never on `mojo precompile`.
- `spec/build-settings.md`: the table of inputs, defines and messages.
- Tests that fail first: `build_cmd.zig` `steps` with the defines in the program argv, at the place section 2 fixes,
  and none in the library argv; the option tests in `main.zig` for each flag; a test that reads every row of
  `spec/build-settings.md`, the precedence rows among them (a manifest with `machine`/`owned` and `--runs-on
  aws-lambda` gives `-D MOPM_RUNS_ON=aws-lambda` and no `MOPM_HOST`).
- Holds: the argv of a package without `[build]`, byte for byte.

### 5. mopm: the unit graph and `mopm unit build|test`

- `src/core/unit_graph.zig`: `runs_on` and `host` in a `bin` or `test` unit's profile; the new format number when any
  unit has them. `src/core/unit_run.zig`, `src/cli/unit_cmd.zig`: the defines, and the `--runs-on`, `--host` flags,
  through the same resolver.
- Tests that fail first: a graph golden with the fields and the new format; a key test (two settings, two keys; the
  `lib` key unchanged); the `unit_run` argv test, with the flag over the profile; the compatibility tests below.
- Holds: every existing graph golden without `[build]` stays format 6, byte for byte.

### 6. buildrules: read the new format

- Its graph reader accepts the new number. It passes nothing new for the manifest's setting: `mopm unit build` writes
  the defines. Its per-build override passes `--runs-on` and `--host` to `mopm unit build`, and its outputs are named by
  action, not by unit `key` (section 4).
- Tests that fail first: its reader test with a graph of the new format; two overrides of one unit give two outputs.

### 7. komira: the Buck2 rules

- `tools/build/mojo`: the `runs_on` and `host` attributes on `mojo_binary` (and its `[shared]`), `mojo_shared_lib`
  and `mojo_test`; `-c mopm.runs_on` and `-c mopm.host`; the check, the defines; `entry` on `mojo_library` and the
  source check; the copy of `spec/build-settings.md`.
- Tests that fail first: an analysis test per row of the table; the `[shared]` and `mojo_shared_lib` commands carry
  the defines; a `mojo_library` that reads `MOPM_RUNS_ON` without `entry = True` fails analysis with the message;
  negative fixtures for the refused rows, outside the pull-request query.
- Holds: no `mojo precompile` command carries a define.
- Holds: the action keys of every target that sets neither attribute.

### 8. komira: `AwsServerlessEntry` and a Lambda Runtime API client

- In `http_server`, on `AwsLambdaRuntime` and the pump of `aws_lambda_http`. The client takes the Runtime API address
  as a value; it reads no environment.
- Tests that fail first: the entry against a fake Runtime API on loopback, port 0: one event in, one response out; a
  failed poll ends the loop with an error.

### 9. komira: `app_entry` and the start check

- The `app_entry` package: `serve`, `run`, `trait Program`, the start check through a replaceable environment source.
- Tests that fail first: a program that calls `serve` with no setting does not compile, with the message; for each
  value, a fixture prints the runtime model and entry it built; each row of the start-check table, with a fake
  environment.

### 10. komira: the parity test

- The fixture of section 4 built by `mopm build` and by `mojo_binary` for each value.
- Tests that fail first (the fixture is new): the two builds of each value print the same two lines.

### 11. komira: `host = "shared"` on the work-stealing runtime

- When that runtime lands, `app_entry` builds `shared` on it instead of `BlockingRuntime`. The setting and mopm do not
  change.
- Tests that fail first: the `shared` fixture prints `MODEL_WORK_STEALING`.

### 12. A deploy tool

- Outside these repositories: any tool that deploys a program passes `--runs-on` and `--host` (or `-c mopm.runs_on`
  and `-c mopm.host`) from its target, and names each artifact by program, platform and setting. mopm and komira need
  no change for it.

Steps 3, 4 and 5 can land before komira uses the setting. A package without `[build]` sees no change at any step.

## Compatibility

- A `mopm.toml` without `[build]`: nothing changes. Same commands, same graph (format 6, byte for byte), same keys.
- A `mopm.toml` with `[build]` is refused by an older mopm (`unknown key 'build' in mopm.toml`). Only programs write it,
  and a program is not a dependency of anything, so no published package carries it.
- A graph with the new fields has a new format number. An older mopm or buildrules refuses it by number, and does not
  build a program without its setting.
- Published packages and the lock: no change (section 4).
- Both refusals by an older reader are intended. An older reader that ignored the setting would build a program for
  no place: one that does not compile, or one that starts in the wrong place. This is why formats 3, 4 and 5 were
  added the same way.

Tests across versions (step 3 and step 5):

- Previous release on new data: `tests/compat/prev_v0_0_108.zig` gains a case in which the previous mopm refuses a
  `mopm.toml` with `[build]` (`unknown key 'build' in mopm.toml`), and `tests/compat/v0.0.108/core/unit_graph.zig`
  gains one in which it refuses a graph of the new format by its number.
- New release on old data: this mopm reads every existing graph golden (format 6) and every `mopm.toml` without
  `[build]`, with the same result as the previous release.

## Open questions

1. Should one package with several programs give each its own place (`runs-on` in a `bins` entry)?
2. What value does a program get that runs as a Cloud Run job, or a Lambda function for non-HTTP events?
3. Should `host = "shared"` be refused until the work-stealing runtime lands, instead of building on `BlockingRuntime`?
4. Should `mopm build` write each setting to its own directory (`target/build/<runs-on>/<name>`), as Cargo does per profile?
5. Should a published program's intended place be in its package metadata, for `mopm run` to default to?
6. Which other places come next (another cloud's container service, a Kubernetes pod), and which runtime does each get?
7. Should a Mac build a Lambda or Cloud Run program for Linux (a cross-compile), instead of refusing it?
8. Should komira's clients that build a private runtime per call become generic over `[RT: Runtime]`, or take a runtime handle?
