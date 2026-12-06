import {
  AuthError,
  Authenticator,
  DeviceLogin,
  hashToken,
  HttpGitHubApi,
  HttpLoginService,
  IdentityTokenVerifier,
  MemoryAuthStore,
  MemoryNamespaceStore,
  type DeviceLoginCentral,
  type FetchLike,
  type GitHubApi,
  type LoginServiceApi,
} from '../src/auth';
import type { CentralSettings } from '../src/central-settings';
import { fakeGitHub, TestClock } from './auth-helpers';
import {
  ACCESS_SESSION,
  APP_ID,
  approvedReply,
  fakeLoginService,
  goodIdentityClaims,
  identityToken,
  ISSUER,
  KEY,
  LOGIN_DEVICE_CODE,
  ORG_ID,
  PERSON,
  REFRESH_TOKEN,
  tokenError,
  type FakeLoginServiceState,
} from './login-service-fake';

/**
 * The login service's device flow behind POST /auth/device and /auth/device/poll (docs/design/central-login-and-notifications.md,
 * sections 3.2 and 3.3): which flow a start runs, each row of the poll mapping, the approval of a linked and of an unlinked
 * person, a failure after redemption, the access session ended and never stored, and the 14-day session.
 */

const DAY_MS = 86_400_000;
const CLIENT = 'mopm 0.1.0';

interface Options {
  signIn?: 'on' | 'off';
  /** false: the stage has no central block. */
  hookedIn?: boolean;
  ls?: Partial<FakeLoginServiceState>;
  gh?: Parameters<typeof fakeGitHub>[0];
  store?: MemoryAuthStore;
  clock?: TestClock;
  /** Wraps the login service client (to make one of its calls throw something unexpected). */
  wrapLoginService?: (ls: LoginServiceApi) => LoginServiceApi;
  /** Wraps the GitHub client. */
  wrapGitHub?: (gh: GitHubApi) => GitHubApi;
}

function setup(o: Options = {}) {
  const clock = o.clock ?? new TestClock();
  const store = o.store ?? new MemoryAuthStore();
  const namespaces = new MemoryNamespaceStore();
  const gh = fakeGitHub(o.gh);
  const ls = fakeLoginService(clock, o.ls);
  const fetchFn: FetchLike = (url, init) => (url.startsWith(ISSUER) ? ls.fetchFn(url, init) : gh.fetchFn(url, init));
  const settings: CentralSettings = {
    issuerUrl: ISSUER,
    notificationsUrl: 'https://notify.example.com',
    appId: APP_ID,
    organizationId: ORG_ID,
    notificationsAppId: 'app_notifications',
    signIn: o.signIn ?? 'on',
  };
  const central: DeviceLoginCentral = {
    settings,
    appName: 'mopm-beta',
    loginService: (o.wrapLoginService ?? ((x) => x))(new HttpLoginService({ issuerUrl: ISSUER, fetchFn })),
    verifier: new IdentityTokenVerifier({ settings, fetchFn, now: clock.now }),
  };
  const logs: Array<Record<string, unknown>> = [];
  const login = new DeviceLogin({
    store,
    namespaces,
    github: (o.wrapGitHub ?? ((x) => x))(new HttpGitHubApi('Iv1.testclientid', fetchFn)),
    now: clock.now,
    ...(o.hookedIn === false ? {} : { central }),
    log: (line) => logs.push(line),
  });
  const auth = new Authenticator({ store, now: clock.now });
  const githubCalls = (suffix: string) => gh.state.calls.filter((c) => c.url.endsWith(suffix));
  return { clock, store, namespaces, gh, ls, login, auth, logs, githubCalls };
}

type Rig = ReturnType<typeof setup>;

async function err(p: Promise<unknown>): Promise<AuthError> {
  try {
    await p;
  } catch (e) {
    expect(e).toBeInstanceOf(AuthError);
    return e as AuthError;
  }
  throw new Error('expected an AuthError, got success');
}

/** The methods of a client instance as an object of bound functions, so a test can replace one of them. */
function bindAll<T extends object>(o: T): T {
  const out: Record<string, unknown> = {};
  for (const k of Object.getOwnPropertyNames(Object.getPrototypeOf(o))) {
    const v = (o as Record<string, unknown>)[k];
    if (k !== 'constructor' && typeof v === 'function') out[k] = (v as (...a: unknown[]) => unknown).bind(o);
  }
  return out as T;
}

