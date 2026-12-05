import { Stack, StackProps } from 'aws-cdk-lib';
import * as dynamodb from 'aws-cdk-lib/aws-dynamodb';
import * as iam from 'aws-cdk-lib/aws-iam';
import { Construct } from 'constructs';
import { StageConfig, isDisposable, tableName } from './config';
import { anyone, assertRegion, deleteAllowedRoleArns, notNamedRoles, removalPolicyFor } from './common';

export interface DataStackProps extends StackProps {
  config: StageConfig;
}

const S = dynamodb.AttributeType.STRING;

interface TableDef {
  id: string;
  pk: string;
  sk?: string;
  /** Attribute holding an epoch-seconds expiry. DynamoDB TTL is lazy cleanup only; code checks expiry on every read. */
  ttl?: string;
  /** A global secondary index. `include` projects only those attributes (plus the keys); absent projects everything. */
  gsi?: { name: string; pk: string; sk?: string; include?: string[] };
  /** Rows are never deleted by anyone (append-only). */
  appendOnly?: boolean;
}

/** Tables from the design (data model). Versions are create-once via conditional writes in code. */
export const TABLES: TableDef[] = [
  // Name search (service/api/src/dynamo-store.ts, SEARCH_INDEX, writes `search_bucket` and reads this index): every
  // row has the same `search_bucket`, so a prefix search is one Query with begins_with on `name`, in name order. One
  // partition is deliberate: a GSI partition serves ~3000 reads a second, far above search traffic over thousands of
  // names, and "browse everything" stays a single ordered Query. The index is sparse: a row without the attribute
  // (written before this index existed) is not searchable until it is backfilled. Projection is what a search result
  // shows, so the Lambda never reads the table for it; repository and license stay out of the index.
  { id: 'packages', pk: 'name', gsi: { name: 'by_search_bucket', pk: 'search_bucket', sk: 'name', include: ['description', 'state', 'created_at'] } },
  { id: 'versions', pk: 'name', sk: 'version' },
  { id: 'owners', pk: 'name', sk: 'github_id', gsi: { name: 'by_github_id', pk: 'github_id', sk: 'name' } },
  { id: 'invitations', pk: 'id', ttl: 'expires_at' },
  { id: 'users', pk: 'github_id' },
  { id: 'uploads', pk: 'upload_id', ttl: 'expires_at' },
  // Token rows are read by hash (every request) and listed by account: the index serves the list and revocation by id.
  { id: 'tokens', pk: 'token_hash', ttl: 'expires_at', gsi: { name: 'by_github_id', pk: 'github_id', sk: 'id' } },
  // A started device login (CLI sign-in), keyed by the hash of the code the CLI holds. Lives ten minutes; TTL cleans up.
  { id: 'device_logins', pk: 'id', ttl: 'expires_at' },
  // A started web sign-in (docs/design/tutorial-sign-in.md, section 6), keyed by the hash of the id in the browser's login
  // cookie (service/lambda/ports/src/web_login.rs). Lives ten minutes; TTL cleans up, and the function checks expiry itself.
  { id: 'web_logins', pk: 'id', ttl: 'expires_at' },
  { id: 'trusted_publishers', pk: 'name', sk: 'publisher' },
  // Owner namespaces (docs/design/namespaces.md): keyed by the namespace string, bound to a GitHub numeric id. A login makes
  // the user's own (service/api/src/auth/namespaces.ts); the index lists an account's namespaces for whoami.
  { id: 'namespaces', pk: 'namespace', gsi: { name: 'by_github_id', pk: 'github_id', sk: 'namespace' } },
  // The members of an organization namespace, managed in mopm: one row per (namespace, member), the member being the
  // account's GitHub numeric id as a string. The index lists the organization namespaces an account is in.
  { id: 'namespace_members', pk: 'namespace', sk: 'member', gsi: { name: 'by_member', pk: 'member', sk: 'namespace' } },
  // A login-service person linked to a GitHub account (docs/design/central-login-and-notifications.md, section 3.3): keyed by
  // `<iss>#<sub>`, with the account's GitHub id and when it was linked; the account's `users` row holds the same link as `login`
  // (service/api/src/auth/dynamo-auth-store.ts). An operator's removal marks the row removed and it stays as the record.
  { id: 'login_links', pk: 'login' },
  { id: 'audit', pk: 'name', sk: 'ts_seq', appendOnly: true },
  { id: 'reserved_names', pk: 'name' },
  // Publish pipeline. `publishes` holds publish records, the per-version commit lock and the rate counters (told apart by
  // key prefix; the TTL attribute cleans up the counters). `config` holds runtime switches, e.g. {key: 'read_only', value: true},
  // and the `stage_settings` item the API stack writes for the Rust functions (lib/stage-settings.ts).
  //
  // The index `by_sweep` is sparse and holds the headers of groups that are not over (`sweep_pk` is 'active' while a group is
  // open, validating or committed and not visible, and the header has none once it is over), ordered by `sweep_at`: the
  // sweeper that resumes a stalled group reads only this. Nothing reads it yet; the headers carry the keys from the first group on.
  { id: 'publishes', pk: 'publish_id', ttl: 'expires_at', gsi: { name: 'by_sweep', pk: 'sweep_pk', sk: 'sweep_at', include: ['status', 'attempt', 'actor', 'rev', 'progress_at', 'deadline_at', 'resend'] } },
  { id: 'config', pk: 'key' },
];

export class DataStack extends Stack {
  readonly tables: Record<string, dynamodb.Table> = {};

  constructor(scope: Construct, id: string, props: DataStackProps) {
    super(scope, id, props);
    assertRegion(this);
    const c = props.config;
    const prod = !isDisposable(c.stage);
    const allowed = deleteAllowedRoleArns(this, c);

    for (const d of TABLES) {
      const t = new dynamodb.Table(this, d.id, {
        tableName: tableName(c.stage, d.id),
        partitionKey: { name: d.pk, type: S },
        ...(d.sk ? { sortKey: { name: d.sk, type: S } } : {}),
        billingMode: dynamodb.BillingMode.PAY_PER_REQUEST,
        pointInTimeRecovery: true,
        deletionProtection: prod,
        encryption: dynamodb.TableEncryption.AWS_MANAGED,
        removalPolicy: removalPolicyFor(c),
        ...(d.ttl ? { timeToLiveAttribute: d.ttl } : {}),
      });
      if (d.gsi) {
        t.addGlobalSecondaryIndex({
          indexName: d.gsi.name,
          partitionKey: { name: d.gsi.pk, type: S },
          ...(d.gsi.sk ? { sortKey: { name: d.gsi.sk, type: S } } : {}),
          ...(d.gsi.include
            ? { projectionType: dynamodb.ProjectionType.INCLUDE, nonKeyAttributes: d.gsi.include }
            : { projectionType: dynamodb.ProjectionType.ALL }),
        });
      }

      // Resource policy: nobody deletes rows except the named roles; audit is append-only for everyone.
      const stmt = new iam.PolicyStatement({
        sid: 'DenyDeleteItem',
        effect: iam.Effect.DENY,
        principals: [anyone()],
        actions: ['dynamodb:DeleteItem'],
        resources: ['*'],
        ...(d.appendOnly ? {} : { conditions: notNamedRoles(allowed) }),
      });
      (t.node.defaultChild as dynamodb.CfnTable).addPropertyOverride('ResourcePolicy', {
        PolicyDocument: new iam.PolicyDocument({ statements: [stmt] }).toJSON(),
      });
      this.tables[d.id] = t;
    }
  }
}
