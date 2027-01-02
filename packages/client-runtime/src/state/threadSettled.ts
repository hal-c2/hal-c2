// @effect-diagnostics globalDate:off -- UI snooze presets use local calendar boundaries and Intl labels.
import {
  DEFAULT_SNOOZE_OPTIONS,
  MAX_SNOOZE_OPTION_MINUTES,
  type SnoozeOption,
  type SnoozeOptionDay,
  type TimestampFormat,
  type OrchestrationV2ThreadShell,
} from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

interface SettlementRunLike {
  readonly turnId?: unknown;
  readonly assistantMessageId?: unknown;
  readonly status?: string;
  readonly state?: string;
  readonly requestedAt?: string | null;
  readonly startedAt?: string | null;
  readonly completedAt?: string | null;
}

interface SettlementRuntimeLike {
  readonly threadId?: unknown;
  readonly providerName?: unknown;
  readonly runtimeMode?: unknown;
  readonly activeTurnId?: unknown;
  readonly lastError?: unknown;
  readonly status: string;
  readonly updatedAt?: string;
}

interface QueuedThreadShell {
  readonly latestUserMessageAt?: string | null;
  readonly latestTurn?: SettlementRunLike | null;
  readonly latestRun?: SettlementRunLike | null;
  readonly session?: SettlementRuntimeLike | null;
  readonly runtime?: SettlementRuntimeLike | null;
}

/**
 * A queued turn start lives for at most this long: session adoption takes
 * seconds, so a user message still unadopted after the grace window is a
 * failed start (or stale data — shells from older servers can carry user
 * messages with no latestTurn at all), not pending work. Without this bound
 * such threads would be permanently unsettleable.
 */
export const QUEUED_TURN_START_GRACE_MS = 2 * 60 * 1_000;
const DAY_MS = 24 * 60 * 60 * 1_000;

/**
 * A user message no turn has picked up yet: the turn.start command was
 * dispatched (message-sent + turn-start-requested) but no session has
 * adopted it, so `session` is still null and the pending work is invisible
 * to the session-status checks. Detectable as a user message strictly newer
 * than every timestamp on the latest turn — on adoption the new turn's
 * requestedAt equals the message time, clearing the condition — and only
 * within the adoption grace window.
 */
export function hasQueuedTurnStart(
  shell: QueuedThreadShell,
  options: { readonly now: string },
): boolean {
  if (
    shell.runtime?.status === "preparing" ||
    shell.runtime?.status === "queued" ||
    shell.runtime?.status === "starting"
  ) {
    return true;
  }
  if (shell.latestUserMessageAt == null) return false;
  // A failed session start clears the queued state: the failure is already
  // visible (status edge / error).
  if (shell.session?.status === "error") return false;
  const messageAt = Date.parse(shell.latestUserMessageAt);
  if (Number.isNaN(messageAt)) return false;
  const nowMs = Date.parse(options.now);
  if (Number.isNaN(nowMs)) return false;
  // Bounded on both sides: message timestamps originate on whichever device
  // sent the message, so a clock ahead of this one yields a negative age
  // that would otherwise hold the queued state for the whole skew. Mirrors
  // the decider's guard.
  if (Math.abs(nowMs - messageAt) > QUEUED_TURN_START_GRACE_MS) return false;
  const turn = shell.latestRun ?? shell.latestTurn ?? null;
  if (turn === null) return true;
  return [turn.requestedAt, turn.startedAt, turn.completedAt].every(
    (candidate) => candidate == null || Date.parse(candidate) < messageAt,
  );
}

/**
 * The snooze lifecycle fields plus everything needed to detect a raised
 * hand. Snooze is an overlay on the active state: a snoozed thread stays
 * "active" in the data model and is only suppressed from the inbox until
 * its wake time passes or the thread demands attention.
 */
export interface ThreadSnoozeShell extends QueuedThreadShell {
  readonly snoozedUntil?: string | null;
  readonly snoozedAt?: string | null;
  readonly hasPendingApprovals: boolean;
  readonly hasPendingUserInput: boolean;
  /** When the newest pending question was asked; without it the question counts as new. */
  readonly pendingUserInputAt?: string | null;
}

/** The thread's last run, under either of the names a shell gives it. */
function latestRunOf(shell: QueuedThreadShell): SettlementRunLike | null {
  return shell.latestRun ?? shell.latestTurn ?? null;
}

