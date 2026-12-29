/** A refusal whose MC also said in full what went wrong (`OrchestrationV2DispatchCommandError`). */
export interface ExplainedRefusal {
  readonly message: string;
  readonly explanation: string;
}

/**
 * What the MC says in full of a call it refused, found through the error's causes and the MC's
 * rpc.error detail; null where it says no more than the message.
 */
export function refusalExplanation(error: unknown): ExplainedRefusal | null {
  const seen = new Set<unknown>();
  const queue: unknown[] = [error];
  while (queue.length > 0) {
    const next = queue.shift();
    if (typeof next !== "object" || next === null || seen.has(next)) continue;
    seen.add(next);
    const { message, explanation, cause, detail } = next as Record<string, unknown>;
    if (typeof explanation === "string" && explanation !== "" && typeof message === "string") {
      return { message, explanation };
    }
    queue.push(cause, detail);
  }
  return null;
}
