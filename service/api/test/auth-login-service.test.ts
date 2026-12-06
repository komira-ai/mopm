import { HttpLoginService, LoginServiceUnavailable, type FetchLike } from '../src/auth';

/**
 * The login service's routes as mopm's device login calls them (docs/design/central-login-and-notifications.md, section 3.2):
 * what each request carries, how each answer is read, and that every call gives up after 10 seconds.
 */

const ISSUER = 'https://login.example.com';

interface Call {
  url: string;
  method: string;
  headers: Record<string, string>;
  body?: string;
  signal?: AbortSignal;
}

/** A client whose every call answers `status` and `body` (or throws `fail`), the calls it made, and the timeouts it asked for. */
function client(reply: { status?: number; body?: unknown; json?: () => Promise<unknown>; fail?: Error } = {}) {
  const calls: Call[] = [];
  const timeouts: number[] = [];
  const signal = new AbortController().signal;
  const fetchFn: FetchLike = async (url, init) => {
    calls.push({ url, ...init });
    if (reply.fail) throw reply.fail;
    const status = reply.status ?? 200;
    return { ok: status >= 200 && status < 300, status, json: reply.json ?? (async () => reply.body ?? {}) };
  };
  const ls = new HttpLoginService({
    issuerUrl: ISSUER,
    fetchFn,
    timeout: (ms) => {
      timeouts.push(ms);
      return signal;
    },
  });
  return { ls, calls, timeouts, signal };
}

async function unavailable(p: Promise<unknown>, message: string) {
  let caught: unknown;
  try {
    await p;
  } catch (e) {
    caught = e;
  }
  expect(caught).toBeInstanceOf(LoginServiceUnavailable);
  expect({ name: (caught as Error).name, message: (caught as Error).message }).toEqual({ name: 'LoginServiceUnavailable', message });
}

const START = { device_code: 'd'.repeat(64), user_code: 'BCDF-GHJK', verification_uri: 'https://hub.example.com/device', expires_in: 300, interval: 5 };

describe('the device authorization', () => {
  test('is a JSON POST of device_label mopm to /device/authorize, and its codes are read', async () => {
    const c = client({ body: { ...START, verification_uri_complete: 'https://hub.example.com/device?user_code=BCDF-GHJK', device_id: 'x' } });
    expect(await c.ls.startDeviceLogin()).toEqual(START);
    expect(c.calls).toEqual([
      {
        url: `${ISSUER}/device/authorize`,
        method: 'POST',
        headers: { accept: 'application/json', 'content-type': 'application/json', 'user-agent': 'mopm-registry' },
        body: '{"device_label":"mopm"}',
        signal: c.signal,
      },
    ]);
  });

  test('an error status or a reply missing a member is unavailable', async () => {
    await unavailable(client({ status: 500 }).ls.startDeviceLogin(), 'the login service answered 500 at /device/authorize');
    for (const drop of Object.keys(START)) {
      const body: Record<string, unknown> = { ...START };
      delete body[drop];
      await unavailable(client({ body }).ls.startDeviceLogin(), 'the login service answered an unusable reply at /device/authorize');
    }
    await unavailable(client({ body: { ...START, expires_in: '300' } }).ls.startDeviceLogin(), 'the login service answered an unusable reply at /device/authorize');
  });
});

describe('the device token poll', () => {
  test('is a JSON POST of the device-code grant to /device/token', async () => {
    const c = client({ status: 400, body: { error: 'authorization_pending' } });
    expect(await c.ls.pollDeviceLogin('abc')).toEqual({ kind: 'pending' });
    expect({ url: c.calls[0]!.url, method: c.calls[0]!.method, body: JSON.parse(c.calls[0]!.body!) }).toEqual({
      url: `${ISSUER}/device/token`,
      method: 'POST',
      body: { grant_type: 'urn:ietf:params:oauth:grant-type:device_code', device_code: 'abc' },
    });
  });

  test("maps the login service's errors, and reads only the access session of an approval", async () => {
    const answer = async (status: number, body: unknown) => client({ status, body }).ls.pollDeviceLogin('abc');
    expect(await answer(400, { error: 'slow_down' })).toEqual({ kind: 'slow_down' });
    expect(await answer(400, { error: 'access_denied' })).toEqual({ kind: 'denied' });
    expect(await answer(400, { error: 'expired_token' })).toEqual({ kind: 'expired' });
    expect(await answer(200, { access_token: 'sess', refresh_token: 'refresh', device_id: 'd', expires_in: 3600 })).toEqual({ kind: 'ok', access_token: 'sess' });
  });

  test('invalid_request, an error it does not know, an error status without one, an empty access token and a body that is not JSON are unavailable', async () => {
    await unavailable(client({ status: 400, body: { error: 'invalid_request' } }).ls.pollDeviceLogin('abc'), 'the login service refused the device poll: invalid_request');
    await unavailable(client({ status: 400, body: { error: 'unsupported_grant_type' } }).ls.pollDeviceLogin('abc'), 'the login service refused the device poll: unsupported_grant_type');
    await unavailable(client({ status: 503, body: {} }).ls.pollDeviceLogin('abc'), 'the login service answered 503 at /device/token');
    await unavailable(client({ status: 200, body: { access_token: '' } }).ls.pollDeviceLogin('abc'), 'the login service answered an unusable reply at /device/token');
    await unavailable(client({ status: 200, body: null }).ls.pollDeviceLogin('abc'), 'the login service answered an unusable reply at /device/token');
    await unavailable(
      client({
        json: async () => {
          throw new SyntaxError('Unexpected token');
        },
      }).ls.pollDeviceLogin('abc'),
      'the login service answered an unusable reply at /device/token',
    );
  });

  test('an approval with an error status is not an approval', async () => {
    await unavailable(client({ status: 500, body: { access_token: 'sess' } }).ls.pollDeviceLogin('abc'), 'the login service answered 500 at /device/token');
  });
});

