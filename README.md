# mopm

mopm is "cargo for Mojo": a package manager plus build, test and coverage
tooling for [Mojo](https://www.modular.com/mojo) projects, with a package
registry at [mopm.dev](https://mopm.dev).

**Status: early.** `mopm --version`, `mopm link-plan`, `mopm metadata`,
`mopm new`, `mopm init`, `mopm build`, `mopm run`, `mopm repl`, `mopm test`, `mopm login`, `mopm logout`,
`mopm whoami`, `mopm pack`, `mopm publish`, `mopm lock`, `mopm update`, `mopm tree`, `mopm sync`, `mopm add`,
`mopm remove`, `mopm plan`, `mopm unit`, `mopm yank`, `mopm stage` and `mopm org` work today, as do the generated commands of the registry's API (`mopm --help` lists them).
Everything else below is a plan, and the design may change. The documentation is on
[mopm.dev/docs](https://mopm.dev/docs/): [why mopm and how it is built](docs/why-and-design.md) and
[getting started](docs/getting-started.md).

## Install

```sh
curl -fsSL https://mopm.dev/install.sh | sh
```

The installer needs only `curl`, `tar`, `awk` and `sha256sum` (or `shasum`). It downloads the release for
your machine (Linux on x86_64 or arm64, or macOS on arm64; there is no Intel Mac release) from
[GitHub releases](https://github.com/komira-ai/mopm/releases), checks its sha256 against the
release's `SHA256SUMS`, and installs `~/.mopm/bin/mopm`. It needs no root and edits no shell startup
file: it prints the `PATH` line to add. `MOPM_VERSION=1.2.3` picks a version and `MOPM_HOME=<dir>`
a different install directory. The script is [`site/static/install.sh`](site/static/install.sh);
read it before you run it.

Or download by hand. Each release lists `mopm-<version>-<target>.tar.gz` for `linux-x86_64`,
`linux-aarch64` and `macos-arm64`, and a `SHA256SUMS` file:

```sh
v=1.2.3 t=linux-x86_64     # your version and target
curl -fsSLO "https://github.com/komira-ai/mopm/releases/download/v$v/mopm-$v-$t.tar.gz"
curl -fsSLO "https://github.com/komira-ai/mopm/releases/download/v$v/SHA256SUMS"
grep " mopm-$v-$t.tar.gz\$" SHA256SUMS | sha256sum -c -     # macOS: shasum -a 256 -c -
tar -xzf "mopm-$v-$t.tar.gz"                              # mopm-$v-$t/mopm
```

Releases carry GitHub build-provenance attestations: `gh attestation verify
mopm-<version>-<target>.tar.gz --repo komira-ai/mopm` checks that a tarball was built by this
repository's release workflow.

Or run mopm in a container. Each release publishes `ghcr.io/komira-ai/mopm:<version>` (and `:latest`, the highest release): mopm
with its default Mojo toolchain installed, for `linux/amd64` and `linux/arm64`, built from the release's verified Linux tarballs
and tested with the network off. It runs as the user `user` in `/home/user`:

```sh
docker run --rm -it -v "$PWD:/home/user/app" -w /home/user/app ghcr.io/komira-ai/mopm:1.2.3 mopm --version
```

The same image is copied to Docker Hub as [`komira/mopm`](https://hub.docker.com/r/komira/mopm), with the same tags and the same
digests, so `docker search mopm` and Docker Desktop find it. Prefer `ghcr.io/komira-ai/mopm`: Docker Hub limits anonymous pulls
per IP address. To pin exactly one image, pull it by digest (`ghcr.io/komira-ai/mopm@sha256:<digest>`); a release's digest is the
same on both registries.

## Goals

1. **Coverage for any Mojo package.** `mopm cov` builds and tests a package and
   reports line (and later branch) coverage, without the package adopting any
   particular build system.
2. **Automatic native linking for downstream consumers.** A Mojo package can
   ship native shared libraries. A package that depends on it should not need
   to know the linker flags: mopm reads the metadata of every installed
   package in the closure and computes the `mojo build` flags, the
   `mojo run -Xlinker` list and the REPL preload list itself, and refuses a
   closure with a missing transitive library or two owners of one library.

## Command tour

```text
mopm new alice/my_pkg      # create a package with a mopm.toml (names are <namespace>/<name>; a bare name takes the namespace `mopm login` stored)
mopm add alice/http_client # add a dependency
mopm build                 # build, linking native libraries for you
mopm run                   # mojo run with the right -Xlinker list
mopm repl                  # mojo repl with natives preloaded
mopm test                  # run tests
mopm publish               # publish to a registry and mopm.dev
mopm cov                   # planned: run tests with coverage
```

Working today:

```text
mopm --version
mopm link-plan tests/fixtures/chain/http_client.mopm.json tests/fixtures/chain/crypto.mopm.json
mopm metadata tests/manifest/valid/full.toml
mopm new alice/my_package --lib  # or --bin; `mopm init` makes one in the current directory
mopm build hello.mojo -o hello   # -Xlinker -L/-l (Linux: --no-as-needed) plus a run path to <env>/lib
mopm run hello.mojo              # one -Xlinker <shared object> per library
mopm repl                        # LD_PRELOAD (macOS DYLD_INSERT_LIBRARIES) for the JIT
mopm test                        # tests/**/test_*.mojo, one process per test (docs/mopm-test.md)
```

Each runs `<env>/bin/mojo` in place of mopm (with `MODULAR_HOME` set to
`<env>/share/max`), so stdin, signals and the exit status are mojo's.
`--print-cmd` prints the command instead.

The environment is `--prefix <dir>`, else `CONDA_PREFIX`, else `MODULAR_HOME`
without its `/share/max`. Every `<env>/lib/mojo/<name>.mopm.json` is read;
a missing transitive library, two owners of one library, a static-only
library under `run` or `repl`, or a library file absent from `<env>/lib` is
refused with a message. With `--print-cmd`, `--os linux|macos` picks the
spelling to print.

## Layout

| path | what |
|---|---|
| `src/cli/` | the `mopm` command line (Zig) |
| `src/core/` | `metadata.zig` (parse `<import name>.mopm.json`, schema 2), `link_planner.zig` (compute link arguments), `toml.zig` (the strict TOML subset), `manifest.zig` (check `mopm.toml`), `scaffold.zig` (`mopm new` and `mopm init`), `env.zig` (find the environment and its packages), `mojo_cmd.zig` (the `mojo` command lines) |
| `spec/` | draft `mopm.toml` spec and the JSON Schema for `<name>.mopm.json` |
| `tests/` | fixtures (metadata sets, and environment trees under `tests/fixtures/env`) and golden files for `link-plan`, `--print-cmd` and running mojo; `tests/manifest/{valid,invalid}` for `mopm.toml`; `tests/new/{lib,bin}` for `mopm new`; `tests/e2e` builds real fixture packages with native libraries and runs `mopm build`, `run` and `repl` against the pinned `mojo` |
| `rules/buck2`, `rules/bazel` | build rules (placeholders) |
| `registry/` | the registry and its index (placeholder) |
| `mojo/mopm_rt` | the Mojo runtime support package (placeholder) |

## Build from source

You need [Zig](https://ziglang.org) 0.12.0 (`tools/install_zig.sh <dir>` installs it, checked against a pinned sha256).

```sh
zig build            # builds zig-out/bin/mopm
zig build test       # unit tests and golden tests; run from the repository root
./buck2 build //:golden  # runs the built CLI against tests/golden (on the build farm)
```

A pull request runs the unit tier (`zig build` and `zig build test` on Linux x86_64 only, and the farm build without the beta targets). After the merge (a push to main, which is also the beta stage of the release) CI also runs Linux aarch64 and macOS arm64 and the Mojo end-to-end drivers (`tests/drivers/test_*_test.zig`) natively, in the
environment `mopm sync --locked` makes in `tests/mojo_env` (the pinned Mojo toolchain, no packages):

```sh
(cd tests/mojo_env && ../../zig-out/bin/mopm sync --locked)
zig build test-e2e -Dmojo-env=tests/mojo_env/.mopm/env   # or one driver: test-<name> (CONTRIBUTING.md lists them)
```

The REPL checks run where the environment has `bin/mojo-lldb`. On a push to main the build farm (`farm.yml`) runs
the same drivers (`//:autolink`, `//:discovery`, `//:supervisor`, `//:flaky`) on Linux x86_64
against komira's pinned Mojo compiler.

## License

Apache-2.0. See [LICENSE](LICENSE).