/** A start through the login service, and its device code. */
async function startCentral(r: Rig): Promise<string> {
  return (await r.login.start({ client: CLIENT, sign_in: ['login_service'] })).device_code;
}

/** An account and a person linked to it, as a link writes them. */
async function seedLink(store: MemoryAuthStore, github_id = 4242, handle = 'octo', person = PERSON) {
  await store.upsertUser(github_id, handle, '2026-10-01T00:00:00.000Z', true);
  expect(await store.linkLogin(person, github_id, '2026-10-01T00:00:00.000Z')).toEqual({ outcome: 'linked' });
}

const startLog = (flow: string) => ({ level: 'info', msg: 'device login started', flow, client: CLIENT });

describe('which flow a start runs', () => {
  test("a start without sign_in runs GitHub's flow on a stage with central_sign_in on, and logs the flow", async () => {
    const r = setup();
    const s = await r.login.start({ client: CLIENT });
    expect(s.verification_uri).toBe('https://github.com/login/device');
    expect(s.user_code).toBe('WDJB-MJHT');
    expect(r.ls.state.calls).toEqual([]);
    expect(r.logs).toEqual([startLog('github')]);
    const row = await r.store.getDeviceLogin(hashToken(s.device_code));
    expect(row?.github_device_code).toBe('gh-device-code-0123456789');
    expect(row?.login_device_code).toBeUndefined();
  });

  test("a start with sign_in [login_service] on a stage with central_sign_in off runs GitHub's flow", async () => {
    const r = setup({ signIn: 'off' });
    const s = await r.login.start({ client: CLIENT, sign_in: ['login_service'] });
    expect(s.verification_uri).toBe('https://github.com/login/device');
    expect(r.ls.state.calls).toEqual([]);
    expect(r.logs).toEqual([startLog('github')]);
  });

  test("a start with sign_in [login_service] on a stage without a central block runs GitHub's flow", async () => {
    const r = setup({ hookedIn: false });
    const s = await r.login.start({ client: CLIENT, sign_in: ['login_service'] });
    expect(s.verification_uri).toBe('https://github.com/login/device');
    expect(r.ls.state.calls).toEqual([]);
    expect(r.logs).toEqual([startLog('github')]);
  });

  test("a start whose sign_in names only flows the registry does not know runs GitHub's flow", async () => {
    const r = setup();
    for (const sign_in of [[], ['passkey'], ['LOGIN_SERVICE', 'login-service']]) {
      expect((await r.login.start({ client: CLIENT, sign_in })).verification_uri).toBe('https://github.com/login/device');
    }
    expect(r.ls.state.calls).toEqual([]);
  });

  test("a sign_in that is not a list, or a list of other values, asks for nothing: GitHub's flow, as a member the registry does not know always was", async () => {
    const r = setup();
    for (const sign_in of ['login_service', { login_service: true }, null, 1, [1], [['login_service']], [{ flow: 'login_service' }]]) {
      expect((await r.login.start({ client: CLIENT, sign_in })).verification_uri).toBe('https://github.com/login/device');
    }
    expect(r.ls.state.calls).toEqual([]);
    // login_service among other values, known or not, is enough.
    expect((await r.login.start({ client: CLIENT, sign_in: [1, 'passkey', 'login_service'] })).verification_uri).toBe('https://hub.example.com/device');
  });

  test('the client is still checked first: a missing client is invalid_request whatever sign_in says', async () => {
    const r = setup();
    expect((await err(r.login.start({ sign_in: ['login_service'] } as never))).code).toBe('invalid_request');
    expect(r.ls.state.calls).toEqual([]);
  });

  test("with central_sign_in on and sign_in holding login_service, the start asks the login service's /device/authorize with device_label mopm and stores its code beside the hash of ours", async () => {
    const r = setup();
    const s = await r.login.start({ client: CLIENT, sign_in: ['passkey', 'login_service'] });
    expect(s).toEqual({ device_code: s.device_code, user_code: 'BCDF-GHJK', verification_uri: 'https://hub.example.com/device', expires_in: 300, interval: 5 });
    expect(s.device_code).not.toBe(LOGIN_DEVICE_CODE);
    const [call] = r.ls.callsTo('/device/authorize');
    expect({ method: call!.method, body: call!.body }).toEqual({ method: 'POST', body: '{"device_label":"mopm"}' });
    expect(r.gh.state.calls).toEqual([]);
    expect(r.logs).toEqual([startLog('login_service')]);
    const row = await r.store.getDeviceLogin(hashToken(s.device_code));
    expect(row).toEqual({
      id: hashToken(s.device_code),
      login_device_code: LOGIN_DEVICE_CODE,
      client: CLIENT,
      created_at: r.clock.now().toISOString(),
      expires_at: new Date(r.clock.t + 300_000).toISOString(),
      interval: 5,
    });
  });

  test('the start keeps the 5-second floor on the interval and lives at most 600 seconds', async () => {
    const r = setup({
      ls: { authorize: { status: 200, body: { device_code: LOGIN_DEVICE_CODE, user_code: 'BCDF-GHJK', verification_uri: 'https://hub.example.com/device', expires_in: 900, interval: 1 } } },
    });
    const s = await r.login.start({ client: CLIENT, sign_in: ['login_service'] });
    expect({ expires_in: s.expires_in, interval: s.interval }).toEqual({ expires_in: 600, interval: 5 });
  });

  test('the login service failing at the start is unavailable (503), and no row is stored', async () => {
    for (const authorize of [{ status: 500, body: {} }, 'silent' as const, { status: 200, body: { device_code: LOGIN_DEVICE_CODE } }]) {
      const r = setup({ ls: { authorize } });
      const e = await err(r.login.start({ client: CLIENT, sign_in: ['login_service'] }));
      expect({ code: e.code, status: e.status, detail: e.detail }).toEqual({ code: 'unavailable', status: 503, detail: { service: 'login service' } });
    }
  });
});

