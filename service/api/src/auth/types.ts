export type TokenKind = 'session' | 'api' | 'oidc';
/** `stage` may create, read and abort a group but never commit or yank one: see `Authenticator.stageToken`. */
export type TokenScope = 'publish' | 'yank' | 'stage';

export interface UserRecord {
  /** Numeric GitHub account id: the identity. The handle can change; the id cannot. */
  github_id: number;
  handle: string;
  created_at: string;
  last_login_at: string;
  /** What GitHub said at the last login: undefined when GitHub did not show it for the granted scope. */
  two_factor?: boolean;
}

/**
 * Only the SHA-256 of the secret and a short display prefix are stored; the secret itself exists once, in
 * the response that creates it.
 */
export interface TokenRecord {
  id: string;
  kind: TokenKind;
  /** The owning account; absent for an `oidc` token, which belongs to a CI identity. */
  github_id?: number;
  name: string;
  /** SHA-256 of the whole token, lowercase hex. */
  hash: string;
  /** First characters of the token, for lists and for support; never enough to use it. */
  prefix: string;
  scopes: TokenScope[];
  /** Packages the scopes apply to. For `all_current` this is the snapshot taken at creation. */
  packages: string[];
  all_current: boolean;
  /** An `oidc` token is good for exactly this version of its single package. */
  version?: string;
  /**
   * An `oidc` token minted for a configured CI publisher: the exact version of each package it may publish
   * (`packages` holds the same names). Absent on a token for a package's registered trusted publisher.
   */
  versions?: Record<string, string>;
  /** An `oidc` token minted for a configured CI publisher: the identity it acts as (`gh-repo:<repository_id>`), the owner it must match. */
  ci_owner?: string;
  /**
   * An `oidc` token minted for a CI publisher that acts for an account (`acts_for`): the CI identity it came through
   * (`gh-repo:<repository_id>`). The token's `github_id` is then the account, and `ci_owner` is absent.
   */
  acts_via?: string;
  /**
   * An `oidc` token minted by `/api/v2`'s exchange for a publisher of a namespace (a registered one, or a configured CI
   * publisher with `namespace`): that namespace. Its `packages` are full names in it, and it writes those only.
   */
  ci_namespace?: string;
  /** Session tokens only: full-strength actions need a login newer than this. */
  fresh_until?: string;
  created_at: string;
  expires_at: string;
  revoked_at?: string;
  last_used_at?: string;
  /** For an `oidc` token: the repository whose workflow earned it. */
  issued_to?: string;
}

/**
 * A login that was started and not yet finished. The caller's device_code is never stored, only its hash. A row runs one
 * upstream flow at a time: GitHub's (`github_device_code`), or the login service's (`login_device_code`) until the login service
 * approves a person not linked yet, when the row runs GitHub's flow to link them (`login` and `github_device_code`).
 */
export interface DeviceLoginRecord {
  /** SHA-256 of the device code handed to the CLI. */
  id: string;
  /** GitHub's own device code: server side only. */
  github_device_code?: string;
  /** The login service's own device code, while the row runs its flow: server side only. */
  login_device_code?: string;
  /** The person the login service approved, `<iss>#<sub>` of the verified identity token, whom GitHub's flow on the row links. */
  login?: string;
  client: string;
  created_at: string;
  expires_at: string;
  interval: number;
  last_polled_at?: string;
  /** A device flow that registers an organization namespace (not a login): the namespace string it was started for. */
  org_namespace?: string;
  /** With `org_namespace`: the GitHub id of the account that started it, the only one that may poll it. */
  account_id?: number;
}

/** What the link's update writes on a device row (AuthStore.setDeviceLink). */
export interface DeviceLinkUpdate {
  /** `<iss>#<sub>` of the verified identity token. */
  login: string;
  github_device_code: string;
  expires_at: string;
  interval: number;
  last_polled_at: string;
}

/**
 * Registered by a package owner: this CI identity may publish this package. Matching is on GitHub's numeric
 * ids (a repository renamed or re-created under the same name does not match), never on names alone.
 */
export interface TrustedPublisher {
  /** Unique within the package. */
  id: string;
  name: string;
  repository_id: string;
  repository_owner_id: string;
  /** Workflow file path in the repository, e.g. `.github/workflows/release.yml`. */
  workflow: string;
  /** When set, the job must run in this deployment environment. */
  environment?: string;
  /** The git ref the job must run on. Absent means `refs/heads/main` (DEFAULT_TRUSTED_REF): a branch or tag is never trusted by default. */
  ref?: string;
  /** The event that started the workflow. Absent means `push` or `workflow_dispatch` (ALLOWED_EVENTS); set, it must equal the claim. */
  event_name?: string;
  added_by: number;
  added_at: string;
}

