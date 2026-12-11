// docs/what-mopm-stores.md states how long the service keeps each thing and what its log line holds. Each of those
// facts is read here from the source that decides it: the session's lifetime (mopm_core's WEB_SESSION_LIFETIME), the
// cookies' Max-Age (mopm_web's cookie.rs), the sign-in's lifetime (fn_web_login's login.json), how often a request
// writes last_used_at (mopm_web's TOUCH_EVERY), the Rust functions' log retention (the stack's RustFunction), the
// sandbox timeout (the stack's stage settings), the sandbox route's log line (fn_tutorial_sandbox's log.json), the
// GitHub scope (fn_web_login's github.json) and the draft's storage key (src/tutorial/page.ts). The three JSON files are
// the ones the functions embed at compile time (`include_bytes!`), so the value read here is the one the function uses.
// A changed lifetime, retention or log field fails here until the page says so. The page's text is never copied into an
// expectation: the expected text is built from the value found in the source.
import { readFileSync } from 'fs';
import { join } from 'path';
import { DOC_PAGES } from '../src/links';
import { DRAFT_KEY } from '../src/tutorial/page';
import { REPO_ROOT } from './build-fixture';

const read = (p: string) => readFileSync(join(REPO_ROOT, p), 'utf8');
const DOC = 'docs/what-mopm-stores.md';
const page = read(DOC);

/** The first capture group of `re` in `src`, or a failure that names what was looked for. */
function found(src: string, re: RegExp, what: string): string {
  const m = re.exec(src);
  if (!m) throw new Error(`source: no ${what}`);
  return m[1];
}

const int = (s: string) => Number(s.replace(/_/g, ''));

/** The member at `path` of the JSON document `doc`, or a failure that names what was looked for. */
function member(doc: unknown, path: string[], what: string): unknown {
  let v = doc;
  for (const key of path) {
    if (typeof v !== 'object' || v === null || Array.isArray(v) || !Object.hasOwn(v, key)) throw new Error(`source: no ${what}`);
    v = (v as Record<string, unknown>)[key];
  }
  return v;
}

/** A string member of `doc`, or a failure that names it. */
function text(doc: unknown, path: string[], what: string): string {
  const v = member(doc, path, what);
  if (typeof v !== 'string') throw new Error(`source: ${what} is not a string`);
  return v;
}

/** A whole-number member of `doc`, or a failure that names it. */
function whole(doc: unknown, path: string[], what: string): number {
  const v = member(doc, path, what);
  if (!Number.isSafeInteger(v)) throw new Error(`source: ${what} is not a whole number`);
  return v as number;
}

/** A member of `doc` that is a list of strings, or a failure that names it. */
function texts(doc: unknown, path: string[], what: string): string[] {
  const v = member(doc, path, what);
  if (!Array.isArray(v) || !v.every((x) => typeof x === 'string')) throw new Error(`source: ${what} is not a list of strings`);
  return v;
}

/** A whole number of seconds as the page writes it: in days, else minutes, else seconds; plural unless one. */
function duration(seconds: number): string {
  const unit = (n: number, word: string) => `${n} ${word}${n === 1 ? '' : 's'}`;
  if (seconds > 0 && seconds % 86_400 === 0) return unit(seconds / 86_400, 'day');
  if (seconds > 0 && seconds % 60 === 0) return unit(seconds / 60, 'minute');
  return unit(seconds, 'second');
}

// CloudWatch Logs' retention, by the CDK's RetentionDays member, as the page writes it. A member not listed here fails
// the test, so a retention the page has no words for cannot pass unread.
const RETENTION: Record<string, string> = {
  ONE_WEEK: 'one week',
  TWO_WEEKS: 'two weeks',
  ONE_MONTH: 'one month',
  TWO_MONTHS: 'two months',
  THREE_MONTHS: 'three months',
  SIX_MONTHS: 'six months',
  ONE_YEAR: 'one year',
};

function retentionText(member: string): string {
  const t = RETENTION[member];
  if (t === undefined) throw new Error(`RetentionDays.${member} has no wording here`);
  return t;
}

/** The cells of the row of a page table whose first cell starts with `first`. */
function row(src: string, first: string): string[] {
  const line = src.split('\n').find((l) => l.startsWith(`| ${first}`));
  if (!line) throw new Error(`no row for ${first}`);
  return line
    .replace(/^\|/, '')
    .replace(/\|$/, '')
    .split('|')
    .map((c) => c.trim());
}

// --------------------------------------------------------------------- the values, from their sources

const token = read('service/lambda/core/src/token.rs');
const cookie = read('service/lambda/web/src/cookie.rs');
const session = read('service/lambda/web/src/session.rs');
const login: unknown = JSON.parse(read('service/lambda/fn_web_login/src/login.json'));
const rustFunction = read('service/infra/stacks/lib/rust-function.ts');
const stageSettings = read('service/infra/stacks/lib/stage-settings.ts');
const sandboxLog: unknown = JSON.parse(read('service/lambda/fn_tutorial_sandbox/src/log.json'));
const github: unknown = JSON.parse(read('service/lambda/fn_web_login/src/github.json'));
const dataStack = read('service/infra/stacks/lib/data-stack.ts');
const apiStack = read('service/infra/stacks/lib/api-stack.ts');
const app = read('service/infra/stacks/lib/app.ts');
const stages = ['beta', 'gamma', 'prod'].map((s) => [s, JSON.parse(read(`service/config/${s}.json`))] as const);

