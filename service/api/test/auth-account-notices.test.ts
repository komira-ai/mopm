import {
  DynamoAuthStore,
  DynamoNamespaceStore,
  MemoryAuthStore,
  MemoryNamespaceStore,
  NamespaceAccess,
  OrgMembers,
  StageNotices,
  TokenService,
  authTablesFor,
  type AccountEvent,
  type AccountNotices,
  type AuthStore,
  type NamespaceStore,
} from '../src/auth';
import { TokenServiceV2 } from '../src/auth/tokens-v2';
import { FakeAuthDoc, LAMBDA_GRANTS } from './auth-fake-doc';
import { TestClock } from './auth-helpers';

// The account notices (src/auth/account-notices.ts): what OrgMembers.set and remove, TokenService.create and
// TokenServiceV2.create send, and when; and StageNotices, which sends the event as a queue message body and never rejects.

const ALICE = 1001; // owner of komira-ai, user namespace `alice`
const BOB = 1002; // user namespace `bob`, not a member
const CAROL = 2001; // member of komira-ai, user namespace `carol`
const ORG = 77;

type Backing = 'memory' | 'dynamodb';

/** A notices fake that records each event and runs `during` while the send is in progress (the write is already done then). */
function recorder(during?: (e: AccountEvent) => Promise<void>) {
  const events: AccountEvent[] = [];
  const notices: AccountNotices = {
    async send(e) {
      await during?.(e);
      events.push(e);
    },
  };
  return { events, notices };
}

async function world(backing: Backing, notices?: AccountNotices) {
  const clock = new TestClock();
  let users: AuthStore;
  let namespaces: NamespaceStore;
  if (backing === 'memory') {
    users = new MemoryAuthStore();
    namespaces = new MemoryNamespaceStore();
  } else {
    const doc = new FakeAuthDoc({ pageSize: 2, grants: LAMBDA_GRANTS });
    const tables = authTablesFor('t');
    users = new DynamoAuthStore(doc, tables);
    namespaces = new DynamoNamespaceStore(doc, tables.namespaces, tables.namespace_members);
  }
  const at = clock.now().toISOString();
  for (const [id, handle] of [[ALICE, 'Alice'], [BOB, 'bob'], [CAROL, 'carol']] as const) await users.upsertUser(id, handle, at, true);
  for (const [ns, id] of [['alice', ALICE], ['bob', BOB], ['carol', CAROL]] as const) await namespaces.createNamespace({ namespace: ns, kind: 'user', github_id: id, created_at: at });
  await namespaces.createOrgNamespace(
    { namespace: 'komira-ai', kind: 'org', github_id: ORG, created_at: at, created_by: ALICE },
    { namespace: 'komira-ai', github_id: ALICE, role: 'owner', added_by: ALICE, added_at: at },
  );
  await namespaces.setMember({ namespace: 'komira-ai', github_id: CAROL, role: 'member', added_by: ALICE, added_at: at });
  const access = new NamespaceAccess({ namespaces, users });
  const members = new OrgMembers({ namespaces, access, users, now: clock.now, ...(notices ? { notices } : {}) });
  return { clock, users, namespaces, access, members };
}

