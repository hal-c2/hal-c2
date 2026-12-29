import { type RunId, ThreadId } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import type { TuiClient } from "../connection.ts";
import { heavyUseAmounts, heavyUseWords } from "../heavyUse.ts";
import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import type { Store } from "../store.ts";
import type { PickRequest } from "./composerState.ts";
import type { PaletteCommand } from "./paletteState.ts";
import { idFromKey } from "./sidebarState.ts";
import { drawnLabel } from "./textDirection.ts";

// A thread whose agent uses a lot (`heavyUse`): the line under the open thread's title that
// says how much, and the stop offered with it, from there, the palette and the thread's menu.
// The MC ends what the agent started; nothing here signals a process.

export const HEAVY_STOP_ACTION = "thread.heavy.stop";

/** Published under `heavyUse`; null while the open thread uses nothing a lot. */
export interface TuiHeavyUseState {
  /** "Using a lot of memory: 12.4 GB of 16.0 GB" */
  readonly text: string;
  /** "Force stop ^X h"; empty for a client that may only read. */
  readonly stop: string;
}

/** A running turn is force stopped; between turns the session, with its dev servers, ends. */
export const heavyStopLabel = (thread: TuiThreadShell): string =>
  thread.session?.activeTurnId ? "Force stop" : "Stop session";

interface HeavyRunsDeps {
  readonly client: Pick<TuiClient, "forceStop" | "stopSession">;
  readonly store: Store;
  readonly state: PropertyMap;
  readonly menu: (request: PickRequest) => void;
  readonly offline: () => boolean;
  /** Whether this client may stop anything; an unknown answer counts as yes. */
  readonly mayOperate: () => Promise<boolean>;
  /** Keeps a request until it settles, so closing the client can wait for it. */
  readonly track: (request: Promise<void>) => void;
  /** The key that runs an action, as the user has it bound. */
  readonly keyName: (action: string) => string | null;
}

/** `dispatch` returns false for actions it does not own. */
export function createHeavyRuns(deps: HeavyRunsDeps) {
  const { client, store, state } = deps;
  let mayOperate = true;
  let learned = false;
  let shown = "";

  const threadOf = (id: string | null | undefined): TuiThreadShell | null =>
    store.getState().shell?.threads.find((thread) => thread.id === id) ?? null;
  const openThread = (): TuiThreadShell | null => {
    const { selection } = store.getState();
    return selection?.kind === "thread" ? threadOf(selection.id) : null;
  };

  /** Who may stop things: asked once, when there is first something to stop. */
  const learn = () => {
    if (learned) return;
    learned = true;
    void deps.mayOperate().then(
      (allowed) => {
        mayOperate = allowed;
        publish();
      },
      () => {
        learned = false;
      },
    );
  };

  const publish = () => {
    const thread = openThread();
    const words = heavyUseWords(thread?.heavyUse);
    const key = deps.keyName(HEAVY_STOP_ACTION);
    const next: TuiHeavyUseState | null =
      thread?.heavyUse && words !== null
        ? {
            text: `Using ${words}: ${heavyUseAmounts(thread.heavyUse)}`,
            stop: mayOperate ? `${heavyStopLabel(thread)}${key ? ` ${key}` : ""}` : "",
          }
        : null;
    if (next) learn();
    // The shell changes many times a minute, the measured use seldom.
    const drawn = JSON.stringify(next);
    if (drawn === shown) return;
    shown = drawn;
    state.set("heavyUse", next);
  };

  /** What the question is about: a run started since it was asked is another one. */
  const runOf = (thread: TuiThreadShell) =>
    `${thread.session?.activeTurnId ?? ""}/${thread.latestTurn?.turnId ?? ""}`;

  const stop = (payload: unknown) => {
    const key = (payload as { readonly key?: unknown } | undefined)?.key;
    const thread = typeof key === "string" ? threadOf(idFromKey(key)) : openThread();
    if (!thread) return;
    const words = heavyUseWords(thread.heavyUse);
    if (words === null) {
      store.setStatus("This thread does not use a lot now.");
      return;
    }
    if (!mayOperate) {
      store.setStatus("This client may only read the thread.");
      return;
    }
    if (deps.offline()) {
      store.setStatus("Not stopped: the environment is offline.", "error");
      return;
    }
    const label = heavyStopLabel(thread);
    const title = drawnLabel(thread.title, 40);
    const asked = runOf(thread);
    deps.menu({
      title: `${label}: ${title} uses ${words}`,
      options: [
        {
          label,
          description: "Ends its agent and all it started, a dev server too.",
          detail: "The next message goes on with the conversation in a fresh session.",
          value: "stop",
        },
        { label: "Keep it running", description: "Nothing is stopped.", value: "keep" },
      ],
      index: 1,
      onChoose: (choice) => {
        if (choice !== "stop") return;
        // Only the run asked about is stopped, and only while it still uses a lot.
        const now = threadOf(thread.id);
        if (!now?.heavyUse) {
          store.setStatus(`${title} no longer uses a lot; nothing was stopped.`);
          return;
        }
        if (runOf(now) !== asked) {
          store.setStatus(`${title} went on to another turn; nothing was stopped.`);
          return;
        }
        const threadId = ThreadId.make(thread.id);
        const run = now.session?.activeTurnId;
        deps.track(
          (run
            ? client.forceStop(threadId, run as string as RunId)
            : client.stopSession(threadId)
          ).then(
            () => store.setStatus(`Stopped ${title}.`, "success"),
            (error: unknown) => {
              const reason = error instanceof Error ? error.message : String(error);
              store.setStatus(`Could not stop ${title}: ${reason}`, "error");
            },
          ),
        );
      },
    });
  };

  return {
    publish,
    /** The stop a thread's menu offers, by its label; null when there is none to offer. */
    offered: (thread: TuiThreadShell): string | null =>
      mayOperate && heavyUseWords(thread.heavyUse) !== null ? heavyStopLabel(thread) : null,
    commands: (): ReadonlyArray<PaletteCommand> => {
      const thread = openThread();
      const words = heavyUseWords(thread?.heavyUse);
      if (!thread || words === null || !mayOperate) return [];
      return [
        {
          id: "heavy-stop",
          title: `${heavyStopLabel(thread)}: it uses ${words}`,
          keyOf: HEAVY_STOP_ACTION,
          keywords: "stop kill end heavy memory cpu processes",
          action: HEAVY_STOP_ACTION,
        },
      ];
    },
    dispatch: (action: string, payload?: unknown): boolean => {
      if (action !== HEAVY_STOP_ACTION) return false;
      stop(payload);
      return true;
    },
  };
}
