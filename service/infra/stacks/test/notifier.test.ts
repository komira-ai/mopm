import * as fs from 'fs';
import * as path from 'path';
import { Template } from 'aws-cdk-lib/assertions';
import { STAGES } from '../lib/config';
import { RUST_ZIP_STUB_DIR, DUMMY_ACCOUNT, build, cfnFlat } from './util';

const A = DUMMY_ACCOUNT;
/** The grants the notifier's own tests run under (service/lambda/fn_notifier/tests/fixtures/role_grants.json). */
const GRANTS_FILE = path.resolve(__dirname, '../../../lambda/fn_notifier/tests/fixtures/role_grants.json');

type Json = Record<string, any>;
const resources = (t: Template, type: string) => t.findResources(type) as Json;
const flat = (s: Json): Json => ({ ...s, Resource: ([] as any[]).concat(s.Resource).map(cfnFlat) });

describe.each(STAGES)('the notifier on %s', (stage) => {
  const t = Template.fromStack(build(stage, { rustZipDir: RUST_ZIP_STUB_DIR }).api);
  const name = `mopm-${stage}-notifier`;
  const fns = Object.entries(resources(t, 'AWS::Lambda::Function')).filter(([, f]) => f.Properties.FunctionName === name);
  const [fnId, fn] = fns[0]!;
  const roleId = fn.Properties.Role['Fn::GetAtt'][0] as string;
  const policies = Object.values(resources(t, 'AWS::IAM::Policy')).filter((p) => p.Properties.Roles.some((r: Json) => r.Ref === roleId));
  const statements = policies.flatMap((p) => p.Properties.PolicyDocument.Statement as Json[]).map(flat);
  const table = (n: string) => `arn:aws:dynamodb:us-east-1:${A}:table/mopm-${stage}-${n}`;
  const topicArn = `arn:aws:sns:us-east-1:${A}:mopm-${stage}-alarms`;
  const logsId = Object.keys(resources(t, 'AWS::Logs::LogGroup')).find((id) => id.startsWith('Notifier'))!;
  const queues = Object.entries(resources(t, 'AWS::SQS::Queue')).filter(([, q]) => q.Properties.QueueName === `${name}-dlq`);
  const [dlqId, dlq] = queues[0]!;

  test('is one provided.al2023 function on x86_64, handler bootstrap, named mopm-<stage>-notifier, with no environment and 60 seconds', () => {
    expect(fns).toHaveLength(1);
    expect(fn.Properties).toMatchObject({
      FunctionName: name,
      Runtime: 'provided.al2023',
      Architectures: ['x86_64'],
      Handler: 'bootstrap',
      Timeout: 60,
    });
    expect(fn.Properties.Environment).toBeUndefined();
  });

  test('its role holds exactly the log writes, the stage_settings read, the alarm episodes, the dead-letter queue send and the key secret', () => {
    expect(statements).toEqual([
      { Sid: 'WriteOwnLogs', Effect: 'Allow', Action: ['logs:CreateLogStream', 'logs:PutLogEvents'], Resource: [`<${logsId}.Arn>`] },
      {
        Sid: 'ReadStageSettings',
        Effect: 'Allow',
        Action: 'dynamodb:GetItem',
        Resource: [table('config')],
        Condition: { 'ForAllValues:StringEquals': { 'dynamodb:LeadingKeys': ['stage_settings'] } },
      },
      {
        Sid: 'AlarmEpisodes',
        Effect: 'Allow',
        Action: ['dynamodb:GetItem', 'dynamodb:PutItem', 'dynamodb:UpdateItem'],
        Resource: [table('config')],
        Condition: { 'ForAllValues:StringLike': { 'dynamodb:LeadingKeys': ['alarm_episode#*'] } },
      },
      { Sid: 'SendToDeadLetterQueue', Effect: 'Allow', Action: ['sqs:GetQueueUrl', 'sqs:SendMessage'], Resource: [`<${dlqId}.Arn>`] },
      {
        Sid: 'ReadSecrets',
        Effect: 'Allow',
        Action: 'secretsmanager:GetSecretValue',
        Resource: [`arn:aws:secretsmanager:us-east-1:${A}:secret:mopm/${stage}/app-credential-key-??????`],
      },
    ]);
  });

  test("the role's per-table actions (the settings read and the episodes together) equal the grants the Rust tests' fake DynamoDB enforces", () => {
    const derived: Record<string, string[]> = {};
    for (const s of statements.filter((x) => /^(ReadStageSettings|AlarmEpisodes|Table)/.test(x.Sid))) {
      for (const arn of s.Resource as string[]) {
        const tbl = arn.split(`table/mopm-${stage}-`)[1]!;
        derived[tbl] = [...new Set([...(derived[tbl] ?? []), ...([] as string[]).concat(s.Action)])].sort();
      }
    }
    const file: Record<string, { actions: string[] }> = JSON.parse(fs.readFileSync(GRANTS_FILE, 'utf8'));
    const expected = Object.fromEntries(Object.entries(file).map(([k, v]) => [k, [...v.actions].sort()]));
    expect(derived).toEqual(expected);
  });

  test('the alarms topic is subscribed by name with protocol lambda, and the topic may invoke the function, once', () => {
    const subs = Object.values(resources(t, 'AWS::SNS::Subscription'));
    expect(subs).toHaveLength(1);
    expect(subs[0]!.Properties.Protocol).toBe('lambda');
    expect(subs[0]!.Properties.Endpoint).toEqual({ 'Fn::GetAtt': [fnId, 'Arn'] });
    expect(cfnFlat(subs[0]!.Properties.TopicArn)).toBe(topicArn);
    const perms = Object.values(resources(t, 'AWS::Lambda::Permission')).filter((p) => p.Properties.FunctionName['Fn::GetAtt']?.[0] === fnId);
    expect(perms).toHaveLength(1);
    expect(perms[0]!.Properties.Principal).toBe('sns.amazonaws.com');
    expect(perms[0]!.Properties.Action).toBe('lambda:InvokeFunction');
    expect(cfnFlat(perms[0]!.Properties.SourceArn)).toBe(topicArn);
  });

  test('no route of the HTTP API reaches it', () => {
    const integrations = resources(t, 'AWS::ApiGatewayV2::Integration');
    for (const i of Object.values(integrations)) expect(i.Properties.IntegrationUri['Fn::GetAtt']?.[0]).not.toBe(fnId);
  });

  test('an asynchronous invoke is retried twice, then the event goes to its standard dead-letter queue', () => {
    expect(fn.Properties.DeadLetterConfig).toEqual({ TargetArn: { 'Fn::GetAtt': [dlqId, 'Arn'] } });
    t.hasResourceProperties('AWS::Lambda::EventInvokeConfig', { FunctionName: { Ref: fnId }, MaximumRetryAttempts: 2 });
    expect(queues).toHaveLength(1);
    expect(dlq.Properties.FifoQueue).toBeUndefined();
    expect(dlq.Properties.SqsManagedSseEnabled).toBe(true);
    expect(dlq.Properties.MessageRetentionPeriod).toBe(14 * 24 * 60 * 60);
  });

  test('the dead-letter queue has an alarm on a single visible message that has no action of any kind', () => {
    const alarms = Object.values(resources(t, 'AWS::CloudWatch::Alarm')).filter((a) => a.Properties.AlarmName === `${name}-dlq-depth`);
    expect(alarms).toHaveLength(1);
    const p = alarms[0]!.Properties;
    expect(p).toMatchObject({
      MetricName: 'ApproximateNumberOfMessagesVisible',
      Namespace: 'AWS/SQS',
      Statistic: 'Maximum',
      Period: 60,
      EvaluationPeriods: 1,
      Threshold: 1,
      ComparisonOperator: 'GreaterThanOrEqualToThreshold',
      TreatMissingData: 'notBreaching',
      Dimensions: [{ Name: 'QueueName', Value: { 'Fn::GetAtt': [dlqId, 'QueueName'] } }],
    });
    expect(p.AlarmActions).toBeUndefined();
    expect(p.OKActions).toBeUndefined();
    expect(p.InsufficientDataActions).toBeUndefined();
  });

  test('the key secret is created without a value and without a generator, kept on prod only', () => {
    const secrets = Object.entries(resources(t, 'AWS::SecretsManager::Secret')).filter(([, s]) => s.Properties.Name === `mopm/${stage}/app-credential-key`);
    expect(secrets).toHaveLength(1);
    expect(Object.keys(secrets[0]![1].Properties).sort()).toEqual(['Description', 'Name']);
    expect(secrets[0]![1].DeletionPolicy).toBe(stage === 'prod' ? 'Retain' : 'Delete');
  });

  test("the key secret's policy is one Deny of GetSecretValue to everyone but the notifier's role, with blockPublicPolicy", () => {
    const secretId = Object.entries(resources(t, 'AWS::SecretsManager::Secret')).find(([, s]) => s.Properties.Name === `mopm/${stage}/app-credential-key`)![0];
    const p = Object.values(resources(t, 'AWS::SecretsManager::ResourcePolicy')).filter((x) => x.Properties.SecretId?.Ref === secretId);
    expect(p).toHaveLength(1);
    expect(p[0]!.Properties.BlockPublicPolicy).toBe(true);
    expect(p[0]!.Properties.ResourcePolicy).toEqual({
      Version: '2012-10-17',
      Statement: [
        {
          Sid: 'OnlyTheNotifierReads',
          Effect: 'Deny',
          Principal: { AWS: '*' },
          Action: 'secretsmanager:GetSecretValue',
          Resource: '*',
          Condition: { ArnNotEquals: { 'aws:PrincipalArn': { 'Fn::GetAtt': [roleId, 'Arn'] } } },
        },
      ],
    });
  });

  test('no other role may read the key secret', () => {
    const readers = Object.values(resources(t, 'AWS::IAM::Policy'))
      .filter((p) => JSON.stringify(p.Properties.PolicyDocument).includes('app-credential-key'))
      .flatMap((p) => p.Properties.Roles.map((r: Json) => r.Ref));
    expect(readers).toEqual([roleId]);
  });

  test('without the Rust zips the API stack has no notifier, queue, subscription or key secret', () => {
    const off = Template.fromStack(build(stage).api);
    expect(JSON.stringify(off.toJSON())).not.toContain('notifier');
    off.resourceCountIs('AWS::SNS::Subscription', 0);
    off.resourceCountIs('AWS::SQS::Queue', 0);
    off.resourceCountIs('AWS::SecretsManager::Secret', 0);
  });
});