describe.each<Backing>(['memory', 'dynamodb'])('member notices on %s', (backing) => {
  test('adding a member sends one namespace_member_added, after the row is written, with the time written on the row', async () => {
    const seen: Array<string | undefined> = [];
    let namespaces: NamespaceStore | undefined;
    const r = recorder(async () => {
      seen.push((await namespaces!.getMember('komira-ai', BOB))?.role);
    });
    const w = await world(backing, r.notices);
    namespaces = w.namespaces;
    w.clock.advance(5_000);
    const out = await w.members.set(ALICE, 'komira-ai', 'bob', 'member');
    expect(out.created).toBe(true);
    expect(r.events).toEqual([{ kind: 'namespace_member_added', namespace: 'komira-ai', member: BOB, actor: ALICE, at: out.member.added_at }]);
    expect(out.member.added_at).toBe(w.clock.now().toISOString());
    expect(seen).toEqual(['member']);
  });

  test('a role change, an unchanged role and every refusal of set send nothing', async () => {
    const r = recorder();
    const w = await world(backing, r.notices);
    expect((await w.members.set(ALICE, 'komira-ai', 'carol', 'owner')).created).toBe(false); // changed
    expect((await w.members.set(ALICE, 'komira-ai', 'carol', 'owner')).created).toBe(false); // same
    const refused = [
      () => w.members.set(BOB, 'komira-ai', 'bob', 'member'), // not a member of the namespace
      () => w.members.set(ALICE, 'komira-ai', 'bob', 'admin'), // bad role
      () => w.members.set(ALICE, 'komira-ai', 'nobody', 'member'), // no such user
      () => w.members.set(ALICE, 'alice', 'bob', 'member'), // a user namespace
    ];
    for (const attempt of refused) await expect(attempt()).rejects.toBeDefined();
    expect(r.events).toEqual([]);
    // Carol is an owner now, so the last owner rule is met with a sole owner only after Carol leaves.
    await w.members.remove(ALICE, 'komira-ai', 'carol');
    r.events.length = 0;
    await expect(w.members.set(ALICE, 'komira-ai', 'alice', 'member')).rejects.toMatchObject({ code: 'last_owner' });
    expect(r.events).toEqual([]);
  });

  test('removing a member sends one namespace_member_removed, after the row is gone, with the time given to the store', async () => {
    const seen: Array<string | undefined> = [];
    let namespaces: NamespaceStore | undefined;
    const r = recorder(async () => {
      seen.push((await namespaces!.getMember('komira-ai', CAROL))?.role ?? 'gone');
    });
    const w = await world(backing, r.notices);
    namespaces = w.namespaces;
    w.clock.advance(7_000);
    await w.members.remove(ALICE, 'komira-ai', 'carol');
    expect(r.events).toEqual([{ kind: 'namespace_member_removed', namespace: 'komira-ai', member: CAROL, actor: ALICE, at: w.clock.now().toISOString() }]);
    expect(seen).toEqual(['gone']);
  });

  test('every refusal of remove sends nothing', async () => {
    const r = recorder();
    const w = await world(backing, r.notices);
    await expect(w.members.remove(CAROL, 'komira-ai', 'alice')).rejects.toMatchObject({ code: 'not_namespace_owner' });
    await expect(w.members.remove(ALICE, 'komira-ai', 'bob')).rejects.toMatchObject({ code: 'member_not_found' });
    await expect(w.members.remove(ALICE, 'komira-ai', 'alice')).rejects.toMatchObject({ code: 'last_owner' });
    await expect(w.members.remove(ALICE, 'komira-ai', 'nobody')).rejects.toMatchObject({ code: 'user_not_found' });
    expect(r.events).toEqual([]);
  });

  test('a failed send leaves the reply of set and remove exactly as with a working queue, and logs one line each', async () => {
    const logged: string[] = [];
    const spy = jest.spyOn(console, 'error').mockImplementation((line: string) => void logged.push(line));
    try {
      const working = await world(backing, recorder().notices);
      const failing = await world(backing, failingNotices());
      expect(await failing.members.set(ALICE, 'komira-ai', 'bob', 'member')).toEqual(await working.members.set(ALICE, 'komira-ai', 'bob', 'member'));
      expect(await failing.members.remove(ALICE, 'komira-ai', 'bob')).toEqual(await working.members.remove(ALICE, 'komira-ai', 'bob'));
      expect(logged).toEqual([
        JSON.stringify({ level: 'error', msg: 'account notice not sent', event: 'namespace_member_added', namespace: 'komira-ai', error: 'Error: queue is down' }),
        JSON.stringify({ level: 'error', msg: 'account notice not sent', event: 'namespace_member_removed', namespace: 'komira-ai', error: 'Error: queue is down' }),
      ]);
    } finally {
      spy.mockRestore();
    }
  });
});

/** A StageNotices whose queue refuses every message. */
function failingNotices(): StageNotices {
  const n = new StageNotices();
  n.hookIn({
    async send() {
      throw new Error('queue is down');
    },
  });
  return n;
}