const sessionSeconds = int(found(token, /WEB_SESSION_LIFETIME: SignedDuration = SignedDuration::from_hours\((\d+) \* 24\);/, 'WEB_SESSION_LIFETIME')) * 86_400;
const sessionMaxAge = int(found(cookie, /pub const SESSION_MAX_AGE: u64 = ([\d_]+);/, 'SESSION_MAX_AGE'));
const loginMaxAge = int(found(cookie, /pub const LOGIN_MAX_AGE: u64 = ([\d_]+);/, 'LOGIN_MAX_AGE'));
const loginSeconds = whole(login, ['login_seconds'], 'login_seconds');
const touchSeconds = int(found(session, /const TOUCH_EVERY: SignedDuration = SignedDuration::from_secs\(([\d_]+)\);/, 'TOUCH_EVERY'));
const sandboxSeconds = int(found(stageSettings, /export const DEFAULT_SANDBOX_TIMEOUT_S = ([\d_]+);/, 'DEFAULT_SANDBOX_TIMEOUT_S'));
const sessionCookie = found(cookie, /pub const SESSION_COOKIE: &str = "([^"]+)";/, 'SESSION_COOKIE');
const loginCookie = found(cookie, /pub const LOGIN_COOKIE: &str = "([^"]+)";/, 'LOGIN_COOKIE');

describe('the helpers', () => {
  test('duration writes days, minutes or seconds, singular for one', () => {
    expect([604_800, 86_400, 600, 1800, 60, 59, 1, 0].map(duration)).toEqual(['7 days', '1 day', '10 minutes', '30 minutes', '1 minute', '59 seconds', '1 second', '0 seconds']);
  });

  test('retentionText refuses a retention it has no words for', () => {
    expect(retentionText('ONE_MONTH')).toBe('one month');
    expect(() => retentionText('FIVE_DAYS')).toThrow('RetentionDays.FIVE_DAYS has no wording here');
  });

  test('found and row name what they did not find', () => {
    expect(() => found('const X: u64 = 1;', /const Y: u64 = (\d+);/, 'Y')).toThrow('source: no Y');
    expect(() => row('| a | b |', '`c`')).toThrow('no row for `c`');
    expect(row('| `a` table | b | 7 days |', '`a`')).toEqual(['`a` table', 'b', '7 days']);
  });

  test('member, text, whole and texts read a JSON document and name what they did not find', () => {
    const doc = { a: { b: 'x', n: 600, keys: ['k', 'l'], half: 1.5, mixed: ['k', 1] }, list: [1] };
    expect(member(doc, ['a', 'b'], 'b')).toBe('x');
    expect(text(doc, ['a', 'b'], 'b')).toBe('x');
    expect(whole(doc, ['a', 'n'], 'n')).toBe(600);
    expect(texts(doc, ['a', 'keys'], 'keys')).toEqual(['k', 'l']);
    expect(() => member(doc, ['a', 'c'], 'c')).toThrow('source: no c');
    expect(() => member(doc, ['a', 'b', 'c'], 'c')).toThrow('source: no c');
    expect(() => member(null, ['a'], 'a')).toThrow('source: no a');
    expect(() => member(doc, ['list', '0'], 'the first')).toThrow('source: no the first');
    expect(() => member(doc, ['a', 'toString'], 'toString')).toThrow('source: no toString');
    expect(() => text(doc, ['a', 'n'], 'n')).toThrow('source: n is not a string');
    expect(() => whole(doc, ['a', 'b'], 'b')).toThrow('source: b is not a whole number');
    expect(() => whole(doc, ['a', 'half'], 'half')).toThrow('source: half is not a whole number');
    expect(() => texts(doc, ['a', 'b'], 'b')).toThrow('source: b is not a list of strings');
    expect(() => texts(doc, ['a', 'mixed'], 'mixed')).toThrow('source: mixed is not a list of strings');
  });
});

