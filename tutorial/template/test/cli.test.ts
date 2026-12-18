import { createHash } from 'crypto';
import { existsSync } from 'fs';
import { join } from 'path';
import { Template, TemplateBase } from 'e2b';
import type { BuildOptions, LogEntry } from 'e2b';
import { Deps, imageDigest, INDEX_MEDIA_TYPE, LATEST_RELEASE_URL, latestRelease, main, manifestUrl, realDeps, REGISTRY_TOKEN_URL, USAGE } from '../src/cli';
import { syncCommand } from '../src/definition';
import { fixtureRepo, REPO_ROOT } from './fixture';

const KEY = 'e2b_0123456789abcdef0123456789abcdef';
const PULL_TOKEN = 'anonymous-pull-token';

type Answer = Awaited<ReturnType<Deps['fetch']>>;

/** An answer of the fake fetch: `body` as its bytes. */
function answer(status: number, body: string): Answer {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: async () => JSON.parse(body),
    arrayBuffer: async () => {
      const b = Buffer.from(body, 'utf8');
      return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength) as ArrayBuffer;
    },
  };
}

/** A manifest of the index, for one platform. */
function entry(os: string, architecture: string) {
  return { mediaType: 'application/vnd.oci.image.manifest.v1+json', digest: `sha256:${'1'.repeat(64)}`, size: 1625, platform: { architecture, os } };
}

/** The image index a release pushes under its version tag: linux/amd64 and linux/arm64, exactly as the registry sends it. */
const INDEX = JSON.stringify({ schemaVersion: 2, mediaType: INDEX_MEDIA_TYPE, manifests: [entry('linux', 'amd64'), entry('linux', 'arm64')] });

/** The sha256 digest of `text`'s bytes, as the registry names content. */
function digestOf(text: string): string {
  return `sha256:${createHash('sha256').update(Buffer.from(text, 'utf8')).digest('hex')}`;
}

const DIGEST = digestOf(INDEX);

/** GitHub and the registry as the build sees them: the latest release is v0.3.9, and every release has its image. */
function github(urls: Record<string, Answer> = {}): (url: string) => Answer {
  return (url) => {
    if (url in urls) return urls[url];
    if (url === LATEST_RELEASE_URL) return answer(200, JSON.stringify({ tag_name: 'v0.3.9' }));
    if (url === REGISTRY_TOKEN_URL) return answer(200, JSON.stringify({ token: PULL_TOKEN }));
    return /\/manifests\/\d+\.\d+\.\d+$/.test(url) ? answer(200, INDEX) : answer(404, '');
  };
}

interface Run {
  code: number;
  out: string[];
  err: string[];
  fetched: string[];
  built: { name: string; options: Omit<BuildOptions, 'alias'> }[];
}

/** Runs main against a fixture repository with fakes; the fakes record every call. */
async function run(argv: string[], over: Partial<Deps> & { site?: (url: string) => Answer } = {}, root = fixtureRepo('0.3', ['hello', 'loops']).root): Promise<Run> {
  const r: Run = { code: -1, out: [], err: [], fetched: [], built: [] };
  const site = over.site ?? github();
  const deps: Deps = {
    repoRoot: root,
    env: { E2B_API_KEY: KEY },
    out: (l) => r.out.push(l),
    err: (l) => r.err.push(l),
    fetch: async (url) => {
      r.fetched.push(url);
      return site(url);
    },
    build: async (_t, name, options) => {
      r.built.push({ name, options });
      return { alias: name, name, tags: [], templateId: 'tpl123', buildId: 'b456' };
    },
    ...over,
  };
  r.code = await main(argv, deps);
  return r;
}

/** No line of the run carries the key. */
function expectNoKey(r: Run) {
  for (const line of [...r.out, ...r.err]) expect(line).not.toContain(KEY);
}