describe("poll: each row of the login service's answers", () => {
  test('authorization_pending is pending with the interval', async () => {
    const r = setup({ ls: { tokenScript: [tokenError('authorization_pending')] } });
    const code = await startCentral(r);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 5 });
    const [call] = r.ls.callsTo('/device/token');
    expect(JSON.parse(call!.body!)).toEqual({ grant_type: 'urn:ietf:params:oauth:grant-type:device_code', device_code: LOGIN_DEVICE_CODE });
  });

  test('slow_down is pending with the interval raised by 5, kept for the next poll', async () => {
    const r = setup({ ls: { tokenScript: [tokenError('slow_down'), tokenError('authorization_pending')] } });
    const code = await startCentral(r);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 10 });
    expect((await r.store.getDeviceLogin(hashToken(code)))?.interval).toBe(10);
    r.clock.advance(10_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 10 });
  });

  test('access_denied is denied, reason login_denied, and the row ends', async () => {
    const r = setup({ ls: { tokenScript: [tokenError('access_denied')] } });
    const code = await startCentral(r);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'denied', reason: 'login_denied' });
    expect((await err(r.login.poll({ device_code: code }))).code).toBe('device_code_unknown');
  });

  test('expired_token is expired, and the row ends', async () => {
    const r = setup({ ls: { tokenScript: [tokenError('expired_token')] } });
    const code = await startCentral(r);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'expired' });
    expect((await err(r.login.poll({ device_code: code }))).code).toBe('device_code_unknown');
  });

  test('invalid_request, an error it does not know, a 5xx, an unusable reply and no reply in 10 seconds are each 503 unavailable, and the row stays: the next poll asks again', async () => {
    for (const failure of [tokenError('invalid_request'), tokenError('unsupported_grant_type'), { status: 502, body: {} }, { status: 200, body: { token_type: 'bearer' } }, 'silent' as const]) {
      const r = setup({ ls: { tokenScript: [failure, tokenError('authorization_pending')] } });
      const code = await startCentral(r);
      const e = await err(r.login.poll({ device_code: code }));
      expect({ code: e.code, status: e.status, detail: e.detail }).toEqual({ code: 'unavailable', status: 503, detail: { service: 'login service' } });
      expect(await r.store.getDeviceLogin(hashToken(code))).toBeDefined();
      r.clock.advance(5_000);
      expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 5 });
      expect(r.ls.callsTo('/device/token')).toHaveLength(2);
    }
  });

  test('a poll faster than the interval is answered without asking the login service, and slows the client down', async () => {
    const r = setup({ ls: { tokenScript: [tokenError('authorization_pending')] } });
    const code = await startCentral(r);
    await r.login.poll({ device_code: code });
    r.clock.advance(1_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 10 });
    expect(r.ls.callsTo('/device/token')).toHaveLength(1);
  });

  test("a poll at the row's deadline is expired without asking the login service, and the row ends", async () => {
    const r = setup();
    const code = await startCentral(r);
    r.clock.advance(300_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'expired' });
    expect(r.ls.callsTo('/device/token')).toEqual([]);
    expect((await err(r.login.poll({ device_code: code }))).code).toBe('device_code_unknown');
  });

  test('a row of the login service polled after central_sign_in is turned off, or the central block removed, ends as expired without asking it', async () => {
    for (const later of [{ signIn: 'off' as const }, { hookedIn: false }]) {
      const first = setup();
      const code = await startCentral(first);
      const after = setup({ ...later, store: first.store, clock: first.clock });
      expect(await after.login.poll({ device_code: code })).toEqual({ status: 'expired' });
      expect(after.ls.state.calls).toEqual([]);
      expect(await first.store.getDeviceLogin(hashToken(code))).toBeUndefined();
    }
  });

  test('a row that holds no upstream device code is not a login: device_code_unknown', async () => {
    const r = setup();
    await r.store.putDeviceLogin({ id: hashToken('dev_no_upstream_code_0123'), client: CLIENT, created_at: r.clock.now().toISOString(), expires_at: new Date(r.clock.t + 600_000).toISOString(), interval: 5 });
    expect((await err(r.login.poll({ device_code: 'dev_no_upstream_code_0123' }))).code).toBe('device_code_unknown');
  });
});

