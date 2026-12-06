import * as fs from 'fs';
import * as path from 'path';
import { Template } from 'aws-cdk-lib/assertions';
import { STAGES } from '../lib/config';
import { build } from './util';

// The publish stack's eight alarms, held to what they were before the alarms topic became their action
// (fixtures/alarms-before.json): the topic is the only change (docs/design/central-login-and-notifications.md, section 4.1).

type Json = Record<string, any>;
const BEFORE: Record<string, Json> = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixtures/alarms-before.json'), 'utf8')).alarms;

/** A logical id without the 8-character hash CDK appends to it, in every Ref and Fn::GetAtt of a value. */
function unhash(v: unknown): unknown {
  const strip = (id: string) => id.replace(/(?<=[A-Za-z0-9])[0-9A-F]{8}$/, '');
  if (Array.isArray(v)) return v.map(unhash);
  if (v !== null && typeof v === 'object') {
    const o = v as Json;
    if (typeof o.Ref === 'string' && Object.keys(o).length === 1) return { Ref: strip(o.Ref) };
    if (Array.isArray(o['Fn::GetAtt']) && Object.keys(o).length === 1) return { 'Fn::GetAtt': [strip(o['Fn::GetAtt'][0]), o['Fn::GetAtt'][1]] };
    return Object.fromEntries(Object.entries(o).map(([k, x]) => [k, unhash(x)]));
  }
  return v;
}

describe.each(STAGES)('the alarms of the publish stack on %s', (stage) => {
  const t = Template.fromStack(build(stage).publish);
  const before: Record<string, Json> = JSON.parse(JSON.stringify(BEFORE).replace(/<stage>/g, stage));
  const alarms: Record<string, Json> = Object.fromEntries(
    Object.values(t.findResources('AWS::CloudWatch::Alarm') as Json).map((a: Json) => [a.Properties.AlarmName, a.Properties]),
  );
  const topicId = Object.keys(t.findResources('AWS::SNS::Topic', { Properties: { TopicName: `mopm-${stage}-alarms` } }))[0]!;

  test('are the eight alarms there were before the topic, by name', () => {
    expect(Object.keys(alarms).sort()).toEqual(Object.keys(before).sort());
    expect(Object.keys(alarms)).toHaveLength(8);
  });

  test('each has the alarms topic as its one ALARM action and its one OK action, and no INSUFFICIENT_DATA action', () => {
    expect(topicId).toBeDefined();
    for (const [name, p] of Object.entries(alarms)) {
      expect([name, p.AlarmActions, p.OKActions, p.InsufficientDataActions]).toEqual([name, [{ Ref: topicId }], [{ Ref: topicId }], undefined]);
    }
  });

  test('each is otherwise unchanged: every other property equals the one it had before the topic, and none is added or removed', () => {
    for (const [name, p] of Object.entries(alarms)) {
      const rest = Object.fromEntries(Object.entries(p).filter(([k]) => k !== 'AlarmActions' && k !== 'OKActions'));
      expect([name, unhash(rest)]).toEqual([name, before[name]]);
    }
  });

  test('the hash stripping keeps an id that has no hash and leaves other values alone', () => {
    expect(unhash({ Ref: 'Plain' })).toEqual({ Ref: 'Plain' });
    expect(unhash({ Ref: 'Queue0123ABCD' })).toEqual({ Ref: 'Queue' });
    expect(unhash({ 'Fn::GetAtt': ['Queue0123ABCD', 'Arn'] })).toEqual({ 'Fn::GetAtt': ['Queue', 'Arn'] });
    expect(unhash({ Ref: 'Queue0123ABCD', Other: 1 })).toEqual({ Ref: 'Queue0123ABCD', Other: 1 });
    expect(unhash([null, 'DEADBEEF', 3])).toEqual([null, 'DEADBEEF', 3]);
  });
});
