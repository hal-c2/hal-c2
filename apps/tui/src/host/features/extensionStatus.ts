import type { TuiThreadExtras } from "../../orchestrationV2Adapter.ts";
import type { Feature, FeatureKit } from "./kit.ts";

/** Most rows the statuses take above the prompt; the last one counts the rest. */
const STATUS_ROWS = 4;

/**
 * What the open thread's extensions say of themselves (Pi's `setStatus`), published under
 * `extensionStatus` as the rows above the prompt; empty with none. They are the agent session's,
 * so they show whether or not a turn runs.
 */
export function createExtensionStatusFeature({ state, store }: FeatureKit): Feature {
  let last = "";
  const publish = () => {
    const detail = store.getState().detail as TuiThreadExtras | null;
    const statuses = detail?.extensionStatuses ?? [];
    const rows =
      statuses.length <= STATUS_ROWS
        ? statuses
        : [
            ...statuses.slice(0, STATUS_ROWS - 1),
            `+${statuses.length - STATUS_ROWS + 1} more statuses`,
          ];
    const drawn = JSON.stringify(rows);
    if (drawn === last) return;
    last = drawn;
    state.set("extensionStatus", rows);
  };
  publish();
  return { sync: publish, dispatch: () => false };
}
