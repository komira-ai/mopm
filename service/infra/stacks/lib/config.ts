// Typed per-stage configuration. Nothing here is a secret or an account id:
// the account comes from the CDK environment at deploy time (CDK_DEFAULT_ACCOUNT).
import * as fs from 'fs';
import * as path from 'path';

export const STAGES = ['beta', 'gamma', 'prod'] as const;
export type Stage = (typeof STAGES)[number];

export interface StageConfig {
  stage: Stage;
  /** Host of the HTTP API custom domain. */
  apiDomain: string;
  /** Host of the conda channel (S3 + CloudFront). */
  condaDomain: string;
  /** Host of the website. */
  siteDomain: string;
  /** The stage's own public hosted zone (beta.mopm.dev, gamma.mopm.dev, mopm.dev), looked up by name in the stage account. Every host above sits inside it. */
  hostedZoneName: string;
  /** Dummy-synth only: skips the hosted zone lookup. Never set at real deploys. */
  hostedZoneId?: string;
  /** The tutorial's sandbox settings, from the `tutorial` block of service/config/<stage>.json. Absent when the file has none. */
  tutorial?: TutorialConfig;
  /** The environment's central services, from the `central` block of service/config/<stage>.json. Absent: the stage is not hooked in. */
  central?: CentralConfig;
}

/**
 * The `tutorial` block of service/config/<stage>.json: what the `stage_settings` item of the config table says about
 * sandboxes (docs/design/tutorial-sign-in.md, section 5). Every field is optional; lib/stage-settings.ts fills the defaults.
 */
export interface TutorialConfig {
  /** The E2B template sandboxes are created from. Absent: the item has none, and the sandbox function answers `tutorial_unavailable`. */
  e2bTemplateId?: string;
  /** E2B's API domain. Default `e2b.app`. */
  e2bDomain?: string;
  /** The sandbox timeout E2B is asked for, in seconds. Default 1800. */
  sandboxTimeoutS?: number;
}

/** Whether the stage's sign-in goes through the environment's login service: `off` or `on`, nothing else. */
export type CentralSignIn = 'off' | 'on';

/**
 * The `central` block of service/config/<stage>.json: how the stage hooks into the environment's central services
 * (docs/design/central-login-and-notifications.md, section 2). All six fields, or no block: a stage without one is not hooked
 * in. lib/stage-settings.ts writes them into the `stage_settings` item as the flat `central_*` attributes.
 */
export interface CentralConfig {
  /** The login service's issuer URL. */
  issuerUrl: string;
  /** The notification service's URL. */
  notificationsUrl: string;
  /** The stage's own app id in the environment's registry. */
  appId: string;
  /** The id of the organization the stage's app belongs to. */
  organizationId: string;
  /** The `notifications` app's id: the audience of the stage's service tokens. */
  notificationsAppId: string;
  signIn: CentralSignIn;
}

/** ACM certificates for CloudFront must live in us-east-1, so every stack does. */
export const REGION = 'us-east-1';

export const ZONE = 'mopm.dev';

export function assertStage(s: string): Stage {
  if (!(STAGES as readonly string[]).includes(s)) {
    throw new Error(`stage must be one of ${STAGES.join(', ')}; got '${s}'`);
  }
  return s as Stage;
}

/** Only beta and gamma are disposable. Prod is the only durable registry. */
export const isDisposable = (stage: Stage): boolean => stage !== 'prod';

/** service/config: the stages' configuration files, one `<stage>.json` each (the e2e workflow reads them too). */
export const CONFIG_DIR = path.resolve(__dirname, '../../../config');

