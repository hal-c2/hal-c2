// The agents panel's rows (`Shell.state.agents`): a thread's workers, what each
// is doing and for how long, drawn to the panel's width and windowed to its
// height. Pure; the desktop's AgentsModel is the reference for the words.
import { PROVIDER_DISPLAY_NAMES, type ProviderDriverKind } from "@hal-c2/contracts";

import {
  AGENT_STATES,
  type AgentStateKey,
  subagentStateKey,
  subagentStateWord,
} from "../agentStates.ts";
import { formatTokens } from "../contextWindow.ts";
import { clip, padClip } from "../format.ts";
import type { TuiSubagent } from "../orchestrationV2Adapter.ts";
import { phaseCounts, workedMs, workflowMembers } from "../subagents.ts";

/** What a worker is doing, as the panel colours it. */
export type AgentState =
  | "blocked"
  | "working"
  | "queued"
  | "idle"
  | "completed"
  | "failed"
  | "stopped";

/** A worker's thread waits on the user: an approval, or an answer to a question. */
export interface AgentBlock {
  readonly approval: boolean;
  readonly question: boolean;
}

export interface TuiAgentRow {
  readonly id: string;
  readonly state: AgentState;
  readonly glyph: string;
  /** The title, clipped and padded so `elapsed` sits at the right edge. */
  readonly title: string;
  readonly elapsed: string;
  readonly stateLabel: string;
  /**
   * " · provider · model" after the state, clipped to what is left; in a
   * two-line row, " · " and the latest activity instead.
   */
  readonly meta: string;
  /** Its latest word: progress while it works, its answer once it ended; a member's model. */
  readonly activity: string;
  /** Its own branch, when it works on another than the thread that started it. */
  readonly branch: string | null;
  /** A worker with its own thread can be opened. */
  readonly childThreadId: string | null;
  readonly selected: boolean;
  /** The row's place in `all`, for mouse selection. */
  readonly index: number;
  /** The lines it is drawn on: three, fewer in a panel too short for one whole worker. */
  readonly lines: number;
}

export interface TuiAgentsState {
  /** "1 needs approval · 2 working · 3 done" ("!1 ●2 ✓3" when narrow), or "" with no workers. */
  readonly summary: string;
  readonly rows: ReadonlyArray<TuiAgentRow>;
  /** Every worker's id in the panel's order, the window's and the rest. */
  readonly ids: ReadonlyArray<string>;
  /** Rows above and below the window, for "↑ 2 more" / "↓ 1 more". */
  readonly above: number;
  readonly below: number;
  readonly selectedIndex: number;
  /** Something still works: the elapsed times move (`agents.tick` once a second). */
  readonly live: boolean;
  readonly blocked: number;
  /** The selected worker is at work and can be stopped by itself (`agents.stop`). */
  readonly stoppable: boolean;
  /**
   * The panel is too short for its title, hint and one whole worker: it shows
   * only the selected worker, on the lines it has, without the title and hint.
   */
  readonly compact: boolean;
}

/** Lines one worker takes: title and time, state and model, latest activity. */
export const AGENT_ROW_LINES = 3;

const LIVE = new Set<TuiSubagent["status"]>(["pending", "running", "waiting"]);
const PLACEHOLDER = /^Child task ended with status\b/i;

const GLYPHS: Record<AgentState, string> = {
  blocked: "!",
  working: "●",
  queued: "◌",
  idle: "○",
  completed: "✓",
  failed: "✗",
  stopped: "■",
};

