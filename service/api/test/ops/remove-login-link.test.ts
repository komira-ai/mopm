import { authTablesFor, DynamoAuthStore } from '../../src/auth/dynamo-auth-store';
import { MemoryAuthStore } from '../../src/auth/memory-auth-store';
import { main, realDeps } from '../../src/ops/remove-login-link/main';
import { digestOf, parseRemoveLinkArgs, runRemoveLink, type RemoveLinkArgs, type RemoveLinkDeps } from '../../src/ops/remove-login-link/tool';
import { FakeAuthDoc } from '../auth-fake-doc';

/**
 * The operator command that removes a login link (src/ops/remove-login-link, docs/design/central-login-and-notifications.md
 * section 3.3), against the DynamoDB adapter on the in-process fake client and the memory adapter. Nothing here reaches a stage.
 */

const P = 'https://login.example.invalid#person-p';
const NOW = new Date('2026-11-20T09:00:00.000Z');
const LINKED_AT = '2026-11-01T10:00:00.000Z';
const ARGS: RemoveLinkArgs = { stage: 'beta', login: P, by: 'operator-a' };

const rig = async (linked = true) => {
  const doc = new FakeAuthDoc({ pageSize: 2, stage: 'beta' });
  const store = new DynamoAuthStore(doc, authTablesFor('beta'));
  await store.upsertUser(7, 'user7', '2026-10-01T00:00:00.000Z', true);
  if (linked) await store.linkLogin(P, 7, LINKED_AT);
  const lines: Record<string, unknown>[] = [];
  const deps: RemoveLinkDeps = { links: store, now: () => NOW, out: (l) => lines.push(l) };
  return { doc, store, lines, deps };
};
const digestLine = (lines: Record<string, unknown>[]) => lines.find((l) => l.kind === 'digest')!.digest as string;

describe('the flags', () => {
  const ok = ['--stage=beta', `--login=${P}`, '--by=operator-a'];
  test('are parsed: a dry run unless --apply names a digest', () => {
    expect(parseRemoveLinkArgs(ok)).toEqual(ARGS);
    expect(parseRemoveLinkArgs([...ok, '--region=eu-west-1', `--apply=${'a'.repeat(64)}`])).toEqual({ ...ARGS, region: 'eu-west-1', apply: 'a'.repeat(64) });
  });

  test('every mistake is an error that says what is wrong', () => {
    for (const [argv, why] of [
      [[], '--stage is beta, gamma or prod'],
      [['--stage=dev', ...ok.slice(1)], '--stage is beta, gamma or prod'],
      [[ok[0]!, ok[2]!], '--login is required'],
      [[ok[0]!, ok[1]!], '--by is required'],
      [[ok[0]!, '--login=no-separator', ok[2]!], '--login is <iss>#<sub>'],
      [[ok[0]!, '--login=#sub-only', ok[2]!], '--login is <iss>#<sub>'],
      [[ok[0]!, '--login=https://login.example.invalid#', ok[2]!], '--login is <iss>#<sub>'],
      [[...ok, 'beta'], 'not a flag with a value: beta'],
      [[...ok, '--apply'], 'not a flag with a value: --apply'],
      [[...ok, '--apply=abc'], '--apply takes the 64 hex digits'],
      [[...ok, '--force=1'], 'unknown flag --force'],
      [[...ok, '--stage=prod'], '--stage is given twice'],
    ] as Array<[string[], string]>) {
      expect(() => parseRemoveLinkArgs(argv)).toThrow(why);
    }
  });
});

