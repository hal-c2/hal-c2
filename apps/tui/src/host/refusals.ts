import { refusalExplanation, type ExplainedRefusal } from "@hal-c2/client-runtime/operations";

import type { TuiClient } from "../connection.ts";

/**
 * `client`, telling `explained` of each call the MC refused with an explanation, before the
 * caller hears of the refusal. Every place that shows one has only its short message.
 */
export function explainingRefusals(
  client: TuiClient,
  explained: (refusal: ExplainedRefusal) => void,
): TuiClient {
  const refused = (error: unknown) => {
    const refusal = refusalExplanation(error);
    if (refusal !== null) explained(refusal);
  };
  const listening =
    (call: (...args: unknown[]) => unknown) =>
    (...args: unknown[]) => {
      const answer = call(...args);
      if (answer instanceof Promise) answer.catch(refused);
      return answer;
    };
  return Object.fromEntries(
    Object.entries(client).map(([name, member]) => [
      name,
      typeof member === "function" ? listening(member) : member,
    ]),
  ) as unknown as TuiClient;
}
