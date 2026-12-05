import { TransactWriteCommand } from '@aws-sdk/lib-dynamodb';
import { authTablesFor, DynamoAuthStore, MemoryAuthStore } from '../src/auth';
import type { AuthStore, LinkOutcome } from '../src/auth';
import { FakeAuthDoc, LAMBDA_GRANTS } from './auth-fake-doc';

// The link of a login-service person to a GitHub account (docs/design/central-login-and-notifications.md, section 3.3): the
// `login_links` table keyed by `<iss>#<sub>` and the `login` of the `users` row, written together while neither has a live
// link. One suite runs against the memory adapter (which defines the rules) and the DynamoDB adapter on the strict fake client,
// as test/auth-store.test.ts does for the rest of the port; the checks after it are what only the DynamoDB rows can show.

const P = 'https://login.example.invalid#person-p';
const Q = 'https://login.example.invalid#person-q';
const T0 = '2026-11-01T10:00:00.000Z';
const T1 = '2026-11-02T10:00:00.000Z';
const T2 = '2026-11-03T10:00:00.000Z';
const T3 = '2026-11-04T10:00:00.000Z';

type Check = (s: AuthStore) => Promise<void>;
const eq = (a: unknown, b: unknown) => expect(a).toEqual(b);
const users = async (s: AuthStore, ...ids: number[]) => {
  for (const id of ids) await s.upsertUser(id, `user${id}`, T0, true);
};

const CHECKS: Record<string, Check> = {
  'a free person and a free account are linked, and the link reads back': async (s) => {
    await users(s, 7);
    eq(await s.linkLogin(P, 7, T1), { outcome: 'linked' });
    eq(await s.getLoginLink(P), { login: P, github_id: 7, linked_at: T1 });
    eq(await s.getLoginLink(Q), undefined);
  },
  'the person and the account already linked to each other answer same and write nothing': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    eq(await s.linkLogin(P, 7, T2), { outcome: 'same' });
    eq(await s.getLoginLink(P), { login: P, github_id: 7, linked_at: T1 });
  },
  'an account linked to another person answers github_linked_elsewhere and writes nothing': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    eq(await s.linkLogin(Q, 7, T2), { outcome: 'github_linked_elsewhere' });
    eq(await s.getLoginLink(Q), undefined);
    eq(await s.getLoginLink(P), { login: P, github_id: 7, linked_at: T1 });
  },
  'a person linked to another account answers person_linked with that account and writes nothing': async (s) => {
    await users(s, 7, 8);
    await s.linkLogin(P, 7, T1);
    eq(await s.linkLogin(P, 8, T2), { outcome: 'person_linked', github_id: 7 });
    eq(await s.getLoginLink(P), { login: P, github_id: 7, linked_at: T1 });
    // Account 8 was not written: another person can still have it.
    eq(await s.linkLogin(Q, 8, T2), { outcome: 'linked' });
  },
  'an account without a users row is not linked': async (s) => {
    await expect(s.linkLogin(P, 99, T1)).rejects.toThrow('account 99 has no users row');
    eq(await s.getLoginLink(P), undefined);
  },
  'a sign-in after the link keeps it: the account is still held': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    await s.upsertUser(7, 'renamed', T2, true);
    eq(await s.linkLogin(Q, 7, T3), { outcome: 'github_linked_elsewhere' });
    eq((await s.getUser(7))?.handle, 'renamed');
  },
  'a removed link counts as absent: the person links again, to another account': async (s) => {
    await users(s, 7, 8);
    await s.linkLogin(P, 7, T1);
    eq(await s.removeLoginLink(P, 'operator-a', T2), 'removed');
    eq(await s.getLoginLink(P), undefined);
    eq(await s.linkLogin(P, 8, T3), { outcome: 'linked' });
    eq(await s.getLoginLink(P), { login: P, github_id: 8, linked_at: T3 });
  },
  'a removed link counts as absent: the account is linked again, by another person, also after a sign-in': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    await s.removeLoginLink(P, 'operator-a', T2);
    await s.upsertUser(7, 'user7', T2, true);
    eq(await s.linkLogin(Q, 7, T3), { outcome: 'linked' });
    eq(await s.getLoginLink(Q), { login: Q, github_id: 7, linked_at: T3 });
  },
  'the same pair links again after a removal': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    await s.removeLoginLink(P, 'operator-a', T2);
    eq(await s.linkLogin(P, 7, T3), { outcome: 'linked' });
    eq(await s.getLoginLink(P), { login: P, github_id: 7, linked_at: T3 });
  },
  'removing a person with no live link answers not_linked, also a second time': async (s) => {
    await users(s, 7);
    eq(await s.removeLoginLink(P, 'operator-a', T1), 'not_linked');
    await s.linkLogin(P, 7, T1);
    eq(await s.removeLoginLink(P, 'operator-a', T2), 'removed');
    eq(await s.removeLoginLink(P, 'operator-b', T3), 'not_linked');
  },
  'two links of one person at once: one is written, the other answers person_linked with its account': async (s) => {
    await users(s, 7, 8);
    const [a, b] = await Promise.all([s.linkLogin(P, 7, T1), s.linkLogin(P, 8, T1)]);
    const won = a.outcome === 'linked' ? 7 : 8;
    const lost: LinkOutcome = won === 7 ? b : a;
    eq([a.outcome, b.outcome].sort(), ['linked', 'person_linked']);
    eq(lost, { outcome: 'person_linked', github_id: won });
    eq(await s.getLoginLink(P), { login: P, github_id: won, linked_at: T1 });
    // The other account holds no login: a third person can have it.
    eq(await s.linkLogin(Q, won === 7 ? 8 : 7, T2), { outcome: 'linked' });
  },
  'two links of one account at once: one is written, the other answers github_linked_elsewhere': async (s) => {
    await users(s, 7);
    const [a, b] = await Promise.all([s.linkLogin(P, 7, T1), s.linkLogin(Q, 7, T1)]);
    eq([a.outcome, b.outcome].sort(), ['github_linked_elsewhere', 'linked']);
    const [winner, loser] = a.outcome === 'linked' ? [P, Q] : [Q, P];
    eq(await s.getLoginLink(winner), { login: winner, github_id: 7, linked_at: T1 });
    eq(await s.getLoginLink(loser), undefined);
  },
  'two removals at once: one removes, the other answers not_linked': async (s) => {
    await users(s, 7);
    await s.linkLogin(P, 7, T1);
    const r = await Promise.all([s.removeLoginLink(P, 'operator-a', T2), s.removeLoginLink(P, 'operator-b', T2)]);
    eq(r.sort(), ['not_linked', 'removed']);
    eq(await s.getLoginLink(P), undefined);
  },
};

