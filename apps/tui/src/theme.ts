import { threadWokeAt } from "@hal-c2/client-runtime/state/thread-settled";
import { RGBA, SyntaxStyle } from "@opentui/core";
import type { EnvironmentTheme } from "@hal-c2/contracts";

import { AGENT_STATES } from "./agentStates.ts";
import { canonicalColor, environmentThemePalette, readableOn } from "./environmentTheme.ts";
import type { TuiThreadShell as OrchestrationThreadShell } from "./orchestrationV2Adapter.ts";
import type { StatusKind } from "./store.ts";

/**
 * Shared visual vocabulary for the TUI: thread status pills and relative-time
 * labels. Their colours map to the named ANSI colours Ink supports:
 * amber→yellow, indigo/violet→magenta, sky→cyan, emerald→green.
 */
export interface ThreadStatus {
  readonly key: string;
  /** Single-cell glyph for a status dot. */
  readonly glyph: string;
  readonly color: string;
  readonly bold: boolean;
  readonly label: string;
  /** Lower = higher priority (used to aggregate a project's status). */
  readonly rank: number;
  /** When it became so, for the states that say for how long (Working, Waiting). */
  readonly since?: string;
}

const PENDING_APPROVAL: ThreadStatus = {
  key: "pending-approval",
  glyph: "◆",
  color: "red",
  bold: true,
  label: AGENT_STATES.approval.word,
  rank: 0,
};
const AWAITING_INPUT: ThreadStatus = {
  key: "awaiting-input",
  glyph: "◆",
  color: "yellow",
  bold: true,
  label: AGENT_STATES.input.word,
  rank: 1,
};
const PLAN_READY: ThreadStatus = {
  key: "plan-ready",
  glyph: "◇",
  color: "magenta",
  bold: false,
  label: AGENT_STATES.plan.word,
  rank: 2,
};
const WORKING: ThreadStatus = {
  key: "working",
  glyph: "●",
  color: "green",
  bold: true,
  label: AGENT_STATES.working.word,
  rank: 3,
};
const WAITING: ThreadStatus = {
  key: "waiting",
  glyph: "◐",
  color: "green",
  bold: false,
  label: AGENT_STATES.waiting.word,
  rank: 4,
};
const CONNECTING: ThreadStatus = {
  key: "connecting",
  glyph: "◌",
  color: "cyan",
  bold: false,
  label: AGENT_STATES.starting.word,
  rank: 5,
};
const ERRORED: ThreadStatus = {
  key: "error",
  glyph: "✕",
  color: "red",
  bold: true,
  label: AGENT_STATES.failed.word,
  rank: 6,
};
/** A failed run that a reset of the usage limit puts right: it ranks and groups as a failure. */
const LIMITED: ThreadStatus = {
  ...ERRORED,
  color: "yellow",
  label: AGENT_STATES.limited.word,
};
/** A finished snooze the user has not looked at yet. */
export const WOKE: ThreadStatus = {
  key: "woke",
  glyph: "◔",
  color: "yellow",
  bold: false,
  label: AGENT_STATES.woke.word,
  rank: 7,
};
const READY: ThreadStatus = {
  key: "ready",
  glyph: "○",
  color: "cyan",
  bold: false,
  // At rest: the dot alone, no word.
  label: "",
  rank: 10,
};
const COMPLETED: ThreadStatus = {
  key: "completed",
  glyph: "✓",
  color: "green",
  bold: false,
  label: AGENT_STATES.done.word,
  rank: 8,
};
/** A run the user or a crash stopped, which nobody has looked at since. */
const STOPPED: ThreadStatus = {
  ...COMPLETED,
  key: "stopped",
  glyph: "○",
  color: "gray",
  label: AGENT_STATES.stopped.word,
};
/** Its machine is away, so what it did last says nothing of what it does now. */
const OFFLINE: ThreadStatus = {
  key: "offline",
  glyph: "◌",
  color: "gray",
  bold: false,
  label: "offline",
  rank: 9.5,
};
const IDLE: ThreadStatus = {
  key: "idle",
  glyph: "○",
  color: "gray",
  bold: false,
  label: AGENT_STATES.idle.word,
  rank: 11,
};
/** Why the goal of a thread otherwise at rest stopped: each waits on the user, and none moves. */
const GOAL_LIMITED: ThreadStatus = { ...LIMITED, key: "goal", bold: false, rank: 9 };
const GOAL_STOPPED = {
  paused: { ...GOAL_LIMITED, glyph: "○", color: "gray", label: AGENT_STATES.paused.word },
  blocked: { ...GOAL_LIMITED, label: AGENT_STATES.blocked.word },
  usage_limited: GOAL_LIMITED,
  budget_limited: GOAL_LIMITED,
} satisfies Record<NonNullable<OrchestrationThreadShell["goalStatus"]>, ThreadStatus>;

