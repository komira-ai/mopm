import { GetCommand } from '@aws-sdk/lib-dynamodb';
import type { DocClient } from './dynamo-store';

/**
 * How the stage hooks into its environment's central services (docs/design/central-login-and-notifications.md, section 2):
 * the six `central_*` attributes of the `stage_settings` item of the stage's config table. The API stack writes them,
 * all together, only when service/config/<stage>.json has a `central` block (service/infra/stacks/lib/stage-settings.ts);
 * the Rust functions read the same attributes (service/lambda/web/src/settings.rs). The API's device login takes the login
 * service's flow from them (src/http/lambda.ts, configureAuth), and
 * the account notices are sent only when they are present (src/http/lambda.ts, hookInNotices).
 */

/** The key of the settings item in the config table. */
export const STAGE_SETTINGS_KEY = 'stage_settings';

/** Whether the stage's sign-in goes through the environment's login service (`central_sign_in`). */
export type CentralSignIn = 'off' | 'on';

/** The item's central attributes, checked. */
export interface CentralSettings {
  /** The login service's issuer, an https URL (`central_issuer_url`). */
  issuerUrl: string;
  /** The notification service, an https URL (`central_notifications_url`). */
  notificationsUrl: string;
  /** The stage's own app id in the environment's registry (`central_app_id`). */
  appId: string;
  /** The id of the organization the stage's app belongs to (`central_organization_id`). */
  organizationId: string;
  /** The `notifications` app's id, the audience of the stage's service tokens (`central_notifications_app_id`). */
  notificationsAppId: string;
  signIn: CentralSignIn;
}

/** What the read finds: the stage is not hooked in (none of the attributes), or it is, with these settings. */
export type Central = { hookedIn: false } | { hookedIn: true; settings: CentralSettings };

export const NOT_HOOKED_IN: Central = { hookedIn: false };

/** The stage's app name in the environment's registry: `mopm` for prod, `mopm-<stage>` for the others (section 2). */
export const centralAppName = (stage: string): string => (stage === 'prod' ? 'mopm' : `mopm-${stage}`);

/** The API cannot start: the item's central attributes are partial or malformed, or the item could not be read. */
export class CentralSettingsError extends Error {
  override name = 'CentralSettingsError';
}

/** The item's central attributes: all of them, or none. */
const CENTRAL_ATTRIBUTES = [
  'central_issuer_url',
  'central_notifications_url',
  'central_app_id',
  'central_organization_id',
  'central_notifications_app_id',
  'central_sign_in',
] as const;
type CentralAttribute = (typeof CENTRAL_ATTRIBUTES)[number];

const HOST_NAME = '(?!-)[a-z0-9-]{1,63}(?<!-)(\\.(?!-)[a-z0-9-]{1,63}(?<!-))+';
/** `https://`, a host name, then an optional path of printable ASCII without `?` or `#`: no port, user, query or fragment. */
const HTTPS_URL = new RegExp(`^https://${HOST_NAME}(/[\\x21\\x22\\x24-\\x3e\\x40-\\x7e]*)?$`);
/** A registry id: printable ASCII, no space. */
const CENTRAL_ID = /^[\x21-\x7e]+$/;

const isCentralSignIn = (v: string): v is CentralSignIn => v === 'off' || v === 'on';

const invalid = (why: string) => new CentralSettingsError(`the ${STAGE_SETTINGS_KEY} item is not valid: ${why}`);

/**
 * The central settings of the `stage_settings` item (as the document client returns it; `undefined` when the table has no
 * such item). An item with none of the attributes is not hooked in. One with some but not all of them, or one of the wrong
 * form, is refused with a CentralSettingsError naming the attribute. Other attributes are not read.
 */
export function centralFromItem(item: Record<string, unknown> | undefined): Central {
  if (item === undefined || CENTRAL_ATTRIBUTES.every((a) => !(a in item))) return NOT_HOOKED_IN;
  const attribute = (name: CentralAttribute): string => {
    if (!(name in item)) throw invalid(`${name} is missing; the central_* attributes are all six or none`);
    const v = item[name];
    if (typeof v !== 'string') throw invalid(`${name} is not a string`);
    return v;
  };
  const url = (name: CentralAttribute): string => {
    const v = attribute(name);
    if (!HTTPS_URL.test(v)) throw invalid(`${name} is not an https:// URL with a lower-case host and no port, user, query or fragment`);
    return v;
  };
  const id = (name: CentralAttribute): string => {
    const v = attribute(name);
    if (!CENTRAL_ID.test(v)) throw invalid(`${name} is not printable ASCII with no space`);
    return v;
  };
  const issuerUrl = url('central_issuer_url');
  const notificationsUrl = url('central_notifications_url');
  const appId = id('central_app_id');
  const organizationId = id('central_organization_id');
  const notificationsAppId = id('central_notifications_app_id');
  const signIn = attribute('central_sign_in');
  if (!isCentralSignIn(signIn)) throw invalid('central_sign_in is not off or on');
  return { hookedIn: true, settings: { issuerUrl, notificationsUrl, appId, organizationId, notificationsAppId, signIn } };
}

/**
 * Reads the `stage_settings` item of the config table `table` (one consistent GetItem) and returns its central settings
 * (centralFromItem). A table without the item is not hooked in: the item exists only where the stack writes it. A failed
 * read is a CentralSettingsError naming the item, with the read's error as its cause.
 */
export async function readCentral(doc: DocClient, table: string): Promise<Central> {
  let item: Record<string, unknown> | undefined;
  try {
    const r = await doc.send(new GetCommand({ TableName: table, Key: { key: STAGE_SETTINGS_KEY }, ConsistentRead: true }));
    item = r.Item;
  } catch (cause) {
    throw new CentralSettingsError(`reading the ${STAGE_SETTINGS_KEY} item: ${String(cause)}`, { cause });
  }
  return centralFromItem(item);
}
