import * as fs from 'fs';
import * as path from 'path';
import { CentralSettingsError, centralFromItem, NOT_HOOKED_IN, readCentral } from '../src/central-settings';
import { FakeDoc } from './publish/fake-doc';

// The API's read of the stage's central settings (the `central_*` attributes of the config table's `stage_settings` item).

/** The item the API stack writes for a beta with a full central block, as DynamoDB holds it (the Rust functions read it too). */
const FIXTURE = path.resolve(__dirname, '../../lambda/web/tests/fixtures/stage_settings_item_central.json');

/** An attribute-value item as the document client returns it: strings, booleans and numbers as themselves. */
function plain(item: Record<string, Record<string, unknown>>): Record<string, unknown> {
  return Object.fromEntries(
    Object.entries(item).map(([k, v]) => {
      if ('S' in v) return [k, v.S];
      if ('BOOL' in v) return [k, v.BOOL];
      return [k, Number(v.N)];
    }),
  );
}

/** The item without a central block: what every stage holds today. */
const today = {
  key: 'stage_settings',
  redirect_uri: 'https://beta.mopm.dev/api/v2/auth/web/callback',
  site_origin: 'https://beta.mopm.dev',
  require_2fa: true,
  e2b_domain: 'e2b.app',
  sandbox_timeout_s: 1800,
};

const central = {
  central_issuer_url: 'https://login.example.com',
  central_notifications_url: 'https://notify.example.com/v1',
  central_app_id: 'app_mopm-beta',
  central_organization_id: 'org_0123',
  central_notifications_app_id: 'app_notifications',
  central_sign_in: 'off',
};
const ATTRIBUTES = Object.keys(central);

const refused = (item: Record<string, unknown>): string => {
  try {
    centralFromItem(item);
  } catch (err) {
    expect(err).toBeInstanceOf(CentralSettingsError);
    expect((err as Error).name).toBe('CentralSettingsError');
    return (err as Error).message;
  }
  throw new Error('not refused');
};

describe('centralFromItem', () => {
  test('an item with no central attribute, or no item at all, is not hooked in', () => {
    expect(centralFromItem(today)).toEqual({ hookedIn: false });
    expect(centralFromItem(undefined)).toEqual({ hookedIn: false });
    expect(NOT_HOOKED_IN).toEqual({ hookedIn: false });
  });

  test('the item the stack writes for a full central block is read into typed values', () => {
    const item = plain(JSON.parse(fs.readFileSync(FIXTURE, 'utf8')));
    expect(centralFromItem(item)).toEqual({
      hookedIn: true,
      settings: {
        issuerUrl: 'https://login.example.com',
        notificationsUrl: 'https://notify.example.com/v1',
        appId: 'app_mopm-beta',
        organizationId: 'org_0123',
        notificationsAppId: 'app_notifications',
        signIn: 'on',
      },
    });
    expect(centralFromItem({ ...today, ...central })).toMatchObject({ hookedIn: true, settings: { signIn: 'off' } });
  });

  test.each(ATTRIBUTES)('a partial block is refused at start: one without %s', (missing) => {
    const item: Record<string, unknown> = { ...today, ...central };
    delete item[missing];
    expect(refused(item)).toBe(`the stage_settings item is not valid: ${missing} is missing; the central_* attributes are all six or none`);
  });

  test('one central attribute alone is as partial as five', () => {
    expect(refused({ ...today, central_sign_in: 'off' })).toBe(
      'the stage_settings item is not valid: central_issuer_url is missing; the central_* attributes are all six or none',
    );
  });

  test.each(ATTRIBUTES)('%s that is not a string is refused', (attribute) => {
    for (const bad of [1, true, null, ['x'], { S: 'x' }]) {
      expect(refused({ ...today, ...central, [attribute]: bad })).toBe(`the stage_settings item is not valid: ${attribute} is not a string`);
    }
  });

  test.each(['', 'On', 'OFF', 'true', 'yes', 'enabled', ' on'])('the sign-in value %p is refused: only off and on', (bad) => {
    expect(refused({ ...today, ...central, central_sign_in: bad })).toBe('the stage_settings item is not valid: central_sign_in is not off or on');
  });

  test.each(['central_issuer_url', 'central_notifications_url'])('%s must be https and a lower-case host, with no port, user, query or fragment', (attribute) => {
    for (const bad of [
      '',
      'http://login.example.com',
      'https://',
      'https://login',
      'https://Login.example.com',
      'https://login.example.com:8443',
      'https://u@login.example.com',
      'https://login.example.com/a?b',
      'https://login.example.com/#x',
      'https://login.example.com/a b',
      'https://-login.example.com',
      'https://login-.example.com',
      'https://login..example.com',
      'https://.login.example.com',
      'https://login.example.com.',
      `https://${'a'.repeat(64)}.example.com`,
      'login.example.com',
    ]) {
      expect(refused({ ...today, ...central, [attribute]: bad })).toBe(
        `the stage_settings item is not valid: ${attribute} is not an https:// URL with a lower-case host and no port, user, query or fragment`,
      );
    }
    for (const good of ['https://pr-12.login.example.com/realms/a_b-1/', `https://${'a'.repeat(63)}.example.com`]) {
      expect(centralFromItem({ ...today, ...central, [attribute]: good })).toMatchObject({ hookedIn: true });
    }
  });

  test.each(['central_app_id', 'central_organization_id', 'central_notifications_app_id'])('%s that is empty or has a space is refused', (attribute) => {
    for (const bad of ['', 'a b', ' a', 'a\n', 'café']) {
      expect(refused({ ...today, ...central, [attribute]: bad })).toBe(`the stage_settings item is not valid: ${attribute} is not printable ASCII with no space`);
    }
  });

  test('other attributes next to the central ones are not read', () => {
    expect(centralFromItem({ ...today, ...central, central_relay_url: ['not', 'read'] })).toMatchObject({ hookedIn: true });
  });
});

