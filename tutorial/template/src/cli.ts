// The held build command of the tutorial's template (README.md): `build.ts` forwards to `main` here.
// It is an operator step, never run in CI: by default a dry run that prints the plan and makes no network call;
// with --build it builds the template on E2B with the team key and prints the new template id.
import { createHash } from 'crypto';
import { join } from 'path';
import { Template } from 'e2b';
import type { BuildInfo, BuildOptions, LogEntry, TemplateBuilder } from 'e2b';
import { describe, IMAGE_NAME, IMAGE_REGISTRY, IMAGE_REPOSITORY, imageRef, templateDefinition } from './definition';
import { listLessons, readBase, releaseOf } from './inputs';

/** The stages, as service/infra/stacks/lib/config.ts names them. */
export const STAGES = ['beta', 'gamma', 'prod'] as const;

/** A template name E2B accepts and a person can read: lower-case letters, digits, `-` and `_`, starting with a letter or digit. */
const NAME = /^[a-z0-9][a-z0-9_-]*$/;

/** Where the newest mopm release is looked up: GitHub's "latest release" (drafts and pre-releases excluded). */
export const LATEST_RELEASE_URL = 'https://api.github.com/repos/komira-ai/mopm/releases/latest';

/** What `main` touches outside itself. Tests pass fakes; `realDeps` passes the real ones. */
export interface Deps {
  repoRoot: string;
  /** The environment, read for E2B_API_KEY only (the provider's own credential variable), and only with --build. */
  env: Record<string, string | undefined>;
  out: (line: string) => void;
  err: (line: string) => void;
  /** Called only with --build: the latest release (when no --mopm-version), then the image's index (`imageDigest`). */
  fetch: (
    url: string,
    init: { headers: Record<string, string> },
  ) => Promise<{ ok: boolean; status: number; json(): Promise<unknown>; arrayBuffer(): Promise<ArrayBuffer> }>;
  /** E2B's `Template.build`, called only with --build. */
  build: (t: TemplateBuilder, name: string, options: Omit<BuildOptions, 'alias'>) => Promise<BuildInfo>;
}

export const USAGE = 'usage: build.ts --stage <beta|gamma|prod> --name <template name> [--mopm-version <X.Y.Z>] [--build]';

interface Args {
  stage: string;
  name: string;
  mopmVersion?: string;
  build: boolean;
}

/** Parses the flags; throws a message for the usage error. */
export function parseArgs(argv: string[]): Args {
  const values: Record<string, string> = {};
  let build = false;
  for (let i = 0; i < argv.length; i++) {
    const flag = argv[i];
    if (flag === '--build') {
      build = true;
      continue;
    }
    if (flag !== '--stage' && flag !== '--name' && flag !== '--mopm-version') throw new Error(`unknown argument '${flag}'`);
    if (flag in values) throw new Error(`${flag} is given twice`);
    const value = argv[++i];
    if (value === undefined || value === '') throw new Error(`${flag} needs a value`);
    values[flag] = value;
  }
  const stage = values['--stage'];
  const name = values['--name'];
  if (stage === undefined) throw new Error('--stage is required');
  if (!(STAGES as readonly string[]).includes(stage)) throw new Error(`unknown stage '${stage}'; the stages are ${STAGES.join(', ')}`);
  if (name === undefined) throw new Error('--name is required');
  if (!NAME.test(name)) throw new Error(`'${name}' is not a template name (lower-case letters, digits, '-' and '_')`);
  return { stage, name, mopmVersion: values['--mopm-version'], build };
}

/** The newest published mopm release, from GitHub's latest-release answer (its `tag_name`). */
export async function latestRelease(fetch: Deps['fetch']): Promise<string> {
  const res = await fetch(LATEST_RELEASE_URL, { headers: { accept: 'application/vnd.github+json' } });
  if (!res.ok) throw new Error(`could not look up the latest mopm release: ${LATEST_RELEASE_URL} answered ${res.status}`);
  const body = (await res.json()) as { tag_name?: unknown } | null;
  const tag = body?.tag_name;
  if (typeof tag !== 'string') throw new Error(`could not look up the latest mopm release: ${LATEST_RELEASE_URL} named no tag`);
  return tag;
}

/** Where the registry hands out an anonymous pull token for the image's repository (the image is public). */
export const REGISTRY_TOKEN_URL = `https://${IMAGE_REGISTRY}/token?scope=repository:${IMAGE_NAME}:pull`;

/** Where the registry answers the manifest a tag names. */
export function manifestUrl(version: string): string {
  return `https://${IMAGE_REGISTRY}/v2/${IMAGE_NAME}/manifests/${version}`;
}

/** The media type of the image index every release pushes under its version tag (tools/image_push.zig). */
export const INDEX_MEDIA_TYPE = 'application/vnd.oci.image.index.v1+json';

/** The platforms the index must hold: the release builds both, and E2B pulls the one of its own architecture. */
export const IMAGE_PLATFORMS = ['linux/amd64', 'linux/arm64'];

interface ImageIndex {
  mediaType?: unknown;
  manifests?: { platform?: { os?: unknown; architecture?: unknown } }[];
}