/** The printed steps for the two fixture lessons from the image of mopm `version` with index `digest`. */
function stepLines(version: string, digest: string): string[] {
  return [
    'steps:',
    `  FROM ghcr.io/komira-ai/mopm:${version}@${digest}`,
    '  COPY tutorial/lessons/hello/project /home/user/lessons/hello/ (owner user)',
    '  RUN chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/hello (as root)',
    '  WORKDIR /home/user/lessons/hello',
    `  RUN ${syncCommand()} (as user)`,
    '  COPY tutorial/lessons/loops/project /home/user/lessons/loops/ (owner user)',
    '  RUN chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/loops (as root)',
    '  WORKDIR /home/user/lessons/loops',
    `  RUN ${syncCommand()} (as user)`,
    '  WORKDIR /home/user',
    '  USER user',
  ];
}

describe('the dry run (the default)', () => {
  test('prints the plan, makes no network call and builds nothing, even with the key set', async () => {
    const r = await run(['--stage', 'beta', '--name', 'mopm-tutorial-beta']);
    expect(r.code).toBe(0);
    expect(r.fetched).toEqual([]);
    expect(r.built).toEqual([]);
    expect(r.err).toEqual([]);
    expect(r.out).toEqual([
      'dry run: nothing is built and nothing is sent (add --build to build)',
      'stage: beta',
      'name: mopm-tutorial-beta',
      'mopm: 0.3.<latest> (the latest release, looked up when --build runs; it must be a release of 0.3 (VERSION))',
      'image: ghcr.io/komira-ai/mopm:0.3.<latest>@<index digest> (read from the registry when --build runs)',
      'lessons: hello, loops',
      ...stepLines('0.3.<latest>', '<index digest>'),
    ]);
    expectNoKey(r);
  });

  test('with --mopm-version, the plan names that release, still with no network call', async () => {
    const r = await run(['--mopm-version', 'v0.3.9', '--stage', 'prod', '--name', 'mopm_tutorial']);
    expect(r.code).toBe(0);
    expect(r.fetched).toEqual([]);
    expect(r.out).toEqual([
      'dry run: nothing is built and nothing is sent (add --build to build)',
      'stage: prod',
      'name: mopm_tutorial',
      'mopm: 0.3.9 (--mopm-version, a release of 0.3 (VERSION))',
      'image: ghcr.io/komira-ai/mopm:0.3.9@<index digest> (read from the registry when --build runs)',
      'lessons: hello, loops',
      ...stepLines('0.3.9', '<index digest>'),
    ]);
  });

  test('--mopm-version of another base than VERSION is refused', async () => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--mopm-version', '0.2.9']);
    expect(r.code).toBe(1);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual(['build.ts: mopm 0.2.9 is not a release of 0.3, the base in VERSION']);
  });

  test('a broken lesson tree fails before anything is printed', async () => {
    const repo = fixtureRepo('0.3', ['Bad']);
    const r = await run(['--stage', 'beta', '--name', 'n'], {}, repo.root);
    expect(r.code).toBe(1);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual(['build.ts: tutorial/lessons/Bad: a lesson id is lower-case letters and digits in words joined by single hyphens']);
  });
});

describe('the flags', () => {
  test.each([
    [['--stage', 'staging', '--name', 'n'], "unknown stage 'staging'; the stages are beta, gamma, prod"],
    [['--stage', 'Beta', '--name', 'n'], "unknown stage 'Beta'; the stages are beta, gamma, prod"],
    [['--name', 'n'], '--stage is required'],
    [['--stage', 'beta'], '--name is required'],
    [['--stage', 'beta', '--name', 'Has Space'], "'Has Space' is not a template name (lower-case letters, digits, '-' and '_')"],
    [['--stage', 'beta', '--name', '-x'], "'-x' is not a template name (lower-case letters, digits, '-' and '_')"],
    [['--stage', 'beta', '--name', 'n', '--dry-run'], "unknown argument '--dry-run'"],
    [['--stage', 'beta', '--stage', 'prod', '--name', 'n'], '--stage is given twice'],
    [['--stage', 'beta', '--name'], '--name needs a value'],
    [['--stage', '', '--name', 'n'], '--stage needs a value'],
    [[], '--stage is required'],
  ])('%j is refused as a usage error', async (argv, msg) => {
    const r = await run(argv);
    expect(r.code).toBe(2);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual([`build.ts: ${msg}`, USAGE]);
    expect(r.fetched).toEqual([]);
    expect(r.built).toEqual([]);
  });
});

