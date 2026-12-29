# Contributing

- Tooling is written in Zig 0.12.0. Run `zig build test` from the repository
  root before opening a pull request; CI runs it on Linux x86_64 on
  every pull request and every merge group of the merge queue (the unit tier only: the end-to-end, packer-conformance and `install.sh`
  checks and the release run after the merge; on the farm, a pull request also builds the real-Mojo end-to-end targets its change
  reaches, "Building with Buck2" below). The other platforms, Linux aarch64 and macOS (arm64), run after the merge
  (push to `main`, as the beta stage of the release), nightly and on manual dispatch; a pull request never runs them
  and no label asks for them, so a change that touches platform-specific code is checked on those platforms once it is on `main`.
  On macOS that is also the build farm's Mac workers: `farm-macos.yml` (a push to `main`, and the release's `beta-macos` stage)
  runs the unit tests and the CLI there as Buck2 actions (`./buck2 build` of the `macos-farm` targets, `platforms/macos.bzl`).
  With the repository variable `MACOS_ON_FARM` set to `true` it is the only place they run on macOS: `ci.yml`'s `test` and
  `registry-build` then drop their `macos-15` leg (RELEASING.md, `beta-macos`).
- The rules every change is written and reviewed against are in
  [AGENTS.md](AGENTS.md), each with an id: among them, a bug fix comes with a
  test that failed before the fix (T5), a behaviour change updates the golden
  files (T19), and docs say only what the code does (P10).
- Open an issue before a large change.
- By contributing you agree your work is licensed under Apache-2.0.

## Building with Buck2, and with `zig build`

Two builds describe the same program, and both stay.

- **`zig build`** is the quick path on your machine: `zig build test` runs the
  unit tests, `zig build` makes `zig-out/bin/mopm`, and
  `./buck2 build //:golden` runs the golden files. `ci.yml`
  runs `zig build test` and `zig build`.