/** Every thread-status dot glyph, for the single-column width guard in tests. */
export const THREAD_STATUS_GLYPHS: ReadonlyArray<string> = [
  PENDING_APPROVAL,
  AWAITING_INPUT,
  PLAN_READY,
  WORKING,
  WAITING,
  CONNECTING,
  ERRORED,
  WOKE,
  READY,
  COMPLETED,
  OFFLINE,
  IDLE,
].map((status) => status.glyph);

/** What a thread's status is read from; an open thread and its row in the list both have it. */
export type ThreadStatusFacts = Partial<
  Pick<
    OrchestrationThreadShell,
    | "moving"
    | "offline"
    | "hasPendingApprovals"
    | "hasPendingUserInput"
    | "hasActionableProposedPlan"
    | "waitingOnBackground"
    | "goalStatus"
    | "backgroundLiveness"
    | "startingAs"
    | "lastErrorClass"
    | "latestTurn"
    | "workingSince"
    | "lastVisitedAt"
    | "snoozedUntil"
    | "snoozedAt"
    | "settledOverride"
  >
> & { readonly session?: { readonly status: string } | null };

/** Whether the latest run ended after the user last looked; false where the MC keeps no visits. */
export function isUnseen(thread: ThreadStatusFacts): boolean {
  const completedAt = thread.latestTurn?.completedAt;
  if (!thread.lastVisitedAt || !completedAt) return false;
  return Date.parse(completedAt) > Date.parse(thread.lastVisitedAt);
}

/** When a snooze ended that the user has not acknowledged by opening or dismissing it, else null. */
export function visibleWokeAt(thread: ThreadStatusFacts, now: string): string | null {
  if (thread.lastVisitedAt === undefined || !thread.snoozedUntil) return null;
  if (thread.settledOverride === "settled") return null;
  const wokeAt = threadWokeAt(thread as OrchestrationThreadShell, { now });
  if (wokeAt === null) return null;
  return thread.lastVisitedAt !== null && Date.parse(thread.lastVisitedAt) >= Date.parse(wokeAt)
    ? null
    : wokeAt;
}

/**
 * The one place a thread's state is decided: its row, its project, the open thread's header
 * and its notices all read it here. Always returns a status (idle is the fallback) so list
 * rows show a dot. `now` is needed to tell that a snooze has ended.
 */
