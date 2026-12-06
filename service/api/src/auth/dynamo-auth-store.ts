import { GetCommand, PutCommand, QueryCommand, TransactWriteCommand, UpdateCommand, DeleteCommand } from '@aws-sdk/lib-dynamodb';
import type { DocClient } from '../dynamo-store';
import { transactionLost } from './dynamo-namespace-store';
import { decideLink, noUserRow } from './login-links';
import type { AuthStore, DeviceLinkUpdate, DeviceLoginRecord, LinkOutcome, LoginLink, TokenRecord, TrustedPublisher, UserRecord } from './types';

/** Table names (service/infra/stacks/lib/config.ts: `mopm-<stage>-<table>`). */
export interface AuthTables {
  users: string;
  tokens: string;
  device_logins: string;
  trusted_publishers: string;
  namespaces: string;
  namespace_members: string;
  login_links: string;
}

export const authTablesFor = (stage: string): AuthTables => ({
  users: `mopm-${stage}-users`,
  tokens: `mopm-${stage}-tokens`,
  device_logins: `mopm-${stage}-device_logins`,
  trusted_publishers: `mopm-${stage}-trusted_publishers`,
  namespaces: `mopm-${stage}-namespaces`,
  namespace_members: `mopm-${stage}-namespace_members`,
  login_links: `mopm-${stage}-login_links`,
});

/** The tokens table's index by account (service/infra/stacks/lib/data-stack.ts): partition github_id, sort id. */
export const TOKENS_BY_GITHUB_ID = 'by_github_id';

type Item = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

const conditionFailed = (err: unknown) => (err as { name?: string })?.name === 'ConditionalCheckFailedException';
const epochSeconds = (iso: string) => Math.floor(Date.parse(iso) / 1000);
const strip = (i: Item, ...drop: string[]) => {
  const out = { ...i };
  for (const k of drop) delete out[k];
  return out;
};

// DynamoDB's time-to-live reads a NUMBER of epoch seconds from the table's TTL attribute, here `expires_at`. The
// records carry ISO strings, so the item keeps both: `expires_at` (seconds, for DynamoDB) and `expires_at_iso`
// (what the record said, millisecond exact). TTL deletion is lazy cleanup, typically within two days of expiry; the
// code decides expiry on every read from the record, so a row that is expired but not yet removed behaves as expired.

// The link of an account (docs/design/central-login-and-notifications.md, section 3.3) is on its `users` row: `login`
// (`<iss>#<sub>`), and once an operator removed it, `login_removed_at` and `login_removed_by`. A removed one counts as absent.
const USER_LINK_ATTRIBUTES = ['login', 'login_removed_at', 'login_removed_by'] as const;
const liveLogin = (user: Item | undefined): string | undefined => (user?.login !== undefined && user.login_removed_at === undefined ? user.login : undefined);

/**
 * The condition that the link of a `users` row is still what `read` had: none, a live `login`, or a removed one. Every write of
 * the row carries it, so a write never drops or revives a link another request wrote after its read; that write then fails.
 */
function sameUserLink(read: Item | undefined): { expr: string; names: Record<string, string>; values: Record<string, unknown> } {
  if (read?.login === undefined) return { expr: 'attribute_not_exists(#l)', names: { '#l': 'login' }, values: {} };
  const names = { '#l': 'login', '#r': 'login_removed_at' };
  if (read.login_removed_at === undefined) return { expr: '#l = :l AND attribute_not_exists(#r)', names, values: { ':l': read.login } };
  return { expr: '#l = :l AND #r = :r', names, values: { ':l': read.login, ':r': read.login_removed_at } };
}
/** `sameUserLink`, and the row's `last_login_at` too, so a link or removal never writes back a sign-in it did not read. */
function sameUserRow(read: Item): { ConditionExpression: string; ExpressionAttributeNames: Record<string, string>; ExpressionAttributeValues: Record<string, unknown> } {
  const c = sameUserLink(read);
  return {
    ConditionExpression: `${c.expr} AND #t = :t`,
    ExpressionAttributeNames: { ...c.names, '#t': 'last_login_at' },
    ExpressionAttributeValues: { ...c.values, ':t': read.last_login_at },
  };
}

