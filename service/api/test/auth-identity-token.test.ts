import { generateKeyPairSync, randomBytes, sign, type KeyObject } from 'node:crypto';
import { IdentityTokenError, IdentityTokenVerifier } from '../src/auth/identity-token';
import type { FetchLike } from '../src/auth';
import { TestClock } from './auth-helpers';

/**
 * The login service's identity tokens (docs/design/central-login-and-notifications.md, section 3.2, "On approval", item 1),
 * verified with the app integration framework's token_verifier rules. Every refusal is checked by its exact reason and message.
 */

const ISSUER = 'https://login.example.com';
const APP_ID = 'mopm-beta';
const KEY_SET_URL = 'https://login.example.com/.well-known/identity-jwks.json';

interface EcKey {
  kid: string;
  privateKey: KeyObject;
  jwk: Record<string, unknown>;
}
function ecKey(kid: string): EcKey {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  return { kid, privateKey, jwk: { ...(publicKey.export({ format: 'jwk' }) as Record<string, unknown>), kid } };
}

const b64u = (v: unknown) => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v)).toString('base64url');

/** An ES256 token signed by `key`: the header is `{alg: ES256, typ: JWT, kid}` with `header` over it. A string payload is used as is. */
function es256(key: EcKey, claims: Record<string, unknown> | string, header: Record<string, unknown> = {}): string {
  const h = b64u({ alg: 'ES256', typ: 'JWT', kid: key.kid, ...header });
  const p = b64u(claims);
  const sig = sign('sha256', Buffer.from(`${h}.${p}`), { key: key.privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  return `${h}.${p}.${sig}`;
}

/** The claims the login service puts in a person's identity token for this app: five minutes, issued now. */
function claims(clock: TestClock, over: Record<string, unknown> = {}): Record<string, unknown> {
  return { iss: ISSUER, aud: APP_ID, sub: 'u_0123456789', sub_kind: 'user', iat: clock.seconds, exp: clock.seconds + 300, ...over };
}

const key = ecKey('k1');
const otherKey = ecKey('k1'); // the same kid with another key: a forger who copies the kid

interface FetchCall {
  url: string;
  method: string;
  headers: Record<string, string>;
  signal?: AbortSignal;
}

/** A verifier whose key set is `reply` (a JSON body with status 200 by default) and the fetches it made. */
function setup(reply: { status?: number; body?: unknown; json?: () => Promise<unknown>; fail?: Error } = {}) {
  const clock = new TestClock();
  const calls: FetchCall[] = [];
  const fetchFn: FetchLike = async (url, init) => {
    calls.push({ url, ...init });
    if (reply.fail) throw reply.fail;
    const status = reply.status ?? 200;
    return { ok: status >= 200 && status < 300, status, json: reply.json ?? (async () => reply.body ?? { keys: [key.jwk] }) };
  };
  const verifier = new IdentityTokenVerifier({ settings: { issuerUrl: ISSUER, appId: APP_ID }, fetchFn, now: clock.now });
  return { clock, calls, verifier };
}

async function refusal(p: Promise<unknown>): Promise<IdentityTokenError> {
  try {
    await p;
  } catch (e) {
    expect(e).toBeInstanceOf(IdentityTokenError);
    return e as IdentityTokenError;
  }
  throw new Error('expected an IdentityTokenError, got a verified token');
}

/** The token is refused as invalid, with exactly this message. */
async function expectInvalid(p: Promise<unknown>, message: string) {
  const e = await refusal(p);
  expect({ reason: e.reason, message: e.message, name: e.name }).toEqual({
    reason: 'token_invalid',
    message: `the identity token was refused: ${message}`,
    name: 'IdentityTokenError',
  });
}

/** The key set could not be read, so the token is refused (fail closed), with exactly this message. */
async function expectKeySetUnreadable(p: Promise<unknown>, message: string) {
  const e = await refusal(p);
  expect({ reason: e.reason, message: e.message }).toEqual({
    reason: 'key_set_unreadable',
    message: `the identity token was refused: the key set at ${KEY_SET_URL} could not be read: ${message}`,
  });
}

describe('identity token: accepted', () => {
  test('a valid token is accepted and yields its issuer and subject; the key set is read from the issuer with one GET', async () => {
    const { clock, calls, verifier } = setup();
    await expect(verifier.verify(es256(key, claims(clock)))).resolves.toEqual({ iss: ISSUER, sub: 'u_0123456789' });
    expect(calls.map((c) => ({ url: c.url, method: c.method, headers: c.headers }))).toEqual([
      { url: KEY_SET_URL, method: 'GET', headers: { accept: 'application/json' } },
    ]);
    expect(calls[0]!.signal).toBeInstanceOf(AbortSignal);
  });

  test('a token checked one second before exp is accepted', async () => {
    const { clock, verifier } = setup();
    const jwt = es256(key, claims(clock));
    clock.advance(299_000);
    await expect(verifier.verify(jwt)).resolves.toEqual({ iss: ISSUER, sub: 'u_0123456789' });
  });

  test('a lifetime of exactly 300 seconds is accepted', async () => {
    const { clock, verifier } = setup();
    await expect(verifier.verify(es256(key, claims(clock, { iat: clock.seconds - 100, exp: clock.seconds + 200 })))).resolves.toEqual({
      iss: ISSUER,
      sub: 'u_0123456789',
    });
  });

  test('the signing key is found among other keys; keys that are not P-256 EC keys, have no kid, or cannot be read are passed over', async () => {
    const rsa = generateKeyPairSync('rsa', { modulusLength: 2048 }).publicKey.export({ format: 'jwk' });
    const p384 = generateKeyPairSync('ec', { namedCurve: 'P-384' }).publicKey.export({ format: 'jwk' });
    const keys = [
      { ...rsa, kid: 'rsa' },
      { ...p384, kid: 'p384' },
      { ...ecKey('x').jwk, kid: '' },
      { ...ecKey('x').jwk, kid: undefined },
      { kty: 'EC', crv: 'P-256', kid: 'broken', x: 'AA', y: 'AA' },
      { kty: 'EC', crv: 'P-256', kid: 'no-y', x: key.jwk.x },
      null,
      'not a key',
      ecKey('k0').jwk,
      key.jwk,
    ];
    const { clock, verifier } = setup({ body: { keys } });
    await expect(verifier.verify(es256(key, claims(clock)))).resolves.toEqual({ iss: ISSUER, sub: 'u_0123456789' });
  });

  test('the key set is read again for each token: a key the issuer removed no longer verifies', async () => {
    let keys: unknown[] = [key.jwk];
    const clock = new TestClock();
    const fetchFn: FetchLike = async () => ({ ok: true, status: 200, json: async () => ({ keys }) });
    const verifier = new IdentityTokenVerifier({ settings: { issuerUrl: ISSUER, appId: APP_ID }, fetchFn, now: clock.now });
    await verifier.verify(es256(key, claims(clock)));
    keys = [];
    await expectInvalid(verifier.verify(es256(key, claims(clock))), 'the key id is not in the key set');
  });
});

describe('identity token: the header', () => {
  test('a typ other than JWT is refused', async () => {
    const { clock, verifier } = setup();
    for (const typ of ['jwt', 'at+jwt', 'JOSE', '']) {
      await expectInvalid(verifier.verify(es256(key, claims(clock), { typ })), 'typ is not JWT');
    }
    await expectInvalid(verifier.verify(es256(key, claims(clock), { typ: undefined })), 'typ is not JWT');
  });

  test('an algorithm other than ES256 is refused before the key set is read', async () => {
    const { clock, calls, verifier } = setup();
    for (const alg of ['RS256', 'ES384', 'HS256', 'none', 'es256', undefined]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock), { alg })), 'the algorithm is not ES256');
    }
    expect(calls).toEqual([]);
  });

  test('an empty or missing kid is refused before the key set is read', async () => {
    const { clock, calls, verifier } = setup();
    await expectInvalid(verifier.verify(es256(key, claims(clock), { kid: '' })), 'kid is missing or empty');
    await expectInvalid(verifier.verify(es256(key, claims(clock), { kid: undefined })), 'kid is missing or empty');
    await expectInvalid(verifier.verify(es256(key, claims(clock), { kid: 7 })), 'kid is missing or empty');
    expect(calls).toEqual([]);
  });

  test('a kid the key set does not hold is refused', async () => {
    const { clock, verifier } = setup({ body: { keys: [ecKey('k2').jwk] } });
    await expectInvalid(verifier.verify(es256(key, claims(clock))), 'the key id is not in the key set');
  });
});

