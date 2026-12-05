import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient } from '@aws-sdk/lib-dynamodb';
import { authTablesFor, DynamoAuthStore } from '../../auth/dynamo-auth-store';
import { parseRemoveLinkArgs, runRemoveLink, type RemoveLinkArgs, type RemoveLinkDeps } from './tool';

/**
 * The entry point of the command that removes a login link (see tool.ts), bundled to dist/ops/remove-login-link/bin.js. It
 * builds the stage's auth store from the flags and the AWS credentials of the environment, and nothing else: the behaviour is
 * in tool.ts, which is what the tests run.
 */

/** The adapter for a stage. */
export function realDeps(args: RemoveLinkArgs): RemoveLinkDeps {
  const doc = DynamoDBDocumentClient.from(new DynamoDBClient(args.region ? { region: args.region } : {}), {
    marshallOptions: { removeUndefinedValues: true },
  });
  return {
    links: new DynamoAuthStore(doc, authTablesFor(args.stage)),
    out: (line) => console.log(JSON.stringify(line)),
  };
}

/** Parse, run, and turn a failure into a message and status 1. `build` makes the adapter (the tests give fakes). */
export async function main(argv: readonly string[], build: (args: RemoveLinkArgs) => RemoveLinkDeps = realDeps): Promise<number> {
  try {
    const args = parseRemoveLinkArgs(argv);
    return await runRemoveLink(args, build(args));
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    return 1;
  }
}
