import {
  type AccountNotices,
  Authenticator,
  authTablesFor,
  CI_PUBLISHERS_ENV,
  parseCiPublishers,
  DeviceLogin,
  type DeviceLoginCentral,
  DynamoAuthStore,
  DynamoNamespaceStore,
  type FetchLike,
  GithubJwtVerifier,
  HttpGitHubApi,
  HttpLoginService,
  IdentityTokenVerifier,
  type NamespaceAccess,
  OrgMembers,
  OrgRegistration,
  OidcExchange,
  ownedPackagesFrom,
  StageNotices,
  TokenService,
} from '../auth';
import { DynamoStore, tablesFor, type DocClient } from '../dynamo-store';
import { centralAppName, NOT_HOOKED_IN, readCentral, type Central } from '../central-settings';
import { publishTablesFor } from '../publish/dynamo-publish-store';
import { SqsQueue, type AwsOptions } from '../publish/aws';
import { documentClient, flagsFor, namespaceAccessFor, publishApiFor, regionOf, stageOf } from '../publish/wiring';
import { TokenServiceV2 } from '../auth/tokens-v2';
import type { Store } from '../store';
import type { V2Deps } from './v2-routes';
import type { Flags } from '../publish/ports';
import type { AuthServices } from './auth-routes';
import { OAuthSecretSource, readSecretFromAws, type SecretReader } from './oauth-secret';
import { route, type RouterDeps, type Stage } from './router';

/** The part of an API Gateway HTTP API (payload format 2.0) event the router needs. */
interface GatewayEvent {
  rawPath: string;
  queryStringParameters?: Record<string, string | undefined> | null;
  headers?: Record<string, string | undefined> | null;
  body?: string | null;
  isBase64Encoded?: boolean;
  requestContext: { requestId: string; http: { method: string } };
}

interface Configured {
  deps: RouterDeps;
  flags: Flags;
  envReadOnly: boolean;
  /** The stage's central settings, read from the `stage_settings` item at the cold start; the device login takes them (configureAuth), and they decide whether the account notices are sent (hookInNotices). */
  central: Central;
}

let configured: Configured | undefined;

/**
 * Accepted `aud` of a CI identity token, per stage. Beta accepts only its own host, so a token minted for another stage
 * is refused there. Gamma and prod keep what they accepted before (the bare domain, and gamma also its own host) until
 * no live client of the exchange is known to depend on it; making them strict is a one-line change to this table.
 */
export const OIDC_AUDIENCES: Record<Stage, readonly string[]> = {
  beta: ['beta.mopm.dev'],
  gamma: ['mopm.dev', 'gamma.mopm.dev'],
  prod: ['mopm.dev'],
};
export const oidcAudiences = (stage: Stage): string[] => [...OIDC_AUDIENCES[stage]];

/**
 * The login service's flow of a stage with a `central` block: its client, the stage's app name, and the identity-token verifier
 * of its issuer and app. Undefined for a stage without the block.
 */
export function deviceLoginCentral(stage: Stage, central: Central, fetchFn: FetchLike): DeviceLoginCentral | undefined {
  if (!central.hookedIn) return undefined;
  const { settings } = central;
  return {
    settings,
    appName: centralAppName(stage),
    loginService: new HttpLoginService({ issuerUrl: settings.issuerUrl, fetchFn }),
    verifier: new IdentityTokenVerifier({ settings, fetchFn, now: () => new Date() }),
  };
}

/**
 * Wires login, tokens and CI exchange. Needs only the table names (from the stage) and the name of the OAuth secret;
 * the secret itself is read when a device login first needs it, so a stage without it still serves everything else.
 * `central` gives the stage's central settings when the device login is first built (after the cold start has read them).
 */
export function configureAuth(
  stage: Stage,
  doc: DocClient,
  env: NodeJS.ProcessEnv,
  read: SecretReader = readSecretFromAws,
  central: () => Central = () => NOT_HOOKED_IN,
  fetchFn: FetchLike = globalThis.fetch as unknown as FetchLike,
  notices?: AccountNotices,
): AuthServices | undefined {
  // Parsed before anything else: a CI_PUBLISHERS value on a stage that may not have one stops the function from starting,
  // whether or not auth is otherwise wired (the check is the code's, not only the infrastructure's).
  const ciPublishers = parseCiPublishers(stage, env[CI_PUBLISHERS_ENV]);
  const secretId = env.MOPM_OAUTH_SECRET_NAME;
  if (!secretId) return undefined;
  const tables = authTablesFor(stage);
  const store = new DynamoAuthStore(doc, tables);
  const namespaces = new DynamoNamespaceStore(doc, tables.namespaces, tables.namespace_members);
  const secret = new OAuthSecretSource({ secretId, read });
  const require2fa = env.MOPM_REQUIRE_2FA !== 'false';
  let device: { clientId: string; svc: DeviceLogin; registration: OrgRegistration } | undefined;
  const services = async () => {
    const clientId = await secret.clientId();
    if (device?.clientId !== clientId) {
      const github = new HttpGitHubApi(clientId, fetchFn);
      const hook = deviceLoginCentral(stage, central(), fetchFn);
      device = {
        clientId,
        svc: new DeviceLogin({ store, namespaces, github, require2fa, ...(hook ? { central: hook } : {}) }),
        registration: new OrgRegistration({ store, namespaces, github }),
      };
    }
    return device;
  };
  return {
    authn: new Authenticator({ store }),
    tokens: new TokenService({ store, ownedPackages: ownedPackagesFrom(doc, tablesFor(stage).owners), ...(notices ? { notices } : {}) }),
    oidc: new OidcExchange({
      store,
      verifier: new GithubJwtVerifier({ audiences: oidcAudiences(stage) }),
      namespaces,
      ...(ciPublishers.length > 0 ? { ciPublishers, registry: new DynamoStore(doc, tablesFor(stage)) } : {}),
    }),
    async devices() {
      return (await services()).svc;
    },
    async registration() {
      return (await services()).registration;
    },
  };
}