/** A link or a removal that loses its transaction to another write is read and decided again this many times more. */
const LINK_RETRIES = 3;

const tokenToItem = (r: TokenRecord): Item => {
  const { hash, github_id, expires_at, ...rest } = r;
  return {
    ...rest,
    token_hash: hash,
    expires_at: epochSeconds(expires_at),
    expires_at_iso: expires_at,
    // Index keys are strings (like the owners table); the number is kept for reading back.
    ...(github_id !== undefined ? { github_id: String(github_id), github_id_num: github_id } : {}),
  };
};
const tokenFromItem = (i: Item): TokenRecord => {
  const { token_hash, github_id, github_id_num, expires_at, expires_at_iso, ...rest } = i;
  return { ...rest, hash: token_hash, expires_at: expires_at_iso, ...(github_id_num !== undefined ? { github_id: github_id_num } : {}) } as TokenRecord;
};

/**
 * AuthStore on DynamoDB. Deviations a reader needs to know:
 * - No row is ever deleted by this adapter's normal paths: the tables deny DeleteItem to every role but the
 *   takedown/cleanup roles (data-stack.ts), and this Lambda's role is not one of them. A finished device login is
 *   marked consumed (its upstream device codes and person are removed from the row) and TTL removes the row later.
 * - listTokens and getUserToken read the by-account index, which is eventually consistent: a token created a moment
 *   ago may be missing from a list for a short time.
 * - removeTrustedPublisher is a real delete and so needs a role the table policy exempts; no route in the Lambda
 *   registers or removes publishers yet.
 * - The login link is a row of `login_links` (keyed by `login`, `<iss>#<sub>`) and the `login` of the account's `users` row.
 *   A link or a removal reads both strongly consistent, decides with the memory adapter's rules, and writes both in one
 *   TransactWriteItems of PutItems, each conditional on its row being what was read; one that loses is read and decided
 *   again, up to LINK_RETRIES more times. A removal writes the rows back marked removed, so nothing is deleted. Every
 *   upsertUser carries the row's link over and is conditional on it being the link it read: a sign-in that races a link or a
 *   removal fails (ConditionalCheckFailedException) rather than undo it, and the person signs in again.
 */
export class DynamoAuthStore implements AuthStore {
  constructor(
    private readonly doc: DocClient,
    private readonly tables: AuthTables,
  ) {}

  async upsertUser(github_id: number, handle: string, now: string, two_factor?: boolean): Promise<UserRecord> {
    const old = await this.userItem(github_id);
    const rec: UserRecord = { github_id, handle, created_at: old?.created_at ?? now, last_login_at: now };
    if (two_factor !== undefined) rec.two_factor = two_factor;
    const link: Item = {};
    for (const k of USER_LINK_ATTRIBUTES) if (old?.[k] !== undefined) link[k] = old[k];
    const c = sameUserLink(old);
    await this.doc.send(
      new PutCommand({
        TableName: this.tables.users,
        Item: { ...rec, github_id: String(github_id), github_id_num: github_id, ...link },
        ConditionExpression: c.expr,
        ExpressionAttributeNames: c.names,
        ...(Object.keys(c.values).length ? { ExpressionAttributeValues: c.values } : {}),
      }),
    );
    return rec;
  }

  async getUser(github_id: number): Promise<UserRecord | undefined> {
    const r = await this.doc.send(new GetCommand({ TableName: this.tables.users, Key: { github_id: String(github_id) } }));
    if (!r.Item) return undefined;
    // A row written when logins still recorded `orgs` keeps that attribute; it is not read. The link is not part of the record.
    return { ...strip(r.Item, 'github_id_num', 'orgs', ...USER_LINK_ATTRIBUTES), github_id: r.Item.github_id_num } as UserRecord;
  }

  /** The `users` row as stored, read strongly consistent: what a write of the row is conditional on. */
  private async userItem(github_id: number): Promise<Item | undefined> {
    const r = await this.doc.send(new GetCommand({ TableName: this.tables.users, Key: { github_id: String(github_id) }, ConsistentRead: true }));
    return r.Item;
  }

