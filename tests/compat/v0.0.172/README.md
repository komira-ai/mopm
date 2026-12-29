# The previous release (v0.0.172), vendored for the generated-sources cross-version test

The core of the release tagged `v0.0.172`, the last release before generated sources, byte for byte, so that `//:compat_generated`
(tests/drivers/compat_generated_test.zig, also run by `zig build test`) can hold what docs/design/generated-sources.md, section 1
"Older and newer readers", says: the previous release's readers meeting a `[generated.<id>]` table and a unit graph of format 8,
and this release reading what the previous one writes. Nothing here is edited: do not change a file in `core/`.

- `core/`: the files of `src/core` at the tag that `manifest` and `unit_graph` reach, transitively (every `@import` and
  `@embedFile`, those inside `test` blocks and in comptime-built names included, since Zig reads every file an `@import` names):
  `manifest`, `lock`, `install_plan`, `unit_graph` and what they import, and under `core/toolchain/` the pins `unit_graph` embeds
  (`mojo-<version>-<subdir>.json` and `zig-for-mojo-<version>.json` for each pinned Mojo version, and `std-modules.txt`).

Only the core is vendored. The command line's own readers (`src/cli`) are not, because they import the core as the module
`mopm_core`, a name the current core holds in the same build; the one refusal of them that the test needs, the format check of
`mopm unit` (`formatProblem` in src/cli/unit_cmd.zig at the tag), is a message over two constants of the vendored `unit_graph`, which
the test builds from them.

`SHA256SUMS`: lines `<sha256>  <repo-relative path>`, one for every file under `core/`, sorted. The test checks every file against
its line before it runs anything, and that no file under `core/` is missing from the list. By hand, from the repository root:
`sha256sum -c tests/compat/v0.0.172/SHA256SUMS`.

## To regenerate

A file `src/core/<f>` of the tag is `core/<f>` here (`git show v0.0.172:src/core/<f>`). To add a file the test needs, copy it from
the tag the same way with everything it imports, and add its line (`sha256sum`) to SHA256SUMS in sorted order. A later release is
vendored in a directory of its own (`tests/compat/v0.0.<n>`), not by editing this one.
