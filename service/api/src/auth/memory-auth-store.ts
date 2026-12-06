import { decideLink, noUserRow } from './login-links';
import type { AuthStore, DeviceLinkUpdate, DeviceLoginRecord, LinkOutcome, LoginLink, TokenRecord, TrustedPublisher, UserRecord } from './types';

const copy = <T>(v: T): T => structuredClone(v);

export class MemoryAuthStore implements AuthStore {
  private users = new Map<number, UserRecord>();
  private tokens = new Map<string, TokenRecord>(); // by id
  private logins = new Map<string, DeviceLoginRecord>();
  private trusted = new Map<string, TrustedPublisher[]>();
  /** The `login_links` rows by person, removed ones included. */
  private links = new Map<string, LoginLink & { removed_at?: string; removed_by?: string }>();
  /** The `login` of each account's `users` row, kept apart from the record so a sign-in's upsert keeps it. */
  private accountLogins = new Map<number, { login: string; removed_at?: string; removed_by?: string }>();

  async upsertUser(github_id: number, handle: string, now: string, two_factor?: boolean) {
    const old = this.users.get(github_id);
    const rec: UserRecord = { github_id, handle, created_at: old?.created_at ?? now, last_login_at: now };
    if (two_factor !== undefined) rec.two_factor = two_factor;
    this.users.set(github_id, rec);
    return copy(rec);
  }
  async getUser(github_id: number) {
    const u = this.users.get(github_id);
    return u && copy(u);
  }

  async putToken(rec: TokenRecord) {
    this.tokens.set(rec.id, copy(rec));
  }
  async getTokenByHash(hash: string) {
    for (const t of this.tokens.values()) if (t.hash === hash) return copy(t);
    return undefined;
  }
  async getUserToken(github_id: number, id: string) {
    const t = this.tokens.get(id);
    return t && t.github_id === github_id ? copy(t) : undefined;
  }
  async listTokens(github_id: number) {
    return [...this.tokens.values()].filter((t) => t.github_id === github_id).map(copy);
  }
  private byHash(hash: string) {
    for (const t of this.tokens.values()) if (t.hash === hash) return t;
    return undefined;
  }
  async revokeToken(hash: string, at: string) {
    const t = this.byHash(hash);
    if (t && !t.revoked_at) t.revoked_at = at;
  }
  async touchToken(hash: string, at: string) {
    const t = this.byHash(hash);
    if (t) t.last_used_at = at;
  }

  async putDeviceLogin(rec: DeviceLoginRecord) {
    this.logins.set(rec.id, copy(rec));
  }
  async getDeviceLogin(id: string) {
    const l = this.logins.get(id);
    return l && copy(l);
  }
  async setDevicePolled(id: string, at: string, interval: number) {
    const l = this.logins.get(id);
    if (l) {
      l.last_polled_at = at;
      l.interval = interval;
    }
  }
  async setDeviceLink(id: string, link: DeviceLinkUpdate) {
    const l = this.logins.get(id);
    if (l) {
      Object.assign(l, copy(link));
      delete l.login_device_code;
    }
  }
  async deleteDeviceLogin(id: string) {
    this.logins.delete(id);
  }

  async addTrustedPublisher(tp: TrustedPublisher) {
    const list = this.trusted.get(tp.name) ?? [];
    list.push(copy(tp));
    this.trusted.set(tp.name, list);
  }
  async listTrustedPublishers(name: string) {
    return (this.trusted.get(name) ?? []).map(copy);
  }
  async removeTrustedPublisher(name: string, id: string) {
    this.trusted.set(name, (this.trusted.get(name) ?? []).filter((t) => t.id !== id));
  }

  private claimed = new Set<string>();
  async claimOnce(key: string, _expires_at: string) {
    if (this.claimed.has(key)) return false;
    this.claimed.add(key);
    return true;
  }

  private liveLink(login: string) {
    const l = this.links.get(login);
    return l && l.removed_at === undefined ? l : undefined;
  }
  private liveAccountLogin(github_id: number) {
    const a = this.accountLogins.get(github_id);
    return a && a.removed_at === undefined ? a.login : undefined;
  }
  async getLoginLink(login: string) {
    const l = this.liveLink(login);
    return l && { login: l.login, github_id: l.github_id, linked_at: l.linked_at };
  }
  async linkLogin(login: string, github_id: number, at: string): Promise<LinkOutcome> {
    const outcome = decideLink(this.liveLink(login)?.github_id, this.liveAccountLogin(github_id), github_id);
    if (outcome.outcome !== 'linked') return outcome;
    if (!this.users.has(github_id)) throw noUserRow(github_id);
    this.links.set(login, { login, github_id, linked_at: at });
    this.accountLogins.set(github_id, { login });
    return outcome;
  }
  async removeLoginLink(login: string, removed_by: string, at: string) {
    const l = this.liveLink(login);
    if (!l) return 'not_linked' as const;
    l.removed_at = at;
    l.removed_by = removed_by;
    this.accountLogins.set(l.github_id, { login, removed_at: at, removed_by });
    return 'removed' as const;
  }

  /** Test aid: every stored token row, to assert what is and is not persisted. */
  dumpTokens(): TokenRecord[] {
    return [...this.tokens.values()].map(copy);
  }
}