describe('identity token: the signature', () => {
  test('a token signed by another key under the same kid is refused', async () => {
    const { clock, verifier } = setup();
    await expectInvalid(verifier.verify(es256(otherKey, claims(clock))), 'the signature does not verify');
  });

  test('a token whose claims were changed after signing is refused', async () => {
    const { clock, verifier } = setup();
    const [h, , s] = es256(key, claims(clock)).split('.');
    const forged = `${h}.${b64u(claims(clock, { sub: 'u_someone_else' }))}.${s}`;
    await expectInvalid(verifier.verify(forged), 'the signature does not verify');
  });

  test('a signature that is not 64 bytes (r and s) is refused', async () => {
    const { clock, verifier } = setup();
    const [h, p] = es256(key, claims(clock)).split('.');
    await expectInvalid(verifier.verify(`${h}.${p}.${randomBytes(63).toString('base64url')}`), 'the signature does not verify');
    await expectInvalid(verifier.verify(`${h}.${p}.${randomBytes(72).toString('base64url')}`), 'the signature does not verify');
    await expectInvalid(verifier.verify(`${h}.${p}.`), 'the signature does not verify');
  });
});

describe('identity token: the claims', () => {
  test('an iss other than central_issuer_url is refused', async () => {
    const { clock, verifier } = setup();
    for (const iss of ['https://login.example.org', `${ISSUER}/`, 'https://LOGIN.example.com', undefined]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { iss }))), "iss is not the stage's issuer");
    }
  });

  test('an aud other than central_app_id is refused, a list holding it included', async () => {
    const { clock, verifier } = setup();
    for (const aud of ['mopm-gamma', 'mopm', '', [APP_ID], [APP_ID, 'other'], undefined]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { aud }))), "aud is not the stage's app id");
    }
  });

  test('a sub_kind other than user is refused', async () => {
    const { clock, verifier } = setup();
    for (const sub_kind of ['service', 'app', 'User', '', undefined]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { sub_kind }))), 'sub_kind is not user');
    }
  });

  test('a missing or empty sub is refused', async () => {
    const { clock, verifier } = setup();
    for (const sub of ['', 42, undefined]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { sub }))), 'sub is missing or empty');
    }
  });

  test('a token checked at exactly exp is refused, with no leeway, and so is one checked after it', async () => {
    const { clock, verifier } = setup();
    const jwt = es256(key, claims(clock));
    clock.advance(300_000);
    await expectInvalid(verifier.verify(jwt), 'the token has expired');
    clock.advance(1_000);
    await expectInvalid(verifier.verify(jwt), 'the token has expired');
  });

  test('a lifetime (exp - iat) over 300 seconds is refused', async () => {
    const { clock, verifier } = setup();
    await expectInvalid(verifier.verify(es256(key, claims(clock, { exp: clock.seconds + 301 }))), 'the lifetime is over 300 seconds');
    await expectInvalid(verifier.verify(es256(key, claims(clock, { iat: clock.seconds - 1 }))), 'the lifetime is over 300 seconds');
    await expectInvalid(verifier.verify(es256(key, claims(clock, { exp: clock.seconds + 86_400 }))), 'the lifetime is over 300 seconds');
  });

  test('an exp or iat that is not a number is refused', async () => {
    const { clock, verifier } = setup();
    for (const exp of [undefined, String(clock.seconds + 300), null]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { exp }))), 'exp is missing or not a number');
    }
    for (const iat of [undefined, String(clock.seconds), null]) {
      await expectInvalid(verifier.verify(es256(key, claims(clock, { iat }))), 'iat is missing or not a number');
    }
  });

  test('an exp or iat too large for a number (JSON 1e999, read as Infinity) is refused, so a token cannot be made to never expire', async () => {
    const { clock, verifier } = setup();
    const payload = (exp: string, iat: string) =>
      `{"iss":"${ISSUER}","aud":"${APP_ID}","sub":"u_0123456789","sub_kind":"user","iat":${iat},"exp":${exp}}`;
    await expectInvalid(verifier.verify(es256(key, payload('1e999', '1e999'))), 'exp is missing or not a number');
    await expectInvalid(verifier.verify(es256(key, payload(String(clock.seconds + 300), '-1e999'))), 'iat is missing or not a number');
    await expect(verifier.verify(es256(key, payload(String(clock.seconds + 300), String(clock.seconds))))).resolves.toEqual({
      iss: ISSUER,
      sub: 'u_0123456789',
    });
  });
});

