// The tutorial's E2B sandbox template, in E2B's template format: the `Template()` builder of the `e2b` package
// (pinned exactly in package.json). E2B, "Template quickstart" (https://docs.e2b.dev/template/quickstart):
// "E2B templates allow you to define custom sandboxes." and "The template name is the identifier that can be used
// to create a new Sandbox." E2B, "User and workdir" (https://docs.e2b.dev/template/user-and-workdir): "The default
// user in the template is `user` with the `/home/user` (home directory) as the working directory." and "The last set
// user and workdir in the template is then persisted as a default to the sandbox execution."
//
// What it holds (docs/design/tutorial-sign-in.md, section 4, "The template"): mopm, the Mojo toolchain and every
// lesson's synced project, so a run in the sandbox downloads nothing (the sandbox has no internet). It starts from
// mopm's container image of a release (packaging/image/Dockerfile), which already holds mopm, the toolchain of mopm's
// default Mojo, the telemetry-off setting and the user `user`; what E2B does with that image is in README.md, "The
// image on E2B".
import { Template, TemplateBuilder } from 'e2b';

/** The sandbox's default user and its home, as E2B defines them (above), and as the image creates them. */
export const SANDBOX_USER = 'user';
export const SANDBOX_HOME = '/home/user';

/** Where the lessons go in the sandbox (tutorial/README.md): `/home/user/lessons/<id>/`. */
export const LESSONS_DIR = `${SANDBOX_HOME}/lessons`;

/** The registry and the name of mopm's container image, which every release pushes (RELEASING.md, "The container
 * image"), and the two together. */
export const IMAGE_REGISTRY = 'ghcr.io';
export const IMAGE_NAME = 'komira-ai/mopm';
export const IMAGE_REPOSITORY = `${IMAGE_REGISTRY}/${IMAGE_NAME}`;

/**
 * mopm's shared download cache in the sandbox (src/cli/sync_cache.zig: `$HOME/.cache/mopm/pkgs`), where the image
 * preinstalled the toolchain of mopm's default Mojo (packaging/image/Dockerfile). Named explicitly so every lesson
 * syncs from it whatever HOME the build step runs with.
 */
export const MOPM_CACHE = `${SANDBOX_HOME}/.cache/mopm/pkgs`;

/** The mopm release whose image the template starts from. */
export interface MopmImage {
  /** X.Y.Z, already checked against VERSION (inputs.ts `releaseOf`): the image's tag. */
  version: string;
  /** `sha256:<64 hex>`, the digest of the image index the tag names (cli.ts `imageDigest`). */
  digest: string;
}

/** What the template is made of. */
export interface TemplateInputs {
  /** The repository root: every `copy` source is relative to it, and nothing outside it is uploaded. */
  repoRoot: string;
  /** Lesson ids, from `listLessons`. */
  lessons: string[];
  image: MopmImage;
}

/**
 * The image reference the template starts from: the release's tag, pinned by the digest of its image index, so E2B
 * pulls exactly those bytes whatever the tag names later. The index holds linux/amd64 and linux/arm64, and E2B pulls
 * the one of its own architecture. The image is public: no registry credentials.
 */
export function imageRef(image: MopmImage): string {
  return `${IMAGE_REPOSITORY}:${image.version}@${image.digest}`;
}

/** The files and directories under the repository root that are never uploaded (E2B's `.dockerignore` syntax): a
 * lesson's `.mopm/` is what `mopm sync` writes on the operator's machine, and the template syncs its own. */
export const FILE_IGNORE_PATTERNS = ['**/.mopm'];

/** What the sync step prints, on standard error, when the lesson's sync downloaded a file. */
export const SYNC_DOWNLOADED = 'mopm sync downloaded a file: this lesson needs something the image does not hold';

/**
 * The lesson's `mopm sync --locked`, from the image's cache. mopm prints `downloading <file> (<n> bytes)` on standard
 * output for every file it has to fetch (src/cli/sync_cmd.zig). The step prints what the sync printed, whether or not
 * it succeeded, then fails with mopm's own status if the sync failed, and with `SYNC_DOWNLOADED` if a line says it
 * downloaded a file: every file a lesson needs must already be in the image. POSIX shell, and nothing but its
 * builtins besides mopm (the line check is `read` and `case`, not grep), so the check cannot pass for want of a tool.
 */
