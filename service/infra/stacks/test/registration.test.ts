import * as fs from 'fs';
import * as path from 'path';
import { STAGES, Stage, stageConfig } from '../lib/config';

// The registration records of service/config/registration (docs/design/central-login-and-notifications.md, section 2): data for an
// administrator of the central registry, read by nothing at run time.

type Json = Record<string, any>;
const DIR = path.resolve(__dirname, '../../../config/registration');
/** The notifier's table of the eight alarms and their kinds, which alarm.rs embeds; every kind it publishes must be one a record declares. */
const ALARM_JSON = path.resolve(__dirname, '../../../lambda/fn_notifier/src/alarm.json');
/** The notifier's table of the three account notice kinds, which account.rs embeds. */
const ACCOUNT_JSON = path.resolve(__dirname, '../../../lambda/fn_notifier/src/account.json');
const alarmTable = (): Json[] => JSON.parse(fs.readFileSync(ALARM_JSON, 'utf8')).alarms;
const accountTable = (): Json[] => JSON.parse(fs.readFileSync(ACCOUNT_JSON, 'utf8')).kinds;

const text = (s: Stage) => fs.readFileSync(path.join(DIR, `${s}.json`), 'utf8');
const record = (s: Stage): Json => JSON.parse(text(s));
const placeholder = (v: unknown) => typeof v === 'string' && /^<[^<>]+>$/.test(v);

describe.each(STAGES)('the registration record of %s', (stage) => {
  const r = record(stage);
  const c = stageConfig(stage);

  test('has exactly the fields of the registry schema, with settings empty', () => {
    expect(Object.keys(r).sort()).toEqual(
      ['auth', 'description', 'display_name', 'environment_id', 'health_url', 'name', 'notification_kinds', 'organization_id', 'owner', 'settings', 'url'].sort(),
    );
    expect(r.settings).toEqual([]);
  });

  test('is named mopm-<stage>, and mopm on prod', () => {
    expect(r.name).toBe(stage === 'prod' ? 'mopm' : `mopm-${stage}`);
  });

  test("its url is the stage's site and its health url the stage's API health route", () => {
    expect(r.url).toBe(`https://${c.siteDomain}/`);
    expect(r.health_url).toBe(`https://${c.apiDomain}/api/v1/health`);
  });

  test('has one P-256 credential key whose coordinates are placeholders, and no private part', () => {
    expect(r.auth).toEqual({ credential_keys: [{ kty: 'EC', crv: 'P-256', x: '<43 characters>', y: '<43 characters>' }] });
    // No base64url run of a coordinate's or a private scalar's length (43 characters) anywhere in the file.
    expect(text(stage)).not.toMatch(/[A-Za-z0-9_-]{43}/);
  });

  test('the environment, the organization and the owner are placeholders for the administrator', () => {
    expect([r.environment_id, r.organization_id, r.owner]).toEqual(['<the environment>', "<the registry's organization>", { team: '<the organization that runs mopm>' }]);
    expect([r.environment_id, r.organization_id, r.owner.team].every(placeholder)).toBe(true);
  });

  test('declares the five alarm kinds and the three account notice kinds, sorted by name, each with a severity the notification service knows', () => {
    expect(r.notification_kinds.map((k: Json) => k.name)).toEqual([
      'api_token_created',
      'dead_letters',
      'group_invariant',
      'group_pending_rows',
      'group_stalled',
      'namespace_member_added',
      'namespace_member_removed',
      'native_mirror_failed',
    ]);
    for (const k of r.notification_kinds) {
      expect(Object.keys(k).sort()).toEqual(['default_severity', 'description', 'name']);
      expect(['info', 'warning', 'error', 'critical']).toContain(k.default_severity);
      expect(k.description).not.toBe('');
    }
  });

  test('the account notice kinds are info', () => {
    const info = r.notification_kinds.filter((k: Json) => k.default_severity === 'info').map((k: Json) => k.name);
    expect(info).toEqual(['api_token_created', 'namespace_member_added', 'namespace_member_removed']);
  });

  test('its kinds are exactly the kinds the notifier publishes (service/lambda/fn_notifier/src/alarm.json and account.json)', () => {
    const alarms = alarmTable().map((a) => a.kind);
    expect(alarms).toHaveLength(8);
    const accounts = accountTable().map((k) => k.name);
    expect(accounts).toHaveLength(3);
    for (const k of [...alarms, ...accounts]) expect(k).toMatch(/^[a-z_]+$/);
    expect(r.notification_kinds.map((k: Json) => k.name)).toEqual([...new Set([...alarms, ...accounts])].sort());
  });

  test("each account notice kind's severity is the one the notifier sends it with", () => {
    const sent = accountTable().map((k) => [k.name, k.severity]);
    const declared = sent.map(([name]) => [name, r.notification_kinds.find((k: Json) => k.name === name)?.default_severity]);
    expect(declared).toEqual(sent);
  });
});

describe('the three registration records', () => {
  const records = STAGES.map(record);

  test('are one per stage, beta, gamma and prod, and nothing else is in the directory but the README', () => {
    expect([...STAGES].sort()).toEqual(['beta', 'gamma', 'prod']);
    expect(fs.readdirSync(DIR).sort()).toEqual(['README.md', 'beta.json', 'gamma.json', 'prod.json']);
  });

  test('differ in name, display name, url and health url, each value its own', () => {
    for (const field of ['name', 'display_name', 'url', 'health_url']) {
      expect([field, new Set(records.map((r) => r[field])).size]).toEqual([field, 3]);
    }
  });

  test('share everything else, the kinds among it', () => {
    const rest = (r: Json) => Object.fromEntries(Object.entries(r).filter(([k]) => !['name', 'display_name', 'url', 'health_url'].includes(k)));
    expect(rest(records[1]!)).toEqual(rest(records[0]!));
    expect(rest(records[2]!)).toEqual(rest(records[0]!));
    expect(records[1]!.notification_kinds).toEqual(records[0]!.notification_kinds);
    expect(records[2]!.notification_kinds).toEqual(records[0]!.notification_kinds);
  });
});