describe('on approval: a linked person', () => {
  test("gets today's approved shape: a session of 14 days, fresh for 15 minutes, the stored handle, and the user namespace made when missing", async () => {
    const r = setup();
    await seedLink(r.store);
    const code = await startCentral(r);
    const p = await r.login.poll({ device_code: code });
    if (p.status !== 'approved') throw new Error(`expected approved, got ${JSON.stringify(p)}`);
    expect(Object.keys(p).sort()).toEqual(['expires_at', 'fresh_until', 'handle', 'namespace', 'status', 'token', 'token_kind']);
    expect(p).toEqual({
      status: 'approved',
      token: p.token,
      token_kind: 'session',
      expires_at: new Date(r.clock.t + 14 * DAY_MS).toISOString(),
      fresh_until: new Date(r.clock.t + 15 * 60_000).toISOString(),
      handle: 'octo',
      namespace: 'octo',
    });
    expect(p.token).toMatch(/^mopm_[a-z2-7]{32,64}$/);
    const who = await r.auth.authenticate(`Bearer ${p.token}`);
    expect(who).toMatchObject({ kind: 'session', github_id: 4242 });
    expect(r.auth.freshSession(who)).toBe(4242);
    expect((await r.namespaces.getNamespace('octo'))?.github_id).toBe(4242);
    // GitHub is never asked; the row is gone.
    expect(r.gh.state.calls).toEqual([]);
    expect((await err(r.login.poll({ device_code: code }))).code).toBe('device_code_unknown');
  });

  test('the session token is named for the client, as a GitHub sign-in names it', async () => {
    const r = setup();
    await seedLink(r.store);
    await r.login.poll({ device_code: await startCentral(r) });
    expect(r.store.dumpTokens().map((t) => ({ kind: t.kind, name: t.name, github_id: t.github_id }))).toEqual([{ kind: 'session', name: `login (${CLIENT})`, github_id: 4242 }]);
  });

  test("the identity token is asked with the access session as the bearer, the stage's app name and its organization", async () => {
    const r = setup();
    await seedLink(r.store);
    await r.login.poll({ device_code: await startCentral(r) });
    const [call] = r.ls.callsTo('/v1/identity/token');
    expect({ method: call!.method, authorization: call!.headers.authorization, body: JSON.parse(call!.body!) }).toEqual({
      method: 'POST',
      authorization: `Bearer ${ACCESS_SESSION}`,
      body: { appName: 'mopm-beta', orgId: ORG_ID },
    });
  });

  test('the access session is ended with the login service logout, and neither it nor the refresh token is stored', async () => {
    const r = setup();
    await seedLink(r.store);
    await r.login.poll({ device_code: await startCentral(r) });
    const logouts = r.ls.callsTo('/v1/logout');
    expect(logouts.map((c) => ({ method: c.method, authorization: c.headers.authorization }))).toEqual([{ method: 'POST', authorization: `Bearer ${ACCESS_SESSION}` }]);
    // The refresh token is sent nowhere: no call carries it.
    expect(JSON.stringify(r.ls.state.calls)).not.toContain(REFRESH_TOKEN);
    expect(JSON.stringify(r.store.dumpTokens())).not.toContain(ACCESS_SESSION);
    expect(JSON.stringify(r.store.dumpTokens())).not.toContain(REFRESH_TOKEN);
    expect(JSON.stringify(r.logs)).not.toContain(ACCESS_SESSION);
  });

  test('a logout the login service fails is logged, and the sign-in still completes', async () => {
    const r = setup({ ls: { logout: { status: 503, body: {} } } });
    await seedLink(r.store);
    expect((await r.login.poll({ device_code: await startCentral(r) })).status).toBe('approved');
    expect(r.logs).toContainEqual({ level: 'warn', msg: 'device login: ending the login service session failed', error: 'LoginServiceUnavailable: the login service answered 503 at /v1/logout' });
  });

  test('a link whose account has no users row is an error, not a session for nobody', async () => {
    class NoUsers extends MemoryAuthStore {
      override async getUser() {
        return undefined;
      }
    }
    const store = new NoUsers();
    await seedLink(store);
    const r = setup({ store });
    await expect(r.login.poll({ device_code: await startCentral(r) })).rejects.toThrow(`login ${PERSON} is linked to account 4242, which has no users row`);
  });
});