/**
 * Whether the row's status is `failed`: the shell carries it on the run
 * ("error" in the older run vocabulary), and on the runtime for a thread
 * that has no run to carry it.
 */
function threadFailed(shell: QueuedThreadShell): boolean {
  const latestRun = latestRunOf(shell);
  if (latestRun !== null) return latestRun.state === "error" || latestRun.status === "failed";
  const runtime = shell.runtime ?? shell.session ?? null;
  return runtime?.status === "error" || runtime?.status === "failed";
}

type PendingRequestSummary = NonNullable<OrchestrationV2ThreadShell["pendingRuntimeRequest"]>;

/**
 * What a thread waits on the user for, newest first: its row names every request only when
 * there are several, and an older MC's the newest alone. A provider's token refresh is a
 * client's to answer. The MC's twin is `HalC2.Projection.Shell.user_requests/1`.
 */
export function userRequests(
  row: Pick<OrchestrationV2ThreadShell, "pendingRuntimeRequest" | "pendingRuntimeRequests">,
): ReadonlyArray<PendingRequestSummary> {
  const newest = row.pendingRuntimeRequest;
  const requests = row.pendingRuntimeRequests ?? (newest ? [newest] : []);
  return requests.filter((request) => request.kind !== "auth_refresh");
}

/**
 * Whether the pending question is one the user snoozed over: it waits in the
 * snoozed thread, where a question asked since wakes it.
 */
function questionSnoozedOver(shell: ThreadSnoozeShell): boolean {
  if (!shell.hasPendingUserInput) return false;
  if (shell.snoozedAt == null || shell.pendingUserInputAt == null) return false;
  return Date.parse(shell.pendingUserInputAt) <= Date.parse(shell.snoozedAt);
}

/**
 * A snoozed thread "raises its hand" when something outranks the user's
 * snooze: the agent is blocked on them (an approval, or a question asked
 * since), or a run failed after they snoozed. A run that finished,
 * was interrupted or cancelled is not that news (upstream #22202), and
 * neither is a failure the thread already carried when it was snoozed.
 * Raising a hand never clears the server-side snooze fields; it only stops
 * the thread from classifying as snoozed.
 *
 * The MC's `HalC2.Orchestration.Settlement.snoozed?/2` decides the same
 * thing from the same row, and the two have to agree: where they differ the
 * thread reads active in the client while the MC keeps it shelved.
 */
export function threadRaisedHandWhileSnoozed(shell: ThreadSnoozeShell): boolean {
  if (shell.hasPendingApprovals) return true;
  if (shell.hasPendingUserInput && !questionSnoozedOver(shell)) return true;
  if (!threadFailed(shell)) return false;
  // A failure the user never snoozed over.
  if (shell.snoozedAt == null) return true;
  const snoozedAt = Date.parse(shell.snoozedAt);
  const latestRun = latestRunOf(shell);
  // Only the failure a run ended on after the snooze, and only from a run
  // that was not already going before it: the user snoozed on whatever that
  // older run was doing. updatedAt moves with every metadata update, so by
  // it a rename reads as a fresh failure (upstream #30063); the run's own
  // times are the ones that say when.
  if (latestRun?.completedAt == null) return false;
  if (!(Date.parse(latestRun.completedAt) > snoozedAt)) return false;
  const beganAt = latestRun.startedAt ?? latestRun.requestedAt ?? null;
  return beganAt == null || Date.parse(beganAt) > snoozedAt;
}

/**
 * A thread may be snoozed unless an approval waits on the user (hiding it
 * defeats the request) or a turn start is queued (a message no turn has
 * adopted yet is invisible pending work the same way it is for settle). A
 * question may be snoozed over: it waits in the thread. So may a running
 * session: snooze only affects visibility, never the agent. Client-side twin of the server
 * invariants so the UI can reject before a round trip.
 */
export function canSnooze(
  shell: Pick<
    ThreadSnoozeShell,
    | "hasPendingApprovals"
    | "latestUserMessageAt"
    | "latestTurn"
    | "latestRun"
    | "session"
    | "runtime"
  >,
  options: { readonly now: string },
): boolean {
  if (shell.hasPendingApprovals) return false;
  if (hasQueuedTurnStart(shell, options)) return false;
  return true;
}

/**
 * Snoozed resolution: hidden from the inbox while the wake time is in the
 * future and the thread has not raised its hand. Timer wakes are derived —
 * no server event fires when snoozedUntil passes; the stale fields simply
 * stop classifying as snoozed (and feed the woke indicator until the user
 * visits or re-engages).
 */