  /** The `login_links` row of a person as stored, removed or not, read strongly consistent. */
  private async linkItem(login: string): Promise<Item | undefined> {
    const r = await this.doc.send(new GetCommand({ TableName: this.tables.login_links, Key: { login }, ConsistentRead: true }));
    return r.Item;
  }

  async getLoginLink(login: string): Promise<LoginLink | undefined> {
    const row = await this.linkItem(login);
    if (!row || row.removed_at !== undefined) return undefined;
    return { login: row.login, github_id: row.github_id, linked_at: row.linked_at };
  }

  async linkLogin(login: string, github_id: number, at: string): Promise<LinkOutcome> {
    for (let attempt = 0; ; attempt++) {
      const person = await this.linkItem(login);
      const user = await this.userItem(github_id);
      const live = person && person.removed_at === undefined ? person : undefined;
      const outcome = decideLink(live?.github_id, liveLogin(user), github_id);
      if (outcome.outcome !== 'linked') return outcome;
      if (!user) throw noUserRow(github_id);
      const { login_removed_at: _a, login_removed_by: _b, ...kept } = user;
      try {
        await this.doc.send(
          new TransactWriteCommand({
            TransactItems: [
              {
                Put: {
                  TableName: this.tables.login_links,
                  Item: { login, github_id, linked_at: at },
                  // The person's row is absent, or the removed row that was read.
                  ...(person
                    ? {
                        ConditionExpression: '#a = :a AND #r = :r',
                        ExpressionAttributeNames: { '#a': 'linked_at', '#r': 'removed_at' },
                        ExpressionAttributeValues: { ':a': person.linked_at, ':r': person.removed_at },
                      }
                    : { ConditionExpression: 'attribute_not_exists(#k)', ExpressionAttributeNames: { '#k': 'login' } }),
                },
              },
              { Put: { TableName: this.tables.users, Item: { ...kept, login }, ...sameUserRow(user) } },
            ],
          }),
        );
        return outcome;
      } catch (err) {
        if (!transactionLost(err) || attempt >= LINK_RETRIES) throw err;
      }
    }
  }

  async removeLoginLink(login: string, removed_by: string, at: string): Promise<'removed' | 'not_linked'> {
    for (let attempt = 0; ; attempt++) {
      const row = await this.linkItem(login);
      if (!row || row.removed_at !== undefined) return 'not_linked';
      const user = await this.userItem(row.github_id);
      if (liveLogin(user) !== login)
        throw new Error(`the login_links row of ${login} names account ${row.github_id}, whose users row does not hold it as its live login`);
      try {
        await this.doc.send(
          new TransactWriteCommand({
            TransactItems: [
              {
                Put: {
                  TableName: this.tables.login_links,
                  Item: { ...row, removed_at: at, removed_by },
                  ConditionExpression: '#a = :a AND attribute_not_exists(#r)',
                  ExpressionAttributeNames: { '#a': 'linked_at', '#r': 'removed_at' },
                  ExpressionAttributeValues: { ':a': row.linked_at },
                },
              },
              { Put: { TableName: this.tables.users, Item: { ...user, login_removed_at: at, login_removed_by: removed_by }, ...sameUserRow(user!) } },
            ],
          }),
        );
        return 'removed';
      } catch (err) {
        if (!transactionLost(err) || attempt >= LINK_RETRIES) throw err;
      }
    }
  }

  async putToken(rec: TokenRecord): Promise<void> {
    await this.doc.send(
      new PutCommand({
        TableName: this.tables.tokens,
        Item: tokenToItem(rec),
        // A token hash is 256 bits of a random secret: a collision is a bug, never overwrite.
        ConditionExpression: 'attribute_not_exists(#h)',
        ExpressionAttributeNames: { '#h': 'token_hash' },
      }),
    );
  }

  async getTokenByHash(hash: string): Promise<TokenRecord | undefined> {
    const r = await this.doc.send(new GetCommand({ TableName: this.tables.tokens, Key: { token_hash: hash }, ConsistentRead: true }));
    return r.Item ? tokenFromItem(r.Item) : undefined;
  }

