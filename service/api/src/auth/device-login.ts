import type { CentralSettings } from '../central-settings';
import type { DeviceLink, DevicePollResponseReason } from '../gen/registry-v2';
import { AuthError } from './errors';
import { GitHubUnavailable, type GitHubApi, type GitHubDeviceStart, type GitHubPoll } from './github';
import { IdentityTokenError, type IdentityTokenVerifier, type VerifiedIdentity } from './identity-token';
import { LoginServiceUnavailable, type LoginServiceApi } from './login-service';
import { ensureUserNamespace, type NamespaceStore } from './namespaces';
import { hashToken, mintToken, newId, SESSION_FRESH_MS, type Clock } from './tokens';
import type { AuthStore, DeviceLoginRecord, UserRecord } from './types';

/** The approval page expires in ten minutes (spec), whatever GitHub allows. */
export const DEVICE_LOGIN_TTL_S = 600;
export const MIN_POLL_INTERVAL_S = 5;
/** The OAuth scope a login asks for: `read:user`, for the account and its two-factor flag. */
export const DEFAULT_GITHUB_SCOPE = 'read:user';
const SLOW_DOWN_STEP_S = 5;
/** The `sign_in` value that asks for the login service's flow. */
export const SIGN_IN_LOGIN_SERVICE = 'login_service';
/** A session minted through the login service lives 14 days, the login service's own session lifetime. */
export const LOGIN_SERVICE_SESSION_DAYS = 14;
const DAY_MS = 86_400_000;

/** What a device flow answers its client while GitHub has no token to give: the login poll and the organization registration poll both. */
export type DeviceWait = { status: 'pending'; interval: number } | { status: 'expired' } | { status: 'denied' };

/** The 503 of the login service failing: `unavailable`. Any other error passes. */
async function callLoginService<T>(f: () => Promise<T>): Promise<T> {
  try {
    return await f();
  } catch (e) {
    if (e instanceof LoginServiceUnavailable) throw new AuthError('unavailable', 'The registry is temporarily unavailable.', { service: 'login service' });
    throw e;
  }
}

const deviceCodeUnknown = () => new AuthError('device_code_unknown', 'The device code is not recognised.');

/** The 503 of GitHub failing: `unavailable`. Any other error passes. */
export async function callGitHub<T>(f: () => Promise<T>): Promise<T> {
  try {
    return await f();
  } catch (e) {
    if (e instanceof GitHubUnavailable) throw new AuthError('unavailable', 'The registry is temporarily unavailable.', { service: 'GitHub' });
    throw e;
  }
}

export interface DeviceStore {
  store: AuthStore;
  now: Clock;
}

/**
 * Store a device row for the GitHub flow `gh` just started and hand back our own device code: the row keeps GitHub's code and the
 * hash of ours, so a leaked client log cannot be polled at GitHub. The row lives `DEVICE_LOGIN_TTL_S` at most, whatever GitHub allows.
 */
export async function storeDeviceFlow(d: DeviceStore, gh: GitHubDeviceStart, row: { client: string } & Partial<Pick<DeviceLoginRecord, 'org_namespace' | 'account_id'>>): Promise<DeviceStart> {
  return storeUpstreamFlow(d, gh, { ...row, github_device_code: gh.device_code });
}

/**
 * Store a device row for an upstream flow (GitHub's or the login service's) that `up` just started, with `row`'s members, and
 * hand back our own device code. The row lives `DEVICE_LOGIN_TTL_S` at most, and keeps the 5-second floor on the interval.
 */