/** How long, as the desktop's agents tab says it: "12s", "3m 04s", "1h 02m". */
export function formatElapsed(ms: number): string {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ${String(seconds % 60).padStart(2, "0")}s`;
  return `${Math.floor(minutes / 60)}h ${String(minutes % 60).padStart(2, "0")}m`;
}

/**
 * A model slug as people say it (the desktop's formatModelSlugName):
 * "claude-opus-4-7" → "Claude Opus 4.7", "gpt-5.5-codex" → "GPT-5.5-Codex";
 * an unknown slug stays as it is.
 */
export function formatModelSlug(slug: string): string {
  const cut = slug.lastIndexOf("/") + 1;
  const prefix = slug.slice(0, cut);
  const name = slug.slice(cut);
  if (/^gpt-\d/i.test(name)) {
    return (
      prefix +
      name.replace(/^gpt/i, "GPT").replace(/-([a-z])/g, (_, l: string) => `-${l.toUpperCase()}`)
    );
  }
  if (!/^(claude-(opus|sonnet|haiku|fable)|gemini|grok|composer)-\d/i.test(name)) return slug;
  const versioned = name.replace(/^(claude-[a-z]+-\d+)-(\d{1,2})(?=-|\[|$)/i, "$1.$2");
  return (
    prefix +
    versioned
      .split("-")
      .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
      .join(" ")
  );
}

const providerName = (driver: string) =>
  PROVIDER_DISPLAY_NAMES[driver as ProviderDriverKind] ?? driver;

/** "Opus 4.7": the model without the family its provider already names. */
function modelName(driver: string, model: string): string {
  const named = formatModelSlug(model);
  const family = `${providerName(driver)} `;
  return named.startsWith(family) && named.length > family.length
    ? named.slice(family.length)
    : named;
}

/** The effort chosen for each worker's thread and the model it goes with, by child thread id. */
export type AgentEfforts = ReadonlyMap<string, { readonly model: string; readonly effort: string }>;

/** What a worker runs with; a workflow's member leaves the provider to the workflow's row. */
function ranWith(
  { driver, model, member, childThreadId }: TuiSubagent,
  efforts?: AgentEfforts,
): string {
  const named = model && modelName(driver, model);
  const chosen = childThreadId ? efforts?.get(childThreadId) : undefined;
  // A provider's own subagent may run another model than the thread that stands for it.
  const effort = chosen?.model === model ? chosen?.effort : null;
  return (member ? [named, member.effort, member.speed] : [providerName(driver), named, effort])
    .filter(Boolean)
    .join(" · ");
}

/** A provider's name for a subagent as people say it: without its prefix, a Codex task path as words. */
export function displayTitle(title: string): string {
  const given = title.trim().replace(/^Subagent:\s*/i, "");
  const path = /^\/root\/(?:[^/]+\/)*([^/]+)\/?$/u.exec(given);
  return path
    ? path[1]!
        .replace(/[_\s]+/gu, " ")
        .trim()
        .replace(/(^|\s)\S/gu, (l) => l.toUpperCase())
    : given;
}

/** The title the user gave it, else its prompt's first line (formatSubagentDisplayTitle). */
export function agentTitle(agent: Pick<TuiSubagent, "title" | "prompt">): string {
  return (
    displayTitle(agent.title ?? "") || agent.prompt.trim().split("\n")[0]?.trim() || "Subagent"
  );
}

function agentState(agent: TuiSubagent, block: AgentBlock | undefined): AgentState {
  if (LIVE.has(agent.status)) {
    if (block && (block.approval || block.question)) return "blocked";
    return agent.status === "pending" ? "queued" : "working";
  }
  switch (agent.status) {
    case "idle":
      return "idle";
    case "completed":
      return "completed";
    case "failed":
      return "failed";
    default:
      return "stopped";
  }
}

/** The title line before the summary ("Agents · "), as AgentsPanel draws it. */
const SUMMARY_LEAD = "Agents · ";
/** The map's state for a row: a blocked worker waits on an approval or an answer. */
const stateKey = (state: AgentState, block: AgentBlock | undefined): AgentStateKey =>
  state === "blocked"
    ? subagentStateKey("waiting", block?.approval ? null : "question")
    : state === "completed"
      ? "done"
      : state;

const stateLabel = (state: AgentState, block: AgentBlock | undefined) =>
  subagentStateWord(stateKey(state, block));

/** Still to end: it waits on the user, has yet to start, or works. */
const isLive = (state: AgentState) =>
  state === "blocked" || state === "working" || state === "queued";

/**
 * A workflow member's wait for a slot, phase and counts. The wait leads: with the time beside
 * the title it says when the member ended, and the workflow's row already counts the phases.
 */
function memberDetail(member: NonNullable<TuiSubagent["member"]>): string {
  const { phase, toolCalls, totalTokens, waitedMs } = member;
  return [
    waitedMs !== null && waitedMs >= 1000 && `waited ${formatElapsed(waitedMs)}`,
    phase,
    toolCalls !== null && `${toolCalls} tool ${toolCalls === 1 ? "call" : "calls"}`,
    totalTokens !== null && `${formatTokens(totalTokens)} tokens`,
  ]
    .filter(Boolean)
    .join(" · ");
}

/** Every worker the panel lists: a workflow's members beside the workflow. */
export const listedAgents = (agents: ReadonlyArray<TuiSubagent>): ReadonlyArray<TuiSubagent> =>
  agents.flatMap((agent) => [agent, ...workflowMembers(agent)]);

/**
 * Its latest word: a live worker's progress, an ended one's answer, never the MC's placeholder.
 * A workflow's member has its words in its own thread, and says here what it runs with.
 */
function activity(agent: TuiSubagent, live: boolean): string {
  if (agent.member) return ranWith(agent);
  const words = (text: string | null) => {
    const trimmed = text?.replace(/\s+/g, " ").trim() ?? "";
    return PLACEHOLDER.test(trimmed) ? "" : trimmed;
  };
  const said = live
    ? words(agent.progress) || words(agent.result)
    : words(agent.result) || words(agent.progress);
  const phases = agent.workflow ? phaseCounts(agent.workflow) : "";
  return [phases, said].filter(Boolean).join(" · ");
}

const ms = (iso: string | null) => (iso === null ? Number.NaN : Date.parse(iso));
const ended = (agent: TuiSubagent) => ms(agent.completedAt ?? agent.updatedAt);

/**
 * Blocked first, then the rest still working (oldest first, as they started),
 * then idle, then what ended (latest first).
 */
function rank(state: AgentState): number {
  return state === "blocked"
    ? 0
    : state === "working" || state === "queued"
      ? 1
      : state === "idle"
        ? 2
        : 3;
}

export function buildTuiAgentsState(input: {
  readonly agents: ReadonlyArray<TuiSubagent>;
  /** Pending requests on each worker's own thread, by child thread id. */
  readonly blocks: ReadonlyMap<string, AgentBlock>;
  /** The branch of each worker's own thread that is not its parent's, by child thread id. */
  readonly branches?: ReadonlyMap<string, string>;
  readonly efforts?: AgentEfforts;
  readonly selectedId: string | null;
  readonly nowMs: number;
  /** The panel's width in cells, border included. */
  readonly width: number;
  /** The rows the panel gives its title, hint and workers, border included. */
  readonly height: number;
}): TuiAgentsState {
  const entry = (agent: TuiSubagent) => {
    const block = agent.childThreadId ? input.blocks.get(agent.childThreadId) : undefined;
    return { agent, block, state: agentState(agent, block) };
  };
  const ordered = input.agents
    .map((agent) => {
      const members = workflowMembers(agent).map(entry);
      const own = entry(agent);
      // A workflow stands where its most pressing member would.
      return { ...own, members, rank: Math.min(...[own, ...members].map((e) => rank(e.state))) };
    })
    .toSorted((a, b) => {
      const byRank = a.rank - b.rank;
      if (byRank !== 0) return byRank;
      if (a.rank < 3) {
        return (ms(a.agent.startedAt) || 0) - (ms(b.agent.startedAt) || 0);
      }
      return (ended(b.agent) || 0) - (ended(a.agent) || 0);
    })
    .flatMap(({ members, ...own }) => [own, ...members]);

  const found = ordered.findIndex(({ agent }) => agent.id === input.selectedId);
  const selectedIndex = found >= 0 ? found : 0;

  // The border and paddingX take four columns; the title and hint lines, two of the rows.
  const inner = Math.max(1, input.width - 4);
  const fits = (rows: number) => Math.max(1, Math.floor(rows / AGENT_ROW_LINES));
  // Too short for the title, the hint and one worker: the selected worker alone,
  // on the lines inside the border (`lines`), so its state stays in the panel.
  const compact = input.height - 4 < AGENT_ROW_LINES;
  const lines = compact
    ? Math.max(0, Math.min(AGENT_ROW_LINES, input.height - 2))
    : AGENT_ROW_LINES;
  // An overflowing list gives a line each to "↑ 2 more" and "↓ 1 more".
  const windowRows = compact
    ? 1
    : ordered.length > fits(input.height - 4)
      ? fits(input.height - 6)
      : fits(input.height - 4);
  const start = Math.min(
    Math.max(0, selectedIndex - windowRows + 1),
    Math.max(0, ordered.length - windowRows),
  );
  const shown = ordered.slice(start, start + windowRows);
  // What the title, the hint and the workers leave of the lines inside the border: a
  // panel too short for the overflow labels drops them, never the selected worker.
  let spare = compact ? 0 : Math.max(0, input.height - 4 - shown.length * AGENT_ROW_LINES);
  const hiddenAbove = start;
  const hiddenBelow = Math.max(0, ordered.length - start - shown.length);
  const above = hiddenAbove > 0 && spare > 0 ? hiddenAbove : 0;
  if (above > 0) spare -= 1;
  const below = hiddenBelow > 0 && spare > 0 ? hiddenBelow : 0;

  const rows = shown.map(({ agent, block, state }, offset): TuiAgentRow => {
    const live = isLive(state);
    const worked = workedMs(agent, input.nowMs);
    const elapsed = worked === null ? "" : formatElapsed(worked);
    const label = stateLabel(state, block);
    const meta = agent.member ? memberDetail(agent.member) : ranWith(agent, input.efforts);
    const title = agent.member ? `└ ${agentTitle(agent)}` : agentTitle(agent);
    const titleWidth = inner - 2 - (elapsed ? Bun.stringWidth(elapsed) + 1 : 0);
    const labelText = clip(label, inner - 2);
    const latest = activity(agent, live);
    const branch = (agent.childThreadId && input.branches?.get(agent.childThreadId)) || null;
    return {
      id: agent.id,
      state,
      glyph: GLYPHS[state],
      title: padClip(title, titleWidth),
      elapsed,
      stateLabel: labelText,
      // Two lines keep the state and the latest word; the model gives way.
      meta: clip(
        lines === 2 && latest ? ` · ${latest}` : meta && ` · ${meta}`,
        inner - 2 - Bun.stringWidth(labelText),
      ),
      // The branch leads: it is what tells the worker's checkout from its parent's.
      activity: clip(branch ? `⎇ ${branch}${latest ? ` · ${latest}` : ""}` : latest, inner - 2),
      branch,
      childThreadId: agent.childThreadId,
      selected: start + offset === selectedIndex,
      index: start + offset,
      lines,
    };
  });

  const selected = ordered[selectedIndex];
  const count = (state: AgentState) => ordered.filter((entry) => entry.state === state).length;
  // Blocked first: it is what the user has to act on.
  const counts = (
    ["blocked", "working", "queued", "idle", "completed", "failed", "stopped"] as const
  )
    .map((state) => [state, count(state)] as const)
    .filter(([, n]) => n > 0);
  // In words, approvals and answers are counted apart, as each worker's row says them.
  const keys = ordered.map(({ state, block }) => stateKey(state, block));
  const words = (
    ["approval", "input", "working", "queued", "idle", "done", "failed", "stopped"] as const
  )
    .map((key) => [key, keys.filter((each) => each === key).length] as const)
    .filter(([, n]) => n > 0)
    .map(([key, n]) => `${n} ${AGENT_STATES[key].word.toLowerCase()}`)
    .join(" · ");
  // A narrow panel counts by glyph, as the rows show them: "!1 ●2 ✓3".
  const summary =
    Bun.stringWidth(`${SUMMARY_LEAD}${words}`) <= inner
      ? words
      : counts.map(([state, n]) => `${GLYPHS[state]}${n}`).join(" ");

  return {
    summary,
    rows,
    ids: ordered.map(({ agent }) => agent.id),
    // A compact panel has no line to spare for "↑ 2 more".
    above,
    below,
    selectedIndex,
    // A queued worker has no time to move yet.
    live: ordered.some(({ state }) => state !== "queued" && isLive(state)),
    blocked: count("blocked"),
    stoppable: selected !== undefined && isLive(selected.state) && selected.agent.stop !== null,
    compact,
  };
}
