# The tutorial's sandbox template

The interactive tutorial runs each lesson in an [E2B](https://e2b.dev) sandbox with the internet turned off, so the
sandbox has to hold everything a run needs. This package defines that sandbox's E2B template, and has the command an
operator runs to build it. The design is `docs/design/tutorial-sign-in.md`, section 4, "The template".

The template starts from mopm's container image of the release named below, `ghcr.io/komira-ai/mopm:<version>`,
pinned by the digest of its image index (`ghcr.io/komira-ai/mopm:<version>@sha256:<digest>`). The release built that
image from its own verified files and smoke-tested it with no network against every lesson (RELEASING.md, "The
container image"), so the tutorial runs in the environment the release tested. The image already holds:

- mopm at `/usr/local/bin/mopm`, the binary of the release's verified linux tarball;
- the Mojo toolchain of mopm's default version, in `user`'s shared cache `/home/user/.cache/mopm/pkgs`;
- `MODULAR_TELEMETRY_ENABLED=false`, as the image's environment and in `/etc/profile.d/mopm.sh`, which every command
  of the sandbox reads (E2B runs them as `bash -l`). The sandbox has no internet, so the Mojo toolchain's telemetry
  can never be sent, and with it on, every `mopm run` waited about 20 s after the program's output for the export to
  give up;
- the user `user` (uid and gid 1000) with the home `/home/user`, E2B's default sandbox user.

On top of it the template adds:

- every lesson under `tutorial/lessons/<id>/`: its `project/` copied to `/home/user/lessons/<id>/`, that directory
  and `/home/user/lessons` given to `user` (E2B's copy creates them as root), and `mopm sync --locked` run there as
  `user` from the image's cache, so the lesson's pinned Mojo toolchain is already installed. The step prints what
  the sync printed and fails the build if a line says `downloading `: a lesson must need nothing the image does not
  hold. The release's smoke test synced each lesson of the release in the image with no network and saw no
  download, so for a checkout whose lessons are the release's, the build downloads nothing;
- `user` and `/home/user` as the sandbox's user and working directory.

The definition is `src/definition.ts`, written with the `Template()` builder of the `e2b` package (pinned exactly in
`package.json`; E2B, "Template quickstart"). It reads `tutorial/lessons/*/` when it runs, so adding a lesson needs no
edit here. A lesson is refused, not skipped, when its id is not lower-case words joined by hyphens or its `project/`
has no `mopm.toml` or `mopm.lock`. A lesson's `.mopm/` (what `mopm sync` writes on your machine) is never uploaded:
the template syncs its own.

**Which mopm.** The release is of the base in the repository's `VERSION` (`MAJOR.MINOR`; RELEASING.md, "How the
version is computed"): by default the latest release, looked up on GitHub when the build runs, and refused if it is
of another base (for example just after `VERSION` was raised, before the first release of the new base). Pass
`--mopm-version X.Y.Z` to name one; it too must be a release of that base, and one that pushed its image (0.0.169
was the first).

**Which digest.** With `--build`, the command reads the digest from the registry: an anonymous pull token, then the
index the tag `<version>` names, asked for as an OCI image index. The digest is the sha256 of the bytes the registry
answered, computed by the command, and the answer must be an OCI index listing `linux/amd64` and `linux/arm64`, or
nothing is built. It is the digest the release run's `image-push` job writes to its summary
(`` `ghcr.io/komira-ai/mopm:<version>` is `sha256:...` ``): compare the two before you build a stage. The lookup
needs no credential because the package is public, an owner's step done once after the first push (RELEASING.md,
"The container image", "The owner's step, once"); while it is private, the registry refuses the anonymous read and
nothing is built.

## The image on E2B

What E2B's `fromImage` needs from an image, and what it does with this one. From the `e2b` 2.64.0 package, E2B's
documentation (<https://docs.e2b.dev/template/base-image>, <https://docs.e2b.dev/template/user-and-workdir>), and
the source of E2B's template builder at
<https://github.com/e2b-dev/infra/tree/1de8e2060e206d3b2f18974096cca5378601385c> (`packages/orchestrator/pkg/template/build`
and `packages/envd`), read without building anything:

- **The SDK** stores the reference as given (`fromImage(baseImage, credentials?)` does not parse it) and sends it as
  `fromImage`; with no credentials it sends no `fromImageRegistry`. The package is public ("Which digest" above), so
  none are needed.
- **The distribution.** E2B identifies it from `/etc/os-release` and supports Debian and Ubuntu among others; images
  with none (scratch, distroless) are refused. The image is Debian 12 slim. Its provisioning step installs what the
  sandbox needs and the image lacks (systemd, sudo, `chrony`, `socat` and the rest) with `apt-get`,
  so the image needs no init, sudo or E2B agent of its own: E2B adds envd as a layer.
- **The architecture.** E2B pulls the manifest of its own architecture from an index (`remote.WithPlatform` with
  `linux` and the builder's architecture) and refuses an image of another one. E2B does not document which
  architecture it runs; the index holds `linux/amd64` and `linux/arm64`, so either is served, and the command
  refuses an index without both.
- **The user.** E2B creates `user` only when the image has none (`id -u user`, else `useradd -m -s /bin/bash user`),
  so the image's `user` (uid 1000, home `/home/user`) stays as it is and owns the preinstalled toolchain. E2B then
  adds it to `sudo` with no password and gives it `/home/user`. The tutorial page's commands and terminal name no
  user, so they run as the sandbox's default user, which this definition sets last: `user`, the image's own.
- **USER, WORKDIR and ENV.** E2B does not take the image's `USER` and `WORKDIR`: a step runs as root unless it names
  a user, which is why every step here names one and the definition ends with `setWorkdir('/home/user')` and
  `setUser('user')`. It does take the image's `ENV` as the template's environment. The telemetry setting reaches
  each command either way: E2B's SDK runs commands as `/bin/bash -l -c`, which reads `/etc/profile.d/mopm.sh`.

## Building it (operator step, never in CI)

Building needs the stage's E2B team key. Nothing in CI or on the farm runs this command; the tests use fakes.

You need Node.js 22.19 or later (what `e2b` requires; the repository pins 24.21.0 in `tools/node/pins.toml`) and a
checkout of the commit whose lessons the template should hold.

```sh
cd tutorial/template
npm ci --ignore-scripts --no-audit --no-fund

# 1. The dry run (the default): prints the stage, name, mopm release, image, lessons and every step. It makes no
#    network call and needs no key, so the image's digest is shown as a placeholder.
npm run template -- --stage beta --name mopm-tutorial-beta

# 2. The build. The key is read from E2B_API_KEY, E2B's own variable, and only with --build. It is passed to E2B
#    as the API key and printed nowhere: build logs and errors show it as <redacted>.
read -rs E2B_API_KEY && export E2B_API_KEY
npm run template -- --stage beta --name mopm-tutorial-beta --build
unset E2B_API_KEY
```

With `--build` it first reads the latest release (unless `--mopm-version` names one) from GitHub and the image's
digest from the registry ("Which digest" above), and stops if either cannot be read. It prints the image it builds
from (`image: ghcr.io/komira-ai/mopm:<version>@sha256:<digest>`) and the same reference on the `FROM` line of the
steps. The build prints `template id: <id>` and `build id: <id>`. Set the template id as the stage's tutorial
template in the stage's settings; the sandbox route creates sandboxes from it.

**Each stage.** One release's image for all three, beta first, each checked before the next. Name the release, so
a release published between two stages does not change the image:

1. **beta**: `npm run template -- --stage beta --name mopm-tutorial-beta --mopm-version <X.Y.Z> --build`. Check that
   the `image:` line is `ghcr.io/komira-ai/mopm:<X.Y.Z>@<digest>` with the digest of that release's `image-push`
   summary, that no lesson's sync step printed `downloading ` (the build stops if one did), and that a run in the
   beta tutorial works. Then set the template id in `tutorial.e2bTemplateId` of `service/config/beta.json`.
2. **gamma**: the same with `--stage gamma --name mopm-tutorial-gamma`, the same `--mopm-version`; the `image:` line
   must name the same digest as beta's. Then `service/config/gamma.json`.
3. **prod**: the same with `--stage prod --name mopm-tutorial-prod`, the same `--mopm-version` and digest. Then
   `service/config/prod.json`.

A release from before the image existed (before 0.0.169) cannot be built: its tag is not in the registry, and the
command stops naming the answer (404).

Flags:

| flag | meaning |
|---|---|
| `--stage beta\|gamma\|prod` | required; the stage the template is for (any other value is refused) |
| `--name <name>` | required; the E2B template name: lower-case letters, digits, `-` and `_` |
| `--mopm-version X.Y.Z` | optional; the mopm release whose image the template starts from, which must be a release of `VERSION`'s base |
| `--build` | build on E2B; without it the command is a dry run |

Exit codes: 0 done, 1 failed (nothing built, or E2B's error printed), 2 usage.

## The author's guide's code

`guide/` holds the browser code of `docs/tutorial-author-guide.md`: a client of one sandbox from the tutorial
endpoint's grant (`sandbox.ts`), the editor's file calls (`editor.ts`) and a terminal over the sandbox's pseudo-terminal
(`terminal.ts`). It is here because this package pins `e2b`, so `npm run typecheck` checks it against the version the
page will use. It is not part of the template.

## Tests

`//tutorial/template:test` and `:typecheck` (`npm test`, `npm run typecheck`), with the coverage floor
`:coverage_floor` (`coverage_floor.txt`). The tests build the definition from small repositories made under
`build/test-scratch` and from this repository's own `VERSION` and `tutorial/lessons`, and run the command with a fake
`fetch` (GitHub and the registry) and a fake E2B build: no network, no key. One test holds the definition's user,
home and cache to the image's `packaging/image/Dockerfile` and `mopm.sh`. One test runs E2B's own file selection (`test/upload-hashes.ts`,
in a child Node process, because it needs a dynamic import Jest cannot run) to check that a lesson's `.mopm/` is
not uploaded.

`test/guide-*.test.ts` run `guide/` against fakes of the SDK's files and pty modules, and `test/guide-doc.test.ts`
holds each code block of `docs/tutorial-author-guide.md` equal to its file in `guide/`.
