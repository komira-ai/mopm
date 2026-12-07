import * as fs from 'fs';
import * as path from 'path';
import { App } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { API_GATEWAY_INTEGRATION_SECONDS, API_LAMBDA_TIMEOUT_SECONDS, ApiStack, AUTH_GRANTS, BETA_CI_PUBLISHERS, BETA_GROUPS_POLICY, PROD_CI_PUBLISHERS, CI_PUBLISHERS_ENV, GROUPS_POLICY_ENV, CLAIM_ROUTES, INDEX_CONFIG_ROUTE, INDEX_READER_ROUTE, INDEX_THROTTLE, AUTH_ROUTES, PUBLISH_ROUTES, V2_ROUTES, READ_ACTIONS, READ_INDEXES, READ_ROUTES, READ_TABLES, WRITE_GRANTS } from '../lib/api-stack';
import { STAGES, stageConfig, tableName } from '../lib/config';
import { DUMMY_ACCOUNT, HANDLER_STUB_DIR, RUST_ZIP_STUB_DIR, build, tpl } from './util';

const acts = (s: any): string[] => ([] as string[]).concat(s.Action);
const flat = (v: any): string => (typeof v === 'string' ? v : JSON.stringify(v));

/**
 * Everything the handler's role may do, checked as rules. Allowed: GetItem/Query on the four read tables; per WRITE_GRANTS on the publish tables; per AUTH_GRANTS
 * on the four auth tables (indexes by name only); GetSecretValue on the OAuth secret. Returns what breaks them.
 */
