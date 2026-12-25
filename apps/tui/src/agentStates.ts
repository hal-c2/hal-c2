// The words for an agent's or a thread's state, as the desktop and phone have them
// (packages/qml/HalC2/Bricks/AgentState.qml). agentStates.test.ts reads that file and
// fails when the two differ. Colours are the TUI's own.

/** `motion`: "spin" is doing something now, "pulse" waits on what comes by itself. */
export const AGENT_STATES = {
  preparing: { word: "Setting up", motion: "pulse" },
  queued: { word: "Queued", motion: "pulse" },
  starting: { word: "Starting", motion: "pulse" },
  working: { word: "Working", motion: "spin" },
  waiting: { word: "Waiting", motion: "none" },
  approval: { word: "Needs approval", motion: "none" },
  input: { word: "Needs answer", motion: "none" },
  plan: { word: "Plan ready", motion: "none" },
  limited: { word: "Limited", motion: "none" },
  paused: { word: "Paused", motion: "none" },
  blocked: { word: "Blocked", motion: "none" },
  idle: { word: "Idle", motion: "none" },
  done: { word: "Done", motion: "none" },
  failed: { word: "Failed", motion: "none" },
  stopped: { word: "Stopped", motion: "none" },
  offline: { word: "Offline", motion: "none" },
  moving: { word: "Moving", motion: "pulse" },
  woke: { word: "Woke", motion: "none" },
} as const;

export type AgentStateKey = keyof typeof AGENT_STATES;

/** A run that has not started working yet, and what it is doing until then. */
export type StartingState = "preparing" | "queued" | "starting";

export const startingState = (status: string | null | undefined): StartingState | null =>
  status === "preparing" || status === "queued" || status === "starting" ? status : null;

/** Which state a subagent is in. One waiting that says not what for is taken to want an approval. */
export function subagentStateKey(status: string, waitingOn?: string | null): AgentStateKey {
  switch (status) {
    case "pending":
      return "queued";
    case "waiting":
      return waitingOn === "question" ? "input" : "approval";
    case "idle":
      return "idle";
    case "completed":
      return "done";
    case "failed":
      return "failed";
    case "cancelled":
    case "interrupted":
      return "stopped";
    default:
      return "working";
  }
}

/** A subagent's row: it can be resumed when idle, and its end is "Completed" on every surface. */
export function subagentStateWord(key: AgentStateKey): string {
  if (key === "idle") return `${AGENT_STATES.idle.word} · resumable`;
  if (key === "done") return "Completed";
  return AGENT_STATES[key].word;
}