describe('--build', () => {
  test("looks up the latest release and its image's digest, builds with the key and prints the template id; logs are redacted", async () => {
    const names: string[] = [];
    const r = await run(['--stage', 'gamma', '--name', 'mopm-tutorial-gamma', '--build'], {
      build: async (_t, name, options) => {
        names.push(name);
        options.onBuildLogs?.({ level: 'info', message: `using key ${KEY}`, timestamp: new Date(0) } as LogEntry);
        return { alias: name, name, tags: [], templateId: 'tpl123', buildId: 'b456' };
      },
    });
    expect(names).toEqual(['mopm-tutorial-gamma']);
    expect(r.code).toBe(0);
    expect(r.fetched).toEqual([LATEST_RELEASE_URL, REGISTRY_TOKEN_URL, manifestUrl('0.3.9')]);
    expect(r.err).toEqual([]);
    expect(r.out).toEqual([
      'building the template on E2B',
      'stage: gamma',
      'name: mopm-tutorial-gamma',
      'mopm: 0.3.9 (the latest release, which is of 0.3 (VERSION))',
      `image: ghcr.io/komira-ai/mopm:0.3.9@${DIGEST} (the index https://ghcr.io/v2/komira-ai/mopm/manifests/0.3.9 answered)`,
      'lessons: hello, loops',
      ...stepLines('0.3.9', DIGEST),
      'e2b: info using key <redacted>',
      'template id: tpl123',
      'build id: b456',
      "next: set tpl123 as the gamma stage's tutorial template id in its settings",
    ]);
    expectNoKey(r);
  });

  test('passes the key to E2B as apiKey and the template under its name; --mopm-version skips the latest lookup', async () => {
    const r = await run(['--stage', 'beta', '--name', 'mopm-tutorial-beta', '--build', '--mopm-version', '0.3.2']);
    expect(r.code).toBe(0);
    expect(r.fetched).toEqual([REGISTRY_TOKEN_URL, manifestUrl('0.3.2')]);
    expect(r.built).toHaveLength(1);
    expect(r.built[0].name).toBe('mopm-tutorial-beta');
    expect(r.built[0].options.apiKey).toBe(KEY);
    expect(r.out).toContain(`  FROM ghcr.io/komira-ai/mopm:0.3.2@${DIGEST}`);
  });

  test.each([{}, { E2B_API_KEY: '' }])('without the key (env %j) it refuses before any network call', async (env) => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], { env });
    expect(r.code).toBe(1);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual(['build.ts: --build needs the team key in E2B_API_KEY']);
    expect(r.fetched).toEqual([]);
    expect(r.built).toEqual([]);
  });

  test('a latest release of another base than VERSION is refused and nothing is built', async () => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], {
      site: github({ [LATEST_RELEASE_URL]: answer(200, JSON.stringify({ tag_name: 'v0.4.1' })) }),
    });
    expect(r.code).toBe(1);
    expect(r.err).toEqual(['build.ts: mopm 0.4.1 is not a release of 0.3, the base in VERSION']);
    expect(r.built).toEqual([]);
  });

  test('a release with no image in the registry (one from before releases pushed it) is not built', async () => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], { site: github({ [manifestUrl('0.3.9')]: answer(404, '{"errors":[]}') }) });
    expect(r.code).toBe(1);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual([`build.ts: could not read ghcr.io/komira-ai/mopm:0.3.9: ${manifestUrl('0.3.9')} answered 404`]);
    expect(r.built).toEqual([]);
  });

  test('an image that is not an index of both architectures is not built', async () => {
    const amd64Only = JSON.stringify({ schemaVersion: 2, mediaType: INDEX_MEDIA_TYPE, manifests: [entry('linux', 'amd64')] });
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], { site: github({ [manifestUrl('0.3.9')]: answer(200, amd64Only) }) });
    expect(r.code).toBe(1);
    expect(r.out).toEqual([]);
    expect(r.err).toEqual(['build.ts: ghcr.io/komira-ai/mopm:0.3.9 is not an OCI image index of linux/amd64 and linux/arm64']);
    expect(r.built).toEqual([]);
  });

  test('an E2B error that quotes the key is printed with the key redacted, by exact equality', async () => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], {
      build: async () => {
        throw new Error(`401: invalid API key ${KEY} (${KEY})`);
      },
    });
    expect(r.code).toBe(1);
    expect(r.err).toEqual(['build.ts: 401: invalid API key <redacted> (<redacted>)']);
    expect(r.out.some((l) => l.startsWith('template id'))).toBe(false);
    expectNoKey(r);
  });

  test('a thrown value that is not an Error is printed as text', async () => {
    const r = await run(['--stage', 'beta', '--name', 'n', '--build'], {
      build: async () => {
        throw `refused ${KEY}`;
      },
    });
    expect(r.code).toBe(1);
    expect(r.err).toEqual(['build.ts: refused <redacted>']);
  });
});

