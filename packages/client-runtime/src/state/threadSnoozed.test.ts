// @effect-diagnostics globalDate:off -- Tests exercise local calendar snooze boundaries.
import { ThreadId } from "@hal-c2/contracts";
import { DEFAULT_SNOOZE_OPTIONS, TurnId } from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import {
  canSnooze,
  effectiveSnoozed,
  hasQueuedTurnStart,
  parseSnoozeOption,
  resolveSnoozePresets,
  snoozeOptionLabel,
  snoozeWakeLabel,
  threadRaisedHandWhileSnoozed,
  threadWokeAt,
  type ThreadSnoozeShell,
} from "./threadSettled.ts";
import type { OrchestrationThreadShell } from "@hal-c2/contracts";

const NOW = "2026-04-10T12:00:00.000Z";
const SNOOZED_AT = "2026-04-10T09:00:00.000Z";
const FUTURE_WAKE = "2026-04-11T09:00:00.000Z";
const PAST_WAKE = "2026-04-10T10:00:00.000Z";

function localDate(year: number, month: number, day: number, hour: number, minute = 0): Date {
  return new Date(year, month - 1, day, hour, minute, 0, 0);
}

function makeShell(input: {
  readonly snoozedUntil?: string | null;
  readonly snoozedAt?: string | null;
  readonly sessionStatus?: "starting" | "running" | "ready" | "error";
  readonly pending?: "approval" | "user-input";
  readonly askedAt?: string;
  readonly turnState?: "completed" | "error";
  readonly turnStartedAt?: string | null;
  readonly turnCompletedAt?: string | null;
}): ThreadSnoozeShell {
  const threadId = ThreadId.make("thread-1");
  return {
    snoozedUntil: input.snoozedUntil ?? null,
    snoozedAt: input.snoozedAt ?? (input.snoozedUntil != null ? SNOOZED_AT : null),
    hasPendingApprovals: input.pending === "approval",
    hasPendingUserInput: input.pending === "user-input",
    ...(input.askedAt === undefined ? {} : { pendingUserInputAt: input.askedAt }),
    session:
      input.sessionStatus === undefined
        ? null
        : {
            threadId,
            status: input.sessionStatus,
            providerName: "Codex",
            runtimeMode: "full-access",
            activeTurnId: null,
            lastError: input.sessionStatus === "error" ? "boom" : null,
            updatedAt: "2026-04-10T11:00:00.000Z",
          },
    latestTurn:
      input.turnCompletedAt === undefined
        ? null
        : {
            turnId: TurnId.make("turn-1"),
            state: input.turnState === "error" ? "error" : "completed",
            requestedAt: SNOOZED_AT,
            startedAt: input.turnStartedAt ?? null,
            completedAt: input.turnCompletedAt,
            assistantMessageId: null,
          },
  };
}

type QueuedTurnShell = Pick<
  OrchestrationThreadShell,
  "latestUserMessageAt" | "latestTurn" | "session"
>;

function makeQueuedTurnShell(overrides: Partial<QueuedTurnShell> = {}): QueuedTurnShell {
  return { latestUserMessageAt: null, latestTurn: null, session: null, ...overrides };
}

describe("effectiveSnoozed", () => {
  it("hides a thread whose wake time is in the future", () => {
    expect(effectiveSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE }), { now: NOW })).toBe(true);
  });

  it("stops classifying as snoozed once the wake time passes (timer wake, no event)", () => {
    expect(effectiveSnoozed(makeShell({ snoozedUntil: PAST_WAKE }), { now: NOW })).toBe(false);
  });

  it("never snoozes a thread with no snooze state", () => {
    expect(effectiveSnoozed(makeShell({}), { now: NOW })).toBe(false);
  });

  it("never hides on malformed wake data", () => {
    expect(effectiveSnoozed(makeShell({ snoozedUntil: "not-a-date" }), { now: NOW })).toBe(false);
  });

  it("wakes early when the agent is blocked on the user", () => {
    expect(
      effectiveSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "approval" }), {
        now: NOW,
      }),
    ).toBe(false);
    expect(
      effectiveSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "user-input" }), {
        now: NOW,
      }),
    ).toBe(false);
  });

  it("stays snoozed over a question asked before the snooze, and wakes on a newer one", () => {
    const asked = (askedAt: string) =>
      effectiveSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "user-input", askedAt }), {
        now: NOW,
      });
    expect(asked("2026-04-10T08:59:00.000Z")).toBe(true);
    expect(asked(SNOOZED_AT)).toBe(true);
    expect(asked("2026-04-10T09:00:01.000Z")).toBe(false);
    expect(asked("not-a-date")).toBe(false);
  });

  it("wakes on an approval that waits beside a question snoozed over", () => {
    const row = {
      ...makeShell({
        snoozedUntil: FUTURE_WAKE,
        pending: "user-input",
        askedAt: "2026-04-10T08:59:00.000Z",
      }),
      hasPendingApprovals: true,
    };
    expect(threadRaisedHandWhileSnoozed(row)).toBe(true);
    expect(effectiveSnoozed(row, { now: NOW })).toBe(false);
  });

  it("stays snoozed while the session keeps working — snooze never pauses the agent", () => {
    expect(
      effectiveSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, sessionStatus: "running" }), {
        now: NOW,
      }),
    ).toBe(true);
  });
});

