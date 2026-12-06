import * as fs from 'fs';
import * as path from 'path';
import { ArnFormat, Duration, Stack, StackProps } from 'aws-cdk-lib';
import * as apigw from 'aws-cdk-lib/aws-apigatewayv2';
import * as integrations from 'aws-cdk-lib/aws-apigatewayv2-integrations';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as cloudwatch from 'aws-cdk-lib/aws-cloudwatch';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as targets from 'aws-cdk-lib/aws-route53-targets';
import * as secretsmanager from 'aws-cdk-lib/aws-secretsmanager';
import * as sns from 'aws-cdk-lib/aws-sns';
import * as sqs from 'aws-cdk-lib/aws-sqs';
import { Construct } from 'constructs';
import { StageConfig, alarmsTopicName, appCredentialKeySecretName, channelBucketName, e2bSecretName, edgeOriginSecretName, groupQueueName, indexQueueName, notifierDlqName, notifyQueueName, oauthSecretName, tableName, validateQueueName } from './config';
import { assertRegion, lookupZone, removalPolicyFor } from './common';
import { RustFunction, RustRoute, RustTableGrant } from './rust-function';
import { StageSettingsWriter } from './stage-settings';

export interface ApiStackProps extends StackProps {
  config: StageConfig;
  /** Release version reported by /api/v1/health. */
  version: string;
  /** Git commit the release was built from, reported by /api/v1/health so e2e can prove what is deployed. */
  commit: string;
  /** Directory holding the built handler (`http/lambda.js`). Defaults to service/api/dist; tests pass a stub. */
  handlerDir?: string;
  /**
   * Directory of the Rust functions' zips (lambda_zip's output, `<function>.zip` each). Present: the `stage_settings` item and the
   * web-session function (`web-session.zip`) are deployed. Absent (every deploy today): neither is. Tests pass a stub.
   */
  rustZipDir?: string;
  /** New uploads are refused and /health says so. (The runtime switch is the `read_only` item of the config table.) */
  readOnly?: boolean;
  /**
   * Interactive publishing, and the web sign-in (the `require_2fa` of the `stage_settings` item), need a GitHub account with
   * two-factor authentication on (the CEO's rule). On unless set false.
   */
  require2fa?: boolean;
  /** Rate limits of begin-upload per UTC day; the code's defaults (generous) apply when absent. */
  limits?: { ratePerAccountPerDay?: number; ratePerTokenPerDay?: number; groupRatePerAccountPerDay?: number; groupRatePerTokenPerDay?: number; claimRatePerAccountPerDay?: number; claimRatePerTokenPerDay?: number; claimRatePerCiNamespacePerDay?: number };
}

/**
 * Where the CI-built handler bundle lives (`npm run build` in service/api writes `dist/`). It is not committed:
 * service-ci.yml and deploy.yml build it before they synthesize or deploy.
 */
export const DEFAULT_HANDLER_DIR = path.resolve(__dirname, '../../../api/dist');

/** The read-only tables the handler may use. Grants are GetItem and Query: never a write, never a Scan. */
export const READ_TABLES = ['packages', 'versions', 'owners', 'audit'] as const;
/**
 * The indexes the read statement may Query, by table. Only the search index: the read API never queries the owners index
 * (owners by_github_id); token creation does, and AUTH_GRANTS grants it there.
 */
export const READ_INDEXES: Record<string, string[]> = { packages: ['by_search_bucket'] };
/** The read operations of spec/api/openapi.yaml served by the handler. */
export const READ_ROUTES = [
  '/api/v1/health',
  '/api/v1/packages',
  '/api/v1/packages/{name}',
  '/api/v1/packages/{name}/versions',
  '/api/v1/packages/{name}/owners',
  '/api/v1/packages/{name}/{version}',
];
export const READ_ACTIONS = ['dynamodb:GetItem', 'dynamodb:Query'];
/** The publish operations of spec/api/openapi.yaml: begin an upload, commit it, read a publish's status. */
export const PUBLISH_ROUTES: Array<{ method: apigw.HttpMethod; path: string }> = [
  { method: apigw.HttpMethod.POST, path: '/api/v1/packages/{name}/{version}/files' },
  { method: apigw.HttpMethod.POST, path: '/api/v1/packages/{name}/{version}/publish' },
  { method: apigw.HttpMethod.GET, path: '/api/v1/publishes/{publish_id}' },
  { method: apigw.HttpMethod.PUT, path: '/api/v1/packages/{name}/{version}/yank' },
  // Groups: create, read, abort and commit. The handler answers `route_not_found` to a create until the stage's `groups_enabled` item admits the caller.
  { method: apigw.HttpMethod.POST, path: '/api/v1/groups' },
  { method: apigw.HttpMethod.GET, path: '/api/v1/groups/{group_id}' },
  { method: apigw.HttpMethod.DELETE, path: '/api/v1/groups/{group_id}' },
  // Commit: queues the group's validation on the group queue. Not gated by the groups switch (a group that exists is finished).
  { method: apigw.HttpMethod.POST, path: '/api/v1/groups/{group_id}/commit' },
  // Yank and unyank of a visible group: queues the rows of the yank on the group queue. Not gated by the groups switch either.
  { method: apigw.HttpMethod.PUT, path: '/api/v1/groups/{group_id}/yank' },
];
/** The claim operation of spec/api/openapi.yaml: reserve a free package name for the caller. The literal `claim` wins over `{version}`. */
export const CLAIM_ROUTES: Array<{ method: apigw.HttpMethod; path: string }> = [{ method: apigw.HttpMethod.POST, path: '/api/v1/packages/{name}/claim' }];
/**
 * The operations of spec/api/openapi-v2.yaml (`/api/v2`), one gateway route each. They are explicit, not a greedy `/api/v2/{proxy+}`:
 * a request the contract does not list never reaches the handler, and the route inventory (spec-gateway.test.ts) reads this list.
 * The handler is the same function as `/api/v1`'s. `/packages/{namespace}/{name}/versions` and `/packages/{namespace}/{name}/{version}`
 * are two routes: the literal segment wins over the parameter.
 */