  async getUserToken(github_id: number, id: string): Promise<TokenRecord | undefined> {
    const r = await this.doc.send(
      new QueryCommand({
        TableName: this.tables.tokens,
        IndexName: TOKENS_BY_GITHUB_ID,
        KeyConditionExpression: '#g = :g AND #i = :i',
        ExpressionAttributeNames: { '#g': 'github_id', '#i': 'id' },
        ExpressionAttributeValues: { ':g': String(github_id), ':i': id },
      }),
    );
    const item = (r.Items ?? [])[0];
    return item ? tokenFromItem(item) : undefined;
  }

  async listTokens(github_id: number): Promise<TokenRecord[]> {
    const out: TokenRecord[] = [];
    let start: Item | undefined;
    do {
      const r = await this.doc.send(
        new QueryCommand({
          TableName: this.tables.tokens,
          IndexName: TOKENS_BY_GITHUB_ID,
          KeyConditionExpression: '#g = :g',
          ExpressionAttributeNames: { '#g': 'github_id' },
          ExpressionAttributeValues: { ':g': String(github_id) },
          ExclusiveStartKey: start,
        }),
      );
      out.push(...(r.Items ?? []).map(tokenFromItem));
      start = r.LastEvaluatedKey;
    } while (start);
    return out;
  }

  async revokeToken(hash: string, at: string): Promise<void> {
    try {
      await this.doc.send(
        new UpdateCommand({
          TableName: this.tables.tokens,
          Key: { token_hash: hash },
          UpdateExpression: 'SET #r = :at',
          // The first revocation time stays; a missing row is nothing to revoke.
          ConditionExpression: 'attribute_exists(#h) AND attribute_not_exists(#r)',
          ExpressionAttributeNames: { '#r': 'revoked_at', '#h': 'token_hash' },
          ExpressionAttributeValues: { ':at': at },
        }),
      );
    } catch (err) {
      if (!conditionFailed(err)) throw err;
    }
  }

  async touchToken(hash: string, at: string): Promise<void> {
    try {
      await this.doc.send(
        new UpdateCommand({
          TableName: this.tables.tokens,
          Key: { token_hash: hash },
          UpdateExpression: 'SET #u = :at',
          ConditionExpression: 'attribute_exists(#h)',
          ExpressionAttributeNames: { '#u': 'last_used_at', '#h': 'token_hash' },
          ExpressionAttributeValues: { ':at': at },
        }),
      );
    } catch (err) {
      if (!conditionFailed(err)) throw err;
    }
  }

  async putDeviceLogin(rec: DeviceLoginRecord): Promise<void> {
    const { expires_at, ...rest } = rec;
    await this.doc.send(
      new PutCommand({
        TableName: this.tables.device_logins,
        Item: { ...rest, expires_at: epochSeconds(expires_at), expires_at_iso: expires_at },
        ConditionExpression: 'attribute_not_exists(#id)',
        ExpressionAttributeNames: { '#id': 'id' },
      }),
    );
  }

  async getDeviceLogin(id: string): Promise<DeviceLoginRecord | undefined> {
    const r = await this.doc.send(new GetCommand({ TableName: this.tables.device_logins, Key: { id }, ConsistentRead: true }));
    const i = r.Item;
    if (!i || i.consumed_at !== undefined) return undefined;
    const { expires_at, expires_at_iso, consumed_at: _c, ...rest } = i;
    return { ...rest, expires_at: expires_at_iso } as DeviceLoginRecord;
  }

  async setDevicePolled(id: string, at: string, interval: number): Promise<void> {
    try {
      await this.doc.send(
        new UpdateCommand({
          TableName: this.tables.device_logins,
          Key: { id },
          UpdateExpression: 'SET #p = :at, #n = :n',
          ConditionExpression: 'attribute_exists(#id) AND attribute_not_exists(#c)',
          ExpressionAttributeNames: { '#p': 'last_polled_at', '#n': 'interval', '#id': 'id', '#c': 'consumed_at' },
          ExpressionAttributeValues: { ':at': at, ':n': interval },
        }),
      );
    } catch (err) {
      if (!conditionFailed(err)) throw err;
    }
  }