export function resolveThreadStatus(thread: ThreadStatusFacts, now?: string): ThreadStatus {
  if (thread.offline) return OFFLINE;
  // On its way to another machine: nothing else can happen to it until it arrives.
  if (thread.moving) {
    return {
      ...CONNECTING,
      key: "moving",
      label: `${AGENT_STATES.moving.word} to ${thread.moving.label}`,
    };
  }
  if (thread.hasPendingApprovals) return PENDING_APPROVAL;
  if (thread.hasPendingUserInput) return AWAITING_INPUT;
  if (thread.hasActionableProposedPlan) return PLAN_READY;
  if (thread.waitingOnBackground) return lasting(WAITING, thread.latestTurn?.completedAt);
  // Background work the agent waits on holds a finished thread Working; the MC decides which.
  const working = lasting(WORKING, thread.workingSince);
  if (thread.backgroundLiveness != null && thread.session?.status !== "error") return working;
  const status = thread.session?.status;
  const woke = now !== undefined && visibleWokeAt(thread, now) !== null;
  const unseen = isUnseen(thread);
  // A failure the user has opened is no news; a limit stays, for it still needs an answer.
  const seenFailure =
    status === "error" &&
    thread.lastErrorClass !== "usage_limit" &&
    thread.lastVisitedAt != null &&
    thread.latestTurn?.completedAt != null &&
    !unseen;
  if (woke && (seenFailure || !["running", "starting", "error"].includes(status ?? ""))) {
    return WOKE;
  }
  const resting = (status: ThreadStatus) =>
    thread.goalStatus ? GOAL_STOPPED[thread.goalStatus] : status;
  if (seenFailure) return resting(READY);
  switch (status) {
    case "running":
      return working;
    case "starting":
      return thread.startingAs
        ? { ...CONNECTING, label: AGENT_STATES[thread.startingAs].word }
        : CONNECTING;
    case "error":
      return thread.lastErrorClass === "usage_limit" ? LIMITED : ERRORED;
    case "ready":
      return unseen ? COMPLETED : resting(READY);
    case "stopped":
      return COMPLETED;
    case "interrupted":
      return unseen ? STOPPED : resting(IDLE);
    default:
      return resting(IDLE);
  }
}

const lasting = (status: ThreadStatus, since: string | null | undefined): ThreadStatus =>
  since ? { ...status, since } : status;

/**
 * The status as a row words it: with how long it has lasted where that is known ("Working 26s").
 * Seconds under a minute, then whole minutes, so a long run redraws the list once a minute; a
 * pull request can be waited on for days, which read as days and hours.
 */
export function threadStatusText(status: ThreadStatus, nowMs: number): string {
  const since = status.since === undefined ? Number.NaN : Date.parse(status.since);
  if (!Number.isFinite(since) || !Number.isFinite(nowMs)) return status.label;
  const seconds = Math.max(0, Math.floor((nowMs - since) / 1000));
  if (seconds < 60) return `${status.label} ${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  const hours = Math.floor(minutes / 60);
  const days = Math.floor(hours / 24);
  const units =
    days > 0
      ? ([
          [days, "d"],
          [hours % 24, "h"],
        ] as const)
      : ([
          [hours, "h"],
          [minutes % 60, "m"],
        ] as const);
  return [status.label, ...units.filter(([count]) => count > 0).map((unit) => unit.join(""))].join(
    " ",
  );
}

/** When `threadStatusText` next says something else, or null for a status with no time. */
export function threadStatusChangesAt(status: ThreadStatus, nowMs: number): number | null {
  const since = status.since === undefined ? Number.NaN : Date.parse(status.since);
  if (!Number.isFinite(since) || !Number.isFinite(nowMs)) return null;
  const elapsed = Math.max(0, nowMs - since);
  const step = elapsed < 60_000 ? 1_000 : elapsed < 86_400_000 ? 60_000 : 3_600_000;
  return nowMs - (elapsed % step) + step;
}

/**
 * Highest-priority non-idle status across a project's threads, or null when every
 * thread is idle (mirrors the web's `resolveProjectStatusIndicator`).
 */
export function resolveProjectStatus(
  threads: ReadonlyArray<OrchestrationThreadShell>,
  now?: string,
): ThreadStatus | null {
  let best: ThreadStatus | null = null;
  for (const thread of threads) {
    const status = resolveThreadStatus(thread, now);
    if (status.key === IDLE.key) continue;
    if (best === null || status.rank < best.rank) best = status;
  }
  return best;
}

/** Colour for a bare session status label (used in the conversation header). */
export function sessionStatusColor(status: string | null | undefined): string {
  switch (status) {
    case "running":
    case "stopped":
      return "green";
    case "starting":
    case "ready":
      return "cyan";
    case "error":
      return "red";
    default:
      return "gray";
  }
}

/** Compact relative time (≤3 chars): now / 2m / 3h / 5d — same thresholds as web. */
export function relativeTime(iso: string, nowMs = Date.now()): string {
  const diffMs = nowMs - new Date(iso).getTime();
  if (!Number.isFinite(diffMs) || diffMs < 0) return "now";
  const seconds = Math.floor(diffMs / 1000);
  if (seconds < 60) return "now";
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h`;
  const days = Math.floor(hours / 24);
  return `${days}d`;
}

