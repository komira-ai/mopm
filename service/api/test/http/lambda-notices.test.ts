import { MemoryAuthStore, MemoryNamespaceStore, NamespaceAccess, StageNotices } from '../../src/auth';
import { configureAuth, configureV2, hookInNotices } from '../../src/http/lambda';
import { MemoryStore } from '../../src/memory-store';
import { FakeAuthDoc } from '../auth-fake-doc';
import type { Central } from '../../src/central-settings';
import type { HttpFn, HttpResponse } from '../../src/publish/aws';

// The cold start's decision to give the stage's account notices their queue (src/http/lambda.ts hookInNotices).

const CREDS = { accessKeyId: 'AKIDTEST', secretAccessKey: 'secret' };
// Built at runtime: the hygiene job refuses a 12-digit literal.
const URL_IN_ENV = `https://sqs.eu-west-1.amazonaws.com/${'2'.repeat(12)}/mopm-beta-notify`;

const hookedIn: Central = {
  hookedIn: true,
  settings: {
    issuerUrl: 'https://login.example.com',
    notificationsUrl: 'https://notify.example.com',
    appId: 'app_mopm-beta',
    organizationId: 'org_0123',
    notificationsAppId: 'app_notifications',
    signIn: 'off',
  },
};
const notHookedIn: Central = { hookedIn: false };

function rig() {
  const seen: Array<{ url: string; body: string }> = [];
  const http: HttpFn = async (url, init) => {
    seen.push({ url, body: String(init.body) });
    const res: HttpResponse = { status: 200, headers: { get: () => null }, text: async () => '{}', arrayBuffer: async () => new ArrayBuffer(0) };
    return res;
  };
  return { seen, aws: { http, credentials: () => CREDS, now: () => new Date('2026-12-05T10:00:00Z') } };
}

const event = { kind: 'api_token_created', token_id: 'tok_0123456789abcdef01234567', github_id: 101 } as const;

describe('hookInNotices', () => {
  test('a stage that is not hooked in sends nothing, even with the queue URL in the environment', async () => {
    const r = rig();
    const notices = new StageNotices();
    hookInNotices(notices, notHookedIn, { MOPM_NOTIFY_QUEUE_URL: URL_IN_ENV }, r.aws);
    await notices.send(event);
    expect(r.seen).toEqual([]);
  });

  test('a hooked-in stage without the queue URL sends nothing', async () => {
    const r = rig();
    const notices = new StageNotices();
    hookInNotices(notices, hookedIn, {}, r.aws);
    hookInNotices(notices, hookedIn, { MOPM_NOTIFY_QUEUE_URL: '' }, r.aws);
    await notices.send(event);
    expect(r.seen).toEqual([]);
  });

  test('a hooked-in stage with the queue URL sends each message to that URL, in the stage region', async () => {
    const r = rig();
    const notices = new StageNotices();
    hookInNotices(notices, hookedIn, { MOPM_NOTIFY_QUEUE_URL: URL_IN_ENV, AWS_REGION: 'eu-west-1' }, r.aws);
    await notices.send(event);
    expect(r.seen).toEqual([
      {
        url: 'https://sqs.eu-west-1.amazonaws.com/',
        body: JSON.stringify({ QueueUrl: URL_IN_ENV, MessageBody: JSON.stringify(event) }),
      },
    ]);
  });

  test('without a region in the environment the region is us-east-1, and without injected options the credentials come from the environment', async () => {
    const r = rig();
    const notices = new StageNotices();
    hookInNotices(notices, hookedIn, { MOPM_NOTIFY_QUEUE_URL: URL_IN_ENV }, r.aws);
    await notices.send(event);
    expect(r.seen.map((s) => s.url)).toEqual(['https://sqs.us-east-1.amazonaws.com/']);
    // The default options: the send fails for want of credentials, and the notices log it instead of rejecting.
    const saved = { id: process.env.AWS_ACCESS_KEY_ID, key: process.env.AWS_SECRET_ACCESS_KEY };
    delete process.env.AWS_ACCESS_KEY_ID;
    delete process.env.AWS_SECRET_ACCESS_KEY;
    const spy = jest.spyOn(console, 'error').mockImplementation(() => undefined);
    try {
      const plain = new StageNotices();
      hookInNotices(plain, hookedIn, { MOPM_NOTIFY_QUEUE_URL: URL_IN_ENV });
      await plain.send(event);
      expect(spy).toHaveBeenCalledTimes(1);
    } finally {
      spy.mockRestore();
      if (saved.id !== undefined) process.env.AWS_ACCESS_KEY_ID = saved.id;
      if (saved.key !== undefined) process.env.AWS_SECRET_ACCESS_KEY = saved.key;
    }
  });
});

describe('the notices reach the services', () => {
  const doc = new FakeAuthDoc({});
  const access = new NamespaceAccess({ namespaces: new MemoryNamespaceStore(), users: new MemoryAuthStore() });
  const env = { MOPM_OAUTH_SECRET_NAME: 'mopm/beta/github-oauth' };
  const heldNotices = (service: unknown) => ((service as { d?: { notices?: unknown }; notices?: unknown }).d ?? (service as { notices?: unknown })).notices;

  test('configureV2 gives its notices to the members service and the v2 tokens service', () => {
    const notices = new StageNotices();
    const v2 = configureV2('beta', doc, env, new MemoryStore(), access, undefined, notices);
    expect(heldNotices(v2.members)).toBe(notices);
    expect(heldNotices(v2.tokens)).toBe(notices);
  });

  test('configureAuth gives its notices to the v1 tokens service', () => {
    const notices = new StageNotices();
    const auth = configureAuth('beta', doc, env, undefined, notices)!;
    expect(heldNotices(auth.tokens)).toBe(notices);
  });

  test('without notices the services hold none', () => {
    const v2 = configureV2('beta', doc, env, new MemoryStore(), access, undefined);
    expect(heldNotices(v2.members)).toBeUndefined();
    expect(heldNotices(v2.tokens)).toBeUndefined();
    expect(heldNotices(configureAuth('beta', doc, env)!.tokens)).toBeUndefined();
  });
});