function policyViolations(stage: string, statements: any[]): string[] {
  const out: string[] = [];
  const secrets = [`secret:mopm/${stage}/github-oauth-??????`];
  for (const s of statements) {
    if (s.Effect !== 'Allow') continue;
    const res = ([] as any[]).concat(s.Resource).map(flat);
    for (const a of acts(s)) {
      if (a === '*' || a.endsWith(':*')) out.push(`wildcard action ${a}`);
      if (a.startsWith('secretsmanager:')) {
        if (a !== 'secretsmanager:GetSecretValue') out.push(`secret action ${a}`);
        for (const r of res) if (!secrets.some((secret) => r.endsWith(secret) || r.includes(`${secret}"`))) out.push(`secret resource ${r}`);
      }
      if (!a.startsWith('dynamodb:')) continue;
      for (const r of res) {
        const m = /table\/mopm-[a-z]+-([a-z_]+)(\/index\/([^"]+))?/.exec(r);
        if (!m) {
          out.push(`${a} on ${r}`);
          continue;
        }
        const table = m[1]!;
        const index = m[3];
        const grant = AUTH_GRANTS[table];
        const written = WRITE_GRANTS.some((g) => g.tables.includes(table) && g.actions.includes(a));
        const readable = (READ_TABLES as readonly string[]).includes(table);
        if (!readable && !grant && !written) out.push(`${a} on unlisted table ${table}`);
        if (readable && !READ_ACTIONS.includes(a) && !written && !(grant && grant.actions.includes(a))) out.push(`${a} on registry table ${table}`);
        if (grant && !readable && !written && !grant.actions.includes(a)) out.push(`${a} on ${table}`);
        if (index !== undefined && !readable && !written && !(grant?.indexes ?? []).includes(index)) out.push(`${a} on index ${table}/${index}`);
      }
    }
  }
  return out;
}

describe.each(STAGES)('ApiStack %s', (stage) => {
  const { api: t } = tpl(stage);
  const host = stage === 'prod' ? 'api.mopm.dev' : `api.${stage}.mopm.dev`;

  test('two Node.js Lambdas, the API and the index reader, from the built bundle, configured for their stage', () => {
    t.resourceCountIs('AWS::Lambda::Function', 2);
    t.hasResourceProperties('AWS::Lambda::Function', {
      Runtime: 'nodejs22.x',
      Handler: 'http/index-lambda.handler',
      Code: { S3Bucket: Match.anyValue(), S3Key: Match.stringLikeRegexp('\\.zip$') },
      Environment: { Variables: { MOPM_STAGE: stage, MOPM_CHANNEL_BUCKET: `mopm-${stage}-channel-${DUMMY_ACCOUNT}` } },
    });
    t.hasResourceProperties('AWS::Lambda::Function', {
      Runtime: 'nodejs22.x',
      Handler: 'http/lambda.handler',
      Code: { S3Bucket: Match.anyValue(), S3Key: Match.stringLikeRegexp('\\.zip$') },
      Environment: {
        Variables: { MOPM_STAGE: stage, MOPM_VERSION: '1.2.3', MOPM_COMMIT: 'c0ffee', MOPM_READ_ONLY: 'false' },
      },
    });
  });

  test('the API Lambda times out under the gateway, and a group create stops reserving well before the Lambda does', () => {
    // The HTTP API ends a call at its integration timeout and answers a Lambda that timed out with a bare HTTP 500 (no body of the
    // registry's, so a client cannot tell it from a crash). The Lambda must end first, and the create's budget plus its tail must fit.
    const fns = Object.values(t.findResources('AWS::Lambda::Function')) as any[];
    const api = fns.find((f) => f.Properties.Handler === 'http/lambda.handler');
    const timeoutMs = api.Properties.Timeout * 1000;
    expect(timeoutMs).toBe(API_LAMBDA_TIMEOUT_SECONDS * 1000);
    expect(timeoutMs).toBeLessThan(API_GATEWAY_INTEGRATION_SECONDS * 1000);
    expect(api.Properties.MemorySize).toBeGreaterThanOrEqual(1024);
    // No integration sets a longer wait than the 30 s the constant names (an absent one is the default, 30 s).
    for (const i of Object.values(t.findResources('AWS::ApiGatewayV2::Integration')) as any[]) {
      expect(i.Properties.TimeoutInMillis ?? API_GATEWAY_INTEGRATION_SECONDS * 1000).toBeLessThanOrEqual(API_GATEWAY_INTEGRATION_SECONDS * 1000);
    }
    // The budget the handler may be given (its default, and the largest the environment may set) is read from the source.
    const src = fs.readFileSync(path.resolve(__dirname, '../../../api/src/publish/config.ts'), 'utf8');
    const dflt = Number(/groupCreateBudgetMs: (\d[\d_]*),/.exec(src)![1]!.replace(/_/g, ''));
    const max = Number(/GROUP_CREATE_BUDGET_MAX_MS = (\d[\d_]*);/.exec(src)![1]!.replace(/_/g, ''));
    expect(dflt).toBeLessThanOrEqual(max);
    // One member's worst case after the budget is looked at: a batch of sixteen runs at once, so it takes one reservation, one
    // checkpoint and the two reads of a member's file, each at the slowest a store or S3 call is allowed to be.
    const SLOW_CALL_MS = 1000;
    const memberWorstMs = 4 * SLOW_CALL_MS;
    expect(max + memberWorstMs).toBeLessThan(timeoutMs);
    expect(dflt + memberWorstMs).toBeLessThan(timeoutMs);
  });

  test('HTTP API serves the read, publish and auth operations, with the default endpoint disabled', () => {
    t.hasResourceProperties('AWS::ApiGatewayV2::Api', { ProtocolType: 'HTTP', DisableExecuteApiEndpoint: true });
    const keys = Object.values(t.findResources('AWS::ApiGatewayV2::Route')).map((r: any) => r.Properties.RouteKey as string);
    expect(keys.sort()).toEqual(
      [
        ...READ_ROUTES.map((r) => `GET ${r}`),
        ...PUBLISH_ROUTES.map((r) => `${r.method} ${r.path}`),
        ...V2_ROUTES.map((r) => `${r.method} ${r.path}`),
        'POST /api/v1/packages/{name}/claim',
        'POST /api/v1/auth/device',
        'POST /api/v1/auth/device/poll',
        'POST /api/v1/auth/oidc/exchange',
        'GET /api/v1/me',
        'POST /api/v1/me/tokens',
        'GET /api/v1/me/tokens',
        'DELETE /api/v1/me/tokens/{token_id}',
        'GET /index/config.json',
        'GET /index/{proxy+}',
      ].sort(),
    );
    expect(AUTH_ROUTES).toHaveLength(7);
    expect(CLAIM_ROUTES.map((r) => `${r.method} ${r.path}`)).toEqual(['POST /api/v1/packages/{name}/claim']);
    expect(keys).toHaveLength(READ_ROUTES.length + PUBLISH_ROUTES.length + AUTH_ROUTES.length + CLAIM_ROUTES.length + V2_ROUTES.length + 2);
    // Claim is POST only (a GET of `.../claim` is the version route's, which the handler refuses); yank (PUT) is routed too.
    expect(keys.filter((k) => /\/claim/.test(k))).toEqual(['POST /api/v1/packages/{name}/claim']);
    expect(keys).toContain('PUT /api/v1/packages/{name}/{version}/yank');
  });

  // Which function answers a route: the literal config route and every /api/v1 route go to the API; the greedy index route to the reader.
  const functionOf = (routeKey: string): string => {
    const route: any = Object.values(t.findResources('AWS::ApiGatewayV2::Route')).find((r: any) => r.Properties.RouteKey === routeKey);
    const target = flatten(route.Properties.Target);
    const integration: any = (t.toJSON().Resources as any)[/"Ref":"([^"]+)"/.exec(target)![1]!];
    const fn = flatten(integration.Properties.IntegrationUri);
    return Object.entries(t.findResources('AWS::Lambda::Function')).find(([id]) => fn.includes(`"${id}"`))![1].Properties.Handler;
  };

  test('the index routes: the config route goes to the API function, the greedy route to the reader, neither has an authorizer', () => {
    expect(INDEX_CONFIG_ROUTE).toBe('GET /index/config.json');
    expect(INDEX_READER_ROUTE).toBe('GET /index/{proxy+}');
    expect(functionOf(INDEX_CONFIG_ROUTE)).toBe('http/lambda.handler');
    expect(functionOf(INDEX_READER_ROUTE)).toBe('http/index-lambda.handler');
    expect(functionOf('GET /api/v1/health')).toBe('http/lambda.handler');
    const routes = Object.values(t.findResources('AWS::ApiGatewayV2::Route')) as any[];
    for (const r of routes.filter((x) => /\/index\//.test(x.Properties.RouteKey))) {
      expect(r.Properties.AuthorizationType ?? 'NONE').toBe('NONE');
      expect(r.Properties.AuthorizerId).toBeUndefined();
    }
    expect(t.findResources('AWS::ApiGatewayV2::Authorizer')).toEqual({});
  });

  test('the two index routes are throttled at the gateway; no function reserves concurrency', () => {
    const stages = Object.values(t.findResources('AWS::ApiGatewayV2::Stage')) as any[];
    expect(stages).toHaveLength(1);
    const settings = stages[0].Properties.RouteSettings;
    const limits = { ThrottlingRateLimit: INDEX_THROTTLE.rateLimit, ThrottlingBurstLimit: INDEX_THROTTLE.burstLimit };
    expect(Object.keys(settings).sort()).toEqual([INDEX_CONFIG_ROUTE, INDEX_READER_ROUTE].sort());
    expect(settings[INDEX_CONFIG_ROUTE]).toEqual(limits);
    expect(settings[INDEX_READER_ROUTE]).toEqual(limits);
    for (const fn of Object.values(t.findResources('AWS::Lambda::Function')) as any[]) {
      expect(fn.Properties.ReservedConcurrentExecutions).toBeUndefined();
    }
  });

  // One permission for the whole API keeps the function's resource policy under Lambda's 20480-byte cap at any route count.
  test('the API function has one invoke permission, for this API, however many routes it serves', () => {
    const handlerId = Object.entries(t.findResources('AWS::Lambda::Function'))
      .find(([, f]) => (f as any).Properties.Handler === 'http/lambda.handler')![0];
    const apiId = Object.keys(t.findResources('AWS::ApiGatewayV2::Api'))[0]!;
    const perms = Object.values(t.findResources('AWS::Lambda::Permission'))
      .filter((p: any) => p.Properties.Principal === 'apigateway.amazonaws.com' && JSON.stringify(p.Properties.FunctionName).includes(handlerId)) as any[];
    expect(perms).toHaveLength(1);
    expect(perms[0].Properties.Action).toBe('lambda:InvokeFunction');
    const arn = JSON.stringify(perms[0].Properties.SourceArn);
    expect(arn).toContain(apiId);
    expect(arn).toContain('/*/*');
  });

  // The route added for `mopm whoami` (GET /api/v1/me): a stage that named it in RouteSettings before CloudFormation created it would
  // fail the update, so no stage setting names it (the index routes are the only ones), and the route exists exactly once.
  test('GET /api/v1/me is one gateway route to the API function and no stage RouteSettings entry names it', () => {
    const key = 'GET /api/v1/me';
    expect(AUTH_ROUTES.filter((r) => r.method === 'GET' && r.path === '/api/v1/me')).toHaveLength(1);
    const routes = Object.values(t.findResources('AWS::ApiGatewayV2::Route')) as any[];
    expect(routes.filter((r) => r.Properties.RouteKey === key)).toHaveLength(1);
    expect(functionOf(key)).toBe('http/lambda.handler');
    for (const stageRes of Object.values(t.findResources('AWS::ApiGatewayV2::Stage')) as any[]) {
      expect(Object.keys(stageRes.Properties.RouteSettings ?? {})).not.toContain(key);
      expect(JSON.stringify(stageRes.Properties)).not.toContain('/api/v1/me');
    }
  });

  // CloudFormation rejects a stage update that names a route which does not exist yet ("Unable to find Route by key ...
  // within the provided RouteSettings"), so the stage must wait for every route its RouteSettings name.
  test('the stage depends on every route its RouteSettings name', () => {
    const stages = Object.entries(t.findResources('AWS::ApiGatewayV2::Stage')) as [string, any][];
    expect(stages.length).toBeGreaterThan(0);
    const routes = t.findResources('AWS::ApiGatewayV2::Route');
    let named = 0;
    for (const [, stageRes] of stages) {
      const dependsOn: string[] = ([] as string[]).concat(stageRes.DependsOn ?? []);
      for (const key of Object.keys(stageRes.Properties.RouteSettings ?? {})) {
        named++;
        const ids = Object.entries(routes).filter(([, r]: [string, any]) => r.Properties.RouteKey === key).map(([id]) => id);
        expect({ key, routes: ids.length }).toEqual({ key, routes: 1 });
        expect({ key, dependsOn: dependsOn.includes(ids[0]!) }).toEqual({ key, dependsOn: true });
      }
    }
    expect(named).toBeGreaterThan(0);
  });

  // The deployed stage keeps its logical id (a failed update is recovered by naming it); this is what the L2 construct
  // path Api/DefaultStage synthesises.
  test('the default stage keeps its logical id', () => {
    expect(Object.keys(t.findResources('AWS::ApiGatewayV2::Stage'))).toEqual(['ApiDefaultStage189A7074']);
  });

  test('the config the API serves is built from the stage hosts it is given', () => {
    const c = stageConfig(stage);
    t.hasResourceProperties('AWS::Lambda::Function', {
      Handler: 'http/lambda.handler',
      Environment: { Variables: Match.objectLike({ MOPM_API_DOMAIN: c.apiDomain, MOPM_CHANNEL_DOMAIN: c.condaDomain }) },
    });
    expect(c.apiDomain).toBe(host);
    expect(c.condaDomain).toBe(stage === 'prod' ? 'conda.mopm.dev' : `conda.${stage}.mopm.dev`);
  });

  test('the handler is told where uploads go and where commits are queued, by name', () => {
    t.hasResourceProperties('AWS::Lambda::Function', {
      Environment: {
        Variables: Match.objectLike({
          MOPM_CHANNEL_BUCKET: `mopm-${stage}-channel-${DUMMY_ACCOUNT}`,
          MOPM_VALIDATE_QUEUE_URL: `https://sqs.us-east-1.amazonaws.com/${DUMMY_ACCOUNT}/mopm-${stage}-validate.fifo`,
        }),
      },
    });
  });

  // Every policy statement the handler's role gets. The role is the only one in the stack with a policy.
  const statements = () =>
    Object.values(t.findResources('AWS::IAM::Policy')).flatMap((r: any) => r.Properties.PolicyDocument.Statement as any[]);
  const flatten = (v: any): string => (typeof v === 'string' ? v : JSON.stringify(v));

  test('registry tables stay read-only: one statement, GetItem and Query, on exactly the four tables', () => {
    const st = statements().filter((s) => s.Sid === 'ReadRegistryTables');
    expect(st).toHaveLength(1);
    expect(st[0].Effect).toBe('Allow');
    expect(acts(st[0]).sort()).toEqual([...READ_ACTIONS].sort());
    expect(READ_ACTIONS).toEqual(['dynamodb:GetItem', 'dynamodb:Query']);
    const resources = flatten(st[0].Resource);
    for (const table of READ_TABLES) expect(resources).toContain(tableName(stage, table));
    expect(resources).not.toContain('"*"');
    const named = (resources.match(/table\/mopm-[a-z]+-[a-z_]+/g) ?? []).map((m) => m.replace(/\/index.*/, ''));
    expect([...new Set(named)].sort()).toEqual(READ_TABLES.map((x) => `table/${tableName(stage, x)}`).sort());
  });

  // The reviewed write grants, pinned by table. A new write needs a line in WRITE_GRANTS (and so a reviewer).
  test('writes: exactly the reviewed grants, table by table', () => {
    expect(WRITE_GRANTS.map((g) => [g.sid, g.actions, g.tables])).toEqual([
      ['ReserveVersions', ['dynamodb:PutItem'], ['versions', 'audit']],
      ['ClaimPackages', ['dynamodb:PutItem'], ['packages', 'owners']],
      ['RecordUploadsAndPublishes', ['dynamodb:GetItem', 'dynamodb:PutItem'], ['uploads', 'publishes']],
      ['ReadSwitches', ['dynamodb:GetItem'], ['config']],
    ]);
    for (const g of WRITE_GRANTS) {
      const st = statements().find((x) => x.Sid === g.sid);
      expect(st).toBeDefined();
      expect(acts(st).sort()).toEqual([...g.actions].sort());
      const named = (flatten(st.Resource).match(/table\/mopm-[a-z]+-[a-z_]+/g) ?? []).sort();
      expect(named).toEqual(g.tables.map((x) => `table/${tableName(stage, x)}`).sort());
    }
  });

  test('the one index the read statement may Query is named exactly; no index wildcard', () => {
    expect(READ_INDEXES).toEqual({ packages: ['by_search_bucket'] });
    const st = statements().filter((s) => s.Sid === 'ReadRegistryTables');
    const resources = JSON.stringify(st[0].Resource);
    expect(resources).toContain(`${tableName(stage, 'packages')}/index/by_search_bucket`);
    expect(resources).not.toContain('index/*');
    expect(resources).not.toContain('by_github_id'); // the read statement has no owners index; token creation's grant is AuthOwners (AUTH_GRANTS)
    expect((resources.match(/\/index\//g) ?? []).length).toBe(1);
  });

  test('each auth table has one statement with exactly its actions; indexes are named, never index/*', () => {
    const st = statements().filter((s) => /^Auth/.test(s.Sid ?? ''));
    expect(st).toHaveLength(Object.keys(AUTH_GRANTS).length);
    for (const [table, g] of Object.entries(AUTH_GRANTS)) {
      const match = st.filter((s) => flatten(s.Resource).includes(`table/${tableName(stage, table)}`));
      expect(match).toHaveLength(1);
      expect(acts(match[0]).sort()).toEqual([...g.actions].sort());
      const res = ([] as any[]).concat(match[0].Resource).map(flatten);
      expect(res).toHaveLength(1 + (g.indexes ?? []).length);
      for (const i of g.indexes ?? []) expect(res.some((r) => r.includes(`/index/${i}`))).toBe(true);
      expect(flatten(match[0].Resource)).not.toContain('index/*');
    }
    expect(AUTH_GRANTS.tokens!.indexes).toEqual(['by_github_id']);
  });

  // A login creates the user namespace with a PutItem conditional on the key being absent; a member change rewrites an
  // organization's row with a PutItem conditional on its revision. Nothing in the handler updates or deletes a namespace.
  test('namespaces: read, create and list by account only; never update or delete', () => {
    expect(AUTH_GRANTS.namespaces).toEqual({ actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query'], indexes: ['by_github_id'] });
    const st = statements().filter((s) => s.Sid === 'AuthNamespaces');
    expect(st).toHaveLength(1);
    expect(acts(st[0]).sort()).toEqual(['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query']);
  });

  // A member is added or changed with a PutItem, read with GetItem and Query, and an account's memberships come from the
  // by_member index; a removal is a row written back, so nothing deletes one.
  test('namespace_members: get, put and query with its one index; never update or delete', () => {
    expect(AUTH_GRANTS.namespace_members).toEqual({ actions: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query'], indexes: ['by_member'] });
    const st = statements().filter((s) => s.Sid === 'AuthNamespaceMembers');
    expect(st).toHaveLength(1);
    expect(acts(st[0]).sort()).toEqual(['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:Query']);
    expect(flatten(st[0].Resource)).toContain(`table/${tableName(stage, 'namespace_members')}/index/by_member`);
  });

  test('the membership_passes table is no longer granted', () => {
    expect(AUTH_GRANTS.membership_passes).toBeUndefined();
    expect(JSON.stringify(statements())).not.toContain('membership_passes');
  });

  // POST /api/v1/me/tokens asks which packages the account owns (ownedPackagesFrom: a Query on the owners table's
  // by_github_id index). A table grant does not cover an index: the index is its own resource.
  test('the role may Query the owners index by_github_id, by its own ARN', () => {
    const ix = `table/${tableName(stage, 'owners')}/index/by_github_id"`;
    const allowing = statements().filter(
      (s) => s.Effect === 'Allow' && acts(s).includes('dynamodb:Query') && ([] as any[]).concat(s.Resource).some((r) => JSON.stringify(r).includes(ix)),
    );
    expect(allowing).toHaveLength(1);
    expect(acts(allowing[0]).sort()).toEqual(['dynamodb:GetItem', 'dynamodb:Query']);
    // Exactly that index of the owners table, not index/*.
    expect(flatten(allowing[0].Resource)).not.toContain('index/*');
  });

  test('the role may read exactly one secret, the stage OAuth app, and nothing else in Secrets Manager', () => {
    const st = statements().filter((s) => acts(s).some((a) => a.startsWith('secretsmanager:')));
    expect(st).toHaveLength(1);
    expect(st[0].Sid).toBe('ReadGitHubOAuthSecret');
    expect(acts(st[0])).toEqual(['secretsmanager:GetSecretValue']);
    expect(([] as any[]).concat(st[0].Resource)).toHaveLength(1);
    expect(flatten(st[0].Resource)).toContain(`secret:mopm/${stage}/github-oauth-??????`);
    expect(flatten(st[0].Resource)).not.toContain('"*"');
    expect(JSON.stringify(statements())).not.toContain('github-app');
    for (const fn of Object.values(t.findResources('AWS::Lambda::Function'))) {
      expect(Object.keys((fn as any).Properties?.Environment?.Variables ?? {}).filter((k) => /APP_SECRET/.test(k))).toEqual([]);
    }
    t.hasResourceProperties('AWS::Lambda::Function', {
      Environment: { Variables: Match.objectLike({ MOPM_OAUTH_SECRET_NAME: `mopm/${stage}/github-oauth`, MOPM_REQUIRE_2FA: 'true' }) },
    });
  });

  test('no statement grants delete, scan, batch or transact writes, or a wildcard action, on any table', () => {
    expect(policyViolations(stage, statements())).toEqual([]);
  });

  // Config-as-code trust is beta's alone: the variable that names the trusted CI identity exists on the beta template and on
  // no other. Creating a package is the one PutItem on packages every stage has (ClaimPackages), for the claim route and the CI
  // exchange alike: there is no CI-only grant.
  test(stage === 'beta' ? 'beta: CI_PUBLISHERS names exactly the komira release workflow on main in the beta environment, with and without the komira-ai namespace, and package creation has the one shared grant' : `${stage}: no function has CI_PUBLISHERS`, () => {
    const fns = Object.values(t.findResources('AWS::Lambda::Function')) as any[];
    const values = fns.map((f) => f.Properties.Environment?.Variables?.[CI_PUBLISHERS_ENV]).filter((v) => v !== undefined);
    const creators = statements().filter(
      (s) => s.Effect === 'Allow' && acts(s).includes('dynamodb:PutItem') && flatten(s.Resource).includes(`table/${tableName(stage, 'packages')}"`),
    );
    expect(creators.map((s) => s.Sid)).toEqual(['ClaimPackages']); // one grant on every stage, none named for CI
    if (stage === 'beta') {
      // Beta trusts the same workflow as prod does, in its beta environment: a row with no namespace (/api/v1) and the publisher of
      // the komira-ai namespace (/api/v2), the same claim pins on both.
      const pins = {
        repository_id: '1376408823',
        repository_owner_id: '305577347',
        workflow: '.github/workflows/release.yml',
        ref: 'refs/heads/main',
        job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
        events: ['push'],
        environment: 'beta',
      };
      expect(values).toHaveLength(1); // the API function; the index reader has none
      expect(JSON.parse(values[0])).toEqual([pins, { ...pins, namespace: 'komira-ai' }]);
      expect(JSON.parse(values[0])).toEqual(BETA_CI_PUBLISHERS);
      expect(acts(creators[0])).toEqual(['dynamodb:PutItem']);
    } else if (stage === 'prod') {
      // Prod trusts the same workflow as an identity that ACTS FOR the owner account (/api/v1) and as the publisher of the komira-ai
      // namespace (/api/v2): its environment is prod, each row carries acts_for or namespace, and nothing else about the claim pins is
      // looser than beta's.
      const pins = {
        repository_id: '1376408823',
        repository_owner_id: '305577347',
        workflow: '.github/workflows/release.yml',
        ref: 'refs/heads/main',
        job_workflow_ref: 'komira-ai/komira/.github/workflows/release.yml@refs/heads/main',
        events: ['push'],
        environment: 'prod',
      };
      expect(values).toHaveLength(1);
      expect(JSON.parse(values[0])).toEqual([
        { ...pins, acts_for: '15257031' },
        { ...pins, namespace: 'komira-ai' },
      ]);
      expect(JSON.parse(values[0])).toEqual(PROD_CI_PUBLISHERS);
      expect(acts(creators[0])).toEqual(['dynamodb:PutItem']);
    } else {
      expect(values).toEqual([]);
      // not even as a literal in the template
      expect(JSON.stringify(t.toJSON())).not.toContain(CI_PUBLISHERS_ENV);
      expect(JSON.stringify(t.toJSON())).not.toContain('1376408823');
    }
  });

  // The handler's loader refuses a prod row with neither acts_for nor namespace (and any row off beta and prod), which stops the function
  // from starting: every row a template carries on prod names an account or a namespace; beta's rows name no account, and one of them
  // the komira-ai namespace. (That the handler loads these exact prod and beta rows, in this order, is
  // service/api/test/auth-ci-publishers.test.ts.)
  test(stage === 'gamma' ? 'gamma: no CI row at all' : `${stage}: every CI row ${stage === 'prod' ? 'acts for the account or names the komira-ai namespace' : 'names no account, and one names the komira-ai namespace'}`, () => {
    const fns = Object.values(t.findResources('AWS::Lambda::Function')) as any[];
    const values = fns.map((f) => f.Properties.Environment?.Variables?.[CI_PUBLISHERS_ENV]).filter((v) => v !== undefined);
    const rows = values.flatMap((v) => JSON.parse(v) as Array<{ acts_for?: string; namespace?: string }>);
    if (stage === 'gamma') expect(rows).toEqual([]);
    else if (stage === 'prod') expect(rows.map((r) => [r.acts_for, r.namespace])).toEqual([['15257031', undefined], [undefined, 'komira-ai']]);
    else expect(rows.map((r) => [r.acts_for, r.namespace])).toEqual([[undefined, undefined], [undefined, 'komira-ai']]);
  });

  // The groups policy is beta's alone too: the variable exists on the beta template, names exactly the CI actor of the trusted
  // publisher (never mode all, never an account), and no other stage's template carries it, as a name or as a value. The two beta
  // rows are one repository, so one actor: the handler refuses a policy that names an actor twice, and the function would not start.
  test(stage === 'beta' ? 'beta: MOPM_GROUPS_POLICY allows exactly the trusted CI identity as an actor, once' : `${stage}: no function has MOPM_GROUPS_POLICY`, () => {
    const fns = Object.values(t.findResources('AWS::Lambda::Function')) as any[];
    const values = fns.map((f) => f.Properties.Environment?.Variables?.[GROUPS_POLICY_ENV]).filter((v) => v !== undefined);
    if (stage === 'beta') {
      expect(values).toHaveLength(1); // the API function; the index reader has none
      expect(JSON.parse(values[0])).toEqual({ mode: 'allow', actors: ['ci:gh-repo:1376408823'] });
      expect(JSON.parse(values[0])).toEqual(BETA_GROUPS_POLICY);
      expect(new Set(BETA_GROUPS_POLICY.actors).size).toBe(BETA_GROUPS_POLICY.actors.length); // no actor twice
      expect(new Set(BETA_GROUPS_POLICY.actors)).toEqual(new Set(BETA_CI_PUBLISHERS.map((p) => `ci:gh-repo:${p.repository_id}`))); // every row's actor
    } else {
      expect(values).toEqual([]);
      expect(JSON.stringify(t.toJSON())).not.toContain(GROUPS_POLICY_ENV);
      expect(JSON.stringify(t.toJSON())).not.toContain('ci:gh-repo:');
    }
  });

  // Can-fail proof: the checker above flags each known defect, so a clean result means something.
  test('the policy checker goes red on known defects', () => {
    const base = statements();
    const withExtra = (extra: any) => [...base, { Effect: 'Allow', ...extra }];
    const tbl = (name: string) => `arn:aws:dynamodb:us-east-1:${DUMMY_ACCOUNT}:table/${tableName(stage, name)}`;
    const variants: Record<string, any[]> = {
      'DeleteItem on tokens': withExtra({ Action: 'dynamodb:DeleteItem', Resource: tbl('tokens') }),
      'Scan on users': withExtra({ Action: 'dynamodb:Scan', Resource: tbl('users') }),
      // The claim grants PutItem on packages and owners (WRITE_GRANTS); any other write there is still a violation.
      'UpdateItem on packages (registry write)': withExtra({ Action: 'dynamodb:UpdateItem', Resource: tbl('packages') }),
      'DeleteItem on owners': withExtra({ Action: 'dynamodb:DeleteItem', Resource: tbl('owners') }),
      'PutItem on trusted_publishers (no route registers one)': withExtra({ Action: 'dynamodb:PutItem', Resource: tbl('trusted_publishers') }),
      'UpdateItem on audit': withExtra({ Action: 'dynamodb:UpdateItem', Resource: tbl('audit') }),
      'wildcard dynamodb action': withExtra({ Action: 'dynamodb:*', Resource: tbl('tokens') }),
      'a table that is in no list': withExtra({ Action: 'dynamodb:GetItem', Resource: tbl('reserved_names') }),
      'Query on every tokens index': withExtra({ Action: 'dynamodb:Query', Resource: `${tbl('tokens')}/index/*` }),
      'secret read widened to every secret': withExtra({ Action: 'secretsmanager:GetSecretValue', Resource: '*' }),
      'a second secret': withExtra({ Action: 'secretsmanager:GetSecretValue', Resource: `arn:aws:secretsmanager:us-east-1:${DUMMY_ACCOUNT}:secret:mopm/${stage}/e2e/test-identity-??????` }),
      'a third secret under the stage prefix': withExtra({ Action: 'secretsmanager:GetSecretValue', Resource: `arn:aws:secretsmanager:us-east-1:${DUMMY_ACCOUNT}:secret:mopm/${stage}/github-app-extra-??????` }),
      'App secret write': withExtra({ Action: 'secretsmanager:PutSecretValue', Resource: `arn:aws:secretsmanager:us-east-1:${DUMMY_ACCOUNT}:secret:mopm/${stage}/github-app-??????` }),
      'secret write': withExtra({ Action: 'secretsmanager:PutSecretValue', Resource: `arn:aws:secretsmanager:us-east-1:${DUMMY_ACCOUNT}:secret:mopm/${stage}/github-oauth-??????` }),
    };
    expect(policyViolations(stage, base)).toEqual([]);
    for (const [name, st] of Object.entries(variants)) {
      expect({ name, caught: policyViolations(stage, st).length > 0 }).toEqual({ name, caught: true });
    }
  });

  test('the reader role: GetObject on index/* and ListBucket only with the prefix index/*, exactly, no wildcard', () => {
    const bucket = `mopm-${stage}-channel-${DUMMY_ACCOUNT}`;
    const read = statements().find((s) => s.Sid === 'ReadIndexObjects');
    const list = statements().find((s) => s.Sid === 'ListIndexPrefix');
    expect(read).toBeDefined();
    expect(list).toBeDefined();
    expect(read.Effect).toBe('Allow');
    expect(acts(read)).toEqual(['s3:GetObject']);
    expect(read.Resource).toBe(`arn:aws:s3:::${bucket}/index/*`);
    expect(read.Condition).toBeUndefined();
    expect(list.Effect).toBe('Allow');
    expect(acts(list)).toEqual(['s3:ListBucket']);
    expect(list.Resource).toBe(`arn:aws:s3:::${bucket}`);
    expect(list.Condition).toEqual({ StringLike: { 's3:prefix': 'index/*' } });
    // Nothing else is granted to the reader's role: its policy holds these two statements and no more.
    const policies = Object.values(t.findResources('AWS::IAM::Policy')) as any[];
    const mine = policies.filter((p) => p.Properties.PolicyDocument.Statement.some((x: any) => x.Sid === 'ReadIndexObjects'));
    expect(mine).toHaveLength(1);
    expect(mine[0].Properties.PolicyDocument.Statement.map((x: any) => x.Sid).sort()).toEqual(['ListIndexPrefix', 'ReadIndexObjects']);
    for (const st of [read, list]) {
      expect(acts(st).filter((a) => a === '*' || a.endsWith('*'))).toEqual([]);
      expect(([] as any[]).concat(st.Resource)).not.toContain('*');
    }
  });


  test('S3 and SQS are reachable only where publishing needs them: quarantine/ and the validate, group and index queues and the account notices queue', () => {
    const s3 = statements().filter((s) => acts(s).some((a) => a.startsWith('s3:')) && s.Sid === 'UploadToQuarantine');
    expect(s3).toHaveLength(1);
    expect(acts(s3[0]).sort()).toEqual(['s3:GetObject', 's3:PutObject']);
    expect(flatten(s3[0].Resource)).toContain('/quarantine/*');
    expect(flatten(s3[0].Resource)).toContain(`mopm-${stage}-channel-${DUMMY_ACCOUNT}`);
    const q = statements().filter((s) => acts(s).some((a) => a.startsWith('sqs:')));
    // Four statements: the validate queue (publish), the group queue (a group's commit), the index queue (yank and unyank rebuild repodata), each
    // send-only, and the account notices queue, which the handler also looks up by its name.
    expect(q).toHaveLength(4);
    for (const st of q) expect(acts(st)).toEqual(st.Sid === 'QueueAccountNotices' ? ['sqs:GetQueueUrl', 'sqs:SendMessage'] : ['sqs:SendMessage']);
    const validate = q.find((st) => st.Sid === 'QueueCommits') ?? q[0];
    const group = q.find((st) => st.Sid === 'QueueGroupCommits');
    const index = q.find((st) => st.Sid === 'QueueIndexRebuilds');
    expect(index).toBeDefined();
    expect(group).toBeDefined();
    expect(flatten(validate.Resource)).toContain(`mopm-${stage}-validate.fifo`);
    expect(flatten(validate.Resource)).not.toContain('index');
    expect(flatten(validate.Resource)).not.toContain('group');
    expect(flatten(group.Resource)).toContain(`mopm-${stage}-group.fifo`);
    expect(flatten(group.Resource)).not.toContain('validate');
    expect(flatten(index.Resource)).toContain(`mopm-${stage}-index.fifo`);
    expect(flatten(index.Resource)).not.toContain('validate');
    expect(flatten(index.Resource)).not.toContain('group');
    const notices = q.find((st) => st.Sid === 'QueueAccountNotices');
    expect(notices).toBeDefined();
    expect(flatten(notices.Resource)).toContain(`mopm-${stage}-notify"`);
    for (const other of [validate, group, index]) expect(flatten(other.Resource)).not.toContain('notify');
  });

  test('the handler is given no setting for the account notices queue, finds it by its name, and may only look it up and send to it', () => {
    const env = (Object.values(t.findResources('AWS::Lambda::Function')) as any[]).find((f) => f.Properties.Handler === 'http/lambda.handler').Properties.Environment.Variables;
    expect(Object.keys(env).filter((k) => k.includes('NOTIFY'))).toEqual([]);
    const st = statements().filter((s) => s.Sid === 'QueueAccountNotices');
    expect(st).toHaveLength(1);
    expect(st[0].Effect).toBe('Allow');
    expect(acts(st[0])).toEqual(['sqs:GetQueueUrl', 'sqs:SendMessage']);
    expect(([] as any[]).concat(st[0].Resource)).toHaveLength(1);
  });

  test('the handler is told the group queue by name (the commit of a group queues its validation there), and the commit route is deployed', () => {
    t.hasResourceProperties('AWS::Lambda::Function', {
      Handler: 'http/lambda.handler',
      Environment: { Variables: Match.objectLike({ MOPM_GROUP_QUEUE_URL: Match.anyValue() }) },
    });
    const env = (Object.values(t.findResources('AWS::Lambda::Function')) as any[]).find((f) => f.Properties.Handler === 'http/lambda.handler').Properties.Environment.Variables;
    expect(flatten(env.MOPM_GROUP_QUEUE_URL)).toContain(`mopm-${stage}-group.fifo`);
    expect(PUBLISH_ROUTES.map((r) => `${r.method} ${r.path}`)).toContain('POST /api/v1/groups/{group_id}/commit');
    t.hasResourceProperties('AWS::ApiGatewayV2::Route', { RouteKey: 'POST /api/v1/groups/{group_id}/commit' });
    expect(PUBLISH_ROUTES.map((r) => `${r.method} ${r.path}`)).toContain('PUT /api/v1/groups/{group_id}/yank');
    t.hasResourceProperties('AWS::ApiGatewayV2::Route', { RouteKey: 'PUT /api/v1/groups/{group_id}/yank' });
  });

  test('custom domain with a DNS-validated certificate', () => {
    t.hasResourceProperties('AWS::ApiGatewayV2::DomainName', { DomainName: host });
    t.hasResourceProperties('AWS::CertificateManager::Certificate', { DomainName: host, ValidationMethod: 'DNS' });
    t.hasResourceProperties('AWS::Route53::RecordSet', Match.objectLike({ Name: `${host}.`, Type: 'A' }));
  });

  test('CORS allows exactly this stage\'s own site origin, over https, and no credentials', () => {
    const own = `https://${stageConfig(stage).siteDomain}`;
    const apis = Object.values(t.findResources('AWS::ApiGatewayV2::Api')) as any[];
    expect(apis).toHaveLength(1);
    const cors = apis[0].Properties.CorsConfiguration;
    expect(cors.AllowOrigins).toEqual([own]);
    expect(own).toBe(stage === 'prod' ? 'https://mopm.dev' : `https://${stage}.mopm.dev`);
    expect(JSON.stringify(cors)).not.toContain('*');
    expect(cors.AllowCredentials).toBeUndefined();
  });

  test('CORS methods are GET, HEAD and OPTIONS only; max-age is bounded; only the request id and retry-after are exposed', () => {
    const cors = (Object.values(t.findResources('AWS::ApiGatewayV2::Api')) as any[])[0].Properties.CorsConfiguration;
    expect([...cors.AllowMethods].sort()).toEqual(['GET', 'HEAD', 'OPTIONS']);
    expect(cors.MaxAge).toBe(3600);
    expect(cors.ExposeHeaders).toEqual(['x-mopm-request-id', 'retry-after']);
    expect(cors.AllowHeaders).toBeUndefined();
  });

  test('log group has bounded retention', () => {
    t.hasResourceProperties('AWS::Logs::LogGroup', { RetentionInDays: 30 });
  });
});

test('a missing handler bundle stops the synth with the fix in the message', () => {
  expect(
    () =>
      new ApiStack(new App(), 'x', {
        env: { account: '1'.repeat(12), region: 'us-east-1' },
        config: stageConfig('beta', 'Z0DUMMYZONE'),
        version: 'v',
        commit: 'c',
        handlerDir: '/nonexistent/handler',
      }),
  ).toThrow(/npm run build/);
});

describe('the daily limits a stage may tune', () => {
  const handlerEnv = (limits?: ConstructorParameters<typeof ApiStack>[2]['limits']) => {
    const stack = new ApiStack(new App(), 'x', {
      env: { account: DUMMY_ACCOUNT, region: 'us-east-1' },
      config: stageConfig('beta', 'Z0DUMMYZONE'),
      version: 'v',
      commit: 'c',
      handlerDir: HANDLER_STUB_DIR,
      limits,
    });
    const fns = Object.values(Template.fromStack(stack).findResources('AWS::Lambda::Function')) as any[];
    return fns.find((f) => f.Properties.Handler === 'http/lambda.handler').Properties.Environment.Variables;
  };

  test('the claim counters reach the handler as the environment variables the service reads, and are absent when not set', () => {
    const env = handlerEnv({ claimRatePerAccountPerDay: 12, claimRatePerTokenPerDay: 3, claimRatePerCiNamespacePerDay: 77 });
    expect(env.MOPM_CLAIM_RATE_PER_ACCOUNT_DAY).toBe('12');
    expect(env.MOPM_CLAIM_RATE_PER_TOKEN_DAY).toBe('3');
    expect(env.MOPM_CLAIM_RATE_PER_CI_NAMESPACE_DAY).toBe('77');
    const none = handlerEnv();
    expect(none.MOPM_CLAIM_RATE_PER_ACCOUNT_DAY).toBeUndefined();
    expect(none.MOPM_CLAIM_RATE_PER_TOKEN_DAY).toBeUndefined();
    expect(none.MOPM_CLAIM_RATE_PER_CI_NAMESPACE_DAY).toBeUndefined();
  });

  test('the upload counters reach the handler as the environment variables the service reads, and are absent when not set', () => {
    const env = handlerEnv({ ratePerAccountPerDay: 40, ratePerTokenPerDay: 9 });
    expect(env.MOPM_RATE_PER_ACCOUNT_DAY).toBe('40');
    expect(env.MOPM_RATE_PER_TOKEN_DAY).toBe('9');
    const none = handlerEnv();
    expect(none.MOPM_RATE_PER_ACCOUNT_DAY).toBeUndefined();
    expect(none.MOPM_RATE_PER_TOKEN_DAY).toBeUndefined();
  });

  test('the group counters reach the handler as the environment variables the service reads, and are absent when not set', () => {
    const env = handlerEnv({ groupRatePerAccountPerDay: 123, groupRatePerTokenPerDay: 45 });
    expect(env.MOPM_GROUP_RATE_PER_ACCOUNT_DAY).toBe('123');
    expect(env.MOPM_GROUP_RATE_PER_TOKEN_DAY).toBe('45');
    const none = handlerEnv();
    expect(none.MOPM_GROUP_RATE_PER_ACCOUNT_DAY).toBeUndefined();
    expect(none.MOPM_GROUP_RATE_PER_TOKEN_DAY).toBeUndefined();
  });
});

// The adapter tests in service/api run under exactly these grants (test/fixtures/lambda-auth-grants.json, enforced by
// their fake DynamoDB client). If the adapter needs an action the role lacks, those tests fail; if this list and that
// file drift, this one fails. Both ends must change in the same pull request.
test('AUTH_GRANTS equals the grants the adapter tests are enforced under', () => {
  const file = path.resolve(__dirname, '../../../api/test/fixtures/lambda-auth-grants.json');
  expect(AUTH_GRANTS).toEqual(JSON.parse(fs.readFileSync(file, 'utf8')));
});

test('the pin goes red when the role gains an action the adapter tests do not know', () => {
  const file = path.resolve(__dirname, '../../../api/test/fixtures/lambda-auth-grants.json');
  const widened = { ...AUTH_GRANTS, users: { actions: [...AUTH_GRANTS.users!.actions, 'dynamodb:DeleteItem'] } };
  expect(widened).not.toEqual(JSON.parse(fs.readFileSync(file, 'utf8')));
});

test('no stage allows another stage\'s origin (the three origin lists are pairwise disjoint)', () => {
  const origins = STAGES.map((st) => {
    const api = tpl(st).api;
    return (Object.values(api.findResources('AWS::ApiGatewayV2::Api')) as any[])[0].Properties.CorsConfiguration.AllowOrigins as string[];
  });
  const all = origins.flat();
  expect(new Set(all).size).toBe(all.length);
  expect(all.sort()).toEqual(['https://beta.mopm.dev', 'https://gamma.mopm.dev', 'https://mopm.dev']);
});

describe.each(STAGES)('the Rust switch (%s)', (stage) => {
  const rustFunctions = (t: Template) => t.findResources('AWS::Lambda::Function', { Properties: { Runtime: 'provided.al2023' } });

  test('with rustZipDir the API stack has exactly the Rust functions, named for the stage', () => {
    const t = Template.fromStack(build(stage, { rustZipDir: RUST_ZIP_STUB_DIR }).api);
    expect(Object.values(rustFunctions(t)).map((r: any) => r.Properties.FunctionName).sort()).toEqual([
      `mopm-${stage}-notifier`,
      `mopm-${stage}-tutorial-sandbox`,
      `mopm-${stage}-web-login`,
      `mopm-${stage}-web-session`,
    ]);
  });

  test('without rustZipDir the API stack has no Rust function', () => {
    expect(Object.keys(rustFunctions(Template.fromStack(build(stage).api)))).toEqual([]);
  });
});