// ── Terminal-themed colours ──────────────────────────────────────────────────
//
// OpenTUI is a truecolor framebuffer renderer, but it can emit *indexed* and
// *default* colour intents that the terminal renders with ITS OWN palette. We use
// those exclusively so the UI borrows the user's theme (any dark/light scheme)
// instead of hardcoding hex that fights their background:
//   - `text`   → the terminal's default foreground (RGBA.defaultForeground)
//   - `bg`     → the terminal's default background (used for inverse cells)
//   - `dim`    → ANSI slot 7 ("white"), the theme's readable secondary grey —
//     used for secondary text that must stay legible (hints, labels, timestamps)
//   - `faint`  → ANSI slot 8 ("bright black"), the theme's darkest grey —
//     reserved for decoration: borders, separators, markers, disabled states
//   - `accent` → ANSI slot 6 (cyan)
//   - `error` / `success` / `warning` → ANSI slots 1/2/3 — the theme author has
//     already tuned these against their own background, so contrast holds on any
//     dark or light scheme
//   - status/role/border colours map their names to ANSI slots 0–15 via `ansi()`.
// The renderer itself is created with a transparent background, so the terminal's
// own backdrop shows through.

const ANSI_INDEX: Record<string, number> = {
  black: 0,
  red: 1,
  green: 2,
  yellow: 3,
  blue: 4,
  magenta: 5,
  cyan: 6,
  white: 7,
  gray: 8,
  grey: 8,
  brightblack: 8,
  brightred: 9,
  brightgreen: 10,
  brightyellow: 11,
  brightblue: 12,
  brightmagenta: 13,
  brightcyan: 14,
  brightwhite: 15,
};

/**
 * An indexed-intent RGBA for an ANSI slot. We deliberately do not call
 * `renderer.getPalette()` to add custom snapshots here: that startup probe emits
 * dozens of OSC replies which OpenTUI 0.4 can misclassify as keyboard input when
 * fragmented by tmux/SSH, forwarding palette data into the embedded shell.
 */
export function indexedColor(index: number): RGBA {
  return RGBA.fromIndex(index);
}

function defaultFg(): RGBA {
  return RGBA.defaultForeground();
}

function defaultBg(): RGBA {
  return RGBA.defaultBackground();
}

/** Resolve a named colour to an indexed RGBA the terminal themes itself. */
export function ansi(name: string): RGBA {
  if (colourTheme === "none") return defaultFg();
  const index = ANSI_INDEX[name.toLowerCase()];
  return index === undefined ? defaultFg() : indexedColor(index);
}

export interface Palette {
  readonly text: RGBA;
  readonly bg: RGBA;
  readonly dim: RGBA;
  readonly faint: RGBA;
  readonly accent: RGBA;
  readonly error: RGBA;
  readonly success: RGBA;
  readonly warning: RGBA;
  readonly selectedBg: RGBA;
  /** Code's colours (`host/codeColours.ts`); comments are `faint`. */
  readonly keyword: RGBA;
  readonly string: RGBA;
  readonly number: RGBA;
  readonly function: RGBA;
  readonly type: RGBA;
}