describe('identity token: an unreadable key set fails closed', () => {
  test('a key set request that fails is a refusal', async () => {
    const { clock, verifier } = setup({ fail: new Error('connect ECONNREFUSED') });
    await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), 'Error: connect ECONNREFUSED');
  });

  test('a key set request that is aborted (no reply in time) is a refusal', async () => {
    const { clock, verifier } = setup({ fail: new DOMException('The operation was aborted due to timeout', 'TimeoutError') });
    await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), 'TimeoutError: The operation was aborted due to timeout');
  });

  test('a key set answered with an error status is a refusal', async () => {
    for (const status of [404, 500, 503]) {
      const { clock, verifier } = setup({ status });
      await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), `the issuer answered ${status}`);
    }
  });

  test('a key set body that is not JSON is a refusal', async () => {
    const { clock, verifier } = setup({ json: async () => JSON.parse('<html>') });
    await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), 'the body is not JSON');
  });

  test('a key set body without a keys list is a refusal', async () => {
    for (const body of [{}, { keys: 'k1' }, { keys: null }, [], 'keys', 7]) {
      const { clock, verifier } = setup({ body });
      await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), 'the body has no keys list');
    }
    const { clock, verifier } = setup({ json: async () => null });
    await expectKeySetUnreadable(verifier.verify(es256(key, claims(clock))), 'the body has no keys list');
  });
});

describe('identity token: malformed tokens', () => {
  test('a token that is not three base64url parts of JSON objects is refused before the key set is read', async () => {
    const { clock, calls, verifier } = setup();
    const good = es256(key, claims(clock));
    const [h, p, s] = good.split('.');
    const cases = [
      '',
      'a.b',
      `${good}.extra`,
      `${h}.${p}`,
      `${h}+.${p}.${s}`,
      `${h}.${p}=.${s}`,
      `${h}.${p}.${s}/`,
      `${b64u('not json')}.${p}.${s}`,
      `${h}.${b64u('{"iss":')}.${s}`,
      `${b64u([1, 2])}.${p}.${s}`,
      `${b64u('null')}.${p}.${s}`,
      `${h}.${b64u('"a string"')}.${s}`,
      `${h}.${b64u('null')}.${s}`,
      'x'.repeat(8193),
    ];
    for (const jwt of cases) await expectInvalid(verifier.verify(jwt), 'the token is malformed');
    await expectInvalid(verifier.verify(undefined as unknown as string), 'the token is malformed');
    expect(calls).toEqual([]);
  });
});
