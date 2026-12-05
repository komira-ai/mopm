import { createHash } from 'node:crypto';
import type { AuthStore, LoginLink } from '../../auth/types';
import { canonicalJson } from '../../canonical-json';
import { STAGES, type Stage } from '../delete-global-names/tool';

/**
 * The operator command that removes a login link (docs/design/central-login-and-notifications.md, section 3.3), so that a
 * person who lost their login-service account can link their GitHub account from a new one, or a person can link another
 * GitHub account. A person cannot remove their own link; this runs with the operator's cloud role (service/docs/runbook.md,
 * "Removing a login link").
 *
 * - A dry run unless `--apply=<digest>` is given: it reads the person's live link and prints it (or `not_linked`) and the
 *   digest of what it read.
 * - `--apply=<digest>` reads again and refuses (status 2, nothing written) unless the digest is the dry run's, so it removes
 *   exactly the link the operator read, on the stage it was read on. Then it writes `removed_at` and `removed_by` on the
 *   person's `login_links` row and `login_removed_at` and `login_removed_by` on the account's `users` row, in one
 *   transaction. Nothing is deleted: both rows stay as the record of the old link, and both count as absent from then on.
 *
 * Nothing here reads the environment: every setting is a flag (the AWS credentials are the SDK's standard variables).
 */

export interface RemoveLinkArgs {
  stage: Stage;
  /** The person, `<iss>#<sub>`. */
  login: string;
  /** Who removes it, written as `removed_by`. */
  by: string;
  region?: string;
  /** The digest of the dry run to apply. Absent: a dry run. */
  apply?: string;
}

const USAGE = 'usage: remove-login-link --stage=<beta|gamma|prod> --login=<iss>#<sub> --by=<operator> [--region=<region>] [--apply=<digest>]';
const DIGEST = /^[0-9a-f]{64}$/;
/** `<iss>#<sub>`: an issuer and a subject, both non-empty. The issuer is a URL and never holds `#`. */
const LOGIN = /^[^#]+#.+$/;

/** The flags as RemoveLinkArgs. Throws an Error that says what is wrong. No positional arguments: every setting is a flag. */
export function parseRemoveLinkArgs(argv: readonly string[]): RemoveLinkArgs {
  const flags = new Map<string, string>();
  for (const a of argv) {
    const m = /^--([a-z-]+)=(.+)$/.exec(a);
    if (!m) throw new Error(`${USAGE}\nnot a flag with a value: ${a}`);
    if (flags.has(m[1]!)) throw new Error(`${USAGE}\n--${m[1]} is given twice`);
    flags.set(m[1]!, m[2]!);
  }
  const known = new Set(['stage', 'login', 'by', 'region', 'apply']);
  for (const k of flags.keys()) if (!known.has(k)) throw new Error(`${USAGE}\nunknown flag --${k}`);
  const stage = flags.get('stage') as Stage | undefined;
  if (!stage || !STAGES.includes(stage)) throw new Error(`${USAGE}\n--stage is beta, gamma or prod`);
  for (const k of ['login', 'by']) if (!flags.has(k)) throw new Error(`${USAGE}\n--${k} is required`);
  const login = flags.get('login')!;
  if (!LOGIN.test(login)) throw new Error(`${USAGE}\n--login is <iss>#<sub>, both non-empty`);
  const apply = flags.get('apply');
  if (apply !== undefined && !DIGEST.test(apply)) throw new Error(`${USAGE}\n--apply takes the 64 hex digits of a dry run's digest`);
  const region = flags.get('region');
  return { stage, login, by: flags.get('by')!, ...(region ? { region } : {}), ...(apply ? { apply } : {}) };
}

export interface RemoveLinkDeps {
  links: Pick<AuthStore, 'getLoginLink' | 'removeLoginLink'>;
  now?: () => Date;
  /** One JSON line each. */
  out: (line: Record<string, unknown>) => void;
}

/** The digest of what a run read: the stage, the person and their live link (none: `null`). */
export const digestOf = (stage: Stage, login: string, link: LoginLink | undefined): string =>
  createHash('sha256')
    .update(canonicalJson({ stage, login, link: link ?? null }))
    .digest('hex');

/** Run the command: 0 when it listed, removed, or had nothing to remove; 2 when it refused and wrote nothing. */
export async function runRemoveLink(args: RemoveLinkArgs, deps: RemoveLinkDeps): Promise<number> {
  const link = await deps.links.getLoginLink(args.login);
  deps.out(link ? { kind: 'link', ...link } : { kind: 'not_linked', login: args.login });
  const digest = digestOf(args.stage, args.login, link);
  deps.out({ kind: 'digest', digest });
  if (args.apply === undefined) return 0;
  if (args.apply !== digest) {
    deps.out({ kind: 'refused', reason: 'the listing changed since the dry run: run it again and read it' });
    return 2;
  }
  if (!link) {
    deps.out({ kind: 'nothing_to_do', login: args.login });
    return 0;
  }
  const at = (deps.now ?? (() => new Date()))().toISOString();
  if ((await deps.links.removeLoginLink(args.login, args.by, at)) === 'not_linked') {
    deps.out({ kind: 'refused', reason: 'the link was removed by another run after the listing' });
    return 2;
  }
  deps.out({ kind: 'removed', login: args.login, github_id: link.github_id, removed_at: at, removed_by: args.by });
  return 0;
}