describe('the dry run', () => {
  test('prints the live link and the digest of the listing, and changes nothing', async () => {
    const { doc, lines, deps } = await rig();
    const before = { links: doc.dump('login_links'), users: doc.dump('users') };
    doc.commands.length = 0;
    expect(await runRemoveLink(ARGS, deps)).toBe(0);
    expect(lines).toEqual([
      { kind: 'link', login: P, github_id: 7, linked_at: LINKED_AT },
      { kind: 'digest', digest: digestOf('beta', P, { login: P, github_id: 7, linked_at: LINKED_AT }) },
    ]);
    expect(doc.commands.every((c) => c === 'GetCommand')).toBe(true);
    expect({ links: doc.dump('login_links'), users: doc.dump('users') }).toEqual(before);
  });

  test('of a person with no live link prints not_linked and its digest', async () => {
    const { lines, deps } = await rig(false);
    expect(await runRemoveLink(ARGS, deps)).toBe(0);
    expect(lines).toEqual([
      { kind: 'not_linked', login: P },
      { kind: 'digest', digest: digestOf('beta', P, undefined) },
    ]);
  });

  test('the digest covers the stage, the person and the link, so none of them can change under an apply', () => {
    const link = { login: P, github_id: 7, linked_at: LINKED_AT };
    const d = digestOf('beta', P, link);
    expect(d).toMatch(/^[0-9a-f]{64}$/);
    for (const other of [
      digestOf('gamma', P, link),
      digestOf('beta', 'https://login.example.invalid#person-q', link),
      digestOf('beta', P, { ...link, github_id: 8 }),
      digestOf('beta', P, { ...link, linked_at: '2026-11-02T10:00:00.000Z' }),
      digestOf('beta', P, undefined),
    ])
      expect(other).not.toBe(d);
  });
});

describe('the apply', () => {
  test("with the dry run's digest writes removed_at and removed_by on the link row and on the users row, and deletes nothing", async () => {
    const { doc, lines, deps } = await rig();
    await runRemoveLink(ARGS, deps);
    const digest = digestLine(lines);
    lines.length = 0;
    expect(await runRemoveLink({ ...ARGS, apply: digest }, deps)).toBe(0);
    expect(lines).toEqual([
      { kind: 'link', login: P, github_id: 7, linked_at: LINKED_AT },
      { kind: 'digest', digest },
      { kind: 'removed', login: P, github_id: 7, removed_at: NOW.toISOString(), removed_by: 'operator-a' },
    ]);
    expect(doc.dump('login_links')).toEqual([{ login: P, github_id: 7, linked_at: LINKED_AT, removed_at: NOW.toISOString(), removed_by: 'operator-a' }]);
    expect(doc.dump('users')[0]).toMatchObject({ login: P, login_removed_at: NOW.toISOString(), login_removed_by: 'operator-a' });
    expect(doc.commands).not.toContain('DeleteCommand');
  });

  test('the person links again after the command, to the same or another account', async () => {
    const { store, lines, deps } = await rig();
    await runRemoveLink(ARGS, deps);
    await runRemoveLink({ ...ARGS, apply: digestLine(lines) }, deps);
    await store.upsertUser(8, 'user8', '2026-10-01T00:00:00.000Z', true);
    expect(await store.linkLogin(P, 8, '2026-11-21T10:00:00.000Z')).toEqual({ outcome: 'linked' });
  });

  test('with another digest refuses with status 2 and writes nothing', async () => {
    const { doc, lines, deps } = await rig();
    const before = doc.dump('login_links');
    doc.commands.length = 0;
    expect(await runRemoveLink({ ...ARGS, apply: 'f'.repeat(64) }, deps)).toBe(2);
    expect(lines.at(-1)).toEqual({ kind: 'refused', reason: 'the listing changed since the dry run: run it again and read it' });
    expect(doc.dump('login_links')).toEqual(before);
    expect(doc.commands).not.toContain('TransactWriteCommand');
  });

  test('refuses with status 2 when the link was removed and made again since the dry run', async () => {
    const { store, lines, deps } = await rig();
    await runRemoveLink(ARGS, deps);
    const digest = digestLine(lines);
    await store.removeLoginLink(P, 'operator-b', '2026-11-10T00:00:00.000Z');
    await store.linkLogin(P, 7, '2026-11-11T00:00:00.000Z');
    lines.length = 0;
    expect(await runRemoveLink({ ...ARGS, apply: digest }, deps)).toBe(2);
    expect((await store.getLoginLink(P))?.linked_at).toBe('2026-11-11T00:00:00.000Z');
  });

  test("of a not_linked dry run's digest does nothing and says so", async () => {
    const { doc, lines, deps } = await rig(false);
    await runRemoveLink(ARGS, deps);
    const digest = digestLine(lines);
    lines.length = 0;
    expect(await runRemoveLink({ ...ARGS, apply: digest }, deps)).toBe(0);
    expect(lines.at(-1)).toEqual({ kind: 'nothing_to_do', login: P });
    expect(doc.commands).not.toContain('TransactWriteCommand');
  });

  test('refuses with status 2 when the link goes between the listing and the removal', async () => {
    const store = new MemoryAuthStore();
    await store.upsertUser(7, 'user7', '2026-10-01T00:00:00.000Z', true);
    await store.linkLogin(P, 7, LINKED_AT);
    const lines: Record<string, unknown>[] = [];
    const deps: RemoveLinkDeps = {
      links: { getLoginLink: (l) => store.getLoginLink(l), removeLoginLink: async () => 'not_linked' },
      now: () => NOW,
      out: (l) => lines.push(l),
    };
    expect(await runRemoveLink({ ...ARGS, apply: digestOf('beta', P, { login: P, github_id: 7, linked_at: LINKED_AT }) }, deps)).toBe(2);
    expect(lines.at(-1)).toEqual({ kind: 'refused', reason: 'the link was removed by another run after the listing' });
  });

  test('takes the time from the clock of the process when none is given', async () => {
    const { doc, lines, deps } = await rig();
    await runRemoveLink(ARGS, deps);
    const { now: _n, ...withoutClock } = deps;
    expect(await runRemoveLink({ ...ARGS, apply: digestLine(lines) }, withoutClock)).toBe(0);
    expect(typeof doc.dump('login_links')[0]!.removed_at).toBe('string');
  });
});