describe('on approval: an unlinked person', () => {
  test("gets pending with link, the row's deadline becomes GitHub's expires_in at most 600 s, and GitHub's approval writes the link, upserts the user and namespace and answers approved", async () => {
    const r = setup();
    const code = await startCentral(r);
    const linkAt = r.clock.t;
    expect(await r.login.poll({ device_code: code })).toEqual({
      status: 'pending',
      interval: 5,
      link: { verification_uri: 'https://github.com/login/device', user_code: 'WDJB-MJHT', expires_in: 600 },
    });
    expect(new URLSearchParams(r.githubCalls('/login/device/code')[0]!.body).get('scope')).toBe('read:user');
    // The row now runs GitHub's flow for the verified person; the login service's code and session are not on it.
    const row = (await r.store.getDeviceLogin(hashToken(code)))!;
    expect(row).toEqual({
      id: hashToken(code),
      client: CLIENT,
      created_at: row.created_at,
      github_device_code: 'gh-device-code-0123456789',
      login: PERSON,
      expires_at: new Date(linkAt + 600_000).toISOString(),
      interval: 5,
      last_polled_at: new Date(linkAt).toISOString(),
    });
    expect(JSON.stringify(row)).not.toContain(ACCESS_SESSION);
    expect(r.ls.callsTo('/v1/logout')).toHaveLength(1);
    expect(await r.store.getLoginLink(PERSON)).toBeUndefined();

    r.clock.advance(5_000);
    const p = await r.login.poll({ device_code: code });
    expect(p).toEqual({
      status: 'approved',
      token: (p as { token: string }).token,
      token_kind: 'session',
      expires_at: new Date(r.clock.t + 14 * DAY_MS).toISOString(),
      fresh_until: new Date(r.clock.t + 15 * 60_000).toISOString(),
      handle: 'octo',
      namespace: 'octo',
    });
    expect(await r.store.getLoginLink(PERSON)).toEqual({ login: PERSON, github_id: 4242, linked_at: r.clock.now().toISOString() });
    expect(await r.store.getUser(4242)).toMatchObject({ github_id: 4242, handle: 'octo', two_factor: true });
    expect((await r.namespaces.getNamespace('octo'))?.github_id).toBe(4242);
    // GitHub's token was used for the user lookup and is stored nowhere.
    expect(JSON.stringify(r.store.dumpTokens())).not.toContain('gho_faketoken');

    // The next sign-in of the same person needs no GitHub at all.
    const before = r.gh.state.calls.length;
    r.clock.advance(60_000);
    expect(await r.login.poll({ device_code: await startCentral(r) })).toMatchObject({ status: 'approved', handle: 'octo' });
    expect(r.gh.state.calls.length).toBe(before);
  });

  test("polls of the link run GitHub's mapping: pending with no link member, slow_down, denied github_denied, and expired at the link's deadline", async () => {
    const r = setup({ gh: { pollScript: [{ error: 'authorization_pending' }, { error: 'slow_down' }, { error: 'access_denied' }] } });
    const code = await startCentral(r);
    expect((await r.login.poll({ device_code: code })).status).toBe('pending');
    r.clock.advance(5_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 5 });
    r.clock.advance(5_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'pending', interval: 10 });
    r.clock.advance(10_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'denied', reason: 'github_denied' });

    const late = setup({ gh: { pollScript: [{ error: 'authorization_pending' }] } });
    const lateCode = await startCentral(late);
    await late.login.poll({ device_code: lateCode });
    late.clock.advance(600_000);
    expect(await late.login.poll({ device_code: lateCode })).toEqual({ status: 'expired' });
    expect(await late.store.getLoginLink(PERSON)).toBeUndefined();
  });

  test('a GitHub account without two-factor authentication is denied two_factor_required, and nothing is written', async () => {
    const r = setup({ gh: { user: { id: 4242, login: 'octo', two_factor_authentication: false } } });
    const code = await startCentral(r);
    await r.login.poll({ device_code: code });
    r.clock.advance(5_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'denied', reason: 'two_factor_required' });
    expect(await r.store.getLoginLink(PERSON)).toBeUndefined();
    expect(await r.store.getUser(4242)).toBeUndefined();
    expect(r.store.dumpTokens()).toEqual([]);
  });

  test('a GitHub account linked to another person is denied github_linked_elsewhere, and no link or session is written', async () => {
    const r = setup();
    await seedLink(r.store, 4242, 'octo', `${ISSUER}#u_someone_else`);
    const code = await startCentral(r);
    await r.login.poll({ device_code: code });
    r.clock.advance(5_000);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'denied', reason: 'github_linked_elsewhere' });
    expect(await r.store.getLoginLink(PERSON)).toBeUndefined();
    expect((await r.store.getLoginLink(`${ISSUER}#u_someone_else`))?.github_id).toBe(4242);
    expect(r.store.dumpTokens()).toEqual([]);
  });

  test('a person linked to the same GitHub account while the link was pending is approved as that account, and nothing is written twice', async () => {
    const r = setup();
    const code = await startCentral(r);
    await r.login.poll({ device_code: code });
    await seedLink(r.store);
    r.clock.advance(5_000);
    expect(await r.login.poll({ device_code: code })).toMatchObject({ status: 'approved', handle: 'octo', expires_at: new Date(r.clock.t + 14 * DAY_MS).toISOString() });
    expect(await r.store.getLoginLink(PERSON)).toEqual({ login: PERSON, github_id: 4242, linked_at: '2026-10-01T00:00:00.000Z' });
  });

  test('a person linked to another account while the link was pending signs in as that account, and nothing else is linked', async () => {
    const r = setup();
    const code = await startCentral(r);
    await r.login.poll({ device_code: code });
    await seedLink(r.store, 777, 'other');
    r.clock.advance(5_000);
    const p = await r.login.poll({ device_code: code });
    expect(p).toMatchObject({ status: 'approved', handle: 'other', namespace: 'other', expires_at: new Date(r.clock.t + 14 * DAY_MS).toISOString() });
    expect((await r.auth.authenticate(`Bearer ${(p as { token: string }).token}`)).github_id).toBe(777);
    expect((await r.store.getLoginLink(PERSON))?.github_id).toBe(777);
  });
});

