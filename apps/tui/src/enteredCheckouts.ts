import * as NodePath from "node:path";

import type { OrchestrationThreadActivity } from "@hal-c2/contracts";

import { toolCommand } from "./worklog.ts";

/** `cd <folder>` where a command starts: first, after `&&`, `;` or a new line, or in `bash -lc '…'`. */
const ENTER =
  /(?:^|&&|\|\||[;\n]|\s-l?c\s+['"])\s*cd\s+(?:--\s+)?(?:"([^"]+)"|'([^']+)'|([^\s;&|<>()'"]+))/g;

/** How many folders a citation is looked for in, so one click is a handful of reads at most. */
const MOST = 5;

/** The folders one command changed into, in order: each `cd` starts where the last one ended. */
function foldersEntered(command: string, cwd: string): string[] {
  const folders: string[] = [];
  let from: string | null = cwd;
  for (const match of command.matchAll(ENTER)) {
    const target = (match[1] ?? match[2] ?? match[3])!;
    // Only the agent's shell can name `~`, `$DIR` and `-`, or a relative folder after one.
    const unknown: boolean =
      /^[~-]|[$`]/.test(target) || (from === null && !NodePath.posix.isAbsolute(target));
    from = unknown ? null : NodePath.posix.resolve(from ?? "/", target);
    if (from !== null) folders.push(from);
  }
  return folders;
}

/**
 * Reads the agent's commands once, and answers for a time it wrote something at (ISO) which
 * folders it had changed into by then, the last one first: where to look for a relative file
 * the thread's own workspace (`cwd`) does not have.
 */
export function enteredCheckouts(
  activities: ReadonlyArray<Pick<OrchestrationThreadActivity, "payload" | "createdAt">>,
  cwd: string,
): (until: string) => string[] {
  const entered = activities.flatMap((activity) => {
    const command = toolCommand(activity.payload);
    if (command === null) return [];
    const at = Date.parse(activity.createdAt);
    return foldersEntered(command, cwd).map((folder) => ({ at, folder }));
  });
  return (until) => {
    const written = Date.parse(until);
    const folders = entered.flatMap(({ at, folder }) =>
      at > written || folder === cwd ? [] : [folder],
    );
    return [...new Set(folders.toReversed())].slice(0, MOST);
  };
}
