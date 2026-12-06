import type { FetchLike } from '../../src/auth';
import { centralAppName, NOT_HOOKED_IN, type Central, type CentralSettings } from '../../src/central-settings';
import { configureAuth, deviceLoginCentral } from '../../src/http/lambda';
import type { SecretReader } from '../../src/http/oauth-secret';
import { FakeAuthDoc } from '../auth-fake-doc';
import { fakeGitHub } from '../auth-helpers';

/**
 * The handler's wiring of the device login to the stage's central settings: a stage with the block and central_sign_in on runs
 * the login service's flow for a client that asks for it; a stage without the block, or with sign-in off, runs GitHub's flow
 * for every start, as before.
 */

const SECRET: SecretReader = async () => JSON.stringify({ client_id: 'Iv1.abcdef012345' });
const ENV = { MOPM_OAUTH_SECRET_NAME: 'mopm/beta/github-oauth' };
const settings = (signIn: 'on' | 'off'): CentralSettings => ({
  issuerUrl: 'https://login.example.com',
  notificationsUrl: 'https://notify.example.com',
  appId: 'app_mopm_beta',
  organizationId: 'org_0001',
  notificationsAppId: 'app_notifications',
  signIn,
});

/** Every GitHub URL answers as GitHub does; the login service's /device/authorize answers a start; calls are recorded. */
function world() {
  const gh = fakeGitHub();
  const urls: string[] = [];
  const fetchFn: FetchLike = async (url, init) => {
    urls.push(url);
    if (url === 'https://login.example.com/device/authorize') {
      return { ok: true, status: 200, json: async () => ({ device_code: 'ls-code', user_code: 'BCDF-GHJK', verification_uri: 'https://hub.example.com/device', expires_in: 300, interval: 5 }) };
    }
    return gh.fetchFn(url, init);
  };
  return { urls, fetchFn };
}

async function startWith(central: Central) {
  const w = world();
  const auth = configureAuth('beta', new FakeAuthDoc({ stage: 'beta' }), ENV, SECRET, () => central, w.fetchFn)!;
  const spy = jest.spyOn(console, 'log').mockImplementation(() => undefined);
  try {
    const s = await (await auth.devices()).start({ client: 'mopm 0.1.0', sign_in: ['login_service'] });
    return { s, urls: w.urls };
  } finally {
    spy.mockRestore();
  }
}

describe('configureAuth with the stage central settings', () => {
  test("a stage with central_sign_in on runs the login service's flow for a start that asks for it", async () => {
    const { s, urls } = await startWith({ hookedIn: true, settings: settings('on') });
    expect(s.verification_uri).toBe('https://hub.example.com/device');
    expect(urls).toEqual(['https://login.example.com/device/authorize']);
  });

  test("a stage with central_sign_in off, or without the central block, runs GitHub's flow for the same start", async () => {
    for (const central of [{ hookedIn: true as const, settings: settings('off') }, NOT_HOOKED_IN]) {
      const { s, urls } = await startWith(central);
      expect(s.verification_uri).toBe('https://github.com/login/device');
      expect(urls).toEqual(['https://github.com/login/device/code']);
    }
  });

  test('the central settings are read when the device login is first built, not when the wiring is made', async () => {
    let central: Central = NOT_HOOKED_IN;
    const w = world();
    const auth = configureAuth('beta', new FakeAuthDoc({ stage: 'beta' }), ENV, SECRET, () => central, w.fetchFn)!;
    central = { hookedIn: true, settings: settings('on') };
    const spy = jest.spyOn(console, 'log').mockImplementation(() => undefined);
    try {
      await (await auth.devices()).start({ client: 'mopm 0.1.0', sign_in: ['login_service'] });
    } finally {
      spy.mockRestore();
    }
    expect(w.urls).toEqual(['https://login.example.com/device/authorize']);
  });
});

describe("the stage's app", () => {
  test('is mopm for prod and mopm-<stage> for the others', () => {
    expect(['beta', 'gamma', 'prod'].map(centralAppName)).toEqual(['mopm-beta', 'mopm-gamma', 'mopm']);
  });

  test('the login service hook carries the app name of its stage, and a stage without the block has none', () => {
    const hook = deviceLoginCentral('prod', { hookedIn: true, settings: settings('on') }, world().fetchFn);
    expect({ appName: hook?.appName, settings: hook?.settings }).toEqual({ appName: 'mopm', settings: settings('on') });
    expect(deviceLoginCentral('beta', NOT_HOOKED_IN, world().fetchFn)).toBeUndefined();
  });
});