describe('token notices', () => {
  async function v1(notices?: AccountNotices) {
    const clock = new TestClock();
    const store = new MemoryAuthStore();
    const tokens = new TokenService({ store, now: clock.now, ownedPackages: async () => ['alpha'], ...(notices ? { notices } : {}) });
    return { store, tokens };
  }
  async function v2(notices?: AccountNotices) {
    const clock = new TestClock();
    const store = new MemoryAuthStore();
    const namespaces = new MemoryNamespaceStore();
    const access = new NamespaceAccess({ namespaces, users: store });
    const at = clock.now().toISOString();
    await namespaces.createNamespace({ namespace: 'alice', kind: 'user', github_id: ALICE, created_at: at });
    await store.upsertUser(ALICE, 'Alice', at, true);
    const tokens = new TokenServiceV2({ store, access, packagesIn: async () => ['alice/alpha'], now: clock.now, ...(notices ? { notices } : {}) });
    return { store, tokens };
  }
  const in1 = { name: 'ci', scopes: ['publish' as const], packages: ['alpha'], expires_in_days: 30 };
  const in2 = { name: 'ci', scopes: ['publish'], packages: ['alice/alpha'], expires_in_days: 30 };

  test('creating a token sends one api_token_created with the row id, after the row is written, and nothing of the secret (v1)', async () => {
    let store: MemoryAuthStore | undefined;
    const rows: number[] = [];
    const r = recorder(async () => void rows.push(store!.dumpTokens().length));
    const w = await v1(r.notices);
    store = w.store;
    const t = await w.tokens.create(ALICE, in1);
    expect(rows).toEqual([1]);
    expect(r.events).toEqual([{ kind: 'api_token_created', token_id: t.id, github_id: ALICE }]);
    expect(t.id).toMatch(/^tok_[0-9a-f]{24}$/);
    const body = JSON.stringify(r.events[0]);
    expect(body).toBe(`{"kind":"api_token_created","token_id":"${t.id}","github_id":${ALICE}}`);
    expect(body).not.toContain(t.token);
    expect(body).not.toContain(t.token.slice(0, 11));
    expect(body).not.toContain('mopm_');
  });

  test('creating a token sends one api_token_created with the row id, after the row is written, and nothing of the secret (v2)', async () => {
    let store: MemoryAuthStore | undefined;
    const rows: number[] = [];
    const r = recorder(async () => void rows.push(store!.dumpTokens().length));
    const w = await v2(r.notices);
    store = w.store;
    const t = await w.tokens.create(ALICE, in2);
    expect(rows).toEqual([1]);
    expect(r.events).toEqual([{ kind: 'api_token_created', token_id: t.id, github_id: ALICE }]);
    const body = JSON.stringify(r.events[0]);
    expect(body).toBe(`{"kind":"api_token_created","token_id":"${t.id}","github_id":${ALICE}}`);
    expect(body).not.toContain(t.token);
    expect(body).not.toContain(t.token.slice(0, 11));
    expect(body).not.toContain('mopm_');
  });

  test('a refused token request sends nothing (v1 and v2)', async () => {
    const r = recorder();
    await expect((await v1(r.notices)).tokens.create(ALICE, { ...in1, name: '' })).rejects.toMatchObject({ code: 'invalid_request' });
    await expect((await v2(r.notices)).tokens.create(ALICE, { ...in2, name: '' })).rejects.toMatchObject({ code: 'invalid_request' });
    expect(r.events).toEqual([]);
  });

  test('a failed send leaves the reply of create as with a working queue (token and id aside) and logs one line (v1 and v2)', async () => {
    const logged: string[] = [];
    const spy = jest.spyOn(console, 'error').mockImplementation((line: string) => void logged.push(line));
    try {
      for (const make of [v1, v2] as const) {
        logged.length = 0;
        const input = make === v1 ? in1 : in2;
        const failing = await make(failingNotices());
        const working = await make(recorder().notices);
        const a = await failing.tokens.create(ALICE, input as never);
        const b = await working.tokens.create(ALICE, input as never);
        expect({ ...a, id: '', token: '' }).toEqual({ ...b, id: '', token: '' });
        expect(a.token).toMatch(/^mopm_[a-z2-7]{40}$/);
        expect(logged).toEqual([JSON.stringify({ level: 'error', msg: 'account notice not sent', event: 'api_token_created', token_id: a.id, error: 'Error: queue is down' })]);
      }
    } finally {
      spy.mockRestore();
    }
  });

  test('without notices, create behaves as before', async () => {
    expect((await (await v1()).tokens.create(ALICE, in1)).name).toBe('ci');
    expect((await (await v2()).tokens.create(ALICE, in2)).name).toBe('ci');
  });
});

describe('StageNotices', () => {
  const event: AccountEvent = { kind: 'namespace_member_added', namespace: 'komira-ai', member: 101, actor: 202, at: '2026-12-05T10:00:00.000Z' };

  test('before hookIn it sends nothing and logs nothing', async () => {
    const spy = jest.spyOn(console, 'error').mockImplementation(() => undefined);
    try {
      await new StageNotices().send(event);
      expect(spy).not.toHaveBeenCalled();
    } finally {
      spy.mockRestore();
    }
  });

  test('after hookIn each event is one message whose body is the event as JSON, in the contract key order', async () => {
    const bodies: string[] = [];
    const n = new StageNotices();
    n.hookIn({ send: async (b) => void bodies.push(b) });
    await n.send(event);
    await n.send({ ...event, kind: 'namespace_member_removed' });
    await n.send({ kind: 'api_token_created', token_id: 'tok_0123456789abcdef01234567', github_id: 101 });
    expect(bodies).toEqual([
      '{"kind":"namespace_member_added","namespace":"komira-ai","member":101,"actor":202,"at":"2026-12-05T10:00:00.000Z"}',
      '{"kind":"namespace_member_removed","namespace":"komira-ai","member":101,"actor":202,"at":"2026-12-05T10:00:00.000Z"}',
      '{"kind":"api_token_created","token_id":"tok_0123456789abcdef01234567","github_id":101}',
    ]);
  });

  test('a rejected send does not reject and logs exactly one line naming the event, the subject and the error', async () => {
    const logged: string[] = [];
    const spy = jest.spyOn(console, 'error').mockImplementation((line: string) => void logged.push(line));
    try {
      const n = failingNotices();
      await expect(n.send(event)).resolves.toBeUndefined();
      await expect(n.send({ kind: 'api_token_created', token_id: 'tok_x', github_id: 1 })).resolves.toBeUndefined();
      expect(logged).toEqual([
        '{"level":"error","msg":"account notice not sent","event":"namespace_member_added","namespace":"komira-ai","error":"Error: queue is down"}',
        '{"level":"error","msg":"account notice not sent","event":"api_token_created","token_id":"tok_x","error":"Error: queue is down"}',
      ]);
    } finally {
      spy.mockRestore();
    }
  });
});
