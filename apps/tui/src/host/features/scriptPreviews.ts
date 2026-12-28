import type { ThreadId } from "@hal-c2/contracts";
import { createComputed, createRoot } from "opentui-qml";

import type { TuiTerminalState } from "../terminalState.ts";
import { errorText, type Feature, type FeatureKit } from "./kit.ts";

/**
 * A script set to open its URL: once the terminal it runs in shows the address, it becomes a
 * preview. Only a script that started is waited for, and only in its own terminal, so the
 * same address left by an earlier run elsewhere opens nothing.
 */
export function createScriptPreviewsFeature(kit: FeatureKit): Feature {
  let waiting: Array<{
    readonly threadId: string;
    readonly terminalId: string;
    readonly url: string;
  }> = [];

  const look = () => {
    const terminal = kit.state.get("terminal") as TuiTerminalState | undefined;
    const threadId = kit.workspace()?.threadId;
    if (waiting.length === 0 || !terminal) return;
    const open = new Set(terminal.tabs.map((tab) => tab.id));
    // Its terminal closed: another one takes that id later.
    waiting = waiting.filter((entry) => entry.threadId !== threadId || open.has(entry.terminalId));
    const text = kit.terminalText() ?? "";
    const ready = waiting.filter(
      (entry) =>
        entry.threadId === threadId &&
        entry.terminalId === terminal.activeId &&
        text.includes(entry.url),
    );
    if (ready.length === 0) return;
    waiting = waiting.filter((entry) => !ready.includes(entry));
    for (const { url } of ready) {
      void kit.track(
        kit.client.openPreview(threadId as ThreadId, url).then(
          () => kit.status(`Preview opened: ${url}`, "success"),
          (error: unknown) => kit.status(`Preview failed: ${errorText(error)}`, "error"),
        ),
      );
    }
  };

  kit.onActionRun(({ threadId, terminalId, action, started }) => {
    const url = action.previewUrl;
    if (action.autoOpenPreview !== true || !url) return;
    void kit.track(
      started.then((ran) => {
        if (!ran) return;
        const same = (entry: (typeof waiting)[number]) =>
          entry.threadId === threadId && entry.terminalId === terminalId && entry.url === url;
        waiting = [...waiting.filter((entry) => !same(entry)), { threadId, terminalId, url }];
        // It may have printed the address before the MC said it had started.
        look();
      }),
    );
  });

  const dispose = createRoot((disposeRoot) => {
    createComputed(look);
    return disposeRoot;
  });
  return { dispatch: () => false, dispose };
}