  async setDeviceLink(id: string, link: DeviceLinkUpdate): Promise<void> {
    try {
      await this.doc.send(
        new UpdateCommand({
          TableName: this.tables.device_logins,
          Key: { id },
          UpdateExpression: 'SET #l = :l, #g = :g, #e = :e, #ei = :ei, #n = :n, #p = :p REMOVE #ld',
          ConditionExpression: 'attribute_exists(#id) AND attribute_not_exists(#c)',
          ExpressionAttributeNames: {
            '#l': 'login',
            '#g': 'github_device_code',
            '#e': 'expires_at',
            '#ei': 'expires_at_iso',
            '#n': 'interval',
            '#p': 'last_polled_at',
            '#ld': 'login_device_code',
            '#id': 'id',
            '#c': 'consumed_at',
          },
          ExpressionAttributeValues: {
            ':l': link.login,
            ':g': link.github_device_code,
            ':e': epochSeconds(link.expires_at),
            ':ei': link.expires_at,
            ':n': link.interval,
            ':p': link.last_polled_at,
          },
        }),
      );
    } catch (err) {
      if (!conditionFailed(err)) throw err;
    }
  }

  async deleteDeviceLogin(id: string): Promise<void> {
    try {
      await this.doc.send(
        new UpdateCommand({
          TableName: this.tables.device_logins,
          Key: { id },
          // Consumed: no longer pollable, and the upstream device codes and the person leave the row now. TTL removes the row.
          UpdateExpression: 'SET #c = :t REMOVE #g, #ld, #l',
          ConditionExpression: 'attribute_exists(#id)',
          ExpressionAttributeNames: { '#c': 'consumed_at', '#g': 'github_device_code', '#ld': 'login_device_code', '#l': 'login', '#id': 'id' },
          ExpressionAttributeValues: { ':t': new Date().toISOString() },
        }),
      );
    } catch (err) {
      if (!conditionFailed(err)) throw err;
    }
  }

  async addTrustedPublisher(tp: TrustedPublisher): Promise<void> {
    await this.doc.send(
      new PutCommand({
        TableName: this.tables.trusted_publishers,
        Item: { ...tp, publisher: tp.id },
        ConditionExpression: 'attribute_not_exists(#p)',
        ExpressionAttributeNames: { '#p': 'publisher' },
      }),
    );
  }

  async listTrustedPublishers(name: string): Promise<TrustedPublisher[]> {
    const out: TrustedPublisher[] = [];
    let start: Item | undefined;
    do {
      const r = await this.doc.send(
        new QueryCommand({
          TableName: this.tables.trusted_publishers,
          KeyConditionExpression: '#n = :n',
          ExpressionAttributeNames: { '#n': 'name' },
          ExpressionAttributeValues: { ':n': name },
          ConsistentRead: true,
          ExclusiveStartKey: start,
        }),
      );
      out.push(...(r.Items ?? []).map((i: Item) => strip(i, 'publisher') as unknown as TrustedPublisher));
      start = r.LastEvaluatedKey;
    } while (start);
    return out;
  }

  /**
   * A conditional PutItem into the tokens table under a key no token hash can have (`jti#` plus a digest; a token's hash
   * is 64 hex characters). The row has no github_id, so it is not in the by-account index. TTL (`expires_at`, seconds)
   * removes it later; until then it still blocks the key, which is what a replay check wants.
   */
  async claimOnce(key: string, expires_at: string): Promise<boolean> {
    try {
      await this.doc.send(
        new PutCommand({
          TableName: this.tables.tokens,
          Item: { token_hash: key, expires_at: epochSeconds(expires_at) },
          ConditionExpression: 'attribute_not_exists(#h)',
          ExpressionAttributeNames: { '#h': 'token_hash' },
        }),
      );
      return true;
    } catch (err) {
      if (conditionFailed(err)) return false;
      throw err;
    }
  }

  async removeTrustedPublisher(name: string, id: string): Promise<void> {
    await this.doc.send(new DeleteCommand({ TableName: this.tables.trusted_publishers, Key: { name, publisher: id } }));
  }
}
