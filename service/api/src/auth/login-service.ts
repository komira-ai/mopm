import type { FetchLike } from './github';

/**
 * The environment's login service, as far as mopm's device login needs it (docs/design/central-login-and-notifications.md,
 * section 3.2): its device login (`POST /device/authorize`, `POST /device/token`), a person's identity token for this stage's
 * app (`POST /v1/identity/token`) and the logout that ends the access session. Every call gives up after 10 seconds, and every
 * failure (no reply, an error status, a reply it cannot read, an error code the poll does not map) is LoginServiceUnavailable.
 * The refresh token of an approval is never read.
 */

/** How long one call may take before it is abandoned. */
export const LOGIN_SERVICE_TIMEOUT_MS = 10_000;
/** What the login service's approval page shows for a mopm device login; no text of the client goes with it. */
export const LOGIN_SERVICE_DEVICE_LABEL = 'mopm';

const AUTHORIZE_PATH = '/device/authorize';
const TOKEN_PATH = '/device/token';
const IDENTITY_TOKEN_PATH = '/v1/identity/token';
const LOGOUT_PATH = '/v1/logout';
const DEVICE_CODE_GRANT = 'urn:ietf:params:oauth:grant-type:device_code';
const UA = 'mopm-registry';

export interface LoginServiceDeviceStart {
  device_code: string;
  user_code: string;
  verification_uri: string;
  expires_in: number;
  interval: number;
}

/** One poll of the login service's device login; `ok` carries the access session of an approval. */
export type LoginServicePoll =
  | { kind: 'pending' }
  | { kind: 'slow_down' }
  | { kind: 'denied' }
  | { kind: 'expired' }
  | { kind: 'ok'; access_token: string };

/** The login service could not be reached, gave no reply in time, or answered something mopm cannot use. */
export class LoginServiceUnavailable extends Error {
  override name = 'LoginServiceUnavailable';
  constructor(
    message: string,
    /** The login service's HTTP status, when it answered one. */
    readonly status?: number,
  ) {
    super(message);
  }
}

export interface LoginServiceApi {
  startDeviceLogin(): Promise<LoginServiceDeviceStart>;
  pollDeviceLogin(deviceCode: string): Promise<LoginServicePoll>;
  /** A person's identity token for `appName` of `orgId`, with the access session of an approval as the bearer. */
  identityToken(accessToken: string, app: { appName: string; orgId: string }): Promise<string>;
  /** Ends the access session. */
  logout(accessToken: string): Promise<void>;
}

export interface HttpLoginServiceOptions {
  /** The stage's `central_issuer_url`. */
  issuerUrl: string;
  fetchFn: FetchLike;
  /** The signal that abandons a call after `ms`; `AbortSignal.timeout` unless a test gives another. */
  timeout?: (ms: number) => AbortSignal;
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);

export class HttpLoginService implements LoginServiceApi {
  private readonly issuer: string;
  private readonly fetchFn: FetchLike;
  private readonly timeout: (ms: number) => AbortSignal;

  constructor(o: HttpLoginServiceOptions) {
    this.issuer = o.issuerUrl;
    this.fetchFn = o.fetchFn;
    this.timeout = o.timeout ?? ((ms) => AbortSignal.timeout(ms));
  }

  /** One POST; the answer, or LoginServiceUnavailable when there is none in time. */
  private async post(path: string, o: { bearer?: string; body?: unknown }) {
    const headers: Record<string, string> = { accept: 'application/json', 'user-agent': UA };
    if (o.body !== undefined) headers['content-type'] = 'application/json';
    if (o.bearer !== undefined) headers.authorization = `Bearer ${o.bearer}`;
    try {
      return await this.fetchFn(`${this.issuer}${path}`, {
        method: 'POST',
        headers,
        ...(o.body !== undefined ? { body: JSON.stringify(o.body) } : {}),
        signal: this.timeout(LOGIN_SERVICE_TIMEOUT_MS),
      });
    } catch (e) {
      throw new LoginServiceUnavailable(`the login service could not be reached at ${path}: ${(e as Error)?.name}`);
    }
  }

  /** The JSON object of an answer, or LoginServiceUnavailable. */
  private async object(res: Awaited<ReturnType<FetchLike>>, path: string): Promise<Record<string, unknown>> {
    let body: unknown;
    try {
      body = await res.json();
    } catch {
      body = undefined;
    }
    if (!isObject(body)) throw new LoginServiceUnavailable(`the login service answered an unusable reply at ${path}`);
    return body;
  }

  private static failed(res: { status: number }, path: string) {
    return new LoginServiceUnavailable(`the login service answered ${res.status} at ${path}`, res.status);
  }

  async startDeviceLogin(): Promise<LoginServiceDeviceStart> {
    const res = await this.post(AUTHORIZE_PATH, { body: { device_label: LOGIN_SERVICE_DEVICE_LABEL } });
    if (!res.ok) throw HttpLoginService.failed(res, AUTHORIZE_PATH);
    const { device_code, user_code, verification_uri, expires_in, interval } = await this.object(res, AUTHORIZE_PATH);
    if (typeof device_code !== 'string' || typeof user_code !== 'string' || typeof verification_uri !== 'string' || typeof expires_in !== 'number' || typeof interval !== 'number') {
      throw new LoginServiceUnavailable(`the login service answered an unusable reply at ${AUTHORIZE_PATH}`);
    }
    return { device_code, user_code, verification_uri, expires_in, interval };
  }

  async pollDeviceLogin(deviceCode: string): Promise<LoginServicePoll> {
    const res = await this.post(TOKEN_PATH, { body: { grant_type: DEVICE_CODE_GRANT, device_code: deviceCode } });
    // The login service answers its errors as `400 {error}`: any other error status is the service failing.
    if (!res.ok && res.status !== 400) throw HttpLoginService.failed(res, TOKEN_PATH);
    const b = await this.object(res, TOKEN_PATH);
    if (res.ok) {
      if (typeof b.access_token !== 'string' || b.access_token === '') throw new LoginServiceUnavailable(`the login service answered an unusable reply at ${TOKEN_PATH}`);
      return { kind: 'ok', access_token: b.access_token };
    }
    switch (b.error) {
      case 'authorization_pending':
        return { kind: 'pending' };
      case 'slow_down':
        return { kind: 'slow_down' };
      case 'access_denied':
        return { kind: 'denied' };
      case 'expired_token':
        return { kind: 'expired' };
      default:
        // invalid_request, and any code this mapping does not name.
        throw new LoginServiceUnavailable(`the login service refused the device poll: ${String(b.error)}`);
    }
  }

  async identityToken(accessToken: string, app: { appName: string; orgId: string }): Promise<string> {
    const res = await this.post(IDENTITY_TOKEN_PATH, { bearer: accessToken, body: { appName: app.appName, orgId: app.orgId } });
    if (!res.ok) throw HttpLoginService.failed(res, IDENTITY_TOKEN_PATH);
    const { token } = await this.object(res, IDENTITY_TOKEN_PATH);
    if (typeof token !== 'string' || token === '') throw new LoginServiceUnavailable(`the login service answered an unusable reply at ${IDENTITY_TOKEN_PATH}`);
    return token;
  }

  async logout(accessToken: string): Promise<void> {
    const res = await this.post(LOGOUT_PATH, { bearer: accessToken });
    if (!res.ok) throw HttpLoginService.failed(res, LOGOUT_PATH);
  }
}