async function storeUpstreamFlow(
  d: DeviceStore,
  up: GitHubDeviceStart,
  row: Pick<DeviceLoginRecord, 'client' | 'github_device_code' | 'login_device_code' | 'org_namespace' | 'account_id'>,
): Promise<DeviceStart> {
  const now = d.now();
  const expires_in = Math.min(up.expires_in, DEVICE_LOGIN_TTL_S);
  const interval = Math.max(up.interval, MIN_POLL_INTERVAL_S);
  const device_code = newId('dev') + newId('x').slice(2);
  await d.store.putDeviceLogin({
    ...row,
    id: hashToken(device_code),
    created_at: now.toISOString(),
    expires_at: new Date(now.getTime() + expires_in * 1000).toISOString(),
    interval,
  });
  return { device_code, user_code: up.user_code, verification_uri: up.verification_uri, expires_in, interval };
}

/** The row of a device code the client sent, or `device_code_unknown`. */
export async function findDeviceRow(store: AuthStore, code: unknown): Promise<DeviceLoginRecord> {
  if (typeof code !== 'string' || code.length < 16 || code.length > 200) throw deviceCodeUnknown();
  const row = await store.getDeviceLogin(hashToken(code));
  if (!row) throw deviceCodeUnknown();
  return row;
}

/**
 * One poll of a device row in GitHub's flow: expiry, the interval the client must keep (polling faster is answered without asking
 * GitHub and slows the client down), then GitHub's answer. A finished flow (denied, expired) deletes the row. `{access_token}` is
 * GitHub's token for an approved flow; the row is left for the caller to delete once it has used the token. A row with no GitHub
 * device code is not in GitHub's flow: `device_code_unknown`.
 */
export async function advanceDeviceFlow(d: DeviceStore & { github: GitHubApi }, row: DeviceLoginRecord): Promise<DeviceWait | { access_token: string }> {
  const code = row.github_device_code;
  if (code === undefined) throw deviceCodeUnknown();
  return advanceUpstream(d, row, () => callGitHub(() => d.github.pollDeviceFlow(code)));
}

/** advanceDeviceFlow's rules with the upstream poll `poll` (GitHub's, or the login service's, whose answers have the same kinds). */
async function advanceUpstream(d: DeviceStore, row: DeviceLoginRecord, poll: () => Promise<GitHubPoll>): Promise<DeviceWait | { access_token: string }> {
  const { id } = row;
  const now = d.now();
  if (Date.parse(row.expires_at) <= now.getTime()) {
    await d.store.deleteDeviceLogin(id);
    return { status: 'expired' };
  }
  if (row.last_polled_at && now.getTime() - Date.parse(row.last_polled_at) < row.interval * 1000) {
    const interval = row.interval + SLOW_DOWN_STEP_S;
    await d.store.setDevicePolled(id, now.toISOString(), interval);
    return { status: 'pending', interval };
  }
  await d.store.setDevicePolled(id, now.toISOString(), row.interval);

  const r = await poll();
  switch (r.kind) {
    case 'pending':
      return { status: 'pending', interval: row.interval };
    case 'slow_down': {
      const interval = Math.max(r.interval ?? 0, row.interval + SLOW_DOWN_STEP_S);
      await d.store.setDevicePolled(id, now.toISOString(), interval);
      return { status: 'pending', interval };
    }
    case 'denied':
      await d.store.deleteDeviceLogin(id);
      return { status: 'denied' };
    case 'expired':
      await d.store.deleteDeviceLogin(id);
      return { status: 'expired' };
    case 'ok':
      return { access_token: r.access_token };
  }
}

/**
 * The stage's hook into its environment's login service (docs/design/central-login-and-notifications.md, section 3.2): present
 * only when the stage has a `central` block. Its flow runs only while `settings.signIn` is `on`.
 */
export interface DeviceLoginCentral {
  settings: CentralSettings;
  /** The stage's app name in the environment's registry (`mopm-beta`, `mopm-gamma`, `mopm`), for the identity token. */
  appName: string;
  loginService: LoginServiceApi;
  verifier: Pick<IdentityTokenVerifier, 'verify'>;
}