describe('latestRelease', () => {
  test("the tag of GitHub's latest release, asked for as JSON", async () => {
    const seen: unknown[] = [];
    const tag = await latestRelease(async (url, init) => {
      seen.push([url, init]);
      return answer(200, JSON.stringify({ tag_name: 'v0.0.12' }));
    });
    expect(tag).toBe('v0.0.12');
    expect(seen).toEqual([[LATEST_RELEASE_URL, { headers: { accept: 'application/vnd.github+json' } }]]);
  });

  test('an error status is refused', async () => {
    await expect(latestRelease(async () => answer(404, '{}'))).rejects.toThrow(
      `could not look up the latest mopm release: ${LATEST_RELEASE_URL} answered 404`,
    );
  });

  test.each(['null', '{}', '{"tag_name":7}'])('an answer without a tag (%s) is refused', async (body) => {
    await expect(latestRelease(async () => answer(200, body))).rejects.toThrow(
      `could not look up the latest mopm release: ${LATEST_RELEASE_URL} named no tag`,
    );
  });
});

describe('imageDigest', () => {
  /** Runs imageDigest against a registry whose tag 0.3.9 answers `body`; records each request. */
  async function read(body: string, status = 200) {
    const seen: [string, { headers: Record<string, string> }][] = [];
    const digest = await imageDigest(async (url, init) => {
      seen.push([url, init]);
      return url === REGISTRY_TOKEN_URL ? answer(200, JSON.stringify({ token: PULL_TOKEN })) : answer(status, body);
    }, '0.3.9');
    return { digest, seen };
  }

  test('an anonymous pull token, then the index of the tag, asked for as an OCI index with the token; the digest is the sha256 of its bytes', async () => {
    const { digest, seen } = await read(INDEX);
    expect(digest).toBe(DIGEST);
    expect(digest).toMatch(/^sha256:[0-9a-f]{64}$/);
    expect(seen).toEqual([
      ['https://ghcr.io/token?scope=repository:komira-ai/mopm:pull', { headers: {} }],
      ['https://ghcr.io/v2/komira-ai/mopm/manifests/0.3.9', { headers: { accept: INDEX_MEDIA_TYPE, authorization: `Bearer ${PULL_TOKEN}` } }],
    ]);
  });

  test('the digest is of the bytes as answered, not of the JSON parsed and written again', async () => {
    // The registry names content by its exact bytes: the same index with other spacing is another digest.
    const spaced = JSON.stringify(JSON.parse(INDEX), undefined, 2);
    const { digest } = await read(spaced);
    expect(digest).toBe(digestOf(spaced));
    expect(digest).not.toBe(DIGEST);
  });

  test('an index with more platforms than the two is accepted', async () => {
    const more = JSON.stringify({ schemaVersion: 2, mediaType: INDEX_MEDIA_TYPE, manifests: [entry('linux', 's390x'), entry('linux', 'arm64'), entry('linux', 'amd64')] });
    expect((await read(more)).digest).toBe(digestOf(more));
  });

  const notIndex = 'ghcr.io/komira-ai/mopm:0.3.9 is not an OCI image index of linux/amd64 and linux/arm64';
  test.each([
    ['a single-architecture manifest', JSON.stringify({ schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json', config: {}, layers: [] })],
    ['a Docker manifest list', JSON.stringify({ schemaVersion: 2, mediaType: 'application/vnd.docker.distribution.manifest.list.v2+json', manifests: [entry('linux', 'amd64'), entry('linux', 'arm64')] })],
    ['an index with linux/amd64 only', JSON.stringify({ mediaType: INDEX_MEDIA_TYPE, manifests: [entry('linux', 'amd64')] })],
    ['an index with linux/arm64 only', JSON.stringify({ mediaType: INDEX_MEDIA_TYPE, manifests: [entry('linux', 'arm64')] })],
    ['an index whose amd64 is not linux', JSON.stringify({ mediaType: INDEX_MEDIA_TYPE, manifests: [entry('windows', 'amd64'), entry('linux', 'arm64')] })],
    ['an index whose entries have no platform', JSON.stringify({ mediaType: INDEX_MEDIA_TYPE, manifests: [{}, null] })],
    ['an index whose manifests is not a list', JSON.stringify({ mediaType: INDEX_MEDIA_TYPE, manifests: { amd64: entry('linux', 'amd64') } })],
    ['an index with no mediaType', JSON.stringify({ manifests: [entry('linux', 'amd64'), entry('linux', 'arm64')] })],
    ['null', 'null'],
  ])('%s is refused', async (_why, body) => {
    await expect(read(body)).rejects.toThrow(notIndex);
  });

  test('an answer that is not JSON is refused', async () => {
    await expect(read('<html>')).rejects.toThrow('ghcr.io/komira-ai/mopm:0.3.9: https://ghcr.io/v2/komira-ai/mopm/manifests/0.3.9 did not answer JSON');
  });

  test.each([401, 404, 500])('an index answered with status %d is refused', async (status) => {
    await expect(read(INDEX, status)).rejects.toThrow(
      `could not read ghcr.io/komira-ai/mopm:0.3.9: https://ghcr.io/v2/komira-ai/mopm/manifests/0.3.9 answered ${status}`,
    );
  });

  test('a token service that answers an error status is refused, and the index is not asked for', async () => {
    const seen: string[] = [];
    const lookup = imageDigest(async (url) => {
      seen.push(url);
      return answer(503, '');
    }, '0.3.9');
    await expect(lookup).rejects.toThrow(`could not get a pull token: ${REGISTRY_TOKEN_URL} answered 503`);
    expect(seen).toEqual([REGISTRY_TOKEN_URL]);
  });

  test.each(['null', '{}', '{"token":7}', '{"token":""}'])('a token answer without a token (%s) is refused', async (body) => {
    await expect(imageDigest(async () => answer(200, body), '0.3.9')).rejects.toThrow(
      `could not get a pull token: ${REGISTRY_TOKEN_URL} named no token`,
    );
  });
});

describe('realDeps', () => {
  afterEach(() => jest.restoreAllMocks());

  test("this checkout, the process environment, its streams, global fetch and E2B's Template.build", async () => {
    const d = realDeps();
    expect(d.repoRoot).toBe(REPO_ROOT);
    expect(existsSync(join(d.repoRoot, 'VERSION'))).toBe(true);
    expect(d.env).toBe(process.env);

    const out = jest.spyOn(process.stdout, 'write').mockImplementation(() => true);
    const err = jest.spyOn(process.stderr, 'write').mockImplementation(() => true);
    d.out('o');
    d.err('e');
    expect(out).toHaveBeenCalledWith('o\n');
    expect(err).toHaveBeenCalledWith('e\n');

    const response = new Response('{}');
    const fetch = jest.spyOn(globalThis, 'fetch').mockResolvedValue(response);
    expect(await d.fetch('https://example.invalid/x', { headers: { a: 'b' } })).toBe(response);
    expect(fetch).toHaveBeenCalledWith('https://example.invalid/x', { headers: { a: 'b' } });

    const info = { alias: 'n', name: 'n', tags: [], templateId: 't', buildId: 'b' };
    // Template is a proxy over TemplateBase that binds its static methods on each read: the spy goes on the class.
    const build = jest.spyOn(TemplateBase, 'build').mockResolvedValue(info);
    const t = Template().fromBaseImage();
    expect(await d.build(t, 'n', { apiKey: 'k' })).toBe(info);
    expect(build).toHaveBeenCalledWith(t, 'n', { apiKey: 'k' });
  });
});