export function effectiveSnoozed(
  shell: ThreadSnoozeShell,
  options: { readonly now: string },
): boolean {
  if (shell.snoozedUntil == null) return false;
  const wakeAtMs = Date.parse(shell.snoozedUntil);
  // Malformed data never hides a thread.
  if (Number.isNaN(wakeAtMs)) return false;
  if (wakeAtMs <= Date.parse(options.now)) return false;
  return !threadRaisedHandWhileSnoozed(shell);
}

/**
 * When a previously-snoozed thread woke, or null if it never snoozed / is
 * still snoozed. Used for the "Woke" indicator: the thread reappears in its
 * original sort position (the inbox sort is deliberately static), so the
 * wake signal has to carry the weight. Compare against the client's
 * lastVisitedAt — visiting clears the indicator like it clears unread.
 *
 * Timer wakes report the wake time itself; raised-hand wakes report the
 * triggering timestamp so a visit BEFORE the early wake doesn't suppress
 * the indicator.
 */
export function threadWokeAt(
  shell: ThreadSnoozeShell,
  options: { readonly now: string },
): string | null {
  if (shell.snoozedUntil == null) return null;
  const wakeAtMs = Date.parse(shell.snoozedUntil);
  if (Number.isNaN(wakeAtMs)) return null;
  // An early hand-raise wake stays authoritative even after the scheduled
  // wake time passes: reporting snoozedUntil then would resurface a Woke
  // indicator the user already cleared by visiting (snoozedUntil is newer
  // than that visit's lastVisitedAt).
  if (threadRaisedHandWhileSnoozed(shell)) {
    // The run's failure comes before the question: one the user snoozed
    // over is older than the snooze and would read as already seen.
    const sinceTheSnooze = (at: string | null | undefined): at is string =>
      at != null && (shell.snoozedAt == null || Date.parse(at) > Date.parse(shell.snoozedAt));
    const ended = latestRunOf(shell)?.completedAt;
    if (threadFailed(shell) && sinceTheSnooze(ended)) return ended;
    if (shell.hasPendingUserInput && sinceTheSnooze(shell.pendingUserInputAt)) {
      return shell.pendingUserInputAt;
    }
    return (shell.runtime ?? shell.session ?? null)?.updatedAt ?? shell.snoozedAt ?? null;
  }
  // No raised hand: woke iff the timer elapsed (still-snoozed → null).
  return wakeAtMs <= Date.parse(options.now) ? shell.snoozedUntil : null;
}

const HOUR_MS = 60 * 60 * 1_000;
const MINUTE_MS = 60 * 1_000;
const WEEKDAYS = [
  "sunday",
  "monday",
  "tuesday",
  "wednesday",
  "thursday",
  "friday",
  "saturday",
] as const;

/** `after:<minutes>` or `at:<day>:<HH:MM>`: stable for one option across renders. */
export type SnoozePresetId = string;

export interface SnoozePreset {
  readonly id: SnoozePresetId;
  readonly label: string;
  /** Menu-row time column. Complements the label instead of repeating it:
      "Tomorrow" pairs with "9:00 AM", not "tomorrow 9:00 AM". */
  readonly whenLabel: string;
  /** ISO wake time. */
  readonly snoozedUntil: string;
}

function snoozeTimeOfDayLabel(date: Date, format: TimestampFormat): string {
  return date.toLocaleTimeString(undefined, {
    hour: "numeric",
    minute: "2-digit",
    ...(format === "locale" ? {} : { hour12: format === "12-hour" }),
  });
}

// Calendar-day advance instead of adding DAY_MS: fixed millisecond offsets
// land on the wrong local day across DST transitions (a spring-forward day
// is 23 hours, so 23:30 + 24h skips the whole next day).
function addSnoozeDays(base: Date, days: number): Date {
  const next = DateTime.toDate(DateTime.makeUnsafe(base));
  next.setDate(next.getDate() + days);
  return next;
}

function capitalize(word: string): string {
  return word.charAt(0).toUpperCase() + word.slice(1);
}

function unitPhrase(count: number, unit: string): string {
  return `${count} ${unit}${count === 1 ? "" : "s"}`;
}

