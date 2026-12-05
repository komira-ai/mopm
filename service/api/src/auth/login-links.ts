import type { LinkOutcome } from './types';

/**
 * The table of docs/design/central-login-and-notifications.md, section 3.3, for one link of `github_id` by a person, from
 * what is live (a removed link or `login` is passed as absent):
 * - `personAccount`: the account of the person's live `login_links` row;
 * - `accountLogin`: the live `login` of the account's `users` row.
 * The person's own link answers first, because it is what a sign-in looks up. An account that holds a live login is
 * linked elsewhere unless the person's row says it is theirs.
 */
export function decideLink(personAccount: number | undefined, accountLogin: string | undefined, github_id: number): LinkOutcome {
  if (personAccount !== undefined) return personAccount === github_id ? { outcome: 'same' } : { outcome: 'person_linked', github_id: personAccount };
  if (accountLogin !== undefined) return { outcome: 'github_linked_elsewhere' };
  return { outcome: 'linked' };
}

/** A link of an account that has no `users` row: the caller upserts the user before it links. */
export const noUserRow = (github_id: number) => new Error(`account ${github_id} has no users row: upsert the user before linking it`);
