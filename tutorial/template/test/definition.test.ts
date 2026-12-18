import { spawnSync } from 'child_process';
import { readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'fs';
import { join } from 'path';
import { Template } from 'e2b';
import {
  describe as describeSteps,
  imageRef,
  MOPM_CACHE,
  SANDBOX_HOME,
  SANDBOX_USER,
  steps,
  SYNC_DOWNLOADED,
  syncCommand,
  templateDefinition,
} from '../src/definition';
import { listLessons, readBase, releaseOf } from '../src/inputs';
import { fixtureRepo, REPO_ROOT, scratchDir } from './fixture';

const DIGEST = `sha256:${'0123456789abcdef'.repeat(4)}`;

/** The sync step's command, written out: what the definition must run in each lesson. */
const SYNC =
  `out="$(mopm sync --locked --cache /home/user/.cache/mopm/pkgs)"; status=$?; printf '%s\\n' "$out"; ` +
  `if [ "$status" -ne 0 ]; then exit "$status"; fi; ` +
  `if ! printf '%s\\n' "$out" | while IFS= read -r line; do case "$line" in 'downloading '*) exit 1;; esac; done; then ` +
  `echo 'mopm sync downloaded a file: this lesson needs something the image does not hold' >&2; exit 1; fi`;

/** The definition of a repository, as the command builds it with the image of a release of its VERSION's base. */
function definitionOf(root: string, patch: number) {
  const version = releaseOf(readBase(root), `${readBase(root)}.${patch}`);
  return templateDefinition({ repoRoot: root, lessons: listLessons(root), image: { version, digest: DIGEST } });
}

/** The lesson ids the definition copies to /home/user/lessons/<id>/. */
async function copiedLessons(root: string): Promise<string[]> {
  const { steps: all } = await steps(definitionOf(root, 1));
  return all.filter((s) => s.type === 'COPY' && s.args[1].startsWith('/home/user/lessons/')).map((s) => s.args[1].split('/')[4]);
}

test('the whole definition, step by step: the release image pinned by digest, then each lesson', async () => {
  const repo = fixtureRepo('0.3', ['hello', 'structs-2']);
  expect(await steps(definitionOf(repo.root, 7))).toEqual({
    fromImage: `ghcr.io/komira-ai/mopm:0.3.7@${DIGEST}`,
    steps: [
      { type: 'COPY', args: ['tutorial/lessons/hello/project', '/home/user/lessons/hello/', 'user', ''] },
      { type: 'RUN', args: ['chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/hello', 'root'] },
      { type: 'WORKDIR', args: ['/home/user/lessons/hello'] },
      { type: 'RUN', args: [SYNC, 'user'] },
      { type: 'COPY', args: ['tutorial/lessons/structs-2/project', '/home/user/lessons/structs-2/', 'user', ''] },
      { type: 'RUN', args: ['chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/structs-2', 'root'] },
      { type: 'WORKDIR', args: ['/home/user/lessons/structs-2'] },
      { type: 'RUN', args: [SYNC, 'user'] },
      { type: 'WORKDIR', args: ['/home/user'] },
      { type: 'USER', args: ['user'] },
    ],
  });
});

test('the image is public and pinned: no registry credentials, and the reference carries the tag and the index digest', async () => {
  const repo = fixtureRepo('0.0', ['hello']);
  const json = JSON.parse(await Template.toJSON(definitionOf(repo.root, 169), false)) as Record<string, unknown>;
  expect(json.fromImage).toBe(`ghcr.io/komira-ai/mopm:0.0.169@${DIGEST}`);
  expect('fromImageRegistry' in json).toBe(false);
  expect('fromTemplate' in json).toBe(false);
  expect(imageRef({ version: '1.2.3', digest: 'sha256:abc' })).toBe('ghcr.io/komira-ai/mopm:1.2.3@sha256:abc');
});

test('nothing is installed over the image: the only root step is the ownership of the lessons', async () => {
  // mopm, the toolchain and the telemetry setting come from the image; a download, install or profile step here
  // would be a second environment beside the one the release tested.
  const repo = fixtureRepo('0.0', ['hello', 'loops']);
  const { steps: all } = await steps(definitionOf(repo.root, 1));
  const root = all.filter((s) => s.type === 'RUN' && s.args[1] === 'root').map((s) => s.args[0]);
  expect(root).toEqual([
    'chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/hello',
    'chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/loops',
  ]);
  expect(all.filter((s) => s.type === 'RUN' && /curl|install|profile\.d|TELEMETRY/.test(s.args[0]))).toEqual([]);
});

test("each lesson's directory is the sandbox user's before mopm sync runs there as that user", async () => {
  // E2B's copy creates the lessons directory and the lesson's directory as root; mopm sync, as the sandbox user,
  // writes the lesson's .mopm/ there, so the root chown has to sit between the copy and the sync, for every lesson.
  const repo = fixtureRepo('0.0', ['hello', 'loops']);
  const { steps: all } = await steps(definitionOf(repo.root, 1));
  const kinds = all.map((s) => `${s.type} ${s.args[0]} ${s.args[1] ?? ''}`.trim());
  for (const id of ['hello', 'loops']) {
    const copy = kinds.indexOf(`COPY tutorial/lessons/${id}/project /home/user/lessons/${id}/`);
    const own = kinds.indexOf(`RUN chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/${id} root`);
    const workdir = kinds.indexOf(`WORKDIR /home/user/lessons/${id}`);
    const sync = kinds.findIndex((k, i) => i > copy && k === `RUN ${SYNC} user`);
    expect(copy).toBeGreaterThanOrEqual(0);
    expect([copy < own, own < workdir, workdir < sync]).toEqual([true, true, true]);
  }
});

test("the sync step: mopm sync --locked from the image's cache, its output printed, a failed sync or any download fails the step", () => {
  expect(syncCommand()).toBe(SYNC);
  expect(MOPM_CACHE).toBe('/home/user/.cache/mopm/pkgs');
  // In order: the sync, its status kept at once, its output printed whatever the status (so a failed sync's
  // `downloading` lines reach the build log), mopm's own status if it failed, then the download check.
  expect(
    syncCommand().startsWith(
      `out="$(mopm sync --locked --cache ${MOPM_CACHE})"; status=$?; printf '%s\\n' "$out"; if [ "$status" -ne 0 ]; then exit "$status"; fi; `,
    ),
  ).toBe(true);
  // The line mopm prints per downloaded file (src/cli/sync_cmd.zig), matched at the start of a line only, with the
  // shell's own read and case: no tool besides sh and mopm.
  expect(syncCommand()).toContain(`case "$line" in 'downloading '*) exit 1;; esac; done; then echo '${SYNC_DOWNLOADED}' >&2; exit 1; fi`);
  expect(syncCommand()).not.toContain('grep');
  expect(syncCommand().endsWith('fi')).toBe(true);
  // The message is one single-quoted shell word: no quote in it can end the word early.
  expect(SYNC_DOWNLOADED).not.toContain("'");
});

/** What the sync step did when run by `sh` with a fake `mopm` first on PATH. */
interface SyncRun {
  status: number | null;
  stdout: string;
  stderr: string;
  /** The arguments the fake mopm was called with, one line. */
  args: string;
}

/**
 * Runs `syncCommand()` as E2B runs a RUN step, `sh -c <command>`, in a fresh scratch directory, with a fake `mopm`
 * there first on PATH: it prints `out` on standard output and `err` on standard error, records its arguments, and
 * exits `exit`. Nothing else is faked, and nothing outside the scratch directory is read or written.
 */
function runSync(out: string, err: string, exit: number): SyncRun {
  const dir = scratchDir('sync');
  const fake = ['#!/bin/sh', `printf '%s\\n' "$*" > '${dir}/args'`, 'printf \'%s\' "$FAKE_OUT"', 'printf \'%s\' "$FAKE_ERR" >&2', 'exit "$FAKE_EXIT"', ''];
  writeFileSync(join(dir, 'mopm'), fake.join('\n'), { mode: 0o755 });
  const r = spawnSync('/bin/sh', ['-c', syncCommand()], {
    cwd: dir,
    encoding: 'utf8',
    env: { PATH: `${dir}:${process.env.PATH ?? ''}`, FAKE_OUT: out, FAKE_ERR: err, FAKE_EXIT: String(exit) },
  });
  return { status: r.status, stdout: r.stdout, stderr: r.stderr, args: readFileSync(join(dir, 'args'), 'utf8') };
}

describe('the sync step, run', () => {
  test("a sync from the image's cache that downloads nothing: its output printed, status 0, mopm given --locked and the image's cache", () => {
    expect(runSync('environment ready\n', '', 0)).toEqual({
      status: 0,
      stdout: 'environment ready\n',
      stderr: '',
      args: 'sync --locked --cache /home/user/.cache/mopm/pkgs\n',
    });
  });

  test('a sync that downloads a file and succeeds fails the step with the message, after printing what mopm printed', () => {
    const out = 'downloading mojo-1.3.0-0.conda (1024 bytes)\nenvironment ready\n';
    expect(runSync(out, '', 0)).toEqual({
      status: 1,
      stdout: out,
      stderr: `${SYNC_DOWNLOADED}\n`,
      args: 'sync --locked --cache /home/user/.cache/mopm/pkgs\n',
    });
  });

  test("a failed sync fails the step with mopm's own status, its output and error printed, and no download message", () => {
    const out = 'downloading mojo-1.3.0-0.conda (1024 bytes)\n';
    expect(runSync(out, 'mopm sync: HashMismatch\n', 3)).toMatchObject({ status: 3, stdout: out, stderr: 'mopm sync: HashMismatch\n' });
  });

  test('a failed sync that printed nothing still fails with its status', () => {
    expect(runSync('', 'mopm sync: AccessDenied\n', 1)).toMatchObject({ status: 1, stdout: '\n', stderr: 'mopm sync: AccessDenied\n' });
  });

  test("only a line that starts with 'downloading ' counts as a download", () => {
    const out = 'nothing downloading here\n  downloading indented\ndownloading-not-a-download\n';
    expect(runSync(out, '', 0)).toMatchObject({ status: 0, stdout: out, stderr: '' });
  });
});

test('the image the template starts from creates the sandbox user and home, syncs its toolchain as that user, and turns telemetry off', () => {
  // packaging/image/Dockerfile: the user E2B keeps (it creates `user` only when the image has none), the cache the
  // sync step reads (the build's `mopm sync --locked` runs as that user, so the toolchain is in its home), and the
  // telemetry setting the template no longer writes itself.
  const dockerfile = readFileSync(join(REPO_ROOT, 'packaging/image/Dockerfile'), 'utf8').split('\n');
  expect(dockerfile).toContain(
    `RUN useradd --create-home --home-dir ${SANDBOX_HOME} --uid 1000 --user-group --shell /bin/bash ${SANDBOX_USER}`,
  );
  const user = dockerfile.indexOf(`USER ${SANDBOX_USER}`);
  const sync = dockerfile.findIndex((l) => l.includes('mopm sync --locked'));
  expect([user >= 0, user < sync]).toEqual([true, true]);
  expect(dockerfile).toContain(`WORKDIR ${SANDBOX_HOME}`);
  expect(MOPM_CACHE).toBe(`${SANDBOX_HOME}/.cache/mopm/pkgs`);
  expect(dockerfile).toContain('ENV MODULAR_TELEMETRY_ENABLED=false');
  expect(dockerfile).toContain('COPY --chmod=0644 mopm.sh /etc/profile.d/mopm.sh');
  const profile = readFileSync(join(REPO_ROOT, 'packaging/image/mopm.sh'), 'utf8').split('\n');
  expect(profile).toContain('export MODULAR_TELEMETRY_ENABLED=false');
});

test('every lesson under tutorial/lessons is in the definition, a new one appears and a removed one goes', async () => {
  const repo = fixtureRepo('0.0', ['hello']);
  expect(await copiedLessons(repo.root)).toEqual(['hello']);
  repo.addLesson('loops');
  expect(await copiedLessons(repo.root)).toEqual(['hello', 'loops']);
  rmSync(join(repo.root, 'tutorial/lessons/hello'), { recursive: true });
  expect(await copiedLessons(repo.root)).toEqual(['loops']);
});

test("the image's version follows VERSION: a release of another base cannot be put in", async () => {
  const repo = fixtureRepo('0.0', ['hello']);
  const from = async () => (await steps(definitionOf(repo.root, 4))).fromImage;
  expect(await from()).toBe(`ghcr.io/komira-ai/mopm:0.0.4@${DIGEST}`);
  repo.write('VERSION', '2.5\n');
  expect(await from()).toBe(`ghcr.io/komira-ai/mopm:2.5.4@${DIGEST}`);
  expect(() => releaseOf(readBase(repo.root), '0.0.4')).toThrow('mopm 0.0.4 is not a release of 2.5, the base in VERSION');
});

test('this repository: the definition copies exactly the lesson directories of tutorial/lessons, from the image of VERSION', async () => {
  const dirs = readdirSync(join(REPO_ROOT, 'tutorial/lessons'))
    .filter((d) => statSync(join(REPO_ROOT, 'tutorial/lessons', d)).isDirectory())
    .sort();
  expect(dirs.length).toBeGreaterThan(0);
  expect(await copiedLessons(REPO_ROOT)).toEqual(dirs);
  const base = readBase(REPO_ROOT);
  expect((await steps(definitionOf(REPO_ROOT, 1))).fromImage).toBe(`ghcr.io/komira-ai/mopm:${base}.1@${DIGEST}`);
});

test('the dry run lines: E2B Dockerfile form with the owner of each COPY and the user of each RUN', async () => {
  const repo = fixtureRepo('0.0', ['hello']);
  expect(await describeSteps(definitionOf(repo.root, 2))).toEqual([
    `FROM ghcr.io/komira-ai/mopm:0.0.2@${DIGEST}`,
    'COPY tutorial/lessons/hello/project /home/user/lessons/hello/ (owner user)',
    'RUN chown user:user /home/user/lessons && chown -R user:user /home/user/lessons/hello (as root)',
    'WORKDIR /home/user/lessons/hello',
    `RUN ${SYNC} (as user)`,
    'WORKDIR /home/user',
    'USER user',
  ]);
});

/** E2B's own file selection for each COPY step (test/upload-hashes.ts, in a child Node process: see there why). */
function uploadHashes(root: string): { src: string; filesHash: string }[] {
  const r = spawnSync(process.execPath, ['-r', 'ts-node/register/transpile-only', join(__dirname, 'upload-hashes.ts'), root], {
    cwd: join(__dirname, '..'),
    encoding: 'utf8',
  });
  expect(r.stderr).toBe('');
  expect(r.status).toBe(0);
  return JSON.parse(r.stdout) as { src: string; filesHash: string }[];
}

test("E2B's upload: every project file is selected and a lesson's .mopm/ is not", () => {
  const repo = fixtureRepo('0.0', ['hello']);
  const before = uploadHashes(repo.root);
  expect(before.map((h) => h.src)).toEqual(['tutorial/lessons/hello/project']);
  expect(before[0].filesHash).toMatch(/^[0-9a-f]{64}$/);

  // What `mopm sync` writes in the project on the operator's machine: not selected, so the hash does not move.
  repo.write('tutorial/lessons/hello/project/.mopm/env/bin/mojo', 'a local toolchain');
  repo.write('tutorial/lessons/hello/project/.mopm/sync.lock', '');
  repo.write('tutorial/lessons/hello/project/src/.mopm/stray', 'x');
  expect(uploadHashes(repo.root)).toEqual(before);

  // A changed project file and a new one are selected.
  repo.write('tutorial/lessons/hello/project/src/main.mojo', 'def main():\n    print("changed")\n');
  const changed = uploadHashes(repo.root);
  expect(changed[0].filesHash).not.toBe(before[0].filesHash);
  repo.write('tutorial/lessons/hello/project/src/extra.mojo', 'fn f(): pass\n');
  expect(uploadHashes(repo.root)[0].filesHash).not.toBe(changed[0].filesHash);
});
