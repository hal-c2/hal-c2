import type { TuiThreadExtras } from "../../orchestrationV2Adapter.ts";
import type { Feature, FeatureKit } from "./kit.ts";

/**
 * What the open thread's extensions say of themselves (Pi's `setStatus`), published under
 * `extensionStatus`, a text each; empty with none. They are the agent session's, so they show
 * whether or not a turn runs. ExtensionStatus.qml shows as many as its pane has room for.
 */
export function createExtensionStatusFeature({ state, store }: FeatureKit): Feature {
  let last = "";
  const publish = () => {
    const detail = store.getState().detail as TuiThreadExtras | null;
    const statuses = detail?.extensionStatuses ?? [];
    const drawn = JSON.stringify(statuses);
    if (drawn === last) return;
    last = drawn;
    state.set("extensionStatus", statuses);
  };
  publish();
  return { sync: publish, dispatch: () => false };
}