/** The terminal's own colours: its default foreground and background and its ANSI slots. */
const terminalPalette = (): Palette => ({
  text: defaultFg(),
  bg: defaultBg(),
  dim: indexedColor(7),
  faint: indexedColor(8),
  accent: indexedColor(6),
  error: indexedColor(1),
  success: indexedColor(2),
  warning: indexedColor(3),
  selectedBg: indexedColor(8),
  keyword: indexedColor(5),
  string: indexedColor(2),
  number: indexedColor(3),
  function: indexedColor(4),
  type: indexedColor(6),
});

/** NO_COLOR: nothing but the terminal's default foreground and background. */
const plainPalette = (): Palette => ({
  text: defaultFg(),
  bg: defaultBg(),
  dim: defaultFg(),
  faint: defaultFg(),
  accent: defaultFg(),
  error: defaultFg(),
  success: defaultFg(),
  warning: defaultFg(),
  selectedBg: defaultBg(),
  keyword: defaultFg(),
  string: defaultFg(),
  number: defaultFg(),
  function: defaultFg(),
  type: defaultFg(),
});

const rgb = (hex: string) => RGBA.fromHex(hex);

/**
 * The client's own themes, for a terminal whose palette the user does not
 * want to borrow. They paint true colours; "terminal" (the default) paints
 * none of its own.
 */
const COLOUR_THEMES = {
  terminal: { label: "Terminal default", palette: terminalPalette },
  solarized: {
    label: "Solarized dark",
    palette: (): Palette => ({
      text: rgb("#93a1a1"),
      bg: rgb("#002b36"),
      dim: rgb("#839496"),
      faint: rgb("#586e75"),
      accent: rgb("#268bd2"),
      error: rgb("#dc322f"),
      success: rgb("#859900"),
      warning: rgb("#b58900"),
      selectedBg: rgb("#073642"),
      keyword: rgb("#859900"),
      string: rgb("#2aa198"),
      number: rgb("#d33682"),
      function: rgb("#268bd2"),
      type: rgb("#b58900"),
    }),
  },
  gruvbox: {
    label: "Gruvbox dark",
    palette: (): Palette => ({
      text: rgb("#ebdbb2"),
      bg: rgb("#282828"),
      dim: rgb("#bdae93"),
      faint: rgb("#665c54"),
      accent: rgb("#83a598"),
      error: rgb("#fb4934"),
      success: rgb("#b8bb26"),
      warning: rgb("#fabd2f"),
      selectedBg: rgb("#3c3836"),
      keyword: rgb("#fb4934"),
      string: rgb("#b8bb26"),
      number: rgb("#d3869b"),
      function: rgb("#8ec07c"),
      type: rgb("#fabd2f"),
    }),
  },
  none: { label: "No colour", palette: plainPalette },
} as const;

export type ColourThemeId = keyof typeof COLOUR_THEMES;

/** The themes the user can pick, in the picker's order (NO_COLOR is not one of them). */
export const COLOUR_THEME_CHOICES: ReadonlyArray<{
  id: ColourThemeId;
  label: string;
}> = (["terminal", "solarized", "gruvbox"] as const).map((id) => ({
  id,
  label: COLOUR_THEMES[id].label,
}));

/** `NO_COLOR` (https://no-color.org): set to anything but the empty string. */
export const noColorRequested = (env: Readonly<Record<string, string | undefined>>): boolean =>
  env.NO_COLOR !== undefined && env.NO_COLOR !== "";

/** A theme an environment publishes, by its id, as the picker and `theme` state name it. */
export const environmentThemeKey = (id: string) => `environment:${id}`;

const startingTheme: ColourThemeId = noColorRequested(process.env) ? "none" : "terminal";

/** A built-in theme's id, or `environmentThemeKey` of a published one. */
let colourTheme: string = startingTheme;

