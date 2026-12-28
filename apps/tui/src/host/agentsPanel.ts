import { isOrchestrationV2WorkActive } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import type { OrchestrationThread } from "../connection.ts";
import { effortName } from "../controls.ts";
import type { TuiSubagent, TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import type { Store, StoreState } from "../store.ts";
import {
  agentTitle,
  buildTuiAgentsState,
  listedAgents,
  type AgentBlock,
  type TuiAgentsState,
  type AgentEfforts,
} from "./agentsState.ts";
import type { PickRequest } from "./composerState.ts";

/** The `layout.rightPanel.kind` of the agents panel. */
export const AGENTS_PANEL = "agents";

const field = (payload: unknown, name: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[name]
    : undefined;

const payloadIndex = (payload: unknown): number | undefined => {
  const index = field(payload, "index");
  return typeof index === "number" && Number.isInteger(index) ? index : undefined;
};

/**
 * The agents panel (`Shell.state.agents`, `agents.*`): the open thread's
 * workers, what each is doing and for how long. Enter follows a worker's own
 * thread; `c` interrupts its run after asking. The host owns the panel slot and
 * forwards store changes (`publish`), open/close (`panelChanged`) and actions.
 */
export function createAgentsPanel(deps: {
  readonly store: Store;
  readonly state: PropertyMap;
  /** Whether the agents panel is open and has the keys. */
  readonly panel: () => { readonly open: boolean; readonly focused: boolean };
  /** The panel's size in cells, border included. */
  readonly size: () => { readonly width: number; readonly height: number };
  readonly nowMs: () => number;
  /** Ask the user to choose (the picker). */
  readonly menu: (spec: PickRequest) => void;
  /**
   * Open a thread in the conversation pane: the keys go to it (a worker's
   * timeline to follow) unless `keepFocus` leaves them on the panel.
   */
  readonly openThread: (threadId: string, options?: { readonly keepFocus?: boolean }) => void;
  /** Interrupt one run of a thread and what it delegated (`run.interrupt`, `stopDelegated`). */
  readonly interrupt: (threadId: string, runId: string) => Promise<unknown>;
  /** Stop a worker's thread that has no run: its parent's task still lists it as working. */
  readonly stopWithoutRun: (threadId: string) => Promise<void>;
  /** Stop one subagent of a provider's run, and nothing else (`subagent.stop`). */
  readonly stopSubagent: (threadId: string, runId: string, subagentId: string) => Promise<void>;
  /** Whether this client may change the thread; a client that may not is offered no stop. */
  readonly mayOperate: () => Promise<boolean>;
  /** The run of a thread an interrupt would stop now, or null when it has none. */
  readonly interruptibleRun: (threadId: string) => Promise<string | null>;
  /** Count a request in `Host.idle()` until it settles. */
  readonly track: (request: Promise<unknown>) => void;
}) {
  const { store, state } = deps;
  let selectedId: string | null = null;
  // Counts the stop questions asked: one whose run arrives after the user left the
  // panel, or its thread, is not asked any more.
  let asking = 0;
  let mayOperate = true;

  const blocks = (shell: StoreState["shell"]): ReadonlyMap<string, AgentBlock> =>
    new Map(
      (shell?.threads ?? []).flatMap((thread) =>
        thread.hasPendingApprovals || thread.hasPendingUserInput
          ? [
              [
                thread.id as string,
                { approval: thread.hasPendingApprovals, question: thread.hasPendingUserInput },
              ] as const,
            ]
          : [],
      ),
    );

  /** Read live from the thread list: a task's worktree branch is renamed once the task is known. */
  const branches = (shell: StoreState["shell"]): ReadonlyMap<string, string> => {
    const threads = shell?.threads ?? [];
    const parent = store.getState().detail?.id;
    const own = threads.find((thread) => thread.id === parent)?.branch ?? null;
    return new Map(
      threads.flatMap((thread) =>
        thread.branch && thread.branch !== own
          ? [[thread.id as string, thread.branch] as const]
          : [],
      ),
    );
  };

  /** The effort of each worker's own thread, with the model it was chosen for. */
  const efforts = (shell: StoreState["shell"]): AgentEfforts =>
    new Map(
      (shell?.threads ?? []).flatMap((thread) => {
        const effort = effortName(thread.modelSelection);
        return effort === null
          ? []
          : [[thread.id as string, { model: thread.modelSelection.model, effort }] as const];
      }),
    );

  /** On a worker's own thread: the thread that started it, the way back. */
  const parentId = (): string | null => {
    const { detail, shell } = store.getState();
    const lineage = detail
      ? shell?.threads.find((thread) => thread.id === detail.id)?.lineage
      : undefined;
    return lineage?.relationshipToParent === "subagent" ? (lineage.parentThreadId ?? null) : null;
  };

  const agentsState = (): TuiAgentsState & { readonly parent: string | null } => {
    const { detail, shell } = store.getState();
    const agents = (detail as (OrchestrationThread & TuiThreadExtras) | null)?.subagents ?? [];
    const parent = parentId();
    const size = deps.size();
    const built = buildTuiAgentsState({
      agents,
      blocks: blocks(shell),
      branches: branches(shell),
      efforts: efforts(shell),
      selectedId,
      nowMs: deps.nowMs(),
      width: size.width,
      // The "↳ parent" line takes a row from the workers.
      height: size.height - (parent ? 1 : 0),
    });
    return {
      ...built,
      stoppable: built.stoppable && mayOperate,
      parent: parent
        ? (shell?.threads.find((thread) => thread.id === parent)?.title ?? "its parent thread")
        : null,
    };
  };

  let shown = agentsState();
  const publishAgents = () => {
    shown = agentsState();
    selectedId = shown.ids[shown.selectedIndex] ?? null;
    state.set("agents", shown);
  };

  const worker = (id: unknown): TuiSubagent | null => {
    const detail = store.getState().detail as (OrchestrationThread & TuiThreadExtras) | null;
    return listedAgents(detail?.subagents ?? []).find((agent) => agent.id === id) ?? null;
  };

  /** The worker a key or a click acts on: the one at `index`, else the selected one. */
  const target = (payload: unknown): TuiSubagent | null => {
    const index = payloadIndex(payload);
    if (index !== undefined && shown.ids[index]) {
      selectedId = shown.ids[index]!;
      publishAgents();
    }
    return worker(shown.ids[shown.selectedIndex]);
  };

  const open = (payload: unknown) => {
    const agent = target(payload);
    if (!agent) return;
    if (!agent.childThreadId) {
      store.setStatus("This subagent runs inside its provider's turn; it has no thread to open.");
      return;
    }
    deps.openThread(agent.childThreadId);
  };

  /** Reads whether this client may stop anything. Not known: the MC decides what a stop may do. */
  const learnMayOperate = () =>
    deps.mayOperate().then(
      (allowed) => {
        mayOperate = allowed;
        publishAgents();
      },
      () => {},
    );

  /** Asks, then stops one worker: the one named by `id` (the timeline's line), else as `target`. */
  const stop = (payload: unknown) => {
    const named = field(payload, "id");
    const agent = named === undefined ? target(payload) : worker(named);
    if (!agent) return;
    const title = agentTitle(agent);
    if (!isOrchestrationV2WorkActive(agent.status)) {
      store.setStatus(`${title} already ended.`);
      return;
    }
    if (!mayOperate) {
      store.setStatus("This client may only read the thread.");
      return;
    }
    const { stop: how } = agent;
    if (how === null) {
      store.setStatus(
        agent.member
          ? "A workflow's member cannot be stopped alone; stop the workflow instead."
          : "This subagent runs inside its provider's turn; stop the turn instead.",
      );
      return;
    }
    const returnMode = deps.panel().focused ? AGENTS_PANEL : "compose";
    const ask = ++asking;
    const threadId = store.getState().detail?.id;
    // Still on the panel (and the thread) the question was asked from; the timeline's line
    // asks with the panel closed.
    const current = () =>
      ask === asking &&
      store.getState().detail?.id === threadId &&
      (returnMode === AGENTS_PANEL
        ? deps.panel().focused
        : named !== undefined || deps.panel().open);
    // A lookup that failed is reported only to the question still asked.
    const failed = () => {
      if (current()) store.setStatus(`Could not stop ${title}.`, "error");
    };
    const asked = () => store.setStatus(`Asked ${title} to stop.`);
    const question = (effect: string, onStop: () => Promise<void>) =>
      deps.menu({
        title: `Stop ${title}?`,
        returnMode,
        options: [
          { label: "Stop the worker", description: effect, value: "stop" },
          { label: "Keep it running", description: "Nothing is stopped.", value: "keep" },
        ],
        index: 1,
        onChoose: (choice) => {
          if (choice === "stop") deps.track(onStop());
        },
      });
    if (how.kind === "task") {
      question(
        agent.workflow
          ? "The workflow ends with all its members; the run it works for goes on."
          : "It ends alone; the run it works for and its other subagents go on.",
        // Its row keeps what the MC says of it: a stop the provider does not confirm is
        // refused, and the subagent goes on.
        async () => {
          // Only the work asked about is stopped: a subagent that ended meanwhile, or was
          // resumed, which keeps its run and its id, is left alone.
          const now = store.getState().detail?.id === threadId ? worker(agent.id) : agent;
          if (!now || !isOrchestrationV2WorkActive(now.status)) {
            store.setStatus(`${title} already ended; nothing was stopped.`);
            return;
          }
          if ((now.resumedAt ?? null) !== (agent.resumedAt ?? null)) {
            store.setStatus(
              `${title} was resumed; ${named === undefined ? "press c again to stop it" : "nothing was stopped"}.`,
            );
            return;
          }
          await deps
            .stopSubagent(threadId as string, how.runId, agent.id)
            .then(asked, (error: unknown) => {
              const reason = error instanceof Error ? error.message : String(error);
              store.setStatus(`Could not stop ${title}: ${reason}`, "error");
            });
        },
      );
      return;
    }
    // The run is read when the user is asked, and only that run is interrupted:
    // a run started while the question is open is not stopped by its answer.
    deps.track(
      deps.interruptibleRun(how.threadId).then((runId) => {
        if (!current()) return;
        question(
          runId === null
            ? "Its task is ended, with what it delegated; the thread that started it is told."
            : "Its run is interrupted, with what it delegated; the thread that started it is told.",
          () =>
            deps.interruptibleRun(how.threadId).then((now) => {
              if (now !== runId) {
                store.setStatus(
                  now === null
                    ? `${title}'s run already ended; nothing was stopped.`
                    : `${title} started another run; ${named === undefined ? "press c again to stop it" : "nothing was stopped"}.`,
                );
                return;
              }
              // No run at all: the MC still lists its task as working (a subagent that was
              // never given a run, or a client that missed the task's end), and ends it.
              return (
                runId === null
                  ? deps.stopWithoutRun(how.threadId)
                  : deps.interrupt(how.threadId, runId)
              ).then(asked, failed);
            }, failed),
        );
      }, failed),
    );
  };

  const dispatch = (action: string, payload?: unknown): boolean => {
    switch (action) {
      case "agents.next":
      case "agents.previous": {
        const count = shown.ids.length;
        if (count === 0) return true;
        const step = action === "agents.next" ? 1 : count - 1;
        selectedId = shown.ids[(shown.selectedIndex + step) % count]!;
        publishAgents();
        return true;
      }
      case "agents.select":
        target(payload);
        return true;
      case "agents.open":
        open(payload);
        return true;
      case "agents.stop":
        // The timeline's line asks with the panel closed, which is what reads it otherwise.
        if (field(payload, "id") === undefined) stop(payload);
        else deps.track(learnMayOperate().then(() => stop(payload)));
        return true;
      case "agents.parent": {
        const parent = parentId();
        if (parent) deps.openThread(parent, { keepFocus: true });
        return true;
      }
      // The panel's clock (AgentsPanel's Timer): elapsed times move while something works.
      case "agents.tick":
        if (deps.panel().open) publishAgents();
        return true;
      default:
        return false;
    }
  };

  const publish = (prev: StoreState | null, next: StoreState) => {
    if (!prev || prev.detail !== next.detail || prev.shell !== next.shell) {
      // Another thread's workers: start at the top, and ask nothing of the last one's.
      if (prev?.detail?.id !== next.detail?.id) {
        selectedId = null;
        asking += 1;
      }
      publishAgents();
    }
  };

  let publishedSize = "";
  return {
    dispatch,
    publish,
    /** The panel was resized: its rows clip and window to the new size. */
    resize: () => {
      const size = JSON.stringify(deps.size());
      if (size === publishedSize) return;
      publishedSize = size;
      publishAgents();
    },
    /** The panel opened (highlight the first worker that needs the user) or closed. */
    panelChanged: (open: boolean) => {
      if (open) {
        selectedId = null;
        deps.track(learnMayOperate());
      } else asking += 1;
      publishAgents();
    },
  };
}