/** The keys a stage's configuration file may have. Anything else is refused, so a misspelt key never passes as absent. */
const FILE_KEYS = ['stage', 'siteDomain', 'condaDomain', 'apiDomain', 'hostedZoneName', 'disposable', 'tutorial', 'central'];
const TUTORIAL_KEYS = ['e2bTemplateId', 'e2bDomain', 'sandboxTimeoutS'];
/** The keys of the central block, every one of them required. */
const CENTRAL_KEYS = ['issuerUrl', 'notificationsUrl', 'appId', 'organizationId', 'notificationsAppId', 'signIn'] as const;
const HOST_NAME = '(?!-)[a-z0-9-]{1,63}(?<!-)(\\.(?!-)[a-z0-9-]{1,63}(?<!-))+';
/** A DNS host name: lower-case labels joined by dots, no scheme, port or path. */
const HOST = new RegExp(`^${HOST_NAME}$`);
/** An https URL: a host name, then an optional path of printable ASCII without `?` or `#`. No port, user, query or fragment. */
const HTTPS_URL = new RegExp(`^https://${HOST_NAME}(/[\\x21\\x22\\x24-\\x3e\\x40-\\x7e]*)?$`);
/** An id in the environment's registry: printable ASCII, no space. */
const CENTRAL_ID = /^[\x21-\x7e]+$/;

const isCentralSignIn = (v: unknown): v is CentralSignIn => v === 'off' || v === 'on';

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);

/**
 * Checks the parsed service/config/<stage>.json (`file` names it in errors) and returns its `tutorial` block. Refuses a key
 * that is not in FILE_KEYS or TUTORIAL_KEYS and a tutorial value of the wrong kind. The other keys' values are held equal to
 * stageConfig by test/config-files.test.ts.
 */
export function parseTutorialConfig(file: string, json: unknown): TutorialConfig | undefined {
  const t = checkFileKeys(file, json).tutorial;
  if (t === undefined) return undefined;
  if (!isObject(t)) throw new Error(`${file}: 'tutorial' must be an object`);
  for (const k of Object.keys(t)) {
    if (!TUTORIAL_KEYS.includes(k)) throw new Error(`${file}: unknown key 'tutorial.${k}'; the keys are ${TUTORIAL_KEYS.join(', ')}`);
  }
  const out: TutorialConfig = {};
  if (t.e2bTemplateId !== undefined) {
    if (typeof t.e2bTemplateId !== 'string' || !/^[A-Za-z0-9_-]+$/.test(t.e2bTemplateId)) {
      throw new Error(`${file}: 'tutorial.e2bTemplateId' must be a non-empty string of letters, digits, '-' and '_'`);
    }
    out.e2bTemplateId = t.e2bTemplateId;
  }
  if (t.e2bDomain !== undefined) {
    if (typeof t.e2bDomain !== 'string' || !HOST.test(t.e2bDomain)) {
      throw new Error(`${file}: 'tutorial.e2bDomain' must be a host name such as e2b.app (no scheme, port or path)`);
    }
    out.e2bDomain = t.e2bDomain;
  }
  if (t.sandboxTimeoutS !== undefined) {
    if (typeof t.sandboxTimeoutS !== 'number' || !Number.isInteger(t.sandboxTimeoutS) || t.sandboxTimeoutS <= 0) {
      throw new Error(`${file}: 'tutorial.sandboxTimeoutS' must be a whole number of seconds above 0`);
    }
    out.sandboxTimeoutS = t.sandboxTimeoutS;
  }
  return out;
}

/** The parsed file as an object whose every top-level key is one of FILE_KEYS. */
function checkFileKeys(file: string, json: unknown): Record<string, unknown> {
  if (!isObject(json)) throw new Error(`${file}: must be a JSON object`);
  for (const k of Object.keys(json)) {
    if (!FILE_KEYS.includes(k)) throw new Error(`${file}: unknown key '${k}'; the keys are ${FILE_KEYS.join(', ')}`);
  }
  return json;
}

/**
 * Checks the parsed service/config/<stage>.json (`file` names it in errors) and returns its `central` block, or undefined when
 * the file has none (the stage is not hooked in). Refuses what parseTutorialConfig refuses at the top level, a block that is not
 * an object, an unknown key in it, a block without one of its six keys, and a value of the wrong form. Never a partial block.
 */