describe('readCentral', () => {
  const docWith = (item?: Record<string, unknown>) => {
    const doc = new FakeDoc({ 'mopm-beta-config': 'key' });
    if (item) doc.table('mopm-beta-config').set('stage_settings', item);
    return doc;
  };

  test('one GetItem of the stage_settings key; a table without the item is not hooked in', async () => {
    const doc = docWith();
    expect(await readCentral(doc, 'mopm-beta-config')).toEqual({ hookedIn: false });
    expect(doc.sent).toEqual(['GetCommand']);
  });

  test("today's item is not hooked in; with the central attributes it is", async () => {
    expect(await readCentral(docWith(today), 'mopm-beta-config')).toEqual({ hookedIn: false });
    expect(await readCentral(docWith({ ...today, ...central }), 'mopm-beta-config')).toMatchObject({ hookedIn: true, settings: { appId: 'app_mopm-beta' } });
  });

  test('the read is consistent and asks for the stage_settings key of the given table', async () => {
    const inputs: unknown[] = [];
    const doc = {
      send: async (cmd: { input: unknown }) => {
        inputs.push(cmd.input);
        return { Item: undefined };
      },
    };
    await readCentral(doc, 'mopm-gamma-config');
    expect(inputs).toEqual([{ TableName: 'mopm-gamma-config', Key: { key: 'stage_settings' }, ConsistentRead: true }]);
  });

  test('a malformed item is refused with the named error', async () => {
    await expect(readCentral(docWith({ ...today, ...central, central_sign_in: 'maybe' }), 'mopm-beta-config')).rejects.toThrow(
      new CentralSettingsError('the stage_settings item is not valid: central_sign_in is not off or on'),
    );
  });

  test('a failed read is a CentralSettingsError naming the item, with the cause kept', async () => {
    const cause = Object.assign(new Error('Rate exceeded'), { name: 'ThrottlingException' });
    const err = await readCentral({ send: async () => Promise.reject(cause) }, 'mopm-beta-config').catch((e: unknown) => e);
    expect(err).toBeInstanceOf(CentralSettingsError);
    expect((err as Error).message).toBe('reading the stage_settings item: ThrottlingException: Rate exceeded');
    expect((err as Error).cause).toBe(cause);
  });
});