/**
 * The digest of the image index that `ghcr.io/komira-ai/mopm:<version>` names: an anonymous pull token, then the
 * tag's manifest, asked for as an OCI index. The digest is the sha256 of the bytes the registry answered, computed
 * here, so it is the content address E2B then pulls by. The answer must be an OCI index listing every platform of
 * `IMAGE_PLATFORMS`, or the build stops. It is the digest the release's `image-push` job writes to its summary.
 */
export async function imageDigest(fetch: Deps['fetch'], version: string): Promise<string> {
  const tokenRes = await fetch(REGISTRY_TOKEN_URL, { headers: {} });
  if (!tokenRes.ok) throw new Error(`could not get a pull token: ${REGISTRY_TOKEN_URL} answered ${tokenRes.status}`);
  const token = ((await tokenRes.json()) as { token?: unknown } | null)?.token;
  if (typeof token !== 'string' || token === '') throw new Error(`could not get a pull token: ${REGISTRY_TOKEN_URL} named no token`);
  const image = `${IMAGE_REPOSITORY}:${version}`;
  const url = manifestUrl(version);
  const res = await fetch(url, { headers: { accept: INDEX_MEDIA_TYPE, authorization: `Bearer ${token}` } });
  if (!res.ok) throw new Error(`could not read ${image}: ${url} answered ${res.status}`);
  const bytes = Buffer.from(await res.arrayBuffer());
  let index: ImageIndex | null;
  try {
    index = JSON.parse(bytes.toString('utf8')) as ImageIndex | null;
  } catch {
    throw new Error(`${image}: ${url} did not answer JSON`);
  }
  const manifests = index?.manifests;
  const platforms = Array.isArray(manifests) ? manifests.map((m) => `${m?.platform?.os}/${m?.platform?.architecture}`) : [];
  if (index?.mediaType !== INDEX_MEDIA_TYPE || !IMAGE_PLATFORMS.every((p) => platforms.includes(p))) {
    throw new Error(`${image} is not an OCI image index of ${IMAGE_PLATFORMS.join(' and ')}`);
  }
  return `sha256:${createHash('sha256').update(bytes).digest('hex')}`;
}

/** Replaces every occurrence of the key in `text`, so no line this command prints can carry it. */
function redactor(key: string | undefined): (text: string) => string {
  return (text) => (key ? text.split(key).join('<redacted>') : text);
}

function message(e: unknown): string {
  return e instanceof Error ? e.message : String(e);
}

/** Runs the command; returns the exit code (0 done, 1 failed, 2 usage). */
export async function main(argv: string[], deps: Deps): Promise<number> {
  let args: Args;
  try {
    args = parseArgs(argv);
  } catch (e) {
    deps.err(`build.ts: ${message(e)}`);
    deps.err(USAGE);
    return 2;
  }
  const key = args.build ? deps.env.E2B_API_KEY : undefined;
  const redact = redactor(key);
  try {
    if (args.build && !key) throw new Error('--build needs the team key in E2B_API_KEY');
    const base = readBase(deps.repoRoot);
    const lessons = listLessons(deps.repoRoot);
    let version: string;
    let mopmNote: string;
    if (args.mopmVersion !== undefined) {
      version = releaseOf(base, args.mopmVersion);
      mopmNote = `--mopm-version, a release of ${base} (VERSION)`;
    } else if (args.build) {
      version = releaseOf(base, await latestRelease(deps.fetch));
      mopmNote = `the latest release, which is of ${base} (VERSION)`;
    } else {
      version = `${base}.<latest>`;
      mopmNote = `the latest release, looked up when --build runs; it must be a release of ${base} (VERSION)`;
    }
    const digest = args.build ? await imageDigest(deps.fetch, version) : '<index digest>';
    const digestNote = args.build ? `the index ${manifestUrl(version)} answered` : 'read from the registry when --build runs';
    const image = { version, digest };
    const template = templateDefinition({ repoRoot: deps.repoRoot, lessons, image });
    deps.out(args.build ? 'building the template on E2B' : 'dry run: nothing is built and nothing is sent (add --build to build)');
    deps.out(`stage: ${args.stage}`);
    deps.out(`name: ${args.name}`);
    deps.out(`mopm: ${version} (${mopmNote})`);
    deps.out(`image: ${imageRef(image)} (${digestNote})`);
    deps.out(`lessons: ${lessons.join(', ')}`);
    deps.out('steps:');
    for (const line of await describe(template)) deps.out(`  ${line}`);
    if (!args.build) return 0;
    const info = await deps.build(template, args.name, {
      apiKey: key,
      onBuildLogs: (entry: LogEntry) => deps.out(redact(`e2b: ${entry.level} ${entry.message}`)),
    });
    deps.out(`template id: ${info.templateId}`);
    deps.out(`build id: ${info.buildId}`);
    deps.out(`next: set ${info.templateId} as the ${args.stage} stage's tutorial template id in its settings`);
    return 0;
  } catch (e) {
    deps.err(redact(`build.ts: ${message(e)}`));
    return 1;
  }
}

/** The real dependencies: this checkout, the process's environment and streams, Node's fetch and E2B's build. */
export function realDeps(): Deps {
  return {
    repoRoot: join(__dirname, '..', '..', '..'),
    env: process.env,
    out: (line) => process.stdout.write(`${line}\n`),
    err: (line) => process.stderr.write(`${line}\n`),
    fetch: (url, init) => fetch(url, init),
    build: (t, name, options) => Template.build(t, name, options),
  };
}