describe('an error that is not the login service or GitHub being unavailable is not turned into an answer', () => {
  const bug = new Error('a store or code fault');

  test('from the login service at the start or at a poll, it propagates unchanged', async () => {
    const r = setup({ wrapLoginService: (ls) => ({ ...bindAll(ls), startDeviceLogin: async () => Promise.reject(bug) }) });
    await expect(r.login.start({ client: CLIENT, sign_in: ['login_service'] })).rejects.toBe(bug);
    const p = setup({ wrapLoginService: (ls) => ({ ...bindAll(ls), pollDeviceLogin: async () => Promise.reject(bug) }) });
    await expect(p.login.poll({ device_code: await startCentral(p) })).rejects.toBe(bug);
  });

  test('from the identity token after redemption, it propagates unchanged, and the access session is still ended', async () => {
    const r = setup({ wrapLoginService: (ls) => ({ ...bindAll(ls), identityToken: async () => Promise.reject(bug) }) });
    await expect(r.login.poll({ device_code: await startCentral(r) })).rejects.toBe(bug);
    expect(r.ls.callsTo('/v1/logout')).toHaveLength(1);
  });

  test("from GitHub's device start for an unlinked person, it propagates unchanged", async () => {
    const r = setup({ wrapGitHub: (gh) => ({ ...bindAll(gh), startDeviceFlow: async () => Promise.reject(bug) }) });
    await expect(r.login.poll({ device_code: await startCentral(r) })).rejects.toBe(bug);
  });
});

