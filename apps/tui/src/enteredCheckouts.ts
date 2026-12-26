import * as NodePath from "node:path";

import type { OrchestrationThreadActivity } from "@hal-c2/contracts";

import { toolCommand } from "./worklog.ts";

/** `cd <folder>` where a command starts: first, after `&&`, `;` or a new line, or in `bash -lc '…'`. */
const ENTER =
  /(?:^|&&|\|\||[;\n]|\s-l?c\s+['"])\s*cd\s+(?:--\s+)?(?:"([^"]+)"|'([^']+)'|([^\s;&|<>()'"]+))/g;

/** How many folders a citation is looked for in, so one click is a handful of reads at most. */
const MOST = 5;

/**
 * The folders the agent changed into by the time it wrote something (`until`, an ISO time),
 * the last one first: where to look for a relative file the thread's own workspace (`cwd`)
 * does not have. Folders only the agent's shell can name (`~`, `$DIR`, `-`) are left out.
 */
export function enteredCheckouts(
  activities: ReadonlyArray<Pick<OrchestrationThreadActivity, "payload" | "createdAt">>,
  cwd: string,
  until: string,
): string[] {
  const folders: string[] = [];
  const written = Date.parse(until);
  for (const activity of activities.toReversed()) {
    if (Date.parse(activity.createdAt) > written) continue;
    const command = toolCommand(activity.payload);
    if (command === null) continue;
    for (const match of [...command.matchAll(ENTER)].toReversed()) {
      const target = (match[1] ?? match[2] ?? match[3])!;
      if (/^[~-]|[$`]/.test(target)) continue;
      const folder = NodePath.posix.resolve(cwd, target);
      if (folder !== cwd && !folders.includes(folder)) folders.push(folder);
      if (folders.length === MOST) return folders;
    }
  }
  return folders;
}
