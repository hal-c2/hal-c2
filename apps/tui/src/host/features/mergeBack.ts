import type { RunId, ThreadId } from "@hal-c2/contracts";

import { isSideChat, type TuiThreadShell } from "../../orchestrationV2Adapter.ts";
import { MERGE_BACK_LABEL } from "../../threadMenu.logic.ts";
import { threadMachineId } from "../projectCheckouts.ts";
import { idFromKey, threadKey } from "../sidebarState.ts";
import { drawnLabel } from "../textDirection.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";

export const MERGE_BACK_ACTION = "thread.mergeBack";

/** The thread `thread` was forked from; null for one that is no fork. */
export const forkSource = (thread: Pick<TuiThreadShell, "lineage">): string | null =>
  thread.lineage?.relationshipToParent === "fork" && !isSideChat(thread)
    ? (thread.lineage.parentThreadId ?? null)
    : null;

/**
 * Handing what a fork did to the thread it came from (`thread.merge_back`), once the user has
 * confirmed which goes into which. The question is about the run that was the fork's latest
 * then: a fork that has gone on since is not merged.
 */
export function createMergeBackFeature(kit: FeatureKit): Feature {
  const threadOf = (id: string | null) =>
    kit.store.getState().shell?.threads.find((thread) => thread.id === id) ?? null;
  const machineOf = (thread: TuiThreadShell) =>
    threadMachineId(kit.store.getState().shell, thread) ??
    kit.store.getState().shell?.machines?.[0]?.id;
  const name = (thread: TuiThreadShell) => `“${drawnLabel(thread.title, 32)}”`;

  /** What a merge would take now, or why there is none to do. */
  const mergeOf = (fork: TuiThreadShell) => {
    const source = threadOf(forkSource(fork));
    if (!source) return "The thread it was forked from is not listed any more.";
    if (machineOf(source) !== machineOf(fork))
      return "Move this fork to the machine its source is on to merge it back.";
    if (fork.latestTurn?.state !== "completed" || fork.session?.activeTurnId)
      return "Complete a run in this fork before merging it back.";
    return { source, run: fork.latestTurn.turnId as string as RunId };
  };

  const send = (fork: TuiThreadShell, source: TuiThreadShell, run: RunId) => {
    const failed = kit.attempt(`${MERGE_BACK_ACTION}:${fork.id}`);
    kit.status(`Merging ${name(fork)} back into ${name(source)}…`, "info");
    void kit.track(
      kit.client.mergeThreadBack(fork.id as ThreadId, source.id as ThreadId, run).then(
        () => {
          const { selection } = kit.store.getState();
          if (selection?.kind === "thread" && selection.id === fork.id)
            kit.store.select({ kind: "thread", id: source.id });
          kit.status(`Merged back into ${name(source)}: its next message has it.`, "success");
        },
        (error: unknown) => failed(`Failed to merge back: ${drawnLabel(errorText(error), 200)}`),
      ),
    );
  };

  const ask = (payload: unknown) => {
    const key = payloadField(payload, "key");
    const { selection } = kit.store.getState();
    const fork = threadOf(typeof key === "string" ? idFromKey(key) : (selection?.id ?? null));
    if (!fork || forkSource(fork) === null) {
      kit.status("This thread is not a fork.", "info");
      return;
    }
    if (kit.offline()) {
      kit.status("Not merged back: the environment is offline.", "error");
      return;
    }
    const asked = mergeOf(fork);
    if (typeof asked === "string") {
      kit.status(asked, "warning");
      return;
    }
    kit.menu({
      title: `merge ${name(fork)} back into ${name(asked.source)}`,
      options: [
        {
          label: "Merge back",
          description: `The next message to ${name(asked.source)} has what the fork did.`,
          value: "merge",
        },
        { label: "Keep them apart", description: "Nothing is merged.", value: "keep" },
      ],
      onChoose: (choice) => {
        if (choice !== "merge") return;
        const now = threadOf(fork.id);
        const merge = now ? mergeOf(now) : "The fork is not listed any more.";
        if (typeof merge === "string") kit.status(`Nothing was merged. ${merge}`, "warning");
        else if (merge.run !== asked.run || merge.source.id !== asked.source.id)
          kit.status(`${name(fork)} went on to another turn; nothing was merged.`, "warning");
        else send(now!, merge.source, merge.run);
      },
    });
  };

  return {
    commands: () => {
      const { selection } = kit.store.getState();
      const thread = selection?.kind === "thread" ? threadOf(selection.id) : null;
      if (!thread || forkSource(thread) === null) return [];
      return [
        {
          id: "merge-back",
          title: MERGE_BACK_LABEL,
          keywords: "fork lineage parent source",
          action: MERGE_BACK_ACTION,
          payload: { key: threadKey(thread.id) },
        },
      ];
    },
    dispatch: (action, payload) => {
      if (action !== MERGE_BACK_ACTION) return false;
      ask(payload);
      return true;
    },
  };
}