/**
 * A person of the login service linked to a GitHub account (docs/design/central-login-and-notifications.md, section 3.3). The
 * person is `<iss>#<sub>` of a verified identity token; the account is mopm's own key, GitHub's numeric id.
 */
export interface LoginLink {
  /** `<iss>#<sub>`. */
  login: string;
  github_id: number;
  linked_at: string;
}

/**
 * What a link answers, by the table of section 3.3:
 * - `linked`: the person and the account were both free; the link is written.
 * - `same`: the two are already linked to each other; nothing is written.
 * - `github_linked_elsewhere`: the account is linked to another person; nothing is written.
 * - `person_linked`: the person is linked to another account (`github_id`); nothing is written. When both hold, this one is
 *   answered: the person's own link is what a sign-in looks up.
 */
export type LinkOutcome =
  | { outcome: 'linked' }
  | { outcome: 'same' }
  | { outcome: 'github_linked_elsewhere' }
  | { outcome: 'person_linked'; github_id: number };

/** Persistence for the auth layer. The memory adapter defines the rules; the DynamoDB adapter keeps them (test/auth-store.test.ts runs one suite over both). */
export interface AuthStore {
  /** Insert or update by github_id, keeping created_at and the row's link (`login`, live or removed); returns the stored row. */
  upsertUser(github_id: number, handle: string, now: string, two_factor?: boolean): Promise<UserRecord>;
  getUser(github_id: number): Promise<UserRecord | undefined>;

  putToken(rec: TokenRecord): Promise<void>;
  getTokenByHash(hash: string): Promise<TokenRecord | undefined>;
  /** One token of one account by id; another account's token is not found. (The DynamoDB adapter reads its by-account index.) */
  getUserToken(github_id: number, id: string): Promise<TokenRecord | undefined>;
  /** Every token of the account, any kind or state. */
  listTokens(github_id: number): Promise<TokenRecord[]>;
  /** By the token's hash (the key). Idempotent: a token that is already revoked keeps its first revoked_at. */
  revokeToken(hash: string, at: string): Promise<void>;
  touchToken(hash: string, at: string): Promise<void>;

  putDeviceLogin(rec: DeviceLoginRecord): Promise<void>;
  getDeviceLogin(id: string): Promise<DeviceLoginRecord | undefined>;
  setDevicePolled(id: string, at: string, interval: number): Promise<void>;
  /**
   * The login service approved a person not linked yet: the row now runs GitHub's flow for them. Writes `link`'s members and
   * drops the login service's device code. A row that is gone or consumed takes nothing.
   */
  setDeviceLink(id: string, link: DeviceLinkUpdate): Promise<void>;
  deleteDeviceLogin(id: string): Promise<void>;

  addTrustedPublisher(tp: TrustedPublisher): Promise<void>;
  listTrustedPublishers(name: string): Promise<TrustedPublisher[]>;
  removeTrustedPublisher(name: string, id: string): Promise<void>;

  /**
   * Claim a one-time key (a CI token's jti, hashed): true for the first caller, false for every later one, atomically.
   * `expires_at` is when the row may be forgotten (DynamoDB TTL removes it lazily; until then the key stays claimed).
   * Used rows are never deleted by this port.
   */
  claimOnce(key: string, expires_at: string): Promise<boolean>;

  /** The live link of a person; a removed one is absent. */
  getLoginLink(login: string): Promise<LoginLink | undefined>;
  /**
   * Link a person to an account whose `users` row exists (the caller upserts the user first; an account without one is an
   * error). The link row and the user's `login` are written together, only while neither has a live link; a removed link
   * counts as absent. Of two links of one person or of one account at once, one is written and the other answers by the
   * rows it then finds.
   */
  linkLogin(login: string, github_id: number, at: string): Promise<LinkOutcome>;
  /**
   * An operator's removal: marks the person's link row and the user's `login` removed, when and by whom, together. Nothing is
   * deleted: the rows stay as the record, and both count as absent from then on. `not_linked` when the person has no live link.
   */
  removeLoginLink(login: string, removed_by: string, at: string): Promise<'removed' | 'not_linked'>;
}