describe('the identity token', () => {
  test('is a JSON POST of appName and orgId to /v1/identity/token with the access session as the bearer', async () => {
    const c = client({ body: { token: 'h.p.s', audience: 'app', actingOrgId: 'org', expiresInSeconds: 300 } });
    expect(await c.ls.identityToken('sess', { appName: 'mopm', orgId: 'org_1' })).toBe('h.p.s');
    expect(c.calls).toEqual([
      {
        url: `${ISSUER}/v1/identity/token`,
        method: 'POST',
        headers: { accept: 'application/json', 'content-type': 'application/json', 'user-agent': 'mopm-registry', authorization: 'Bearer sess' },
        body: '{"appName":"mopm","orgId":"org_1"}',
        signal: c.signal,
      },
    ]);
  });

  test('a refusal, an error status or a reply without a token is unavailable', async () => {
    await unavailable(client({ status: 404, body: { error: 'no_such_app' } }).ls.identityToken('sess', { appName: 'mopm', orgId: 'o' }), 'the login service answered 404 at /v1/identity/token');
    await unavailable(client({ body: { token: '' } }).ls.identityToken('sess', { appName: 'mopm', orgId: 'o' }), 'the login service answered an unusable reply at /v1/identity/token');
    await unavailable(client({ body: [] }).ls.identityToken('sess', { appName: 'mopm', orgId: 'o' }), 'the login service answered an unusable reply at /v1/identity/token');
  });
});

describe('the logout', () => {
  test('is a POST to /v1/logout with the access session as the bearer and no body', async () => {
    const c = client({ body: {} });
    await c.ls.logout('sess');
    expect(c.calls).toEqual([
      { url: `${ISSUER}/v1/logout`, method: 'POST', headers: { accept: 'application/json', 'user-agent': 'mopm-registry', authorization: 'Bearer sess' }, signal: c.signal },
    ]);
  });

  test('an error status is unavailable, and the reply body is not read', async () => {
    await unavailable(client({ status: 500 }).ls.logout('sess'), 'the login service answered 500 at /v1/logout');
    const c = client({
      json: async () => {
        throw new Error('not read');
      },
    });
    await c.ls.logout('sess');
  });
});

describe('every call', () => {
  test('gives up after 10 seconds: each asks for a 10-second signal, and a call that is cut off or cannot connect is unavailable', async () => {
    const c = client({ body: { ...START, token: 't' } });
    await c.ls.startDeviceLogin();
    await c.ls.pollDeviceLogin('abc').catch(() => undefined);
    await c.ls.identityToken('sess', { appName: 'mopm', orgId: 'o' });
    await c.ls.logout('sess');
    expect(c.timeouts).toEqual([10_000, 10_000, 10_000, 10_000]);
    expect(c.calls.every((x) => x.signal === c.signal)).toBe(true);

    const cut = client({ fail: new DOMException('The operation was aborted due to timeout', 'TimeoutError') });
    await unavailable(cut.ls.startDeviceLogin(), 'the login service could not be reached at /device/authorize: TimeoutError');
    await unavailable(cut.ls.pollDeviceLogin('abc'), 'the login service could not be reached at /device/token: TimeoutError');
    await unavailable(cut.ls.identityToken('s', { appName: 'mopm', orgId: 'o' }), 'the login service could not be reached at /v1/identity/token: TimeoutError');
    await unavailable(cut.ls.logout('s'), 'the login service could not be reached at /v1/logout: TimeoutError');
    await unavailable(client({ fail: new TypeError('fetch failed') }).ls.logout('s'), 'the login service could not be reached at /v1/logout: TypeError');
  });

  test('without a timeout given, the signal is a real 10-second one', async () => {
    const calls: Call[] = [];
    const ls = new HttpLoginService({
      issuerUrl: ISSUER,
      fetchFn: async (url, init) => {
        calls.push({ url, ...init });
        return { ok: true, status: 200, json: async () => ({}) };
      },
    });
    await ls.logout('sess');
    expect(calls[0]!.signal).toBeInstanceOf(AbortSignal);
    expect(calls[0]!.signal!.aborted).toBe(false);
  });

  test('the status of an error answer is kept on the error', async () => {
    let caught: LoginServiceUnavailable | undefined;
    await client({ status: 503 })
      .ls.logout('s')
      .catch((e: LoginServiceUnavailable) => {
        caught = e;
      });
    expect(caught?.status).toBe(503);
  });
});