export function parseCentralConfig(file: string, json: unknown): CentralConfig | undefined {
  const c = checkFileKeys(file, json).central;
  if (c === undefined) return undefined;
  if (!isObject(c)) throw new Error(`${file}: 'central' must be an object`);
  for (const k of Object.keys(c)) {
    if (!(CENTRAL_KEYS as readonly string[]).includes(k)) throw new Error(`${file}: unknown key 'central.${k}'; the keys are ${CENTRAL_KEYS.join(', ')}`);
  }
  for (const k of CENTRAL_KEYS) {
    if (c[k] === undefined) {
      throw new Error(`${file}: 'central.${k}' is missing; a central block names all of ${CENTRAL_KEYS.join(', ')}, or the file has no central block`);
    }
  }
  const url = (k: 'issuerUrl' | 'notificationsUrl'): string => {
    const v = c[k];
    if (typeof v !== 'string' || !HTTPS_URL.test(v)) {
      throw new Error(`${file}: 'central.${k}' must be an https:// URL: a lower-case host, then an optional path, with no port, user, query or fragment`);
    }
    return v;
  };
  const id = (k: 'appId' | 'organizationId' | 'notificationsAppId'): string => {
    const v = c[k];
    if (typeof v !== 'string' || !CENTRAL_ID.test(v)) throw new Error(`${file}: 'central.${k}' must be a non-empty string of printable ASCII characters with no space`);
    return v;
  };
  const issuerUrl = url('issuerUrl');
  const notificationsUrl = url('notificationsUrl');
  const appId = id('appId');
  const organizationId = id('organizationId');
  const notificationsAppId = id('notificationsAppId');
  const signIn = c.signIn;
  if (!isCentralSignIn(signIn)) throw new Error(`${file}: 'central.signIn' must be 'off' or 'on'`);
  return { issuerUrl, notificationsUrl, appId, organizationId, notificationsAppId, signIn };
}

/** The `central` block of service/config/<stage>.json, checked (parseCentralConfig); undefined when the file has none. */
export function readCentralConfig(stage: Stage): CentralConfig | undefined {
  return parseCentralConfig(`service/config/${stage}.json`, readStageFile(stage));
}

const readStageFile = (stage: Stage): unknown => JSON.parse(fs.readFileSync(path.join(CONFIG_DIR, `${stage}.json`), 'utf8'));

/** The `tutorial` block of service/config/<stage>.json, checked (parseTutorialConfig). */
export function readTutorialConfig(stage: Stage): TutorialConfig | undefined {
  return parseTutorialConfig(`service/config/${stage}.json`, readStageFile(stage));
}

/**
 * A stage's configuration. `tutorial` and `central` default to the blocks in service/config/<stage>.json (readTutorialConfig,
 * readCentralConfig); tests pass their own.
 */
export function stageConfig(
  stage: Stage,
  hostedZoneId?: string,
  tutorial: TutorialConfig | undefined = readTutorialConfig(stage),
  central: CentralConfig | undefined = readCentralConfig(stage),
): StageConfig {
  const site = stage === 'prod' ? ZONE : `${stage}.${ZONE}`;
  return {
    stage,
    siteDomain: site,
    condaDomain: `conda.${site}`,
    apiDomain: `api.${site}`,
    // Each stage account holds only its own zone; prod holds mopm.dev and delegates beta and gamma (service/infra/dns).
    hostedZoneName: site,
    ...(hostedZoneId ? { hostedZoneId } : {}),
    ...(tutorial ? { tutorial } : {}),
    ...(central ? { central } : {}),
  };
}

/** Role names the bucket and table policies exempt from the delete deny. Created by the access/service stacks. */
export const takedownRoleName = (s: Stage) => `mopm-${s}-takedown`;
export const cleanupRoleName = (s: Stage) => `mopm-${s}-cleanup`;