/** How a span option reads: "In 1 hour", "In 90 minutes", "In 2 days". */
function afterLabel(minutes: number): string {
  if (minutes % (24 * 60) === 0) return `In ${unitPhrase(minutes / (24 * 60), "day")}`;
  if (minutes % 60 === 0) return `In ${unitPhrase(minutes / 60, "hour")}`;
  return `In ${unitPhrase(minutes, "minute")}`;
}

/** Days from today to the option's day: a weekday is its next one after today. */
function daysAheadFor(day: SnoozeOptionDay, now: Date): number {
  if (day === "today") return 0;
  if (day === "tomorrow") return 1;
  return (WEEKDAYS.indexOf(day) - now.getDay() + 7) % 7 || 7;
}

/** What a set-time option is called by the day it wakes on, not the day it names. */
function atLabel(day: SnoozeOptionDay, daysAhead: number, wake: Date): string {
  if (daysAhead === 0) {
    const hour = wake.getHours();
    return hour < 12 ? "This morning" : hour < 17 ? "This afternoon" : "This evening";
  }
  if (daysAhead === 1) return "Tomorrow";
  if (day === "monday") return "Next week";
  const weekday = capitalize(WEEKDAYS[wake.getDay()]!);
  return daysAhead === 7 ? `Next ${weekday}` : weekday;
}

interface ResolvedOption extends SnoozePreset {
  readonly wakeMs: number;
  readonly namesDay: boolean;
}

function resolveOption(
  option: SnoozeOption,
  now: Date,
  format: TimestampFormat,
): ResolvedOption | null {
  if (option.kind === "after") {
    const wake = DateTime.toDate(DateTime.makeUnsafe(now.getTime() + option.minutes * MINUTE_MS));
    return {
      id: `after:${option.minutes}`,
      label: afterLabel(option.minutes),
      whenLabel: snoozeTimeOfDayLabel(wake, format),
      snoozedUntil: wake.toISOString(),
      wakeMs: wake.getTime(),
      namesDay: false,
    };
  }
  const [hours, minutes] = option.time.split(":").map(Number);
  const daysAhead = daysAheadFor(option.day, now);
  const wake = addSnoozeDays(now, daysAhead);
  wake.setHours(hours!, minutes!, 0, 0);
  // A time today is only worth offering while it is more than an hour away;
  // "In 1 hour" covers anything sooner.
  if (daysAhead === 0 && wake.getTime() - now.getTime() <= HOUR_MS) return null;
  const label = atLabel(option.day, daysAhead, wake);
  return {
    id: `at:${option.day}:${option.time}`,
    label,
    whenLabel: snoozeTimeOfDayLabel(wake, format),
    snoozedUntil: wake.toISOString(),
    wakeMs: wake.getTime(),
    namesDay: label !== "Next week",
  };
}

/**
 * The "snooze until" choices for the environment's snooze options (the
 * defaults when it has none), soonest first. Options that land on the same
 * minute collapse into the first one in the user's list: on Sundays
 * "Tomorrow" and "Next week" are both Monday morning, so only "Tomorrow" is
 * offered. A choice waking on another day whose label does not say so shows
 * the weekday beside its time. Times are written in the user's `timestampFormat`.
 */
export function resolveSnoozePresets(
  now: Date,
  snoozeOptions: ReadonlyArray<SnoozeOption> = DEFAULT_SNOOZE_OPTIONS,
  timestampFormat: TimestampFormat = "locale",
): ReadonlyArray<SnoozePreset> {
  // Duplicates go in the user's order, before the sort: within a minute the
  // seconds would otherwise pick the one kept.
  const minutes = new Set<number>();
  const resolved = snoozeOptions
    .map((option) => resolveOption(option, now, timestampFormat))
    .filter((option): option is ResolvedOption => {
      if (option === null) return false;
      const minute = Math.floor(option.wakeMs / MINUTE_MS);
      if (minutes.has(minute)) return false;
      minutes.add(minute);
      return true;
    })
    .toSorted((left, right) => left.wakeMs - right.wakeMs);
  const presets: SnoozePreset[] = [];
  for (const option of resolved) {
    const wake = new Date(option.wakeMs);
    const sameDay = wake.toDateString() === now.toDateString();
    presets.push({
      id: option.id,
      label: option.label,
      whenLabel:
        sameDay || option.namesDay
          ? option.whenLabel
          : `${wake.toLocaleDateString(undefined, { weekday: "short" })} ${option.whenLabel}`,
      snoozedUntil: option.snoozedUntil,
    });
  }
  return presets;
}

