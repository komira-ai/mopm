# Build settings: inputs, defines and messages

The build setting says where a program runs: `runs-on` (`aws-lambda`, `cloud-run` or `machine`) and, on a machine,
`host` (`shared` or `owned`). It comes from `[build]` in `mopm.toml` and from the flags `--runs-on` and `--host`. mopm
turns it into `-D` defines on the compile of each program and each test, never on the `mojo precompile` of a library.
The design is [docs/design/build-settings.md](../docs/design/build-settings.md); this file is the table its rules give.
mopm's unit tests read every row (`src/core/build_setting.zig`), and a build system that writes the same defines can
test itself against the same rows.

## The rules

1. **Order.** The flags, then `[build]` of the package whose programs or tests are built, then nothing.
2. **`--runs-on` replaces the whole manifest setting.** `host` then comes from `--host` alone: a manifest with
   `runs-on = "machine"` and `host = "owned"`, built with `--runs-on aws-lambda`, builds for AWS Lambda.
3. **`--host` alone keeps the manifest's `runs-on`** and replaces only `host`.
4. **The merged setting is checked once**, with the messages below.
5. **Which commands read the manifest.** `mopm build` with no program reads `mopm.toml` in the current directory. `mopm
   test` reads the `mopm.toml` of each package root it is given (a directory), or of the current directory for a test
   file, and none when there is no file; a file it cannot read or refuses is refused with a flag, and counts as no
   setting without one. `mopm build <file.mojo>` and `mopm run` take the setting from the flags only.
6. **macOS.** `mopm build` and `mopm run` refuse `aws-lambda` and `cloud-run` when the command is for macOS (this host,
   or `--os macos` with `--print-cmd`): those places run Linux programs. `mopm test` is not refused, since a test does
   not start a place's entry.

## The defines