/** Roles that may delete data on this stage: takedown everywhere, cleanup only where disposable. */
export const deleteAllowedRoleNames = (s: Stage): string[] =>
  isDisposable(s) ? [takedownRoleName(s), cleanupRoleName(s)] : [takedownRoleName(s)];

export const channelBucketName = (s: Stage, account: string) => `mopm-${s}-channel-${account}`;
export const siteBucketName = (s: Stage, account: string) => `mopm-${s}-site-${account}`;
export const tableName = (s: Stage, table: string) => `mopm-${s}-${table}`;

/** The secret holding a stage's GitHub OAuth app ({"client_id","client_secret"}); created by service/infra/access/lib/oauth-secret.ts. */
export const oauthSecretName = (s: Stage) => `mopm/${s}/github-oauth`;

/**
 * The secret holding a stage's edge-origin value: the site distribution sends it to the API as the `x-mopm-edge` origin
 * header on `/api/*`, so a function can tell a request that came through the site host. Generated when the site stack
 * creates it (lib/site-stack.ts); never written by hand.
 */
export const edgeOriginSecretName = (s: Stage) => `mopm/${s}/edge-origin`;

/**
 * The secret holding a stage's E2B API key (`{"api_key": "<key>"}`). The API stack creates it empty (lib/api-stack.ts): no value
 * is generated, and the operator writes the key (service/docs/runbook.md). Only the tutorial sandbox function may read it.
 */
export const e2bSecretName = (s: Stage) => `mopm/${s}/e2b`;

/**
 * The secret holding a stage's app credential key (the ES256 private key the notifier signs its app credential with,
 * docs/design/central-login-and-notifications.md, section 4.1). The API stack creates it empty (lib/api-stack.ts): the operator
 * writes the key, and only the notifier function may read it. The function reads it on a stage with a `central` block only.
 */
export const appCredentialKeySecretName = (s: Stage) => `mopm/${s}/app-credential-key`;

/** The SNS topic every alarm of the publish stack sends to, on `ALARM` and on `OK`; the notifier subscribes to it. */
export const alarmsTopicName = (s: Stage) => `mopm-${s}-alarms`;
/** The notifier's dead-letter queue (standard): messages SNS could not get handled, and those the function sets aside itself. */
export const notifierDlqName = (s: Stage) => `mopm-${s}-notifier-dlq`;
/** The queue the API sends account notices to (a member added or removed, an API token created); the notifier takes it. Standard. */
export const notifyQueueName = (s: Stage) => `mopm-${s}-notify`;

/** FIFO queues of the publish pipeline (the API stack builds the validate queue's URL from the name, so the names live here). */
export const validateQueueName = (s: Stage) => `mopm-${s}-validate.fifo`;
export const validateDlqName = (s: Stage) => `mopm-${s}-validate-dlq.fifo`;
export const indexQueueName = (s: Stage) => `mopm-${s}-index.fifo`;
export const indexDlqName = (s: Stage) => `mopm-${s}-index-dlq.fifo`;
export const groupQueueName = (s: Stage) => `mopm-${s}-group.fifo`;
export const groupDlqName = (s: Stage) => `mopm-${s}-group-dlq.fifo`;

/** The four subdirs every channel has (spec/channel.md, Layout). Same list as SUBDIRS_V1 in service/api (a test compares them). */
export const CHANNEL_SUBDIRS = ['noarch', 'linux-64', 'linux-aarch64', 'osx-arm64'] as const;

/**
 * The conda-forge name mirror: one object in the channel bucket, written by the mirror job and read by the validators
 * (service/api/src/validate/native-mirror.ts, MIRROR_KEY; publish.test.ts holds the two equal).
 */
export const NATIVE_MIRROR_KEY = 'native-mirror/conda-forge-names.gz';