- **Buck2** (`./buck2`, a pinned release; the build rules come from the
  `komira` repository, fetched at the commit `.buckconfig` names) is what the
  build farm runs: `./buck2 build //...`. The build has no shell and no Python:
  every test is a Zig test. The unit tests are welded into the executables
  (`//:mopm` is not built unless `//:core_test` and `//:cli_test` passed).
  The Zig drivers in `tests/drivers` run the built programs: `//:golden` (the
  golden files; it replaced `tests/run_golden.sh`), `//:registry_login` and
  `//:registry_publish` (the former `tests/registry_e2e/*.py`), `//:group_publish` (`mopm publish --staged` and `mopm group yank` against the fake registry), `//:stage` (`mopm stage` against the fake registry, and `publish --staged` on its output), `//:install_e2e`
  (`mopm sync`, then `mopm build` and `run` with the real Mojo; the former `tests/install_e2e/run.py`), `//:sync_e2e` (`mopm sync`
  installing the environment itself with no pixi on `PATH`: pinned bytes only, a current environment downloads nothing, a mirror
  closure, a failed install leaves the old environment; on every pull request), `//:sync_state_e2e`, `//:sync_refuse_e2e`
  and `//:sync_cache_e2e` (`mopm sync` against a moved, damaged, interrupted or concurrently synced project; each refusal and
  what it leaves; the cache layout, system libraries and conflicting paths; on every pull request), `//:gen_errors_current` (the committed
  `registry/fake/errors.zig` is what `./buck2 run //:gen_errors -- spec/api/openapi.yaml registry/fake/errors.zig`
  makes of the spec; the former `gen_errors.py`), `//:api_gen_test` (`spec/api/openapi-v2.yaml`,
  `service/api/src/gen/registry-v2.ts` and `src/core/registry_v2.zig` are what `zig build gen-api` makes of
  `spec/api/mopm/registry/v2/*.proto`; `zig build test` and `lint.yml` run it too), and the
  contract checks: `//:contract` (the OpenAPI
  document, the JSON Schemas, the API cases and the examples),
  `//:contract_replay` (the fake registry against the API
  cases), `//:lock_golden` (the lock goldens; it replaced `tests/resolve/check_golden.py`) and
  `//:resolve_e2e` (it replaced `tests/resolve_e2e/run.py`). The JSON Schema and YAML
  readers they use are in `tests/drivers` and implement only what the specs
  use; they refuse anything else with a message (see the headers of
  `jsonschema.zig` and `yaml.zig`). The Python scripts of the remaining checks
  stay for `ci.yml` until `farm.yml` has matched it, and are deleted
  then.
  The Mojo end-to-end suites run on the farm with no pixi, shell or Python:
  `//:autolink` (`tests/drivers/test_autolink_test.zig`), `//:discovery`,
  `//:supervisor` and `//:flaky` (drivers `tests/drivers/test_*_test.zig`; the
  shell and Python scripts they replaced are deleted). They use the Mojo 1.0.0 compiler komira
  pins (`komira//tools/build/toolchains:mojo_compiler`, handed over as a
  directory), komira's zig as the C compiler (`zig cc`, through
  `tests/drivers/zigcc.zig`: `mojo build` links through `cc` on `PATH`), and
  the built `mopm`; `//:mojo_probe` shows the toolchain works from this cell.
  `//:group_e2e` is the check that the `group-e2e` job of `e2e.yml` runs against a deployed stage (`mojo precompile`, `mopm stage`, an
  `--overlay` install and the README's program, `mopm publish --staged`, a rejected member, yank), here against a loopback registry:
  with a stand-in compiler (`tests/drivers/fake_toolchain.zig`) and a stand-in toolchain closure for `mopm sync --toolchain`
  (`tests/drivers/conda_pkg.zig`) it is a unit test; `//:group_e2e_mojo` is the same file
  with the real Mojo 1.0.0 (beta tier: on a pull request only when the change reaches it, below).
  `//:signin_e2e` is the check that the smoke-linux job of `e2e.yml` runs after every deploy against the website's sign-in and
  sandbox routes (`tests/drivers/signin_e2e.zig`, `mopm-signin-e2e`), here against a loopback site host and API host that answer
  correctly and then wrong in each way the check names.
  The `readme-e2e` job of `e2e.yml` runs `site/tools/readme-e2e.ts` after every deploy: the package page's shell and the
  view the site's own code builds from the API's readme, failing when the readme shows `mojo-hidden`
  (`site/README.md`, "Smoke test"); `site/test/readme-e2e.test.ts` runs it against a fake site (`//site:test`).
  `//:shared_native` (`tests/drivers/shared_native_test.zig`, on every pull request; `//:shared_native_macos` is the same file on a Mac) packs a package
  that ships its own shared library (`[native.<id>] kind = "shared"`), serves it from the fake registry, syncs it, and runs a real program,
  with an empty environment, that opens the library by its bare name: the run path of the installed program is all that finds it
  (the library and the program are built from `tests/shared_native` by `tests/shared_native/defs.bzl`).
  `//:native_static` (farm only, with `tests/drivers/mojo_compile_shim.zig` as the toolchain's `mojo_compile`) takes a
  static archive in an empty-module package from `mopm pack` and `mopm lock` to a test linked by `mopm unit test`.
  `//:native_workspace` is the walk of a user whose workspace member ships its own C library (`[native.<id>]` with `srcs`, fixture
  `tests/e2e/natws`) and whose other package links it: `mopm lock` and `mopm plan --unit-graph`, the native built from its C sources,
  `mopm unit build` of the libraries and the program, `mopm pack`, and an `--overlay` install of the packed set in a fresh project where
  the program is built and run again. With a stand-in compiler and toolchain closure it is a unit test (the graph, the C build, the link line, the
  archive in the install, the lock); `//:native_workspace_mojo` is the same file with the real Mojo 1.0.0 and checks the values the
  program prints (beta tier).
  `//:build_targets` is `mopm build` of a package (fixture `tests/e2e/pathdep`): with no program it makes the library as a `.mojoc`
  and each program of `[targets]`, and a program (by file or by target) can import the package's path dependencies, including a path
  dependency of a path dependency. With a stand-in compiler that logs its command lines it checks what mopm asked the compiler for
  (a pull request); `//:build_targets_mojo` is the same file with the real Mojo 1.0.0 and checks the program's output (beta tier).
  The beta targets (every target that depends on the Mojo compiler, `rdeps(//..., toolchains//:mojo_compiler_1.3.0)`) run on a
  pull request when the change reaches them: `farm.yml` builds the list `//:pr-tier` (`tools/pr_tier.zig`) writes, the unit
  targets and each beta target whose buck2 target hash (recursive, with file contents) differs from the one at `HEAD^1`, or every
  beta target when a file the build files load, the buckconfig or the buck2 version changed. A change that reaches none builds
  the unit targets alone; a push to main builds `//...`. `tests/drivers/farm_tier_lint.zig` holds `farm.yml` to that list.
  `//:define_reach_mojo` (beta tier only) shows where a `-D` given to a program's `mojo build` takes effect in a library
  precompiled to a `.mojoc` with no define (fixture `tests/e2e/define_reach`, real Mojo 1.0.0): a read in a function body and
  a module-level `comptime` read both see the program's value, and a generic function's `comptime assert`s fail the
  program's build, not the library's precompile.
  The same drivers run natively on the GitHub runners (Linux x86_64, Linux
  aarch64, macOS arm64) from `ci.yml`: `zig build test-autolink`, `test-discovery`, `test-supervisor`, `test-flaky`,
  `test-native-workspace`, `test-build-targets` and `test-define-reach` (`test-e2e` runs them all) with
  `-Dmojo-env=tests/mojo_env/.mopm/env`, the environment `mopm sync --locked` makes in `tests/mojo_env` (mojo 1.0.0, no
  pixi), and the system C compiler.
  The pinned compiler closure has no lldb, so `mojo repl` cannot run there and
  the REPL checks print `SKIP` (they run if the toolchain gains
  `bin/mojo-lldb`), so the REPL is not exercised in CI until then.
  The repository's own lints are Zig tests too: `//:hygiene`
  (`tests/drivers/hygiene.zig`, over every file of the repository),
  `//:workflows` (`tests/drivers/workflow_lint.zig`, over the workflows) and
  `//:lint_selftest` (both lints over `tests/lint/fixtures`, against the table in
  `tests/drivers/lint_selftest_test.zig`). Those readers are lenient about YAML, so `//:actionlint` also runs the pinned actionlint (1.7.12, as buildrules pins it) over every workflow, a strict parse (`lint.yml` installs the same release with `tools/install_actionlint.zig`). `farm.yml` runs them with `//...` (and fails a push to
  `main` when the farm is not configured); `lint.yml` runs the same Zig tests (with the release, autopin and `//:agents` checks) with `zig test` on a
  GitHub-hosted runner for every pull request, forks included, and every push to `main`, with no
  secret and a read-only token (without `BUILDRULES_TEST_WORK` they read the files `git ls-files`
  lists). The
  farm has no bash, so the syntax check of `run:` scripts is not `bash -n`: `tests/drivers/shell_syntax.zig` stands in for
  it (unterminated quotes and expansions, unbalanced `if`/`fi`, `do`/`done`,
  `case`/`esac`, braces and parentheses; not the rest of bash's grammar).
  Without a farm configured (`.buckconfig.local`, gitignored) the actions run on
  your machine.

### The service packages (TypeScript) on the farm

`service/api` and `service/infra/{stacks,dns,access}` have Buck2 targets that run the
commands `service-ci.yml` runs, on the farm, from pinned npm packages instead of
`npm ci` (`service-ci.yml` stays as it is until these match it):

| target | the command it replaces |
|---|---|
| `//service/api:typecheck`, `:test`, `:dist`, `:dist_has_handler` | `tsc --noEmit`, `jest --ci` (2 workers), `npm run build` (esbuild: one self-contained file per handler) and `test -f dist/http/lambda.js` |
| `//service/infra/{stacks,dns,access}:typecheck`, `:test` | `tsc --noEmit` and `jest --ci` |
| `//service/infra/stacks:synth_{beta,gamma,prod}` | `cdk synth` of each stage with a dummy account and zone id; the API bundle is `//service/api:dist` and the site build `//site:dist` (the stack refuses to synthesize without it); the synths, `:typecheck` and `:test` also take `site/src/routes.ts` (the edge router's grammar) and `site/test/fixtures/routes.json` (its vectors) |
| `//service/infra/dns:synth_{beta,gamma,prod,delegation}` | the four `cdk synth` runs with dummy values |
| `//site:typecheck`, `:test`, `:dist`, `:dist_has_pages` | the site job's `npm run typecheck` (both runs), `npm test`, `npm run build` and its `test -f dist/<page>` checks (`site/README.md`) |
| `//tutorial/template:typecheck`, `:test` | `npm run typecheck` and `npm test` of the tutorial's E2B template definition (`tutorial/template/README.md`; it has no `service-ci.yml` job, and its held build command is never a target) |

The API, the site and the tutorial template use buildrules' `npm_package(path = ".")` (`buildrules.lock.bzl` is generated by `buildrules npm sync service/api site tutorial/template` after `npm install`; `buildrules npm check` and the `:check` target fail on a lock changed without it). The infra packages use buildrules' `npm_modules` rule, which lays out each package's `node_modules` from its
`package-lock.json` and one pinned tarball per package (`service/infra/*/pins.lock.bzl`: URL, sha256 and
size, checked against the lockfile's sha512 integrity); no install script runs, there is no network and no
shell or Python. Node.js is pinned in `tools/node/pins.toml`. The tests that read files outside their
package get them as `data` (the specification and contract cases for the API, the access policy template,
the stages' configuration and the API's golden grants for the stacks). The held commands (`bootstrap`, `oauth-secret` and `dns-cli`, TypeScript under `bin/` and `lib/`) are tested by
jest against a fake host, so `:test` covers them.

After `npm install` or `npm update` changes a `package-lock.json`, regenerate its pins (kpin is
buildrules' tool, `./buck2 run buildrules//rules/kpin`), then commit the lock with the lockfile:

```sh
./buck2 run buildrules//rules/kpin -- update --pins service/pins.toml \
    --lock service/infra/stacks/pins.lock.bzl --npm service/infra/stacks/package-lock.json
./buck2 run buildrules//rules/kpin -- check --pins service/pins.toml \
    --lock service/infra/stacks/pins.lock.bzl --npm service/infra/stacks/package-lock.json
```

`update` fetches what the lock lacks; `check` is offline and fails (exit 3 for a changed hash) when the lock
is not what the lockfile says. The build fails, naming the package, when a lockfile package has no
tarball in `pins.lock.bzl`.

`.github/workflows/kpin-update.yml` runs the same two commands every Monday (and on demand) for every lock here
(`tools/node` and the three infra packages under `service/infra`), on a GitHub-hosted runner with no farm, and, when a file changed,
pushes a new branch `kpin/weekly-<run id>` (a plain push, never a force-push) and opens a pull request from it, then
closes the older open `kpin/weekly-*` pull requests (a comment links the new one) and deletes their branches. It uses the default `GITHUB_TOKEN` only. Exit 3
(a changed hash for a version already pinned) fails the job and opens nothing. Two limits: the repository
setting "Allow GitHub Actions to create and approve pull requests" must be on, and a pull request opened with
`GITHUB_TOKEN` starts no other workflow, so push an empty commit to its branch (or close and reopen the pull
request) to run its checks. A new `pins.lock.bzl` needs a line in the workflow's `KPIN_SETS`; `//:hygiene` fails the pull request that adds one without it (the job itself fails until
it has one). kpin's fetcher speaks TLS 1.3 only (buildrules' `rules/kpin/README.md`): `registry.npmjs.org`
answers TLS 1.2 only, so `update` cannot fetch a new npm tarball from a runner or from here today, and the job
fails on a lock that lacks one.

A Dependabot bump of a `package-lock.json` leaves its pin table stale. `autopin-compute.yml` and `autopin-commit.yml` regenerate
the tables of Dependabot's own pull requests with the released `buildrules autopin` and commit them to the pull request's branch
(the design, the trust each workflow holds and what an owner sets up first: `RELEASING.md`, "The Dependabot pin update"; nothing of it runs
before the GitHub App is installed). `pin-verify.yml` is the required check on every pull request that every table it covers (`site/` and `service/api/`) is what its lockfile
calls for, so a hand-made `package-lock.json` change needs the same regenerated table: `./buck2 run buildrules//rules/kpin` for the
infra packages, which the bot does not touch (their lockfiles bundle packages, aws-cdk-lib with transitive bundles, that the tool refuses; `RELEASING.md` says which), `buildrules npm sync <dir>` for `site/` and `service/api/`. A bot-pinned pull request is not a reviewed
dependency: read the lockfile diff. A Dependabot branch gets no farm build (`farm.yml` skips it), and a pull request that touches
`.github/` is never pinned by the bot and is checked by its own copy of `pin-verify.yml`, so read the workflow change. A new package with a
`package-lock.json` needs a `--set` line in `autopin-compute.yml` (and the same in the other three invocations) and a `dependabot.yml` entry, or a place in `autopin_manual` of
`tests/drivers/hygiene.zig` with the reason; `//:hygiene` fails the pull request that adds one without. Changes to the autopin workflows are held by `tests/drivers/autopin_lint.zig`
(`zig test tests/drivers/autopin_lint_test.zig`, also `//:autopin_workflows`): add a faulty variant with any rule you add.

`.github/workflows/advisories.yml` scans every tracked `package-lock.json` and `Cargo.lock` for known
vulnerabilities once a day (and on demand), with a pinned, sha256-verified OSV-Scanner
(`tools/install_osv_scanner.zig`). It only reports: findings go to the job summary and to one issue titled
`Advisories` (opened or updated while there are findings, closed when there are none), and it never runs on a pull
request or a push, so an advisory cannot block a pull request or turn `main` or a release red. The job fails only
when the scan cannot run (the download does not match its sha256, or the scanner exits above 1), on the scheduled run.

A source file you add under `src/core`, `src/cli` or `registry/fake` is picked
up by both (Buck2 takes each directory by glob; it skips dotfiles, so a new
dotfile under `tests/` is named in `BUCK`). Keeping `build.zig` and `BUCK` in
step is rule B18 of [AGENTS.md](AGENTS.md), with what it asks of each;
`//:build_parity` (`zig test tools/build_parity.zig` from the root) checks it.

The unit tests read `tests/...` relative to the working directory, the
repository root under `zig build test` and in the Buck2 action; a runner that
starts them elsewhere sets `MOPM_SOURCE_ROOT` (`src/core/testroot.zig`). The
supervisor tests (`src/core/test_proc.zig`) run `/bin/sh -c` scripts, or, when
`MOPM_TEST_CHILD` names `tests/drivers/proc_child.zig`, the same behaviour from
that program.