describe('a failure after redemption ends the row with denied login_unavailable', () => {
  // Every row has all three members: jest passes a `done` callback in place of a member a row leaves out.
  const failures: Array<[string, Partial<FakeLoginServiceState>, { githubDown?: boolean }]> = [
    ['the identity token route answers 503', { identity: () => ({ status: 503, body: {} }) }, {}],
    ['the identity token route refuses (404)', { identity: () => ({ status: 404, body: { error: 'no_such_app' } }) }, {}],
    ['the identity token route gives no reply in 10 seconds', { identity: () => 'silent' }, {}],
    ['the identity token has the wrong aud', { identity: (c) => ({ status: 200, body: { token: identityToken(KEY, goodIdentityClaims(c, { aud: 'app_other' })) } }) }, {}],
    ['the key set cannot be read', { keySet: { status: 500, body: {} } }, {}],
    ["GitHub's device flow cannot start for an unlinked person", {}, { githubDown: true }],
  ];

  test.each(failures)('%s', async (_name, ls, o) => {
    const r = setup({ ls });
    // GitHub down: every GitHub call answers 502 (setup's fetch reads the fake's fetchFn at each call).
    if (o.githubDown) r.gh.fetchFn = async () => ({ ok: false, status: 502, json: async () => ({}) });
    const code = await startCentral(r);
    expect(await r.login.poll({ device_code: code })).toEqual({ status: 'denied', reason: 'login_unavailable' });
    expect((await err(r.login.poll({ device_code: code }))).code).toBe('device_code_unknown');
    // The access session was ended all the same, and nothing was linked or minted.
    expect(r.ls.callsTo('/v1/logout')).toHaveLength(1);
    expect(await r.store.getLoginLink(PERSON)).toBeUndefined();
    expect(r.store.dumpTokens()).toEqual([]);
    const failed = r.logs.filter((l) => l.level === 'error');
    expect(failed).toHaveLength(1);
    expect(failed[0]!.msg).toBe('device login: the login service sign-in failed after its approval was redeemed');
    expect(JSON.stringify(r.logs)).not.toContain(ACCESS_SESSION);
  });

  test('the exact log line names the step and the error', async () => {
    const r = setup({ ls: { identity: () => ({ status: 503, body: {} }) } });
    await r.login.poll({ device_code: await startCentral(r) });
    expect(r.logs.filter((l) => l.level === 'error')).toEqual([
      {
        level: 'error',
        msg: 'device login: the login service sign-in failed after its approval was redeemed',
        step: 'identity_token',
        error: 'LoginServiceUnavailable: the login service answered 503 at /v1/identity/token',
      },
    ]);
  });
});

describe("the session's lifetime", () => {
  test('a session minted through the login service lives 14 days, one minted through GitHub on the same stage 30', async () => {
    const r = setup({ ls: { tokenScript: [approvedReply] } });
    await seedLink(r.store);
    const central = await r.login.poll({ device_code: await startCentral(r) });
    const github = await r.login.poll({ device_code: (await r.login.start({ client: CLIENT })).device_code });
    expect([central, github].map((p) => (p as { expires_at: string }).expires_at)).toEqual([
      new Date(r.clock.t + 14 * DAY_MS).toISOString(),
      new Date(r.clock.t + 30 * DAY_MS).toISOString(),
    ]);
  });
});

describe('without a log function', () => {
  test('the start line goes to standard output as one JSON object', async () => {
    const spy = jest.spyOn(console, 'log').mockImplementation(() => undefined);
    try {
      const gh = fakeGitHub();
      const login = new DeviceLogin({ store: new MemoryAuthStore(), namespaces: new MemoryNamespaceStore(), github: new HttpGitHubApi('cid', gh.fetchFn) });
      await login.start({ client: CLIENT });
      expect(spy.mock.calls).toEqual([[JSON.stringify(startLog('github'))]]);
    } finally {
      spy.mockRestore();
    }
  });
});