export const currentColourTheme = (): string => colourTheme;

/**
 * The palette every brick and styled line reads. It is one object for the
 * life of the process: `setColourTheme` rewrites its fields in place, so a
 * caller holding `THEME` (or a palette defaulting to it) follows the theme.
 */
export const THEME: Palette = COLOUR_THEMES[startingTheme].palette();

function paintWith(id: string, palette: Palette): void {
  colourTheme = id;
  Object.assign(THEME as { -readonly [K in keyof Palette]: Palette[K] }, palette);
}

/** Switch the palette; the host repaints what it already drew (`theme.set`). */
export function setColourTheme(id: ColourThemeId): void {
  paintWith(id, COLOUR_THEMES[id].palette());
}

const ints = (colour: RGBA) => {
  const [r, g, b] = colour.toInts();
  return [r, g, b] as const;
};
const BLACK = [0, 0, 0] as const;
const WHITE = [255, 255, 255] as const;

/**
 * A colour that is not the theme's (an account's accent, a provider's own) as text: made
 * lighter or darker until it reads on the theme's background. The terminal's own background
 * is not known, so there it is a tone that reads on black and on white. Null when it is no
 * colour, or the terminal shows none.
 */
export function readableColour(css: string | undefined): RGBA | null {
  const hex = css === undefined || colourTheme === "none" ? null : canonicalColor(css);
  if (hex === null) return null;
  const known = THEME.bg.intent !== "default";
  let colour = ints(rgb(hex.slice(0, 7)));
  for (const behind of known ? [ints(THEME.bg)] : [BLACK, WHITE]) {
    colour = readableOn(colour, behind) ?? colour;
  }
  return RGBA.fromInts(...colour);
}

/** Paint with a theme an environment publishes, grown from its seeds; the host repaints. */
export function setEnvironmentTheme(theme: EnvironmentTheme): void {
  const roles = environmentThemePalette(theme);
  const palette = { ...roles } as Record<keyof Palette, string | RGBA>;
  for (const role of Object.keys(roles) as Array<keyof Palette>) palette[role] = rgb(roles[role]);
  paintWith(environmentThemeKey(theme.id), palette as Palette);
}

/**
 * OpenTUI's empty SyntaxStyle does not assign attributes to Markdown scopes,
 * leaving headings, emphasis, links, and inline code visually indistinguishable
 * from prose. Keep the styling terminal-themed while restoring that hierarchy.
 */
export function createTuiSyntaxStyle(palette: Palette = THEME): SyntaxStyle {
  return SyntaxStyle.fromStyles({
    default: { fg: palette.text },
    conceal: { fg: palette.faint, dim: true },
    "markup.heading": { fg: palette.accent, bold: true },
    "markup.strong": { fg: palette.text, bold: true },
    "markup.italic": { fg: palette.text, italic: true },
    "markup.strikethrough": { fg: palette.faint, dim: true },
    "markup.raw": { fg: ansi("yellow") },
    "markup.list": { fg: palette.accent, bold: true },
    "markup.quote": { fg: palette.dim, italic: true },
    "markup.link": { fg: palette.accent },
    "markup.link.label": { fg: palette.accent, underline: true },
    "markup.link.url": { fg: palette.dim, underline: true },
  });
}

/** The active palette. */
export const usePalette = (): Palette => THEME;

/** Glyph + colour for a status-line tone (mirrors the web toast icon set). */
export function statusGlyphColor(kind: StatusKind): {
  readonly glyph: string;
  readonly color: RGBA;
} {
  switch (kind) {
    case "success":
      return { glyph: "✓", color: THEME.success };
    case "warning":
      return { glyph: "!", color: THEME.warning };
    case "error":
      return { glyph: "✗", color: THEME.error };
    case "busy":
      return { glyph: "⟳", color: THEME.accent };
    default:
      return { glyph: "·", color: THEME.faint };
  }
}