const BEFORE_SNOOZE = "2026-04-10T08:30:00.000Z";
const BEGAN = "2026-04-10T09:10:00.000Z";
const AFTER_SNOOZE = "2026-04-10T09:30:00.000Z";
/** Every run in the table puts its session's status edge here. */
const UPDATED = "2026-04-10T11:00:00.000Z";

interface WakeCase {
  readonly name: string;
  readonly run?: {
    readonly state: "completed" | "error" | "running";
    readonly startedAt?: string;
    readonly completedAt?: string;
  };
  readonly request?: {
    readonly kind: "approval" | "user-input" | "auth-refresh";
    readonly askedAt?: string;
  };
  readonly snoozedAt?: string | null;
  readonly wakes: boolean;
  readonly wokeAt: string | null;
}

function wakeShell(wake: WakeCase): ThreadSnoozeShell {
  const run = wake.run;
  return {
    snoozedUntil: FUTURE_WAKE,
    snoozedAt: wake.snoozedAt === undefined ? SNOOZED_AT : wake.snoozedAt,
    // An auth_refresh is the runtime's own errand: the shell drops it from
    // both flags, as the MC's rule drops it from what needs the user.
    hasPendingApprovals: wake.request?.kind === "approval",
    hasPendingUserInput: wake.request?.kind === "user-input",
    ...(wake.request?.askedAt === undefined ? {} : { pendingUserInputAt: wake.request.askedAt }),
    session:
      run === undefined
        ? null
        : {
            threadId: ThreadId.make("thread-1"),
            status: run.state === "error" ? "error" : run.state === "running" ? "running" : "ready",
            providerName: "Codex",
            runtimeMode: "full-access",
            activeTurnId: null,
            lastError: null,
            updatedAt: UPDATED,
          },
    latestTurn:
      run === undefined
        ? null
        : {
            turnId: TurnId.make("turn-1"),
            state:
              run.state === "error" ? "error" : run.state === "running" ? "running" : "completed",
            requestedAt: run.startedAt ?? null,
            startedAt: run.startedAt ?? null,
            completedAt: run.completedAt ?? null,
            assistantMessageId: null,
          },
  };
}

/**
 * What wakes a snoozed thread early, row by row. The client has to answer
 * what the MC's `HalC2.Orchestration.Settlement.snoozed?/2` answers for the
 * same row: where the two differ the thread reads active in the client
 * while the MC keeps it shelved. The same table runs over the desktop's
 * copy of the rule in apps/desktop/shell/src/sidebar_model/tests.rs.
 *
 * Upstream #22202: a run that finished is not news the snooze has to end
 * for. Upstream #30063: the row's updatedAt moves with every rename and
 * sync, so only the run's own times say when it failed.
 */
