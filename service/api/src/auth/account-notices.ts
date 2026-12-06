/**
 * The account events the API tells the notifier about (docs/design/central-login-and-notifications.md, section 4.2): a member
 * added to or removed from an organization namespace, and an API token created. Each is one SQS message whose body is the
 * event as JSON. `member`, `actor` and `github_id` are GitHub account ids; `at` is the time written on the member row.
 */
export type AccountEvent =
  | { kind: 'namespace_member_added'; namespace: string; member: number; actor: number; at: string }
  | { kind: 'namespace_member_removed'; namespace: string; member: number; actor: number; at: string }
  | { kind: 'api_token_created'; token_id: string; github_id: number };

/** What the services send to. `send` never rejects: a failed send is logged and the caller carries on. */
export interface AccountNotices {
  send(e: AccountEvent): Promise<void>;
}

/** Where a message body goes: the queue the stage's notifier reads. */
export interface NoticeQueue {
  send(body: string): Promise<void>;
}

/**
 * The notices of a stage. It sends nothing, and logs nothing, until `hookIn` gives it a queue (the cold start does that only
 * for a stage that is hooked in to the central services and has the queue's URL).
 */
export class StageNotices implements AccountNotices {
  private queue: NoticeQueue | undefined;

  hookIn(queue: NoticeQueue): void {
    this.queue = queue;
  }

  async send(e: AccountEvent): Promise<void> {
    const queue = this.queue;
    if (queue === undefined) return;
    try {
      await queue.send(JSON.stringify(e));
    } catch (err) {
      const subject = e.kind === 'api_token_created' ? { token_id: e.token_id } : { namespace: e.namespace };
      console.error(JSON.stringify({ level: 'error', msg: 'account notice not sent', event: e.kind, ...subject, error: String(err) }));
    }
  }
}