export interface DeviceLoginConfig {
  store: AuthStore;
  /** Where the account's user namespace is made at login (docs/design/namespaces.md 2.1). */
  namespaces: NamespaceStore;
  github: GitHubApi;
  /**
   * Refuse a login whose GitHub account does not have two-factor authentication on. A LEAN pending the CEO:
   * defaults ON. It fails closed: if GitHub does not show the field, the login is denied.
   */
  require2fa?: boolean;
  /**
   * OAuth scope to request. Default `read:user`; see github.ts.
   */
  githubScope?: string;
  /** The lifetime of a session minted through GitHub's flow; default 30 days. */
  sessionTtlDays?: number;
  /** The login service's flow; absent on a stage without a `central` block, where every start runs GitHub's flow. */
  central?: DeviceLoginCentral;
  /** Where the log lines go, one object each; default one JSON line on standard output. */
  log?: (line: Record<string, unknown>) => void;
  now?: Clock;
}

export interface DeviceStart {
  device_code: string;
  user_code: string;
  verification_uri: string;
  expires_in: number;
  interval: number;
}

/** The start body: `sign_in` is optional, the flows the client can show besides GitHub's. */
export interface DeviceStartInput {
  client: string;
  sign_in?: unknown;
}

/** Why a login was denied (`reason` on `denied`): the values of the spec's `DevicePollResponse.reason`. */
export type DeviceDenialReason = DevicePollResponseReason;

/** The second code of a link (`link` on `pending`): where the person enters it to link their GitHub account, and for how long. */
export type DeviceLinkCode = DeviceLink;

export type DevicePoll =
  | { status: 'pending'; interval: number; link?: DeviceLinkCode }
  | { status: 'expired' }
  | { status: 'denied'; reason?: DeviceDenialReason }
  | {
      status: 'approved';
      token: string;
      token_kind: 'session';
      expires_at: string;
      fresh_until: string;
      handle: string;
      /** The account's user namespace, when this login made it or already held it. */
      namespace?: string;
    };

/**
 * Whether a start body's `sign_in` asks for the login service's flow: a list that holds `login_service`. Anything else, a value
 * it does not know or a `sign_in` that is not a list, asks for nothing, as the registry has always ignored members it does not
 * know.
 */
const asksLoginService = (sign_in: unknown): boolean => Array.isArray(sign_in) && sign_in.includes(SIGN_IN_LOGIN_SERVICE);

const LOGIN_UNAVAILABLE: DevicePoll = { status: 'denied', reason: 'login_unavailable' };

export class DeviceLogin {
  private readonly store: AuthStore;
  private readonly namespaces: NamespaceStore;
  private readonly github: GitHubApi;
  private readonly require2fa: boolean;
  private readonly scope: string;
  private readonly sessionTtlMs: number;
  private readonly central: DeviceLoginCentral | undefined;
  private readonly log: (line: Record<string, unknown>) => void;
  private readonly now: Clock;

  constructor(c: DeviceLoginConfig) {
    this.store = c.store;
    this.namespaces = c.namespaces;
    this.github = c.github;
    this.require2fa = c.require2fa ?? true;
    this.scope = c.githubScope ?? DEFAULT_GITHUB_SCOPE;
    this.sessionTtlMs = (c.sessionTtlDays ?? 30) * DAY_MS;
    this.central = c.central;
    this.log = c.log ?? ((line) => console.log(JSON.stringify(line)));
    this.now = c.now ?? (() => new Date());
  }

  /** The login service's flow, while the stage has it on. */
  private centralOn(): DeviceLoginCentral | undefined {
    return this.central?.settings.signIn === 'on' ? this.central : undefined;
  }