describe('docs/what-mopm-stores.md', () => {
  test('is a published docs page', () => {
    expect(DOC_PAGES).toContainEqual({ slug: 'what-mopm-stores', source: DOC });
  });

  test('the session: the row lives as long as the cookie, and the page says how long in both tables and the summary', () => {
    // Two constants decide it (the row's expiry and the cookie's Max-Age); the page has one number, so they must agree.
    expect(sessionMaxAge).toBe(sessionSeconds);
    const d = duration(sessionSeconds);
    expect(row(page, '`tokens` table')[2]).toBe(d);
    expect(row(page, `\`${sessionCookie}\``)[2]).toBe(`${d}, or until you sign out`);
    expect(page).toContain(`a hash of the session token, which ends ${d} after you sign in`);
    expect(page).toContain(`the row stays, unusable, until its ${d} are over`);
  });

  test('the sign-in in progress: the row lives as long as the login cookie, and the page says how long', () => {
    expect(loginMaxAge).toBe(loginSeconds);
    const d = duration(loginSeconds);
    expect(row(page, '`web_logins` table')[2]).toBe(d);
    expect(row(page, `\`${loginCookie}\``)[2]).toBe(d);
    expect(page).toContain(`**A sign-in in progress**: kept for ${d}.`);
  });

  test('last_used_at: the page says how often a request writes it', () => {
    expect(row(page, '`tokens` table')[1]).toContain(`written at most once every ${touchSeconds} seconds while you use mopm.dev signed in`);
  });

  test('the logs: every Rust function log group keeps what the page says', () => {
    const members = [...rustFunction.matchAll(/retention: logs\.RetentionDays\.([A-Z_]+)/g)].map((m) => m[1]);
    expect(members).toHaveLength(1);
    const t = retentionText(members[0]);
    expect(row(page, 'logs')[2]).toBe(t);
    expect(page).toContain(`one line per request to the sign-in, session and sandbox routes, kept for ${t}.`);
  });

  test('the sandbox: E2B ends it when the stage settings say, and the page says when', () => {
    const d = duration(sandboxSeconds);
    expect(page).toContain(`E2B ends the sandbox ${d} after it was created`);
    expect(page).toContain(`at most ${d} after it was created`);
  });

  test("the sandbox route's log line on the page has exactly the keys, in order, of the line the function writes", () => {
    // log.json is what fn_tutorial_sandbox's log.rs writes each line from: its event, each line's outcome and keys in order.
    const keys = (s: string) => [...s.matchAll(/"([a-z_]+)":/g)].map((m) => m[1]);
    const block = found(page, /```json\n(\{"event":"tutorial_sandbox".*\})\n```/, 'the log line block');
    expect(keys(block)).toEqual(texts(sandboxLog, ['lines', 'created', 'keys'], 'the created line\'s keys'));
    // The constant parts of the line are the function's: the event name and the outcome of a created sandbox.
    const event = text(sandboxLog, ['event'], 'the event');
    const outcome = text(sandboxLog, ['lines', 'created', 'outcome'], 'the created line\'s outcome');
    expect(JSON.parse(block)).toMatchObject({ event, outcome });
    expect([event, outcome]).toEqual(['tutorial_sandbox', 'created']);
  });

  test("the browser: the draft's key and the cookies' names are the ones the code uses", () => {
    expect(row(page, `\`${DRAFT_KEY}\``)[1]).toBe("the browser's `localStorage` for the site");
    expect(row(page, `\`${sessionCookie}\``)[1]).toContain('`HttpOnly`');
    expect(row(page, `\`${loginCookie}\``)[1]).toContain('a cookie with the same attributes');
  });

  test('the sandbox timeout the page states is every stage\'s: no stage config overrides the default', () => {
    for (const [stage, c] of stages) expect([stage, c.tutorial?.sandboxTimeoutS]).toEqual([stage, undefined]);
  });

  test("the cookies' attributes: the page names each attribute every cookie carries", () => {
    const attrs = found(cookie, /const ATTRIBUTES: &str = "([^"]+)";/, 'ATTRIBUTES').split('; ');
    expect(attrs).toEqual(['Secure', 'HttpOnly', 'Path=/', 'SameSite=Lax']);
    const cell = row(page, `\`${sessionCookie}\``)[1];
    for (const a of attrs.filter((x) => x !== 'Path=/')) expect(cell).toContain(`\`${a}\``);
    expect(cell).toContain("for the site's own host only");
  });

  test('the GitHub scope the page names is the one the sign-in asks for', () => {
    const scope = text(github, ['scope'], 'scope');
    expect(page).toContain(`OAuth web flow with the scope \`${scope}\``);
  });

  test('two-factor authentication: required unless a stage turns it off, and no stage does', () => {
    expect(apiStack).toContain('this.addRustFunctions(c, props.rustZipDir, props.require2fa ?? true)');
    expect(app).not.toContain('require2fa');
    expect(page).toContain('mopm.dev requires two-factor authentication on the GitHub account');
  });

  test('backups and encryption: every table has point-in-time recovery and is encrypted at rest, as the page says', () => {
    expect(dataStack).toContain('pointInTimeRecovery: true,');
    expect(dataStack).toContain('encryption: dynamodb.TableEncryption.AWS_MANAGED,');
    expect(dataStack).not.toMatch(/recoveryPeriodInDays/);
    expect(page).toContain('Every table has point-in-time recovery on, so DynamoDB keeps a deleted row restorable for a further 35 days');
    expect(page).toContain('The tables are encrypted at rest.');
  });

  test('names E2B and links its terms and privacy policy', () => {
    expect(page).toContain("[E2B's terms](https://e2b.dev/terms)");
    expect(page).toContain("[E2B's privacy policy](https://e2b.dev/privacy)");
  });
});
