import { OrgMembers, StageNotices, TokenService, type AccountEvent, type AccountNotices } from '../../src/auth';
import { TokenServiceV2 } from '../../src/auth/tokens-v2';
import { route, type HttpResponse, type RouterDeps } from '../../src/http/router';
import { ALICE, BOB, CAROL, DAVE, ERIN, createRig } from '../publish/create-rig';

// The account notices through route(): a member added or removed and an API token created, over real HTTP requests with the
// real OrgMembers, TokenService and TokenServiceV2. What it proves: the event each route sends (and that a route that
// changes nothing sends nothing), and that a queue that rejects changes neither the status, the headers nor the body.

class RecordingNotices implements AccountNotices {
  readonly events: AccountEvent[] = [];
  async send(e: AccountEvent): Promise<void> {
    this.events.push(e);
  }
}

/** Notices hooked in to a queue whose every send rejects. */
function failingNotices(): StageNotices {
  const notices = new StageNotices();
  notices.hookIn({ send: async () => Promise.reject(new Error('queue down')) });
  return notices;
}

/** The rig of the namespace tests (komira-ai: DAVE owner, CAROL member; ALICE and BOB with user namespaces), with `notices` in the services. */
async function world(notices: AccountNotices) {
  const r = createRig();
  await r.seed();
  const at = r.clock.now().toISOString();
  for (const [id, handle] of [[CAROL, 'carol'], [DAVE, 'dave'], [ERIN, 'erin']] as const) {
    await r.authStore.upsertUser(id, handle, at, true);
    await r.namespaces.createNamespace({ namespace: handle, kind: 'user', github_id: id, created_at: at });
  }
  const members = new OrgMembers({ namespaces: r.namespaces, access: r.access, users: r.authStore, now: r.clock.now, notices });
  const tokensV1 = new TokenService({ store: r.authStore, ownedPackages: async () => ['alpha'], now: r.clock.now, notices });
  const tokensV2 = new TokenServiceV2({ store: r.authStore, access: r.access, packagesIn: async () => [], now: r.clock.now, notices });
  const deps: RouterDeps = {
    ...r.deps,
    auth: { ...r.deps.auth!, tokens: tokensV1 },
    v2: { ...r.deps.v2!, members, tokens: tokensV2 },
  };
  const call = (method: string, path: string, authorization: string, body?: unknown) =>
    route({ method, path, query: {}, headers: { authorization }, ...(body !== undefined ? { body: JSON.stringify(body) } : {}) }, deps, 'req-notices');
  return { r, at, call };
}

const MEMBER = '/api/v2/namespaces/komira-ai/members';
const V1_TOKEN = { name: 'ci', scopes: ['publish'], packages: ['alpha'], expires_in_days: 30 };
const V2_TOKEN = { name: 'ci', scopes: ['publish'], packages: ['alice/thing'], expires_in_days: 30 };

/** A response with what differs per mint (the token's id and secret) taken out, so two runs can be compared. */
const comparable = (res: HttpResponse) => {
  const body = res.body === '' ? undefined : (JSON.parse(res.body) as Record<string, unknown>);
  if (body) {
    delete body.id;
    delete body.token;
  }
  return { status: res.statusCode, headers: res.headers, body };
};

/** The log lines of the notices that were not sent, parsed. */
const unsentLines = (spy: jest.SpyInstance) =>
  spy.mock.calls.map((c) => JSON.parse(String(c[0])) as Record<string, unknown>).filter((l) => l.msg === 'account notice not sent');