  /**
   * The login service's flow runs when the stage's `central_sign_in` is on and `sign_in` holds `login_service`; every other start
   * runs GitHub's flow. One log line per start names the flow.
   */
  async start(input: DeviceStartInput): Promise<DeviceStart> {
    const client = input?.client;
    if (typeof client !== 'string' || client.length < 1 || client.length > 80) {
      throw new AuthError('invalid_request', 'The request is not valid: client must be 1 to 80 characters.', { detail: 'client must be 1 to 80 characters' });
    }
    const asked = asksLoginService(input.sign_in);
    const central = asked ? this.centralOn() : undefined;
    this.log({ level: 'info', msg: 'device login started', flow: central ? 'login_service' : 'github', client });
    const d = { store: this.store, now: this.now };
    if (central) {
      const up = await callLoginService(() => central.loginService.startDeviceLogin());
      return storeUpstreamFlow(d, up, { client, login_device_code: up.device_code });
    }
    const gh = await callGitHub(() => this.github.startDeviceFlow(this.scope));
    return storeDeviceFlow(d, gh, { client });
  }

  async poll(input: { device_code: string }): Promise<DevicePoll> {
    const login = await findDeviceRow(this.store, input?.device_code);
    // A code of an organization registration is not a login: it never makes a session.
    if (login.org_namespace !== undefined) throw deviceCodeUnknown();
    if (login.login_device_code !== undefined) return this.pollLoginService(login, login.login_device_code);
    const id = login.id;
    const now = this.now();
    const r = await advanceDeviceFlow({ store: this.store, github: this.github, now: this.now }, login);
    if (!('access_token' in r)) return r.status === 'denied' ? { status: 'denied', reason: 'github_denied' } : r;

    const gh = await callGitHub(() => this.github.getUser(r.access_token));
    // The login is over at GitHub: the row goes, and GitHub's token, never stored, is used once more below and dropped.
    await this.store.deleteDeviceLogin(id);
    if (this.require2fa && gh.two_factor !== true) {
      return { status: 'denied', reason: 'two_factor_required' };
    }
    const iso = now.toISOString();
    const user = await this.store.upsertUser(gh.id, gh.login, iso, gh.two_factor);
    if (login.login === undefined) return this.approve(user, login.client, now, this.sessionTtlMs);

    // GitHub's flow of a link (section 3.3): the person the login service approved, and this GitHub account.
    const linked = await this.store.linkLogin(login.login, gh.id, iso);
    switch (linked.outcome) {
      case 'linked':
      case 'same':
        return this.approve(user, login.client, now, LOGIN_SERVICE_SESSION_DAYS * DAY_MS);
      case 'github_linked_elsewhere':
        return { status: 'denied', reason: 'github_linked_elsewhere' };
      case 'person_linked':
        // The person was linked to another account meanwhile: a sign-in of the person is a sign-in of that account.
        return this.approve(await this.linkedUser(login.login, linked.github_id), login.client, now, LOGIN_SERVICE_SESSION_DAYS * DAY_MS);
    }
  }

  /**
   * One poll of a row in the login service's flow: its answers mapped as section 3.2's table says, the row's expiry and interval
   * kept as GitHub's are. A row of a stage whose login service flow is off now ends as expired.
   */
  private async pollLoginService(row: DeviceLoginRecord, code: string): Promise<DevicePoll> {
    const central = this.centralOn();
    if (!central) {
      await this.store.deleteDeviceLogin(row.id);
      return { status: 'expired' };
    }
    const r = await advanceUpstream({ store: this.store, now: this.now }, row, () => callLoginService(() => central.loginService.pollDeviceLogin(code)));
    if (!('access_token' in r)) return r.status === 'denied' ? { status: 'denied', reason: 'login_denied' } : r;
    return this.redeemed(row, r.access_token, central);
  }