const WAKE_TABLE: ReadonlyArray<WakeCase> = [
  { name: "a quiet snooze", wakes: false, wokeAt: null },
  {
    name: "a run that finished after it",
    run: { state: "completed", startedAt: BEGAN, completedAt: AFTER_SNOOZE },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a run that finished before it",
    run: { state: "completed", startedAt: BEFORE_SNOOZE, completedAt: BEFORE_SNOOZE },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a run that began after it and failed",
    run: { state: "error", startedAt: BEGAN, completedAt: AFTER_SNOOZE },
    wakes: true,
    wokeAt: AFTER_SNOOZE,
  },
  {
    name: "a failure from a run that was already going",
    run: { state: "error", startedAt: BEFORE_SNOOZE, completedAt: AFTER_SNOOZE },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a failure the run never stamped an end on",
    run: { state: "error", startedAt: BEGAN },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a failure with no times of its own",
    run: { state: "error" },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a failure with nothing snoozed over it",
    run: { state: "error", startedAt: BEGAN, completedAt: AFTER_SNOOZE },
    snoozedAt: null,
    wakes: true,
    wokeAt: AFTER_SNOOZE,
  },
  {
    name: "an approval",
    run: { state: "running", startedAt: BEGAN },
    request: { kind: "approval", askedAt: AFTER_SNOOZE },
    wakes: true,
    wokeAt: UPDATED,
  },
  {
    name: "a question asked after it",
    run: { state: "running", startedAt: BEGAN },
    request: { kind: "user-input", askedAt: AFTER_SNOOZE },
    wakes: true,
    wokeAt: AFTER_SNOOZE,
  },
  {
    name: "a question the user snoozed over",
    run: { state: "running", startedAt: BEGAN },
    request: { kind: "user-input", askedAt: BEFORE_SNOOZE },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a question with no time",
    run: { state: "running", startedAt: BEGAN },
    request: { kind: "user-input" },
    wakes: true,
    wokeAt: UPDATED,
  },
  {
    name: "a refresh of the provider's credentials",
    run: { state: "running", startedAt: BEGAN },
    request: { kind: "auth-refresh", askedAt: AFTER_SNOOZE },
    wakes: false,
    wokeAt: null,
  },
  {
    name: "a failure under a question snoozed over",
    run: { state: "error", startedAt: BEGAN, completedAt: AFTER_SNOOZE },
    request: { kind: "user-input", askedAt: BEFORE_SNOOZE },
    wakes: true,
    wokeAt: AFTER_SNOOZE,
  },
  {
    name: "a run still going",
    run: { state: "running", startedAt: BEGAN },
    wakes: false,
    wokeAt: null,
  },
];

describe("what wakes a snoozed thread", () => {
  for (const wake of WAKE_TABLE) {
    it(`${wake.name}: ${wake.wakes ? "wakes it" : "leaves it snoozed"}`, () => {
      const shell = wakeShell(wake);
      expect(threadRaisedHandWhileSnoozed(shell)).toBe(wake.wakes);
      expect(effectiveSnoozed(shell, { now: NOW })).toBe(!wake.wakes);
      expect(threadWokeAt(shell, { now: NOW })).toBe(wake.wokeAt);
    });
  }
});

describe("threadRaisedHandWhileSnoozed", () => {
  it("is false for a quiet snoozed thread", () => {
    expect(threadRaisedHandWhileSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE }))).toBe(false);
  });

  it("is true for approvals, input, and failures", () => {
    expect(
      threadRaisedHandWhileSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "approval" })),
    ).toBe(true);
    expect(
      threadRaisedHandWhileSnoozed(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "user-input" })),
    ).toBe(true);
    expect(
      threadRaisedHandWhileSnoozed(
        makeShell({
          snoozedUntil: FUTURE_WAKE,
          sessionStatus: "error",
          turnState: "error",
          turnStartedAt: "2026-04-10T09:10:00.000Z",
          turnCompletedAt: "2026-04-10T10:30:00.000Z",
        }),
      ),
    ).toBe(true);
  });
});

describe("canSnooze", () => {
  it("allows snoozing quiet and working threads alike", () => {
    expect(canSnooze({ ...makeShell({}), latestUserMessageAt: null }, { now: NOW })).toBe(true);
    expect(
      canSnooze(
        { ...makeShell({ sessionStatus: "running" }), latestUserMessageAt: null },
        { now: NOW },
      ),
    ).toBe(true);
  });

  it("refuses a waiting approval, not a waiting question", () => {
    expect(
      canSnooze({ ...makeShell({ pending: "approval" }), latestUserMessageAt: null }, { now: NOW }),
    ).toBe(false);
    expect(
      canSnooze(
        { ...makeShell({ pending: "user-input" }), latestUserMessageAt: null },
        { now: NOW },
      ),
    ).toBe(true);
  });

  it("refuses a queued turn start — same invisible-pending-work rule as settle", () => {
    // Fresh user message, no turn has adopted it, within the grace window.
    expect(
      canSnooze(
        { ...makeShell({}), latestUserMessageAt: "2026-04-10T11:59:30.000Z" },
        { now: NOW },
      ),
    ).toBe(false);
    // Outside the grace window the message is stale data, not queued work.
    expect(
      canSnooze(
        { ...makeShell({}), latestUserMessageAt: "2026-04-10T11:00:00.000Z" },
        { now: NOW },
      ),
    ).toBe(true);
  });
});