export function syncCommand(): string {
  return [
    `out="$(mopm sync --locked --cache ${MOPM_CACHE})"`,
    'status=$?',
    `printf '%s\\n' "$out"`,
    'if [ "$status" -ne 0 ]; then exit "$status"; fi',
    `if ! printf '%s\\n' "$out" | while IFS= read -r line; do case "$line" in 'downloading '*) exit 1;; esac; done; then echo '${SYNC_DOWNLOADED}' >&2; exit 1; fi`,
  ].join('; ');
}

/**
 * Gives `/home/user/lessons` and the lesson's directory `dir`, with everything under it, to the sandbox user. E2B's
 * `copy` with `user` owns the copied files by that user but creates the directories on the way (here `lessons` and
 * `lessons/<id>`) as root, so without this `mopm sync` as the sandbox user cannot write the lesson's `.mopm/` (seen
 * on E2B: `mopm sync: AccessDenied`), and neither could the lesson's own runs in the sandbox.
 */
function ownLessonCommand(dir: string): string {
  return `chown ${SANDBOX_USER}:${SANDBOX_USER} ${LESSONS_DIR} && chown -R ${SANDBOX_USER}:${SANDBOX_USER} ${dir}`;
}

/**
 * The template definition. Steps, in order:
 * 1. mopm's image of the release (`imageRef`): mopm at /usr/local/bin/mopm, the toolchain of mopm's default Mojo in
 *    `MOPM_CACHE`, and the toolchain's telemetry off for every command (/etc/profile.d/mopm.sh and the image's ENV).
 * 2. For each lesson: its project/ is copied to /home/user/lessons/<id>/, then `/home/user/lessons` and the
 *    lesson's directory are given to the sandbox user (`ownLessonCommand`), and `mopm sync --locked` runs there as
 *    that user (`syncCommand`), which installs the pinned Mojo toolchain from the image's cache into the lesson's
 *    .mopm/env and fails the build if it had to download anything. It runs in the final place because mopm's
 *    environment records the project's absolute path.
 * 3. The sandbox user and its home become the sandbox's defaults. E2B does not take them from the image's USER and
 *    WORKDIR (README.md, "The image on E2B"), so they are set here.
 */
export function templateDefinition(inputs: TemplateInputs): TemplateBuilder {
  let t = Template({ fileContextPath: inputs.repoRoot, fileIgnorePatterns: FILE_IGNORE_PATTERNS }).fromImage(imageRef(inputs.image));
  for (const id of inputs.lessons) {
    const dir = `${LESSONS_DIR}/${id}`;
    t = t
      .copy(`tutorial/lessons/${id}/project`, `${dir}/`, { user: SANDBOX_USER })
      .runCmd(ownLessonCommand(dir), { user: 'root' })
      .setWorkdir(dir)
      .runCmd(syncCommand(), { user: SANDBOX_USER });
  }
  return t.setWorkdir(SANDBOX_HOME).setUser(SANDBOX_USER);
}

/** One step of the definition, as E2B serialises it (`Template.toJSON`). */
export interface Step {
  type: string;
  args: string[];
}

/** The definition's base image and steps, as E2B serialises them, without reading any file (no hashes). */
export async function steps(t: TemplateBuilder): Promise<{ fromImage: string; steps: Step[] }> {
  const json = JSON.parse(await Template.toJSON(t, false)) as { fromImage: string; steps: Step[] };
  return { fromImage: json.fromImage, steps: json.steps.map((s) => ({ type: s.type, args: s.args })) };
}

/** The steps as lines a person reads in the dry run: E2B's Dockerfile form, with the user of each COPY and RUN. */
export async function describe(t: TemplateBuilder): Promise<string[]> {
  const { fromImage, steps: all } = await steps(t);
  const lines = [`FROM ${fromImage}`];
  for (const s of all) {
    if (s.type === 'COPY') lines.push(`COPY ${s.args[0]} ${s.args[1]} (owner ${s.args[2]})`);
    else if (s.type === 'RUN') lines.push(`RUN ${s.args[0]} (as ${s.args[1]})`);
    else lines.push(`${s.type} ${s.args.join(' ')}`);
  }
  return lines;
}