export const V2_ROUTES: Array<{ method: apigw.HttpMethod; path: string }> = [
  { method: apigw.HttpMethod.GET, path: '/api/v2/health' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/auth/device' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/auth/device/poll' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/auth/oidc/exchange' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/me' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/me/tokens' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/me/tokens' },
  { method: apigw.HttpMethod.DELETE, path: '/api/v2/me/tokens/{token_id}' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/namespaces' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/namespaces/poll' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/namespaces/{namespace}' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/namespaces/{namespace}/members' },
  { method: apigw.HttpMethod.PUT, path: '/api/v2/namespaces/{namespace}/members/{user}' },
  { method: apigw.HttpMethod.DELETE, path: '/api/v2/namespaces/{namespace}/members/{user}' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/packages' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/packages/{namespace}/{name}' },
  { method: apigw.HttpMethod.PUT, path: '/api/v2/packages/{namespace}/{name}' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/packages/{namespace}/{name}/versions' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/packages/{namespace}/{name}/{version}' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/packages/{namespace}/{name}/{version}/files' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/packages/{namespace}/{name}/{version}/publish' },
  { method: apigw.HttpMethod.PUT, path: '/api/v2/packages/{namespace}/{name}/{version}/yank' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/publishes/{publish_id}' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/groups' },
  { method: apigw.HttpMethod.GET, path: '/api/v2/groups/{group_id}' },
  { method: apigw.HttpMethod.DELETE, path: '/api/v2/groups/{group_id}' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/groups/{group_id}/commit' },
  { method: apigw.HttpMethod.PUT, path: '/api/v2/groups/{group_id}/yank' },
];
/**
 * What the handler may write, table by table (the reviewed list; api.test.ts pins it). No DeleteItem, no Scan, no
 * UpdateItem. (The tokens table, including the last-used mark, is granted by AUTH_GRANTS.) A new version is a transaction of two PutItems (version + audit).
 * A claim is a transaction of three PutItems (package + owner + audit), each created only if its key is absent: hence PutItem on packages and
 * owners, and nothing else there (an owner is never changed or removed by the API).
 */
export const WRITE_GRANTS: Array<{ sid: string; actions: string[]; tables: string[] }> = [
  { sid: 'ReserveVersions', actions: ['dynamodb:PutItem'], tables: ['versions', 'audit'] },
  { sid: 'ClaimPackages', actions: ['dynamodb:PutItem'], tables: ['packages', 'owners'] },
  { sid: 'RecordUploadsAndPublishes', actions: ['dynamodb:GetItem', 'dynamodb:PutItem'], tables: ['uploads', 'publishes'] },
  { sid: 'ReadSwitches', actions: ['dynamodb:GetItem'], tables: ['config'] },
];

/** The notifier's timeout: up to four HTTPS calls of 10 seconds each per message (a service token and a publish, each sent again once). */
export const NOTIFIER_TIMEOUT_SECONDS = 60;
/** The environment variable the handler reads its configured CI publishers from. The code refuses to load it on any stage but beta and prod (prod: rows that act for an account, `acts_for`, or publish in a namespace, `namespace`). */
export const CI_PUBLISHERS_ENV = 'CI_PUBLISHERS';
/** The web-session function's routes (docs/design/tutorial-sign-in.md, section 2). */
export const WEB_SESSION_ROUTES: RustRoute[] = [
  { method: apigw.HttpMethod.GET, path: '/api/v2/auth/web/session' },
  { method: apigw.HttpMethod.POST, path: '/api/v2/auth/web/logout' },
];

/** The web-session function's table grants (section 5); the config table's `stage_settings` read is RustFunction's own. */
export const WEB_SESSION_TABLES: RustTableGrant[] = [
  { table: 'tokens', actions: ['dynamodb:GetItem', 'dynamodb:UpdateItem'] },
  { table: 'users', actions: ['dynamodb:GetItem'] },
];

/**
 * The CI identity the BETA stage trusts by configuration (config as code): the komira repository's release workflow, on
 * main, from a push only (never a manual run), as the workflow itself and not as a reusable workflow called by another
 * (`job_workflow_ref` is pinned as well as `workflow_ref`), in its `beta` environment. GitHub's numeric ids of the repository and its owner (public).
 * Two rows of that one identity, as on prod:
 * - The row with no namespace serves `/api/v1`'s exchange, under which the identity owns the packages it creates itself.
 * - The `namespace` row serves `/api/v2`'s exchange: a token for full names in `komira-ai` (whose GitHub id is the repository's owner
 *   id, 305577347), with which `mopm publish` creates a missing package. It needs the `komira-ai` namespace registered on beta.
 * Set on the beta stage only (see the ApiStack); gamma gets no such variable and prod has PROD_CI_PUBLISHERS.
 */
export const BETA_CI_PUBLISHERS = [
  {
    repository_id: '1376408823',
    repository_owner_id: '305577347',
    workflow: '.github/workflows/release.yml',
    ref: 'refs/heads/main',
    job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
    events: ['push'],
    environment: 'beta',
  },
  {
    repository_id: '1376408823',
    repository_owner_id: '305577347',
    workflow: '.github/workflows/release.yml',
    ref: 'refs/heads/main',
    job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
    events: ['push'],
    environment: 'beta',
    namespace: 'komira-ai',
  },
];

/**
 * The CI identity the PROD stage trusts by configuration: the same komira release workflow (main, push only, `job_workflow_ref`
 * pinned) in its `prod` environment, in two rows while the release moves its packages into the `komira-ai` namespace.
 * - The `acts_for` row serves `/api/v1`'s exchange: it mints a token whose principal is the owner account (its GitHub numeric id),
 *   the packages must already be that account's flat names, none is created, and no CI owner is set. Its groups are the account's
 *   (`u:<id>` on the `groups_enabled` item of the config table).
 * - The `namespace` row serves `/api/v2`'s exchange: it mints a token for full names in `komira-ai` (whose GitHub id is the repository's
 *   owner id, 305577347), with which `mopm publish` creates a missing package. Its group actor is `ci:gh-repo:1376408823`, which the
 *   `groups_enabled` item must list (a human flip, not configuration here).
 * Removing either trust is a deploy without its row (service/docs/runbook.md). Set on the prod stage only; beta keeps BETA_CI_PUBLISHERS
 * and gamma has none.
 */
export const PROD_CI_PUBLISHERS = [
  {
    repository_id: '1376408823',
    repository_owner_id: '305577347',
    workflow: '.github/workflows/release.yml',
    ref: 'refs/heads/main',
    job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
    events: ['push'],
    environment: 'prod',
    acts_for: '15257031',
  },
  {
    repository_id: '1376408823',
    repository_owner_id: '305577347',
    workflow: '.github/workflows/release.yml',
    ref: 'refs/heads/main',
    job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
    events: ['push'],
    environment: 'prod',
    namespace: 'komira-ai',
  },
];

/** The environment variable the handler reads its static groups policy from. The code refuses to load it on any stage but beta. */
export const GROUPS_POLICY_ENV = 'MOPM_GROUPS_POLICY';
/**
 * Who may create a group on the BETA stage by configuration (config as code): exactly the CI actors of BETA_CI_PUBLISHERS
 * (`ci:gh-repo:<repository id>`), each once, never mode `all`, never an account. A repository's rows share one actor, and the handler
 * refuses a policy that names an actor twice (the function would not start), so the actors are the distinct repository ids. A static
 * policy is ORed with the `groups_enabled` item of the config table and an item's `deny` does not override it: stopping it takes a
 * deploy. Gamma and prod keep the human flip.
 */
export const BETA_GROUPS_POLICY = { mode: 'allow', actors: [...new Set(BETA_CI_PUBLISHERS.map((p) => `ci:gh-repo:${p.repository_id}`))] };
// The CI publisher creates the packages it publishes with the same conditional PutItem on `packages` that the claim route uses
// (WRITE_GRANTS, sid ClaimPackages, every stage). There is no CI-only grant: what is beta-only is the CI_PUBLISHERS variable.

/** The operations of spec/api/openapi.yaml for login, tokens and CI exchange. */
export const AUTH_ROUTES: { method: apigw.HttpMethod; path: string }[] = [
  { method: apigw.HttpMethod.POST, path: '/api/v1/auth/device' },
  { method: apigw.HttpMethod.POST, path: '/api/v1/auth/device/poll' },
  { method: apigw.HttpMethod.POST, path: '/api/v1/auth/oidc/exchange' },
  { method: apigw.HttpMethod.GET, path: '/api/v1/me' },
  { method: apigw.HttpMethod.POST, path: '/api/v1/me/tokens' },
  { method: apigw.HttpMethod.GET, path: '/api/v1/me/tokens' },
  { method: apigw.HttpMethod.DELETE, path: '/api/v1/me/tokens/{token_id}' },
];

/**
 * What the handler may do on the auth tables, and nothing more. No table gets DeleteItem (the tables deny it to this
 * role anyway; expiry is DynamoDB TTL). `indexes` are the only indexes it may query.
 * - tokens: create (PutItem), read by hash (GetItem), mark used or revoked (UpdateItem), list by account (Query on the index).
 *   The same PutItem, conditional on the key being absent, claims a CI token's jti (key `jti#<digest>`, TTL a few minutes past
 *   the CI token's expiry): the replay check of the OIDC exchange needs no grant beyond these.
 * - users: read and upsert a row at login.
 * - device_logins: start (PutItem), poll (GetItem), record the poll and consume (UpdateItem).
 * - trusted_publishers: read only; nothing in the Lambda registers publishers yet.
 * - namespaces: read one (GetItem), create one at login or at the registration of an organization (PutItem, conditional on
 *   the key being absent; a member change rewrites an organization's row with its member revision raised, conditional on the
 *   revision it read), and list an account's (Query on its by_github_id index). No UpdateItem is granted.
 * - namespace_members: read one (GetItem), add or change one (PutItem; a removal is a row written back as removed), list a
 *   namespace's members (Query) and an account's memberships (Query on its by_member index). A member change is a
 *   TransactWriteItems of PutItems, which IAM authorizes as PutItem on each table.
 * - owners: read, and Query on its by_github_id index (POST /me/tokens lists the packages the account owns). The table is
 *   also in READ_TABLES; an index is a separate resource, so the index ARN is granted here.
 */
export const AUTH_GRANTS: Record<string, { actions: string[]; indexes?: string[] }> = {
  tokens: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:UpdateItem', 'dynamodb:Query'], indexes: ['by_github_id'] },
  users: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem'] },
  device_logins: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:UpdateItem'] },
  trusted_publishers: { actions: ['dynamodb:GetItem', 'dynamodb:Query'] },
  owners: { actions: ['dynamodb:GetItem', 'dynamodb:Query'], indexes: ['by_github_id'] },
  namespaces: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query'], indexes: ['by_github_id'] },
  namespace_members: { actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query'], indexes: ['by_member'] },
};

/** `GET /index/config.json` is built from code by the API Lambda; every other file under /index/ is read from the bucket by the reader. */
export const INDEX_CONFIG_ROUTE = 'GET /index/config.json';
export const INDEX_READER_ROUTE = 'GET /index/{proxy+}';
/**
 * The reader is unauthenticated and has no CDN in front, so each request is an invocation. The gateway throttles the two
 * index routes (requests per second, with a burst) so a scrape cannot take the account's Lambda concurrency from publish
 * and the read API. (A reservation on the function is not used: Lambda refuses one that leaves the unreserved pool under 10.)
 */
export const INDEX_THROTTLE = { rateLimit: 50, burstLimit: 100 };

/** Methods a browser may use on the read API. HEAD and OPTIONS are listed for preflight; only GET routes exist. */
export const CORS_METHODS = [apigw.CorsHttpMethod.GET, apigw.CorsHttpMethod.HEAD, apigw.CorsHttpMethod.OPTIONS];
/** How long a browser may cache a preflight answer. */
/** How long the HTTP API waits for an integration (its default and its largest). */
export const API_GATEWAY_INTEGRATION_SECONDS = 30;
/** The API Lambda's timeout: well under the gateway's wait. */
export const API_LAMBDA_TIMEOUT_SECONDS = 25;
export const CORS_MAX_AGE = Duration.hours(1);
/** The response headers a page may read: the request id to show with an error, and Retry-After so it can say when to try again after a 429 or a read-only 503. */
export const CORS_EXPOSED_HEADERS = ['x-mopm-request-id', 'retry-after'];
/** The one browser origin that may call a stage's API: its own site, over https. Never `*`. */
export const siteOrigin = (c: StageConfig) => `https://${c.siteDomain}`;

export class ApiStack extends Stack {
  readonly api: apigw.HttpApi;
  readonly handler: lambda.Function;
  readonly indexReader: lambda.Function;

  constructor(scope: Construct, id: string, props: ApiStackProps) {
    super(scope, id, props);
    assertRegion(this);
    const c = props.config;

    const logGroup = new logs.LogGroup(this, 'HandlerLogs', {
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: removalPolicyFor(c),
    });
    const handlerDir = props.handlerDir ?? DEFAULT_HANDLER_DIR;
    if (!fs.existsSync(handlerDir)) {
      throw new Error(`the API handler bundle is missing at ${handlerDir}; run 'npm ci && npm run build' in service/api first`);
    }
    this.handler = new lambda.Function(this, 'Handler', {
      runtime: lambda.Runtime.NODEJS_22_X,
      handler: 'http/lambda.handler',
      // The asset holds one bundled file per handler (esbuild, service/api `npm run build`); the AWS SDK v3 comes with the
      // Node.js 22 runtime and is the one thing left out. test/bundle.test.ts loads every handler from its asset.
      code: lambda.Code.fromAsset(handlerDir),
      // 1024 MB for the CPU it brings: a group create does hundreds of store and S3 calls, each signed and parsed in this process.
      memorySize: 1024,
      // Under the HTTP API's 30 s limit on an integration (API_GATEWAY_INTEGRATION_SECONDS), so a call the Lambda ends is the Lambda's
      // timeout and not the gateway's: the gateway answers a Lambda that times out with a bare HTTP 500, the registry's own errors never
      // run. A group create stops reserving after groupCreateBudgetMs (service/api/src/publish/config.ts, at most 9 s) and spends a
      // batch more finishing; test/api.test.ts holds the budget and that tail under this timeout. Login calls GitHub and Secrets Manager.
      timeout: Duration.seconds(API_LAMBDA_TIMEOUT_SECONDS),
      logGroup,
      environment: {
        MOPM_STAGE: c.stage,
        MOPM_VERSION: props.version,
        MOPM_COMMIT: props.commit,
        MOPM_READ_ONLY: String(props.readOnly ?? false),
        // The NAME of the secret holding the stage's GitHub OAuth app (never its value). Created by
        // service/infra/access/lib/oauth-secret.ts; until it exists the device login routes answer 503.
        MOPM_OAUTH_SECRET_NAME: oauthSecretName(c.stage),
        MOPM_REQUIRE_2FA: String(props.require2fa ?? true),
        // Beta only: the CI identity this stage trusts (BETA_CI_PUBLISHERS), with and without the komira-ai namespace. Absent on gamma; prod's is the next line.
        ...(c.stage === 'beta' ? { [CI_PUBLISHERS_ENV]: JSON.stringify(BETA_CI_PUBLISHERS) } : {}),
        // Prod only: the CI identity that acts for an account or publishes in a namespace (PROD_CI_PUBLISHERS). Gamma has none; the handler refuses a row with neither here.
        ...(c.stage === 'prod' ? { [CI_PUBLISHERS_ENV]: JSON.stringify(PROD_CI_PUBLISHERS) } : {}),
        // Beta only: who may create a group (BETA_GROUPS_POLICY: that CI identity). Absent elsewhere, and the handler refuses it elsewhere.
        ...(c.stage === 'beta' ? { [GROUPS_POLICY_ENV]: JSON.stringify(BETA_GROUPS_POLICY) } : {}),
        // The hosts GET /index/config.json names, from the stage's configuration.
        MOPM_API_DOMAIN: c.apiDomain,
        MOPM_CHANNEL_DOMAIN: c.condaDomain,
        // Where uploads go (a presigned PUT into quarantine/) and where a commit is queued. Built from names, not
        // references, so this stack does not depend on the publish stack's exports.
        MOPM_CHANNEL_BUCKET: channelBucketName(c.stage, this.account),
        MOPM_VALIDATE_QUEUE_URL: `https://sqs.${this.region}.amazonaws.com/${this.account}/${validateQueueName(c.stage)}`,
        // Yank and unyank queue a repodata rewrite of the version's subdirs on the index writer's FIFO queue.
        MOPM_INDEX_QUEUE_URL: `https://sqs.${this.region}.amazonaws.com/${this.account}/${indexQueueName(c.stage)}`,
        // A group's commit queues its validation on the group queue (its own queue, so a group never takes a single publish's slot).
        MOPM_GROUP_QUEUE_URL: `https://sqs.${this.region}.amazonaws.com/${this.account}/${groupQueueName(c.stage)}`,
        // Account notices (a member added or removed, an API token created) go to the notifier's queue; the API sends only on a stage with a `central` block.
        MOPM_NOTIFY_QUEUE_URL: `https://sqs.${this.region}.amazonaws.com/${this.account}/${notifyQueueName(c.stage)}`,
        ...(props.limits?.ratePerAccountPerDay !== undefined ? { MOPM_RATE_PER_ACCOUNT_DAY: String(props.limits.ratePerAccountPerDay) } : {}),
        ...(props.limits?.ratePerTokenPerDay !== undefined ? { MOPM_RATE_PER_TOKEN_DAY: String(props.limits.ratePerTokenPerDay) } : {}),
        ...(props.limits?.groupRatePerAccountPerDay !== undefined ? { MOPM_GROUP_RATE_PER_ACCOUNT_DAY: String(props.limits.groupRatePerAccountPerDay) } : {}),
        ...(props.limits?.groupRatePerTokenPerDay !== undefined ? { MOPM_GROUP_RATE_PER_TOKEN_DAY: String(props.limits.groupRatePerTokenPerDay) } : {}),
        ...(props.limits?.claimRatePerAccountPerDay !== undefined ? { MOPM_CLAIM_RATE_PER_ACCOUNT_DAY: String(props.limits.claimRatePerAccountPerDay) } : {}),
        ...(props.limits?.claimRatePerTokenPerDay !== undefined ? { MOPM_CLAIM_RATE_PER_TOKEN_DAY: String(props.limits.claimRatePerTokenPerDay) } : {}),
        ...(props.limits?.claimRatePerCiNamespacePerDay !== undefined
          ? { MOPM_CLAIM_RATE_PER_CI_NAMESPACE_DAY: String(props.limits.claimRatePerCiNamespacePerDay) }
          : {}),
      },
    });

    // Read-only on the registry's tables and the indexes named in READ_INDEXES: the read API never writes.
    const tableArns = READ_TABLES.map((t) => this.formatArn({ service: 'dynamodb', resource: 'table', resourceName: tableName(c.stage, t) }));
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'ReadRegistryTables',
        actions: READ_ACTIONS,
        resources: [
          ...tableArns,
          ...Object.entries(READ_INDEXES).flatMap(([t, ixs]) =>
            ixs.map((ix) => this.formatArn({ service: 'dynamodb', resource: 'table', resourceName: `${tableName(c.stage, t)}/index/${ix}` })),
          ),
        ],
      }),
    );

    // Login and tokens: per-table, per-action grants (AUTH_GRANTS); a named index gets its own ARN, never `index/*`.
    for (const [table, g] of Object.entries(AUTH_GRANTS)) {
      const arn = this.formatArn({ service: 'dynamodb', resource: 'table', resourceName: tableName(c.stage, table) });
      this.handler.addToRolePolicy(
        new iam.PolicyStatement({
          sid: `Auth${table.replace(/(^|_)(\w)/g, (_m, _u, ch: string) => ch.toUpperCase())}`,
          actions: g.actions,
          resources: [arn, ...(g.indexes ?? []).map((i) => `${arn}/index/${i}`)],
        }),
      );
    }
    // The GitHub OAuth app of this stage: one secret, read only. Secrets Manager appends six random characters to the
    // name in the ARN, so the ARN ends in six `?` (single-character wildcards), which cannot match a longer name.
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'ReadGitHubOAuthSecret',
        actions: ['secretsmanager:GetSecretValue'],
        resources: [
          this.formatArn({
            service: 'secretsmanager',
            resource: 'secret',
            resourceName: `${oauthSecretName(c.stage)}-??????`,
            arnFormat: ArnFormat.COLON_RESOURCE_NAME,
          }),
        ],
      }),
    );

    const arnOf = (t: string) => this.formatArn({ service: 'dynamodb', resource: 'table', resourceName: tableName(c.stage, t) });
    for (const g of WRITE_GRANTS) {
      this.handler.addToRolePolicy(new iam.PolicyStatement({ sid: g.sid, actions: g.actions, resources: g.tables.map(arnOf) }));
    }
    // Uploads: the URL is signed with this role, so the role must be allowed the PUT it signs, and commit looks at the
    // object it was told about (HEAD needs GetObject). Both only under quarantine/; nothing else in the bucket.
    const quarantine = `arn:aws:s3:::${channelBucketName(c.stage, this.account)}/quarantine/*`;
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({ sid: 'UploadToQuarantine', actions: ['s3:PutObject', 's3:GetObject'], resources: [quarantine] }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'QueueCommits',
        actions: ['sqs:SendMessage'],
        resources: [this.formatArn({ service: 'sqs', resource: validateQueueName(c.stage) })],
      }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'QueueIndexRebuilds',
        actions: ['sqs:SendMessage'],
        resources: [this.formatArn({ service: 'sqs', resource: indexQueueName(c.stage) })],
      }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'QueueGroupCommits',
        actions: ['sqs:SendMessage'],
        resources: [this.formatArn({ service: 'sqs', resource: groupQueueName(c.stage) })],
      }),
    );
    this.handler.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'QueueAccountNotices',
        actions: ['sqs:SendMessage'],
        resources: [this.formatArn({ service: 'sqs', resource: notifyQueueName(c.stage) })],
      }),
    );

    // The index reader: its own function and role, so the API role keeps its single quarantine statement. It may read
    // objects under index/ and list the bucket only with that prefix. S3 answers 403 (not 404) for a key that is not
    // there, because that decision ignores the prefix condition; the reader then lists with the exact key as the prefix,
    // which the grant allows, and answers 404 only when no listed key equals it. Any other S3 answer is 502.
    const bucketArn = `arn:aws:s3:::${channelBucketName(c.stage, this.account)}`;
    this.indexReader = new lambda.Function(this, 'IndexReader', {
      runtime: lambda.Runtime.NODEJS_22_X,
      handler: 'http/index-lambda.handler',
      code: lambda.Code.fromAsset(handlerDir),
      memorySize: 256,
      timeout: Duration.seconds(10),
      logGroup: new logs.LogGroup(this, 'IndexReaderLogs', {
        retention: logs.RetentionDays.ONE_MONTH,
        removalPolicy: removalPolicyFor(c),
      }),
      environment: { MOPM_STAGE: c.stage, MOPM_CHANNEL_BUCKET: channelBucketName(c.stage, this.account) },
    });
    this.indexReader.addToRolePolicy(
      new iam.PolicyStatement({ sid: 'ReadIndexObjects', actions: ['s3:GetObject'], resources: [`${bucketArn}/index/*`] }),
    );
    this.indexReader.addToRolePolicy(
      new iam.PolicyStatement({
        sid: 'ListIndexPrefix',
        actions: ['s3:ListBucket'],
        resources: [bucketArn],
        conditions: { StringLike: { 's3:prefix': 'index/*' } },
      }),
    );

    const zone = lookupZone(this, c);
    const cert = new acm.Certificate(this, 'Cert', {
      domainName: c.apiDomain,
      validation: acm.CertificateValidation.fromDns(zone),
    });
    const domain = new apigw.DomainName(this, 'Domain', { domainName: c.apiDomain, certificate: cert });

    this.api = new apigw.HttpApi(this, 'Api', {
      apiName: `mopm-${c.stage}`,
      disableExecuteApiEndpoint: true,
      defaultDomainMapping: { domainName: domain },
      // The gateway answers preflight itself and adds the allow-origin header to the handler's answers for this
      // origin only. No credentials: the read API takes no cookies and no token.
      corsPreflight: {
        allowOrigins: [siteOrigin(c)],
        allowMethods: CORS_METHODS,
        exposeHeaders: CORS_EXPOSED_HEADERS,
        maxAge: CORS_MAX_AGE,
      },
    });
    // One invoke permission for the whole API, not one per route: each per-route statement is a few hundred bytes of the
    // function's resource policy, which Lambda caps at 20480 bytes, and the v1 and v2 routes together pass that cap.
    const integration = new integrations.HttpLambdaIntegration('ApiIntegration', this.handler, { scopePermissionToRoute: false });
    for (const route of READ_ROUTES) {
      this.api.addRoutes({ path: route, methods: [apigw.HttpMethod.GET], integration });
    }
    for (const r of AUTH_ROUTES) this.api.addRoutes({ path: r.path, methods: [r.method], integration });
    for (const r of PUBLISH_ROUTES) this.api.addRoutes({ path: r.path, methods: [r.method], integration });
    for (const r of CLAIM_ROUTES) this.api.addRoutes({ path: r.path, methods: [r.method], integration });
    // /api/v2: explicit per-operation routes to the same handler (V2_ROUTES).
    for (const r of V2_ROUTES) this.api.addRoutes({ path: r.path, methods: [r.method], integration });
    // The CLI sends no token: neither index route has an authorizer. The literal route wins over the greedy one.
    const configRoutes = this.api.addRoutes({ path: '/index/config.json', methods: [apigw.HttpMethod.GET], integration });
    const readerRoutes = this.api.addRoutes({
      path: '/index/{proxy+}',
      methods: [apigw.HttpMethod.GET],
      integration: new integrations.HttpLambdaIntegration('IndexReaderIntegration', this.indexReader),
    });
    // A route named in RouteSettings must exist when the stage is updated, so the stage depends on each such route.
    // Without the dependency CloudFormation updates the stage first and fails: "Unable to find Route by key".
    const throttled: Record<string, apigw.HttpRoute[]> = {
      [INDEX_CONFIG_ROUTE]: configRoutes,
      [INDEX_READER_ROUTE]: readerRoutes,
    };
    const stage = this.api.defaultStage!;
    const routeSettings: Record<string, { ThrottlingRateLimit: number; ThrottlingBurstLimit: number }> = {};
    for (const [key, routes] of Object.entries(throttled)) {
      routeSettings[key] = { ThrottlingRateLimit: INDEX_THROTTLE.rateLimit, ThrottlingBurstLimit: INDEX_THROTTLE.burstLimit };
      stage.node.addDependency(...routes);
    }
    (stage.node.defaultChild as apigw.CfnStage).routeSettings = routeSettings;

    const target = route53.RecordTarget.fromAlias(
      new targets.ApiGatewayv2DomainProperties(domain.regionalDomainName, domain.regionalHostedZoneId),
    );
    new route53.ARecord(this, 'ARecord', { zone, recordName: c.apiDomain, target });
    new route53.AaaaRecord(this, 'AaaaRecord', { zone, recordName: c.apiDomain, target });

    if (props.rustZipDir !== undefined) this.addRustFunctions(c, props.rustZipDir, props.require2fa ?? true);
  }

  /**
   * What the Rust functions need in this stack (docs/design/tutorial-sign-in.md, sections 2 and 5): the `stage_settings` item they
   * read at cold start, and the functions themselves, each a RustFunction (lib/rust-function.ts) created here from `zipDir`:
   * - `web-login`, the GitHub sign-in of the website (GET /api/v2/auth/web/start and /callback). It is the only function that
   *   reads the OAuth app secret besides the TypeScript handler's device login.
   * - `web-session` (`<zipDir>/web-session.zip`) on GET /api/v2/auth/web/session and POST /api/v2/auth/web/logout.
   * - `tutorial-sandbox`, the tutorial's sandboxes (POST /api/v2/tutorial/sandbox), with the E2B secret only it may read.
   * - `notifier`, which takes the messages of the alarms' topic and of the account notices queue
   *   (docs/design/central-login-and-notifications.md, sections 4.1 and 4.2). It has no route; see addNotifier.
   */
  private addRustFunctions(c: StageConfig, zipDir: string, require2fa: boolean): void {
    if (!fs.existsSync(zipDir)) {
      throw new Error(`the Rust function zips are missing: ${zipDir} does not exist`);
    }
    new StageSettingsWriter(this, 'StageSettings', { config: c, require2fa });
    new RustFunction(this, 'WebLogin', {
      config: c,
      name: 'web-login',
      zipDir,
      api: this.api,
      routes: [
        { method: apigw.HttpMethod.GET, path: '/api/v2/auth/web/start' },
        { method: apigw.HttpMethod.GET, path: '/api/v2/auth/web/callback' },
      ],
      // The grants of service/lambda/fn_web_login/tests/fixtures/role_grants.json (the config read is RustFunction's own).
      tables: [
        { table: 'web_logins', actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:UpdateItem'] },
        { table: 'users', actions: ['dynamodb:GetItem', 'dynamodb:PutItem'] },
        { table: 'namespaces', actions: ['dynamodb:GetItem', 'dynamodb:PutItem'] },
        { table: 'tokens', actions: ['dynamodb:PutItem', 'dynamodb:UpdateItem'] },
      ],
      secrets: [oauthSecretName(c.stage), edgeOriginSecretName(c.stage)],
    });
    new RustFunction(this, 'WebSession', {
      config: c,
      name: 'web-session',
      zipDir,
      api: this.api,
      routes: WEB_SESSION_ROUTES,
      tables: WEB_SESSION_TABLES,
      secrets: [edgeOriginSecretName(c.stage)],
    });

    // L1, not the L2 Secret: the L2 generates a value when given none. This one has no value until the operator writes the key.
    const e2b = new secretsmanager.CfnSecret(this, 'E2bSecret', {
      name: e2bSecretName(c.stage),
      description: `The E2B API key of the mopm ${c.stage} tutorial sandboxes, {"api_key": "<key>"}; written by the operator, never generated`,
    });
    e2b.applyRemovalPolicy(removalPolicyFor(c));

    const sandbox = new RustFunction(this, 'TutorialSandbox', {
      config: c,
      name: 'tutorial-sandbox',
      zipDir,
      api: this.api,
      routes: [{ method: apigw.HttpMethod.POST, path: '/api/v2/tutorial/sandbox' }],
      tables: [
        { table: 'tokens', actions: ['dynamodb:GetItem', 'dynamodb:UpdateItem'] },
        { table: 'users', actions: ['dynamodb:GetItem'] },
      ],
      secrets: [edgeOriginSecretName(c.stage), e2bSecretName(c.stage)],
    });

    // Only the sandbox function's role reads the key. Deny, not an allow list: no other principal in the account can read it,
    // whatever its own policy says. Writing the value (PutSecretValue) and CloudFormation are not denied.
    new secretsmanager.CfnResourcePolicy(this, 'E2bSecretPolicy', {
      secretId: e2b.ref,
      blockPublicPolicy: true,
      resourcePolicy: {
        Version: '2012-10-17',
        Statement: [
          {
            Sid: 'OnlyTheSandboxFunctionReads',
            Effect: 'Deny',
            Principal: { AWS: '*' },
            Action: 'secretsmanager:GetSecretValue',
            Resource: '*',
            Condition: { ArnNotEquals: { 'aws:PrincipalArn': sandbox.role.roleArn } },
          },
        ],
      },
    });

    this.addNotifier(c, zipDir);
  }

  /**
   * The notifier (docs/design/central-login-and-notifications.md, sections 4.1 and 4.2): a Rust function with no route that takes the
   * messages of the stage's alarms topic (`mopm-<stage>-alarms`, made by the publish stack, named here and not exported) and of the
   * account notices queue (`mopm-<stage>-notify`, made here, sent to by the API handler).
   * It is deployed on every stage; on one with no `central` block it takes each message and publishes nothing.
   * - Its dead-letter queue holds what SNS could not get handled after Lambda's retries, and what the function sets aside itself
   *   (a 4xx that a retry cannot fix). The alarm on it has no action: an outage of the notification path cannot be reported through itself.
   * - The notices queue is standard, takes the function by an event source mapping of batch size 1 (a failed invocation fails one
   *   message), and moves a message to the dead-letter queue above after three receives. Its visibility timeout is six times the
   *   function's timeout.
   * - The app credential key secret is created empty, as the E2B secret is, and only the notifier's role may read it.
   */
  private addNotifier(c: StageConfig, zipDir: string): void {
    const dlq = new sqs.Queue(this, 'NotifierDlq', {
      queueName: notifierDlqName(c.stage),
      encryption: sqs.QueueEncryption.SQS_MANAGED,
      enforceSSL: true,
      retentionPeriod: Duration.days(14),
    });
    new cloudwatch.Alarm(this, 'NotifierDlqAlarm', {
      alarmName: `mopm-${c.stage}-notifier-dlq-depth`,
      alarmDescription:
        'A notification of an alarm could not be sent and is in the notifier\'s dead-letter queue. This alarm has no action. Read the notifier\'s log line for the message, then redrive or delete it (service/docs/runbook.md).',
      metric: dlq.metricApproximateNumberOfMessagesVisible({ period: Duration.minutes(1), statistic: 'Maximum' }),
      threshold: 1,
      evaluationPeriods: 1,
      comparisonOperator: cloudwatch.ComparisonOperator.GREATER_THAN_OR_EQUAL_TO_THRESHOLD,
      treatMissingData: cloudwatch.TreatMissingData.NOT_BREACHING,
    });

    const notify = new sqs.Queue(this, 'NotifyQueue', {
      queueName: notifyQueueName(c.stage),
      encryption: sqs.QueueEncryption.SQS_MANAGED,
      enforceSSL: true,
      visibilityTimeout: Duration.seconds(NOTIFIER_TIMEOUT_SECONDS * 6),
      retentionPeriod: Duration.days(4),
      deadLetterQueue: { queue: dlq, maxReceiveCount: 3 },
    });

    // L1, as the E2B secret is: the L2 Secret generates a value when given none.
    const key = new secretsmanager.CfnSecret(this, 'AppCredentialKeySecret', {
      name: appCredentialKeySecretName(c.stage),
      description: `The ES256 private key the mopm ${c.stage} notifier signs its app credential with; written by the operator, never generated`,
    });
    key.applyRemovalPolicy(removalPolicyFor(c));

    const notifier = new RustFunction(this, 'Notifier', {
      config: c,
      name: 'notifier',
      zipDir,
      // The grants of service/lambda/fn_notifier/tests/fixtures/role_grants.json (the config read of stage_settings is RustFunction's own).
      // The recipients of an account notice: the members of a namespace (Query) and the sign-in link of an account (GetItem).
      tables: [
        { table: 'namespace_members', actions: ['dynamodb:Query'] },
        { table: 'users', actions: ['dynamodb:GetItem'] },
      ],
      keyedTables: [
        {
          sid: 'AlarmEpisodes',
          table: 'config',
          actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:UpdateItem'],
          leadingKeys: ['alarm_episode#*'],
        },
      ],
      asyncInvoke: { deadLetterQueue: dlq, retryAttempts: 2 },
      // Up to four HTTPS calls of 10 seconds each per message (a service token and a publish, each sent again once).
      timeoutSeconds: NOTIFIER_TIMEOUT_SECONDS,
      secrets: [appCredentialKeySecretName(c.stage)],
    });

    // Declared by hand, as the validator's trigger is (lib/publish-stack.ts): SqsEventSource puts a hash of the queue's path into the
    // mapping's logical id, which differs per stage. The grant adds the receive, delete and visibility actions on the queue.
    notify.grantConsumeMessages(notifier.fn);
    const trigger = new lambda.EventSourceMapping(this, 'NotifyTrigger', {
      target: notifier.fn,
      eventSourceArn: notify.queueArn,
      batchSize: 1,
    });
    trigger.node.addDependency(notifier.role);

    // Only the notifier's role reads the key (as the E2B secret's policy).
    new secretsmanager.CfnResourcePolicy(this, 'AppCredentialKeySecretPolicy', {
      secretId: key.ref,
      blockPublicPolicy: true,
      resourcePolicy: {
        Version: '2012-10-17',
        Statement: [
          {
            Sid: 'OnlyTheNotifierReads',
            Effect: 'Deny',
            Principal: { AWS: '*' },
            Action: 'secretsmanager:GetSecretValue',
            Resource: '*',
            Condition: { ArnNotEquals: { 'aws:PrincipalArn': notifier.role.roleArn } },
          },
        ],
      },
    });

    // The topic is the publish stack's, which this stack depends on; it is named by ARN so that no cross-stack export is made. The
    // subscription and the invoke permission are declared by hand (the L2 subscription would add a policy statement and a hashed id).
    const topicArn = Stack.of(this).formatArn({ service: 'sns', resource: alarmsTopicName(c.stage) });
    new sns.CfnSubscription(this, 'NotifierSubscription', { topicArn, protocol: 'lambda', endpoint: notifier.fn.functionArn });
    notifier.fn.addPermission('AllowAlarmsTopic', { principal: new iam.ServicePrincipal('sns.amazonaws.com'), sourceArn: topicArn });
  }
}
