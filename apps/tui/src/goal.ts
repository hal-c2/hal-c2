import type { OrchestrationThread, OrchestrationV2ProviderThread } from "@hal-c2/contracts";

import { formatTokens } from "./contextWindow.ts";
import type { TuiThreadExtras } from "./orchestrationV2Adapter.ts";
import { isWorking } from "./timeline.ts";

/** What can be asked of a thread's goal now. */
export interface GoalControls {
  readonly clear: boolean;
  readonly resume: boolean;
}

/** Whether the provider can go on with the goal it stopped short of. Claude has no way to. */
export const goalStopped = ({ driver, goal }: OrchestrationV2ProviderThread): boolean =>
  driver !== "claudeAgent" && !!goal && goal.status !== "active" && goal.status !== "complete";

/** A goal can go at any time. Resuming one would stop the running turn, so it waits for its end. */
export function goalControls(detail: OrchestrationThread | null): GoalControls {
  const goal = (detail as (OrchestrationThread & TuiThreadExtras) | null)?.goal;
  return {
    clear: goal !== undefined,
    resume: detail !== null && goal?.resumable === true && !isWorking(detail),
  };
}

/** What the goal took so far: its tokens, of its budget when it has one, and Claude's checks. */
export function goalUsage(goal: NonNullable<TuiThreadExtras["goal"]>): string {
  const { tokensUsed, tokenBudget, checks } = goal;
  const budget = tokenBudget === undefined ? "" : ` / ${formatTokens(tokenBudget)}`;
  return [
    ...(tokensUsed === undefined ? [] : [`${formatTokens(tokensUsed)}${budget} tokens`]),
    ...(checks === undefined ? [] : [`${checks} check${checks === 1 ? "" : "s"}`]),
  ].join(" · ");
}