describe("hasQueuedTurnStart", () => {
  it("expires queued state after two minutes", () => {
    const thread = makeQueuedTurnShell({
      latestUserMessageAt: "2026-04-10T11:57:59.000Z",
    });
    expect(hasQueuedTurnStart(thread, { now: NOW })).toBe(false);
  });

  it("clears queued state when a turn adopts the message or the session fails", () => {
    const messageAt = "2026-04-10T11:59:00.000Z";
    const adopted = makeQueuedTurnShell({
      latestUserMessageAt: messageAt,
      latestTurn: {
        turnId: TurnId.make("turn-adopted"),
        state: "running",
        requestedAt: messageAt,
        startedAt: null,
        completedAt: null,
        assistantMessageId: null,
      },
    });
    const failed = makeQueuedTurnShell({
      latestUserMessageAt: messageAt,
      session: {
        threadId: ThreadId.make("thread-failed"),
        status: "error",
        providerName: "Codex",
        runtimeMode: "full-access",
        activeTurnId: null,
        lastError: "failed",
        updatedAt: NOW,
      },
    });
    expect(hasQueuedTurnStart(adopted, { now: NOW })).toBe(false);
    expect(hasQueuedTurnStart(failed, { now: NOW })).toBe(false);
  });

  it("bounds future client clock skew", () => {
    const farAhead = makeQueuedTurnShell({
      latestUserMessageAt: "2026-04-10T12:03:00.000Z",
    });
    const slightlyAhead = makeQueuedTurnShell({
      latestUserMessageAt: "2026-04-10T12:01:00.000Z",
    });
    expect(hasQueuedTurnStart(farAhead, { now: NOW })).toBe(false);
    expect(hasQueuedTurnStart(slightlyAhead, { now: NOW })).toBe(true);
  });
});

describe("threadWokeAt", () => {
  it("is null for never-snoozed and still-snoozed threads", () => {
    expect(threadWokeAt(makeShell({}), { now: NOW })).toBe(null);
    expect(threadWokeAt(makeShell({ snoozedUntil: FUTURE_WAKE }), { now: NOW })).toBe(null);
  });

  it("reports the wake time for a timer wake", () => {
    expect(threadWokeAt(makeShell({ snoozedUntil: PAST_WAKE }), { now: NOW })).toBe(PAST_WAKE);
  });

  it("reports the end of the run an early failure wake came from", () => {
    expect(
      threadWokeAt(
        makeShell({
          snoozedUntil: FUTURE_WAKE,
          sessionStatus: "error",
          turnState: "error",
          turnStartedAt: "2026-04-10T09:10:00.000Z",
          turnCompletedAt: "2026-04-10T10:30:00.000Z",
        }),
        { now: NOW },
      ),
    ).toBe("2026-04-10T10:30:00.000Z");
  });

  it("falls back to session activity for a wake with no time of its own", () => {
    // Nothing but the snooze itself to go by.
    expect(
      threadWokeAt(makeShell({ snoozedUntil: FUTURE_WAKE, pending: "approval" }), {
        now: NOW,
      }),
    ).toBe(SNOOZED_AT);
    expect(
      threadWokeAt(
        makeShell({ snoozedUntil: FUTURE_WAKE, pending: "approval", sessionStatus: "running" }),
        {
          now: NOW,
        },
      ),
    ).toBe("2026-04-10T11:00:00.000Z");
  });

  it("keeps the early wake authoritative after the scheduled time passes", () => {
    // Woke early at 10:30 via run-completed; the scheduled wake (PAST_WAKE
    // 10:00 relative to a later now) has ALSO passed. Reporting the
    // scheduled time would resurface a Woke pill the user already cleared
    // by visiting between the early wake and now.
    expect(
      threadWokeAt(
        makeShell({
          snoozedUntil: PAST_WAKE,
          turnState: "error",
          turnStartedAt: "2026-04-10T09:10:00.000Z",
          turnCompletedAt: "2026-04-10T09:30:00.000Z",
        }),
        { now: NOW },
      ),
    ).toBe("2026-04-10T09:30:00.000Z");
  });
});