describe.each<[string, () => AuthStore]>([
  ['memory', () => new MemoryAuthStore()],
  ['dynamodb (strict fake)', () => new DynamoAuthStore(new FakeAuthDoc({ pageSize: 2 }), authTablesFor('t'))],
])('the login link: %s', (_label, make) => {
  test.each(Object.entries(CHECKS))('%s', async (_name, check) => {
    await check(make());
  });
});

describe('the login link on DynamoDB', () => {
  const rig = () => {
    const doc = new FakeAuthDoc({ pageSize: 2 });
    return { doc, store: new DynamoAuthStore(doc, authTablesFor('t')) };
  };

  test('a link writes the login_links row and the login of the users row, in one transaction, and the user keeps the rest of its row', async () => {
    const { doc, store } = rig();
    await users(store, 7);
    doc.commands.length = 0;
    await store.linkLogin(P, 7, T1);
    eq(doc.commands.filter((c) => c !== 'GetCommand'), ['TransactWriteCommand']);
    eq(doc.dump('login_links'), [{ login: P, github_id: 7, linked_at: T1 }]);
    eq(doc.dump('users'), [{ github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0, two_factor: true, login: P }]);
    // The link is not part of the user record the port returns.
    eq(await store.getUser(7), { github_id: 7, handle: 'user7', created_at: T0, last_login_at: T0, two_factor: true });
  });

  test('a removal writes removed_at and removed_by on both rows, deletes nothing, and a new link of the person replaces only its own row', async () => {
    const { doc, store } = rig();
    await users(store, 7, 8);
    await store.linkLogin(P, 7, T1);
    await store.removeLoginLink(P, 'operator-a', T2);
    eq(doc.dump('login_links'), [{ login: P, github_id: 7, linked_at: T1, removed_at: T2, removed_by: 'operator-a' }]);
    eq(doc.dump('users').find((u) => u.github_id === '7'), {
      github_id: '7',
      github_id_num: 7,
      handle: 'user7',
      created_at: T0,
      last_login_at: T0,
      two_factor: true,
      login: P,
      login_removed_at: T2,
      login_removed_by: 'operator-a',
    });
    await store.linkLogin(P, 8, T3);
    // The old account keeps the record of the removed link; the person's row is the new link.
    eq(doc.dump('login_links'), [{ login: P, github_id: 8, linked_at: T3 }]);
    expect(doc.dump('users').find((u) => u.github_id === '7')).toMatchObject({ login: P, login_removed_at: T2, login_removed_by: 'operator-a' });
    expect(doc.dump('users').find((u) => u.github_id === '8')).toMatchObject({ login: P });
    expect(doc.commands).not.toContain('DeleteCommand');
  });

  test('a link of an account whose removed login is relinked drops the removal marks from the users row', async () => {
    const { doc, store } = rig();
    await users(store, 7);
    await store.linkLogin(P, 7, T1);
    await store.removeLoginLink(P, 'operator-a', T2);
    await store.linkLogin(Q, 7, T3);
    eq(doc.dump('users')[0], { github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0, two_factor: true, login: Q });
    // The removed person's row stays as the record of the old link.
    expect(doc.dump('login_links')).toContainEqual({ login: P, github_id: 7, linked_at: T1, removed_at: T2, removed_by: 'operator-a' });
  });

  test('the tables refuse DeleteItem: the link and the removal need no DeleteItem, and the fake refuses one under a grant without it', async () => {
    const grants = { ...LAMBDA_GRANTS, login_links: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem'] } };
    const doc = new FakeAuthDoc({ pageSize: 2, grants });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    await store.linkLogin(P, 7, T1);
    await store.removeLoginLink(P, 'operator-a', T2);
    eq(await store.linkLogin(P, 7, T3), { outcome: 'linked' });
    expect(doc.commands).not.toContain('DeleteCommand');
    const { DeleteCommand } = await import('@aws-sdk/lib-dynamodb');
    await expect(doc.send(new DeleteCommand({ TableName: 'mopm-t-login_links', Key: { login: P } }))).rejects.toMatchObject({ name: 'AccessDeniedException' });
    eq(doc.dump('login_links').length, 1);
  });

  test('the API function cannot read or write the link yet: its grants name no login_links table', async () => {
    const doc = new FakeAuthDoc({ pageSize: 2, grants: LAMBDA_GRANTS });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    await expect(store.getLoginLink(P)).rejects.toMatchObject({ name: 'AccessDeniedException' });
    await expect(store.linkLogin(P, 7, T1)).rejects.toMatchObject({ name: 'AccessDeniedException' });
    await expect(store.removeLoginLink(P, 'operator-a', T1)).rejects.toMatchObject({ name: 'AccessDeniedException' });
  });

  test('two links of one person at once: the loser lost the transaction (both wrote), then read the winner', async () => {
    const { doc, store } = rig();
    await users(store, 7, 8);
    doc.commands.length = 0;
    await Promise.all([store.linkLogin(P, 7, T1), store.linkLogin(P, 8, T1)]);
    eq(doc.commands.filter((c) => c === 'TransactWriteCommand').length, 2);
    eq(doc.dump('users').filter((u) => u.login === P).length, 1);
  });

  test('two links of one account at once: the loser lost the transaction (both wrote), then read the winner', async () => {
    const { doc, store } = rig();
    await users(store, 7);
    doc.commands.length = 0;
    await Promise.all([store.linkLogin(P, 7, T1), store.linkLogin(Q, 7, T1)]);
    eq(doc.commands.filter((c) => c === 'TransactWriteCommand').length, 2);
    eq(doc.dump('login_links').length, 1);
  });

  test('a link committed between a sign-in reading the users row and writing it is kept: the sign-in fails instead', async () => {
    const doc = new FakeAuthDoc({ pageSize: 2 });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    const original = doc.send.bind(doc);
    let linked = false;
    doc.send = async (cmd: any) => {
      const out = await original(cmd);
      // Right after the sign-in's read of the users row, another request links the account.
      if (!linked && cmd.constructor.name === 'GetCommand' && cmd.input.TableName === 'mopm-t-users') {
        linked = true;
        await store.linkLogin(P, 7, T1);
      }
      return out;
    };
    await expect(store.upsertUser(7, 'renamed', T2, true)).rejects.toMatchObject({ name: 'ConditionalCheckFailedException' });
    expect(doc.dump('users')[0]).toMatchObject({ handle: 'user7', login: P });
  });

  test('a sign-in carries a removed link and its marks over unchanged', async () => {
    const { doc, store } = rig();
    await users(store, 7);
    await store.linkLogin(P, 7, T1);
    await store.removeLoginLink(P, 'operator-a', T2);
    await store.upsertUser(7, 'renamed', T3);
    eq(doc.dump('users')[0], { github_id: '7', github_id_num: 7, handle: 'renamed', created_at: T0, last_login_at: T3, login: P, login_removed_at: T2, login_removed_by: 'operator-a' });
  });

  test('a link that loses its transaction every time is an error after three more tries', async () => {
    const doc = new FakeAuthDoc({ pageSize: 2 });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    const original = doc.send.bind(doc);
    let n = 0;
    doc.send = async (cmd: any) => {
      // A sign-in lands before each transaction, so the users row is never the one read.
      if (cmd instanceof TransactWriteCommand) await store.upsertUser(7, 'user7', `2026-11-05T10:00:0${n++}.000Z`, true);
      return original(cmd);
    };
    await expect(store.linkLogin(P, 7, T1)).rejects.toMatchObject({ name: 'TransactionCanceledException' });
    eq(n, 4);
    eq(doc.dump('login_links'), []);
  });

  test('a removal that loses its transaction every time is an error after three more tries', async () => {
    const doc = new FakeAuthDoc({ pageSize: 2 });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    await store.linkLogin(P, 7, T1);
    const original = doc.send.bind(doc);
    let n = 0;
    doc.send = async (cmd: any) => {
      if (cmd instanceof TransactWriteCommand) await store.upsertUser(7, 'user7', `2026-11-05T10:00:0${n++}.000Z`, true);
      return original(cmd);
    };
    await expect(store.removeLoginLink(P, 'operator-a', T2)).rejects.toMatchObject({ name: 'TransactionCanceledException' });
    eq(n, 4);
    eq(doc.dump('login_links'), [{ login: P, github_id: 7, linked_at: T1 }]);
  });

  test('a removal whose users row does not hold the live link is refused and writes nothing', async () => {
    for (const user of [
      undefined,
      { github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0 },
      { github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0, login: Q },
      { github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0, login: P, login_removed_at: T1, login_removed_by: 'x' },
    ]) {
      const doc = new FakeAuthDoc({ pageSize: 2 });
      const store = new DynamoAuthStore(doc, authTablesFor('t'));
      doc.seed('login_links', { login: P, github_id: 7, linked_at: T1 });
      if (user) doc.seed('users', user);
      await expect(store.removeLoginLink(P, 'operator-a', T2)).rejects.toThrow(`the login_links row of ${P} names account 7, whose users row does not hold it as its live login`);
      eq(doc.dump('login_links'), [{ login: P, github_id: 7, linked_at: T1 }]);
      expect(doc.commands).not.toContain('TransactWriteCommand');
    }
  });

  test('a transaction refused for a reason other than a condition is an error at once, not a retry', async () => {
    const grants = { ...LAMBDA_GRANTS, login_links: { actions: ['dynamodb:GetItem'] } };
    const doc = new FakeAuthDoc({ pageSize: 2, grants });
    const store = new DynamoAuthStore(doc, authTablesFor('t'));
    await users(store, 7);
    await expect(store.linkLogin(P, 7, T1)).rejects.toMatchObject({ name: 'AccessDeniedException' });
    doc.seed('login_links', { login: P, github_id: 7, linked_at: T1 });
    doc.seed('users', { github_id: '7', github_id_num: 7, handle: 'user7', created_at: T0, last_login_at: T0, login: P });
    await expect(store.removeLoginLink(P, 'operator-a', T2)).rejects.toMatchObject({ name: 'AccessDeniedException' });
    eq(doc.commands.filter((c) => c === 'TransactWriteCommand').length, 2);
  });
});