/** The full names of a namespace's packages, sorted: a prefix read of the registry's name index. */
export function packagesInFrom(registry: Pick<Store, 'searchPackages'>): (namespace: string) => Promise<string[]> {
  return async (namespace) => {
    const out: string[] = [];
    for (let after: string | undefined; ; ) {
      const page = await registry.searchPackages(`${namespace}/`, after, 100);
      out.push(...page.map((p) => p.name));
      if (page.length < 100) return out;
      after = page[page.length - 1]!.name;
    }
  };
}

/**
 * What `/api/v2` needs (src/http/v2-routes.ts). `getMe` and `createToken` need the auth tables, so they are wired with login
 * (MOPM_OAUTH_SECRET_NAME); `createPackage` with the publish side; the members of an organization namespace with the stage's
 * namespace and member tables alone.
 */
export function configureV2(
  stage: Stage,
  doc: DocClient,
  env: NodeJS.ProcessEnv,
  registry: Store,
  access: NamespaceAccess,
  creates: V2Deps['creates'],
  notices?: AccountNotices,
): V2Deps {
  const tables = authTablesFor(stage);
  const namespaces = new DynamoNamespaceStore(doc, tables.namespaces, tables.namespace_members);
  const users = new DynamoAuthStore(doc, tables);
  return {
    access,
    namespaces,
    members: new OrgMembers({ namespaces, access, users, ...(notices ? { notices } : {}) }),
    ...(creates ? { creates } : {}),
    ...(env.MOPM_OAUTH_SECRET_NAME ? { tokens: new TokenServiceV2({ store: users, access, packagesIn: packagesInFrom(registry), ...(notices ? { notices } : {}) }) } : {}),
  };
}

/**
 * Gives the stage's notices their queue, `mopm-<stage>-notify` (found by its name when the first notice is sent): only when the
 * stage is hooked in to the central services. Otherwise the notices stay as they are and send nothing.
 */
export function hookInNotices(notices: StageNotices, central: Central, stage: Stage, env: NodeJS.ProcessEnv, aws: Partial<AwsOptions> = {}): void {
  if (!central.hookedIn) return;
  notices.hookIn(new SqsQueue(notifyQueueName(stage), { region: regionOf(env), ...aws }));
}

/** The account notices queue of a stage; the API stack makes it with this name. */
export const notifyQueueName = (stage: Stage) => `mopm-${stage}-notify`;

/**
 * The cold start: everything from the environment first, so a refused environment is refused before any read; then the
 * `stage_settings` item's central settings (src/central-settings.ts), whose malformed or partial block, or failed read,
 * fails the start. A failed start is not kept: the next invocation starts again.
 */
async function configure(): Promise<Configured> {
  // Read below, after the environment; the device login takes it when it is first built, after this start has finished.
  let central: Central = NOT_HOOKED_IN;
  const stage = stageOf(process.env) as Stage;
  const doc = documentClient();
  const flags = flagsFor(process.env, doc, stage);
  const envReadOnly = process.env.MOPM_READ_ONLY === 'true';
  const store = new DynamoStore(doc, tablesFor(stage));
  const access = namespaceAccessFor(doc, stage);
  const publish = publishApiFor(process.env, doc, stage, flags, access);
  const notices = new StageNotices();
  const deps: RouterDeps = {
    store,
    stage,
    version: process.env.MOPM_VERSION ?? 'dev',
    commit: process.env.MOPM_COMMIT ?? 'dev',
    readOnly: envReadOnly,
    publish,
    auth: configureAuth(stage, doc, process.env, readSecretFromAws, () => central, undefined, notices),
    v2: configureV2(stage, doc, process.env, store, access, publish?.creates, notices),
    ...(process.env.MOPM_API_DOMAIN && process.env.MOPM_CHANNEL_DOMAIN
      ? { indexConfig: { apiDomain: process.env.MOPM_API_DOMAIN, channelDomain: process.env.MOPM_CHANNEL_DOMAIN } }
      : {}),
  };
  central = await readCentral(doc, publishTablesFor(stage).config);
  hookInNotices(notices, central, stage, process.env);
  return { deps, flags, envReadOnly, central };
}

export const handler = async (event: GatewayEvent) => {
  configured ??= await configure();
  const c = configured;
  // /health reports the switch. If it cannot be read, health still answers, with the deployment's own value.
  let readOnly = c.envReadOnly;
  try {
    readOnly = await c.flags.readOnly();
  } catch (err) {
    console.error(JSON.stringify({ level: 'error', msg: 'read-only switch unreadable', error: String(err) }));
  }
  const body = event.body ? (event.isBase64Encoded ? Buffer.from(event.body, 'base64').toString('utf8') : event.body) : undefined;
  return route(
    {
      method: event.requestContext.http.method,
      path: event.rawPath,
      query: event.queryStringParameters ?? {},
      headers: event.headers ?? {},
      ...(body !== undefined ? { body } : {}),
    },
    { ...c.deps, readOnly },
    event.requestContext.requestId,
  );
};
