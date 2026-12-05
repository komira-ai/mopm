import { createPublicKey, verify as cryptoVerify, type KeyObject } from 'node:crypto';
import type { CentralSettings } from '../central-settings';
import type { FetchLike } from './github';
import type { Clock } from './tokens';

/**
 * Verifies the login service's identity tokens with the app integration framework's token_verifier rules
 * (docs/design/central-login-and-notifications.md, section 3.2, "On approval", item 1): ES256 only, `typ` `JWT`, a
 * non-empty `kid` that the key set holds, `iss` equal to the stage's `central_issuer_url`, `aud` equal to its
 * `central_app_id`, `sub_kind` `user`, refused at `exp <= now` with no leeway, and `exp - iat` at most 300 seconds. The key
 * set is read from `{central_issuer_url}/.well-known/identity-jwks.json` for every token, and a key set that cannot be read
 * refuses the token (fail closed). Built on node:crypto, as the CI token verifier (oidc.ts) is.
 *
 * Nothing calls it yet: the login service's device flow (the same section) is what will.
 */

/** Where the issuer serves its identity-token keys, after `central_issuer_url`. */
export const IDENTITY_JWKS_PATH = '/.well-known/identity-jwks.json';
/** The longest lifetime (`exp - iat`) an identity token may have, in seconds. */
export const IDENTITY_TOKEN_MAX_LIFETIME_S = 300;
/** How long the key set request may take before it is abandoned (and the token refused). */
const KEY_SET_TIMEOUT_MS = 10_000;
/** A longer token is refused before it is decoded. */
const MAX_TOKEN_BYTES = 8192;
/** An ES256 signature is r and s, 32 bytes each. */
const ES256_SIGNATURE_BYTES = 64;

/** Why a token was refused: it does not pass the rules, or the key set could not be read to check it. */
export type IdentityTokenRefusal = 'token_invalid' | 'key_set_unreadable';

/** The identity token was refused; `reason` says which way. */
export class IdentityTokenError extends Error {
  override name = 'IdentityTokenError';
  constructor(
    readonly reason: IdentityTokenRefusal,
    detail: string,
  ) {
    super(`the identity token was refused: ${detail}`);
  }
}

/** Who a verified token says the caller is. */
export interface VerifiedIdentity {
  /** The issuer: the stage's `central_issuer_url`. */
  iss: string;
  /** The person's id at the issuer. */
  sub: string;
}

export interface IdentityTokenVerifierOptions {
  /** The stage's issuer and app id, from its central settings. */
  settings: Pick<CentralSettings, 'issuerUrl' | 'appId'>;
  /** How the key set is fetched (`globalThis.fetch` in the service). */
  fetchFn: FetchLike;
  now: Clock;
}

const invalid = (detail: string) => new IdentityTokenError('token_invalid', detail);

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);

/** The JSON object a base64url part holds. */
function decodePart(part: string): Record<string, unknown> {
  if (!/^[A-Za-z0-9_-]*$/.test(part)) throw invalid('the token is malformed');
  let v: unknown;
  try {
    v = JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));
  } catch {
    throw invalid('the token is malformed');
  }
  if (!isObject(v)) throw invalid('the token is malformed');
  return v;
}

export class IdentityTokenVerifier {
  private readonly issuer: string;
  private readonly appId: string;
  private readonly keySetUrl: string;
  private readonly fetchFn: FetchLike;
  private readonly now: Clock;

  constructor(o: IdentityTokenVerifierOptions) {
    this.issuer = o.settings.issuerUrl;
    this.appId = o.settings.appId;
    this.keySetUrl = `${o.settings.issuerUrl}${IDENTITY_JWKS_PATH}`;
    this.fetchFn = o.fetchFn;
    this.now = o.now;
  }

  /** The P-256 keys of the issuer's key set, by kid. A key set that cannot be fetched or has no `keys` list fails closed. */
  private async keySet(): Promise<Map<string, KeyObject>> {
    const unreadable = (why: string) => new IdentityTokenError('key_set_unreadable', `the key set at ${this.keySetUrl} could not be read: ${why}`);
    let res: Awaited<ReturnType<FetchLike>>;
    try {
      res = await this.fetchFn(this.keySetUrl, {
        method: 'GET',
        headers: { accept: 'application/json' },
        signal: AbortSignal.timeout(KEY_SET_TIMEOUT_MS),
      });
    } catch (e) {
      throw unreadable(String(e));
    }
    if (!res.ok) throw unreadable(`the issuer answered ${res.status}`);
    let body: unknown;
    try {
      body = await res.json();
    } catch {
      throw unreadable('the body is not JSON');
    }
    if (!isObject(body) || !Array.isArray(body.keys)) throw unreadable('the body has no keys list');
    const keys = new Map<string, KeyObject>();
    for (const k of body.keys as unknown[]) {
      if (!isObject(k) || k.kty !== 'EC' || k.crv !== 'P-256' || typeof k.kid !== 'string' || k.kid === '') continue;
      try {
        keys.set(k.kid, createPublicKey({ key: k as never, format: 'jwk' }));
      } catch {
        /* a key that cannot be read signs nothing here */
      }
    }
    return keys;
  }

  /** The token's issuer and subject, or an IdentityTokenError saying why it was refused. */
  async verify(jwt: string): Promise<VerifiedIdentity> {
    if (typeof jwt !== 'string' || jwt.length > MAX_TOKEN_BYTES) throw invalid('the token is malformed');
    const parts = jwt.split('.');
    if (parts.length !== 3) throw invalid('the token is malformed');
    const [h, p, s] = parts as [string, string, string];
    const header = decodePart(h);
    const claims = decodePart(p);
    if (!/^[A-Za-z0-9_-]*$/.test(s)) throw invalid('the token is malformed');

    // The algorithm is fixed here, never taken from the token's choice.
    if (header.alg !== 'ES256') throw invalid('the algorithm is not ES256');
    if (header.typ !== 'JWT') throw invalid('typ is not JWT');
    const kid = header.kid;
    if (typeof kid !== 'string' || kid === '') throw invalid('kid is missing or empty');

    const key = (await this.keySet()).get(kid);
    if (key === undefined) throw invalid(`the key id ${kid} is not in the key set`);
    const signature = Buffer.from(s, 'base64url');
    if (signature.length !== ES256_SIGNATURE_BYTES || !cryptoVerify('sha256', Buffer.from(`${h}.${p}`), { key, dsaEncoding: 'ieee-p1363' }, signature)) {
      throw invalid('the signature does not verify');
    }

    if (claims.iss !== this.issuer) throw invalid("iss is not the stage's issuer");
    if (claims.aud !== this.appId) throw invalid("aud is not the stage's app id");
    if (claims.sub_kind !== 'user') throw invalid('sub_kind is not user');
    const { sub, exp, iat } = claims;
    if (typeof sub !== 'string' || sub === '') throw invalid('sub is missing or empty');
    if (typeof exp !== 'number') throw invalid('exp is missing or not a number');
    if (typeof iat !== 'number') throw invalid('iat is missing or not a number');
    // JSON numbers are finite, so the two below are plain comparisons. No leeway: at exp itself the token is spent.
    if (exp * 1000 <= this.now().getTime()) throw invalid('the token has expired');
    if (exp - iat > IDENTITY_TOKEN_MAX_LIFETIME_S) throw invalid(`the lifetime is over ${IDENTITY_TOKEN_MAX_LIFETIME_S} seconds`);
    return { iss: this.issuer, sub };
  }
}