describe('account notices through the router', () => {
  test('PUT of a new member answers 201 and sends one namespace_member_added with the time of the response', async () => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    const res = await w.call('PUT', `${MEMBER}/bob`, await w.r.session(DAVE), { role: 'member' });
    expect(res.statusCode).toBe(201);
    const body = JSON.parse(res.body);
    expect(body).toEqual({ user: 'bob', handle: 'bob', github_id: BOB, role: 'member', added_at: w.at });
    expect(notices.events).toEqual([{ kind: 'namespace_member_added', namespace: 'komira-ai', member: BOB, actor: DAVE, at: body.added_at }]);
  });

  test('PUT that only changes the role of a member answers 200 and sends nothing', async () => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    const res = await w.call('PUT', `${MEMBER}/carol`, await w.r.session(DAVE), { role: 'owner' });
    expect([res.statusCode, JSON.parse(res.body).role]).toEqual([200, 'owner']);
    expect(notices.events).toEqual([]);
  });

  test('DELETE of a member answers 204 and sends one namespace_member_removed', async () => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    const res = await w.call('DELETE', `${MEMBER}/carol`, await w.r.session(DAVE));
    expect([res.statusCode, res.body]).toEqual([204, '']);
    expect(notices.events).toEqual([{ kind: 'namespace_member_removed', namespace: 'komira-ai', member: CAROL, actor: DAVE, at: w.at }]);
  });

  test('a refused member request sends nothing', async () => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    expect((await w.call('PUT', `${MEMBER}/bob`, await w.r.session(CAROL), { role: 'member' })).statusCode).toBe(403);
    expect((await w.call('DELETE', `${MEMBER}/dave`, await w.r.session(DAVE))).statusCode).toBe(409);
    expect((await w.call('DELETE', `${MEMBER}/erin`, await w.r.session(DAVE))).statusCode).toBe(404);
    expect(notices.events).toEqual([]);
  });

  test.each([
    ['/api/v1/me/tokens', V1_TOKEN],
    ['/api/v2/me/tokens', V2_TOKEN],
  ])('POST %s answers 201 and sends one api_token_created with the id of the response and nothing of the secret', async (path, input) => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    const res = await w.call('POST', path, await w.r.session(ALICE), input);
    expect(res.statusCode).toBe(201);
    const body = JSON.parse(res.body);
    expect(body.token).toMatch(/^mopm_/);
    expect(notices.events).toEqual([{ kind: 'api_token_created', token_id: body.id, github_id: ALICE }]);
    expect(JSON.stringify(notices.events)).not.toContain(body.token);
  });

  test.each([
    ['/api/v1/me/tokens', V1_TOKEN],
    ['/api/v2/me/tokens', V2_TOKEN],
  ])('POST %s that is refused sends nothing', async (path, input) => {
    const notices = new RecordingNotices();
    const w = await world(notices);
    expect((await w.call('POST', path, await w.r.session(ALICE, false), input)).statusCode).toBe(401);
    expect((await w.call('POST', path, await w.r.session(ALICE), { ...input, scopes: [] })).statusCode).toBe(400);
    expect(notices.events).toEqual([]);
  });
});

describe('a notice that cannot be sent leaves the response as it was', () => {
  let spy: jest.SpyInstance;
  beforeEach(() => {
    spy = jest.spyOn(console, 'error').mockImplementation(() => undefined);
  });
  afterEach(() => spy.mockRestore());

  /** Runs `request` against a world with working notices and one with a rejecting queue, and compares the two. */
  async function sameResponse(request: (w: Awaited<ReturnType<typeof world>>) => Promise<HttpResponse>, status: number, subject: Record<string, unknown>) {
    const working = new RecordingNotices();
    const good = comparable(await request(await world(working)));
    expect(good.status).toBe(status);
    expect(working.events).toHaveLength(1);
    expect(spy).not.toHaveBeenCalled();

    const bad = comparable(await request(await world(failingNotices())));
    expect(bad).toEqual(good);
    const lines = unsentLines(spy);
    expect(lines).toEqual([{ level: 'error', msg: 'account notice not sent', event: working.events[0]!.kind, ...subject, error: 'Error: queue down' }]);
  }

  test('PUT of a new member: the same 201, headers and body, and one log line', async () => {
    await sameResponse(async (w) => w.call('PUT', `${MEMBER}/bob`, await w.r.session(DAVE), { role: 'member' }), 201, { namespace: 'komira-ai' });
  });

  test('DELETE of a member: the same 204, headers and body, and one log line', async () => {
    await sameResponse(async (w) => w.call('DELETE', `${MEMBER}/carol`, await w.r.session(DAVE)), 204, { namespace: 'komira-ai' });
  });

  test('POST /api/v1/me/tokens: the same 201, headers and body but for the id and secret, and one log line', async () => {
    const working = new RecordingNotices();
    const good = await world(working);
    const goodRes = await good.call('POST', '/api/v1/me/tokens', await good.r.session(ALICE), V1_TOKEN);
    const bad = await world(failingNotices());
    const badRes = await bad.call('POST', '/api/v1/me/tokens', await bad.r.session(ALICE), V1_TOKEN);
    expect(goodRes.statusCode).toBe(201);
    expect(comparable(badRes)).toEqual(comparable(goodRes));
    expect(JSON.parse(badRes.body).token).toMatch(/^mopm_/);
    expect(unsentLines(spy)).toEqual([
      { level: 'error', msg: 'account notice not sent', event: 'api_token_created', token_id: JSON.parse(badRes.body).id, error: 'Error: queue down' },
    ]);
  });

  test('POST /api/v2/me/tokens: the same 201, headers and body but for the id and secret, and one log line', async () => {
    const working = new RecordingNotices();
    const good = await world(working);
    const goodRes = await good.call('POST', '/api/v2/me/tokens', await good.r.session(ALICE), V2_TOKEN);
    const bad = await world(failingNotices());
    const badRes = await bad.call('POST', '/api/v2/me/tokens', await bad.r.session(ALICE), V2_TOKEN);
    expect(goodRes.statusCode).toBe(201);
    expect(comparable(badRes)).toEqual(comparable(goodRes));
    expect(JSON.parse(badRes.body).token).toMatch(/^mopm_/);
    expect(unsentLines(spy)).toEqual([
      { level: 'error', msg: 'account notice not sent', event: 'api_token_created', token_id: JSON.parse(badRes.body).id, error: 'Error: queue down' },
    ]);
  });
});