describe('main', () => {
  test('runs the command with the adapters it builds and returns its status', async () => {
    const { lines, deps } = await rig();
    expect(await main(['--stage=beta', `--login=${P}`, '--by=operator-a'], () => deps)).toBe(0);
    expect(lines[0]).toEqual({ kind: 'link', login: P, github_id: 7, linked_at: LINKED_AT });
  });

  test('a flag mistake or a failing adapter is a message on stderr and exit status 1', async () => {
    const err = jest.spyOn(console, 'error').mockImplementation(() => undefined);
    try {
      expect(await main(['--stage=dev'], () => { throw new Error('not reached'); })).toBe(1);
      expect(err.mock.calls[0]![0]).toContain('--stage is beta, gamma or prod');
      const failing: RemoveLinkDeps = { links: { getLoginLink: async () => Promise.reject(new Error('AccessDenied')), removeLoginLink: async () => 'removed' }, out: () => undefined };
      expect(await main(['--stage=beta', `--login=${P}`, '--by=operator-a'], () => failing)).toBe(1);
      expect(err.mock.calls[1]![0]).toBe('AccessDenied');
      const plain: RemoveLinkDeps = { links: { getLoginLink: async () => Promise.reject('plain'), removeLoginLink: async () => 'removed' }, out: () => undefined };
      expect(await main(['--stage=beta', `--login=${P}`, '--by=operator-a'], () => plain)).toBe(1);
      expect(err.mock.calls[2]![0]).toBe('plain');
      // With no adapters given it would build the stage's own; a flag mistake stops it before that.
      expect(await main(['--login=x#y'])).toBe(1);
      expect(err.mock.calls[3]![0]).toContain('--stage is beta, gamma or prod');
    } finally {
      err.mockRestore();
    }
  });

  test('realDeps builds the stage adapter from the flags without calling anything, and prints JSON lines', () => {
    const log = jest.spyOn(console, 'log').mockImplementation(() => undefined);
    try {
      const d = realDeps({ ...ARGS, region: 'eu-west-1' });
      expect(Object.keys(d).sort()).toEqual(['links', 'out']);
      d.out({ kind: 'x' });
      expect(log).toHaveBeenCalledWith('{"kind":"x"}');
      expect(realDeps(ARGS).links).toBeInstanceOf(DynamoAuthStore);
    } finally {
      log.mockRestore();
    }
  });
});

describe('the bundle entry', () => {
  test('passes the process arguments to main and exits with its status', async () => {
    let exited: (code: unknown) => void = () => undefined;
    const exitCalled = new Promise<unknown>((resolve) => {
      exited = resolve;
    });
    const exit = jest.spyOn(process, 'exit').mockImplementation(((code?: unknown) => {
      exited(code);
    }) as never);
    const err = jest.spyOn(console, 'error').mockImplementation(() => undefined);
    const argv = process.argv;
    try {
      process.argv = ['node', 'bin.js', '--stage=dev'];
      await jest.isolateModulesAsync(async () => {
        await import('../../src/ops/remove-login-link/bin');
        await exitCalled;
      });
      expect(exit).toHaveBeenCalledWith(1);
      expect(err.mock.calls[0]![0]).toContain('--stage is beta, gamma or prod');
    } finally {
      process.argv = argv;
      exit.mockRestore();
      err.mockRestore();
    }
  });
});
