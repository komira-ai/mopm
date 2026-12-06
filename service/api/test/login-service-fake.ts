import { generateKeyPairSync, sign, type KeyObject } from 'node:crypto';
import type { FetchLike } from '../src/auth';
import type { TestClock } from './auth-helpers';

/**
 * A fake of the environment's login service, as far as mopm's device login uses it: `POST /device/authorize`,
 * `POST /device/token`, `POST /v1/identity/token`, the logout and the identity key set. No network.
 */

export const ISSUER = 'https://login.example.com';
export const APP_ID = 'app_mopm_beta';
export const ORG_ID = 'org_0001';
/** The person the fake's identity tokens name. */
export const SUB = 'u_0123456789';
export const PERSON = `${ISSUER}#${SUB}`;
export const ACCESS_SESSION = 'ls_access_session_secret';
export const REFRESH_TOKEN = 'ls_refresh_token_secret';
export const LOGIN_DEVICE_CODE = 'ls-device-code-0123456789abcdef';

export interface EcKey {
  kid: string;
  privateKey: KeyObject;
  jwk: Record<string, unknown>;
}
export function ecKey(kid: string): EcKey {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  return { kid, privateKey, jwk: { ...(publicKey.export({ format: 'jwk' }) as Record<string, unknown>), kid } };
}

const b64u = (v: unknown) => Buffer.from(JSON.stringify(v)).toString('base64url');

/** An ES256 identity token signed by `key`. */
export function identityToken(key: EcKey, claims: Record<string, unknown>): string {
  const h = b64u({ alg: 'ES256', typ: 'JWT', kid: key.kid });
  const p = b64u(claims);
  const sig = sign('sha256', Buffer.from(`${h}.${p}`), { key: key.privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  return `${h}.${p}.${sig}`;
}

export const KEY = ecKey('k1');

/** A reply of the fake: a status and a body, or `silent` (no reply: the call's signal fires, as at 10 seconds). */
export type FakeReply = { status: number; body: unknown } | 'silent';

export interface FakeLoginServiceState {
  authorize: FakeReply;
  /** What the next polls of `/device/token` answer: shift()ed in order; the last repeats. */
  tokenScript: FakeReply[];
  /** The identity token's reply; by default a good token for SUB, issued at the clock's now. */
  identity: (clock: TestClock) => FakeReply;
  keySet: FakeReply;
  logout: FakeReply;
  calls: Array<{ url: string; method: string; headers: Record<string, string>; body?: string; signal?: AbortSignal }>;
}

export const approvedReply: FakeReply = {
  status: 200,
  body: { access_token: ACCESS_SESSION, refresh_token: REFRESH_TOKEN, device_id: 'dev_1', approver_public_key: null, expires_in: 3600 },
};
export const tokenError = (error: string): FakeReply => ({ status: 400, body: { error } });

/** The claims of a good identity token for SUB at `clock`. */
export const goodIdentityClaims = (clock: TestClock, over: Record<string, unknown> = {}) => ({
  iss: ISSUER,
  aud: APP_ID,
  sub: SUB,
  sub_kind: 'user',
  org: ORG_ID,
  iat: clock.seconds,
  exp: clock.seconds + 300,
  ...over,
});

export function fakeLoginService(clock: TestClock, over: Partial<FakeLoginServiceState> = {}) {
  const state: FakeLoginServiceState = {
    authorize: {
      status: 200,
      body: {
        device_code: LOGIN_DEVICE_CODE,
        user_code: 'BCDF-GHJK',
        verification_uri: 'https://hub.example.com/device',
        verification_uri_complete: 'https://hub.example.com/device?user_code=BCDF-GHJK',
        expires_in: 300,
        interval: 5,
      },
    },
    tokenScript: [approvedReply],
    identity: (c) => ({ status: 200, body: { token: identityToken(KEY, goodIdentityClaims(c)) } }),
    keySet: { status: 200, body: { keys: [KEY.jwk] } },
    logout: { status: 200, body: {} },
    calls: [],
    ...over,
  };
  const fetchFn: FetchLike = async (url, init) => {
    state.calls.push({ url, ...init });
    const path = url.slice(ISSUER.length);
    const reply: FakeReply =
      path === '/device/authorize'
        ? state.authorize
        : path === '/device/token'
          ? state.tokenScript.length > 1
            ? state.tokenScript.shift()!
            : state.tokenScript[0]!
          : path === '/v1/identity/token'
            ? state.identity(clock)
            : path === '/.well-known/identity-jwks.json'
              ? state.keySet
              : path === '/v1/logout'
                ? state.logout
                : { status: 404, body: {} };
    if (reply === 'silent') throw new DOMException('The operation was aborted due to timeout', 'TimeoutError');
    return { ok: reply.status >= 200 && reply.status < 300, status: reply.status, json: async () => reply.body };
  };
  /** The calls to one path of the fake. */
  const callsTo = (path: string) => state.calls.filter((c) => c.url === `${ISSUER}${path}`);
  return { state, fetchFn, callsTo };
}