  /**
   * The login service approved, and redeemed its approval: it gives the access session once. The identity token is asked with it,
   * the session is ended, and neither it nor the refresh token is kept. A failure from here on ends the row with `denied`,
   * reason `login_unavailable`: the person signs in again.
   */
  private async redeemed(row: DeviceLoginRecord, session: string, central: DeviceLoginCentral): Promise<DevicePoll> {
    const now = this.now();
    let who: VerifiedIdentity;
    try {
      let token: string;
      try {
        token = await central.loginService.identityToken(session, { appName: central.appName, orgId: central.settings.organizationId });
      } finally {
        await this.endSession(central, session);
      }
      who = await central.verifier.verify(token);
    } catch (e) {
      if (!(e instanceof LoginServiceUnavailable || e instanceof IdentityTokenError)) throw e;
      return this.loginUnavailable(row, e instanceof LoginServiceUnavailable ? 'identity_token' : 'verify', e);
    }
    const login = `${who.iss}#${who.sub}`;
    const link = await this.store.getLoginLink(login);
    if (link) {
      await this.store.deleteDeviceLogin(row.id);
      return this.approve(await this.linkedUser(login, link.github_id), row.client, now, LOGIN_SERVICE_SESSION_DAYS * DAY_MS);
    }

    // Not linked: GitHub's device flow runs on the same row, and the person enters its code to link their account.
    let gh: GitHubDeviceStart;
    try {
      gh = await this.github.startDeviceFlow(this.scope);
    } catch (e) {
      if (!(e instanceof GitHubUnavailable)) throw e;
      return this.loginUnavailable(row, 'github_start', e);
    }
    const expires_in = Math.min(gh.expires_in, DEVICE_LOGIN_TTL_S);
    const interval = Math.max(gh.interval, MIN_POLL_INTERVAL_S);
    await this.store.setDeviceLink(row.id, {
      login,
      github_device_code: gh.device_code,
      expires_at: new Date(now.getTime() + expires_in * 1000).toISOString(),
      interval,
      last_polled_at: now.toISOString(),
    });
    return { status: 'pending', interval, link: { verification_uri: gh.verification_uri, user_code: gh.user_code, expires_in } };
  }

  /** Ends the access session at the login service. A logout that fails is logged and changes no answer. */
  private async endSession(central: DeviceLoginCentral, session: string): Promise<void> {
    try {
      await central.loginService.logout(session);
    } catch (e) {
      this.log({ level: 'warn', msg: 'device login: ending the login service session failed', error: String(e) });
    }
  }

  private async loginUnavailable(row: DeviceLoginRecord, step: string, e: Error): Promise<DevicePoll> {
    this.log({ level: 'error', msg: 'device login: the login service sign-in failed after its approval was redeemed', step, error: String(e) });
    await this.store.deleteDeviceLogin(row.id);
    return LOGIN_UNAVAILABLE;
  }

  /** The `users` row of the account a person is linked to. A link is written only for an account that has one. */
  private async linkedUser(login: string, github_id: number): Promise<UserRecord> {
    const user = await this.store.getUser(github_id);
    if (!user) throw new Error(`login ${login} is linked to account ${github_id}, which has no users row`);
    return user;
  }

  /** A session for `user`, its user namespace made when missing, and today's approved answer. */
  private async approve(user: UserRecord, client: string, now: Date, ttlMs: number): Promise<DevicePoll> {
    const iso = now.toISOString();
    // The user namespace: made, already held, or none (taken by another id, reserved, outside the grammar). None never
    // stops the login: the account can still publish in organization namespaces. A store failure fails the login, as a
    // failing user upsert does: the person logs in again, and the next login makes the namespace.
    const ns = await ensureUserNamespace(this.namespaces, user.github_id, user.handle, iso);
    const m = await mintToken(this.store, {
      kind: 'session',
      github_id: user.github_id,
      name: `login (${client})`,
      scopes: [],
      packages: [],
      all_current: false,
      fresh_until: new Date(now.getTime() + SESSION_FRESH_MS).toISOString(),
      created_at: iso,
      expires_at: new Date(now.getTime() + ttlMs).toISOString(),
    });
    return {
      status: 'approved',
      token: m.secret,
      token_kind: 'session',
      expires_at: m.record.expires_at,
      fresh_until: m.record.fresh_until!,
      handle: user.handle,
      ...(ns.status === 'created' || ns.status === 'held' ? { namespace: ns.namespace } : {}),
    };
  }
}