| setting | defines |
|---|---|
| none | none: the command lines are the same, byte for byte, as with no setting at all |
| `runs-on = "aws-lambda"` | `-D MOPM_RUNS_ON=aws-lambda` |
| `runs-on = "cloud-run"` | `-D MOPM_RUNS_ON=cloud-run` |
| `runs-on = "machine"`, `host = "shared"` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared` |
| `runs-on = "machine"`, `host = "owned"` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |

Where they go on the command line:

- `mopm build`: the first flags after `mojo build`, for each program (`[targets] bins`, or the program named). The
  library's `mojo precompile` gets none.
- `mopm run`: the first flags after `mojo run`, before `--optimization-level` when `--opt-level` gives one.
- `mopm test`: right after `-D ASSERT=all`, before `--optimization-level`.
- `-I` and the source always come after them.

## The table

Each row is one input and what mopm does with it. `[build]` cells are the values as `mopm.toml` writes them; flag
cells are the flag's value as given; an empty cell is a key or a flag that is absent. The result is `none` (no
define), the defines, or `refused:` and the message mopm prints after `mopm <command>: `. A manifest's own refusal is
printed with its line and column; those of `[build]` are all in [docs/configuration.md](../docs/configuration.md),
and the rows below show one of each kind that the flags can meet.

| command | os | `[build] runs-on` | `[build] host` | `--runs-on` | `--host` | result |
|---|---|---|---|---|---|---|
| build | linux | | | | | none |
| build | linux | `"aws-lambda"` | | | | `-D MOPM_RUNS_ON=aws-lambda` |
| build | linux | `"cloud-run"` | | | | `-D MOPM_RUNS_ON=cloud-run` |
| build | linux | `"machine"` | `"shared"` | | | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared` |
| build | linux | `"machine"` | `"owned"` | | | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| build | linux | `"aws-lambda"` | | `cloud-run` | | `-D MOPM_RUNS_ON=cloud-run` |
| build | linux | `"machine"` | `"owned"` | `aws-lambda` | | `-D MOPM_RUNS_ON=aws-lambda` |
| build | linux | `"machine"` | `"owned"` | `cloud-run` | | `-D MOPM_RUNS_ON=cloud-run` |
| build | linux | `"machine"` | `"owned"` | `machine` | `shared` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared` |
| build | linux | `"machine"` | `"owned"` | `machine` | | refused: `--runs-on machine: runs-on = "machine" needs --host shared or --host owned` |
| build | linux | `"machine"` | `"shared"` | | `owned` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| build | linux | `"cloud-run"` | | | `owned` | refused: `--host owned: host is only for runs-on = "machine"; this build runs on "cloud-run"` |
| build | linux | `"aws-lambda"` | | | `shared` | refused: `--host shared: host is only for runs-on = "machine"; this build runs on "aws-lambda"` |
| build | linux | `"aws-lambda"` | | `machine` | `owned` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| build | linux | | | `aws-lambda` | | `-D MOPM_RUNS_ON=aws-lambda` |
| build | linux | | | `machine` | `owned` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| build | linux | | | `machine` | | refused: `--runs-on machine: runs-on = "machine" needs --host shared or --host owned` |
| build | linux | | | | `owned` | refused: `--host owned: host is only for runs-on = "machine"; this build names no place (pass --runs-on machine)` |
| build | linux | | | `aws-lambda` | `owned` | refused: `--host owned: host is only for runs-on = "machine"; this build runs on "aws-lambda"` |
| build | linux | | | `lambda` | | refused: `--runs-on lambda: "lambda" is not a place mopm knows; use "aws-lambda", "cloud-run" or "machine"` |
| build | linux | | | `machine` | `dedicated` | refused: `--host dedicated: "dedicated" is not a host mopm knows; use "shared" or "owned"` |
| build | linux | `"aws-lambda"` | | `lambda` | | refused: `--runs-on lambda: "lambda" is not a place mopm knows; use "aws-lambda", "cloud-run" or "machine"` |
| build | linux | `"lambda"` | | `aws-lambda` | | refused: `mopm.toml:9:1: [build] runs-on = "lambda" is not a place mopm knows; use "aws-lambda", "cloud-run" or "machine"` |
| build | linux | `"aws-lambda"` | `"owned"` | `machine` | `owned` | refused: `mopm.toml:10:1: [build] host is only for runs-on = "machine"; a Lambda function does not own its host (remove host)` |
| build | linux | `"machine"` | | `machine` | `owned` | refused: `mopm.toml:9:1: [build] runs-on = "machine" needs host = "shared" or host = "owned"` |
| build | macos | `"aws-lambda"` | | | | refused: `mopm.toml: [build] runs-on = "aws-lambda": AWS Lambda runs Linux programs; build this on Linux (linux-64 or linux-aarch64)` |
| build | macos | `"machine"` | `"owned"` | `cloud-run` | | refused: `--runs-on cloud-run: Cloud Run runs Linux programs; build this on Linux (linux-64 or linux-aarch64)` |
| build | macos | `"aws-lambda"` | | `machine` | `shared` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared` |
| build | macos | | | | | none |
| `build <file.mojo>` | linux | | | | | none |
| `build <file.mojo>` | linux | | | `cloud-run` | | `-D MOPM_RUNS_ON=cloud-run` |
| `build <file.mojo>` | linux | | | `machine` | `shared` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared` |
| `build <file.mojo>` | macos | | | `aws-lambda` | | refused: `--runs-on aws-lambda: AWS Lambda runs Linux programs; build this on Linux (linux-64 or linux-aarch64)` |
| run | linux | | | | | none |
| run | linux | | | `aws-lambda` | | `-D MOPM_RUNS_ON=aws-lambda` |
| run | linux | | | | `shared` | refused: `--host shared: host is only for runs-on = "machine"; this build names no place (pass --runs-on machine)` |
| run | macos | | | `cloud-run` | | refused: `--runs-on cloud-run: Cloud Run runs Linux programs; build this on Linux (linux-64 or linux-aarch64)` |
| run | macos | | | `machine` | `owned` | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| test | linux | | | | | none |
| test | linux | `"machine"` | `"owned"` | | | `-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned` |
| test | linux | `"machine"` | `"owned"` | `aws-lambda` | | `-D MOPM_RUNS_ON=aws-lambda` |
| test | linux | `"cloud-run"` | | | `owned` | refused: `--host owned: host is only for runs-on = "machine"; this build runs on "cloud-run"` |
| test | macos | `"aws-lambda"` | | | | `-D MOPM_RUNS_ON=aws-lambda` |
| test | macos | | | `cloud-run` | | `-D MOPM_RUNS_ON=cloud-run` |

An empty flag value (`--runs-on=`, `--host ""`) is a usage error of the command line, before any of this.