/** How a snooze option reads in settings: "In 2 hours", "Monday at 18:00". */
export function snoozeOptionLabel(option: SnoozeOption): string {
  return option.kind === "after"
    ? afterLabel(option.minutes)
    : `${capitalize(option.day)} at ${option.time}`;
}

const SPAN_UNITS: Readonly<Record<string, number>> = {
  m: 1,
  min: 1,
  mins: 1,
  minute: 1,
  minutes: 1,
  h: 60,
  hour: 60,
  hours: 60,
  d: 24 * 60,
  day: 24 * 60,
  days: 24 * 60,
};

/**
 * Reads a snooze option as the user types it, the way `snoozeOptionLabel`
 * writes it: "In 2 hours", "45m", "Tomorrow at 21:00", "monday 18:00".
 * Null when it is not one, or past the longest span.
 */
export function parseSnoozeOption(text: string): SnoozeOption | null {
  const input = text.trim().toLowerCase();
  const span = /^(?:in\s+)?(\d+)\s*([a-z]+)$/.exec(input);
  if (span) {
    const unit = SPAN_UNITS[span[2]!];
    if (unit === undefined) return null;
    const minutes = Number(span[1]) * unit;
    return minutes >= 1 && minutes <= MAX_SNOOZE_OPTION_MINUTES ? { kind: "after", minutes } : null;
  }
  const at = /^([a-z]+)\s+(?:at\s+)?(\d{1,2}):(\d{2})$/.exec(input);
  if (!at) return null;
  const day = at[1] as SnoozeOptionDay;
  if (day !== "today" && day !== "tomorrow" && !(WEEKDAYS as ReadonlyArray<string>).includes(day)) {
    return null;
  }
  const hours = Number(at[2]);
  const minutes = Number(at[3]);
  if (hours > 23 || minutes > 59) return null;
  const pad = (value: number) => String(value).padStart(2, "0");
  return { kind: "at", day, time: `${pad(hours)}:${pad(minutes)}` };
}

/**
 * Compact "wakes in" label for snoozed rows: "2h", "18h", "3d". Minutes
 * round up so a snooze never reads "0m" while still hidden. Shared by web
 * and mobile so the same wake time never reads differently per client.
 */
export function snoozeWakeLabel(snoozedUntil: string, options: { readonly now: string }): string {
  const wakeMs = Date.parse(snoozedUntil);
  const nowMs = Date.parse(options.now);
  if (Number.isNaN(wakeMs) || Number.isNaN(nowMs)) return "now";
  const remainingMs = wakeMs - nowMs;
  if (remainingMs <= 0) return "now";
  if (remainingMs < HOUR_MS) return `${Math.max(1, Math.ceil(remainingMs / 60_000))}m`;
  if (remainingMs < DAY_MS) return `${Math.ceil(remainingMs / HOUR_MS)}h`;
  return `${Math.ceil(remainingMs / DAY_MS)}d`;
}

export type CustomSnoozeInput =
  | { readonly mode: "date"; readonly date: string; readonly time: string }
  | {
      readonly mode: "duration";
      readonly amount: string;
      readonly unit: "minutes" | "hours" | "days";
    };

/** Resolve local calendar input or elapsed time, rejecting past and invalid dates. */
export function resolveCustomSnooze(input: CustomSnoozeInput, now: Date): string | null {
  let wake: Date;
  if (input.mode === "duration") {
    const amount = Number(input.amount);
    if (!Number.isFinite(amount) || amount <= 0) return null;
    const unitMs = { minutes: 60_000, hours: HOUR_MS, days: 24 * HOUR_MS }[input.unit];
    wake = new Date(now.getTime() + amount * unitMs);
  } else {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(input.date) || !/^\d{2}:\d{2}$/.test(input.time)) return null;
    wake = new Date(`${input.date}T${input.time}:00`);
    // Reject rolled-over dates and nonexistent local times during DST changes.
    if (localSnoozeDate(wake) !== input.date || localSnoozeTime(wake) !== input.time) return null;
  }
  return Number.isFinite(wake.getTime()) && wake.getTime() > now.getTime()
    ? wake.toISOString()
    : null;
}

export function localSnoozeDate(date: Date): string {
  return `${String(date.getFullYear()).padStart(4, "0")}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
}

export function localSnoozeTime(date: Date): string {
  return `${String(date.getHours()).padStart(2, "0")}:${String(date.getMinutes()).padStart(2, "0")}`;
}