describe("snoozeWakeLabel", () => {
  const now = "2026-06-02T00:00:00.000Z";

  it("formats remaining time coarsely, rounding up", () => {
    expect(snoozeWakeLabel("2026-06-02T00:30:00.000Z", { now })).toBe("30m");
    expect(snoozeWakeLabel("2026-06-02T01:30:00.000Z", { now })).toBe("2h");
    expect(snoozeWakeLabel("2026-06-03T02:00:00.000Z", { now })).toBe("2d");
  });

  it("never reads zero or negative while still snoozed", () => {
    expect(snoozeWakeLabel("2026-06-02T00:00:30.000Z", { now })).toBe("1m");
    expect(snoozeWakeLabel("2026-06-01T23:59:59.000Z", { now })).toBe("now");
    expect(snoozeWakeLabel("not-a-date", { now })).toBe("now");
    expect(snoozeWakeLabel("2026-06-02T09:00:00.000Z", { now: "bad" })).toBe("now");
  });
});

describe("resolveSnoozePresets", () => {
  // 2026-04-08 is a Wednesday, 2026-08-30 a Sunday.
  const labels = (presets: ReadonlyArray<{ readonly label: string }>) =>
    presets.map((preset) => preset.label);

  it("writes the wake times in the time format the caller names", () => {
    const evening = [{ kind: "at", day: "today", time: "18:00" }] as const;
    const when = (format: "12-hour" | "24-hour") =>
      resolveSnoozePresets(localDate(2026, 4, 8, 10), evening, format)[0]?.whenLabel;

    expect(when("24-hour")).toBe("18:00");
    expect(when("12-hour")).toMatch(/^6:00\sPM$/);
  });

  it("offers the five default choices, soonest first", () => {
    const presets = resolveSnoozePresets(localDate(2026, 4, 8, 10));
    expect(labels(presets)).toEqual([
      "In 1 hour",
      "In 3 hours",
      "This evening",
      "Tomorrow",
      "Next week",
    ]);
    expect(presets[1]!.snoozedUntil).toBe(localDate(2026, 4, 8, 13).toISOString());
    expect(presets[2]!.snoozedUntil).toBe(localDate(2026, 4, 8, 18).toISOString());
    expect(presets[3]!.snoozedUntil).toBe(localDate(2026, 4, 9, 9).toISOString());
    expect(presets[4]!.snoozedUntil).toBe(localDate(2026, 4, 13, 9).toISOString());
  });

  it("drops a time today once it is near or past", () => {
    expect(labels(resolveSnoozePresets(localDate(2026, 4, 8, 17, 30)))).toEqual([
      "In 1 hour",
      "In 3 hours",
      "Tomorrow",
      "Next week",
    ]);
    const evening = [{ kind: "at", day: "today", time: "18:00" }] as const;
    expect(resolveSnoozePresets(localDate(2026, 4, 8, 19), evening)).toEqual([]);
  });

  it("offers the user's own options, soonest first", () => {
    const presets = resolveSnoozePresets(localDate(2026, 4, 8, 10), [
      { kind: "at", day: "monday", time: "18:00" },
      { kind: "after", minutes: 120 },
      { kind: "at", day: "tomorrow", time: "21:00" },
    ]);
    expect(presets.map((preset) => preset.snoozedUntil)).toEqual([
      localDate(2026, 4, 8, 12).toISOString(),
      localDate(2026, 4, 9, 21).toISOString(),
      localDate(2026, 4, 13, 18).toISOString(),
    ]);
    expect(labels(presets)).toEqual(["In 2 hours", "Tomorrow", "Next week"]);
  });

  it("names a choice for the day it wakes on", () => {
    const sunday = localDate(2026, 8, 30, 10);
    expect(
      labels(resolveSnoozePresets(sunday, [{ kind: "at", day: "monday", time: "18:00" }])),
    ).toEqual(["Tomorrow"]);
    expect(
      labels(
        resolveSnoozePresets(localDate(2026, 4, 8, 7), [
          { kind: "at", day: "today", time: "11:00" },
          { kind: "at", day: "today", time: "14:00" },
          { kind: "at", day: "friday", time: "09:00" },
          { kind: "at", day: "wednesday", time: "09:00" },
        ]),
      ),
    ).toEqual(["This morning", "This afternoon", "Friday", "Next Wednesday"]);
  });

  it("offers one choice where two wake at the same minute", () => {
    const sunday = resolveSnoozePresets(localDate(2026, 8, 30, 7, 1));
    expect(labels(sunday)).toEqual(["In 1 hour", "In 3 hours", "This evening", "Tomorrow"]);
    expect(new Date(sunday[3]!.snoozedUntil).getDay()).toBe(1);

    const eight = resolveSnoozePresets(localDate(2026, 4, 8, 10), [
      ...DEFAULT_SNOOZE_OPTIONS,
      { kind: "after", minutes: 8 * 60 },
    ]);
    expect(eight.filter((preset) => new Date(preset.snoozedUntil).getHours() === 18)).toHaveLength(
      1,
    );
  });

  it("keeps the first in the user's list where two wake at the same minute", () => {
    // At 10:00:30 "In 2 hours" wakes at 12:00:30, after "Today at 12:00" by the clock but in
    // the same minute; it comes first in the list, so it is the one offered.
    const now = new Date(2026, 3, 8, 10, 0, 30);
    const presets = resolveSnoozePresets(now, [
      { kind: "after", minutes: 120 },
      { kind: "at", day: "today", time: "12:00" },
    ]);
    expect(presets.map((preset) => preset.id)).toEqual(["after:120"]);
  });

  it("moves a time a daylight saving change skips on by the change, as every client does", () => {
    // Lord Howe Island jumps half an hour, 02:00 to 02:30, on 4 October 2026: 02:15 is
    // 02:45, not the next whole hour (sidebar_model.rs pins the same on desktop and phone).
    const zone = process.env.TZ;
    process.env.TZ = "Australia/Lord_Howe";
    try {
      const [tomorrow] = resolveSnoozePresets(new Date(2026, 9, 3, 12), [
        { kind: "at", day: "tomorrow", time: "02:15" },
      ]);
      expect(tomorrow!.snoozedUntil).toBe("2026-10-03T15:45:00.000Z");
    } finally {
      if (zone === undefined) delete process.env.TZ;
      else process.env.TZ = zone;
    }
  });

  it("shows the weekday beside a time on another day the label does not name", () => {
    const presets = resolveSnoozePresets(localDate(2026, 4, 8, 22), [
      { kind: "after", minutes: 180 },
      { kind: "at", day: "tomorrow", time: "09:00" },
    ]);
    expect(presets[0]!.whenLabel.startsWith("Thu")).toBe(true);
    expect(presets[1]!.whenLabel.startsWith("Thu")).toBe(false);
  });
});

describe("snooze option text", () => {
  it("reads back what it writes", () => {
    for (const option of [
      ...DEFAULT_SNOOZE_OPTIONS,
      { kind: "after", minutes: 90 },
      { kind: "after", minutes: 2 * 24 * 60 },
    ] as const) {
      expect(parseSnoozeOption(snoozeOptionLabel(option))).toEqual(option);
    }
    expect(snoozeOptionLabel({ kind: "at", day: "monday", time: "18:00" })).toBe("Monday at 18:00");
  });

  it("takes short forms and refuses what is not an option", () => {
    expect(parseSnoozeOption("45m")).toEqual({ kind: "after", minutes: 45 });
    expect(parseSnoozeOption("friday 8:30")).toEqual({ kind: "at", day: "friday", time: "08:30" });
    expect(parseSnoozeOption("In 31 days")).toBeNull();
    expect(parseSnoozeOption("0 minutes")).toBeNull();
    expect(parseSnoozeOption("Someday at 10:00")).toBeNull();
    expect(parseSnoozeOption("Today at 24:00")).toBeNull();
    expect(parseSnoozeOption("soon")).toBeNull();
  });
});
