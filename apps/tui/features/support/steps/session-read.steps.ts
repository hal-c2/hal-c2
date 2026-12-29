// A host slow to describe the user's session (connections/connection-health.feature).
//
// In the terminal the session decides one setting: whether the Updates page may
// start a server update (`server.updateServer` needs the session's scopes). So
// "settings" here is that page, and "changeable" is its server row offering the
// update. The client reads the session through `readSession` (src/sessionRead.ts),
// whose waits run on this file's clock, never a real one.
import { expect } from "bun:test";

import { memoryMutedThreads } from "../../../src/host/mutedThreads.ts";
import { SESSION_WAITS_MS, type SessionTimers } from "../../../src/sessionRead.ts";
import { step } from "../../steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  mc,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { elapse, type ReconnectWorld, useManualTimers } from "../reconnectWorld.ts";
import { settle } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

/** Timers that fire only when a step moves the clock on. */
class StepClock implements SessionTimers {
  private now = 0;
  private nextId = 1;
  private readonly timers = new Map<number, { due: number; run: () => void }>();

  readonly set = (run: () => void, ms: number) => {
    const id = this.nextId++;
    this.timers.set(id, { due: this.now + ms, run });
    return id;
  };

  readonly clear = (handle: unknown) => {
    this.timers.delete(handle as number);
  };

  /** How long until the next timer fires, or null when none waits. */
  pending(): number | null {
    let next: number | null = null;
    for (const { due } of this.timers.values()) next = next === null ? due : Math.min(next, due);
    return next === null ? null : next - this.now;
  }

  /** Move on `ms`, firing every timer that comes due on the way, in order. */
  advance(ms: number): void {
    const until = this.now + ms;
    for (;;) {
      const due = [...this.timers.entries()]
        .filter(([, timer]) => timer.due <= until)
        .toSorted(([, a], [, b]) => a.due - b.due)[0];
      if (!due) break;
      this.timers.delete(due[0]);
      this.now = due[1].due;
      due[1].run();
    }
    this.now = until;
  }
}

interface SessionWorld extends SettingsWorld, ReconnectWorld {
  /** What the page said while the session could not be read. */
  whileFailing?: string[];
  sessionClock?: StepClock;
  /** How long the environment takes to describe the session, in ms. */
  sessionTakesMs?: number;
}

const APP_VERSION = "1.4.0";
const UPDATE_ROW = "This machine 1.3.0 → 1.4.0 · Update server";
const UPDATE_ENDED = "1.4.0 cannot run on this machine.";
const UNDESCRIBED =
  "This environment did not describe your session within 60 seconds. It is asked again every 30 seconds while this page is open.";
const REFUSED =
  "This environment refused to describe your session: This session may not be described. It is asked again every 30 seconds while this page is open.";

const clock = (ctx: SessionWorld) => ctx.sessionClock!;

/** Hold the environment's answers; the host is not idle while they are out. */
function hold(ctx: SessionWorld): void {
  mc(ctx).session.hold = true;
  ctx.held = (ctx.held ?? 0) + 1;
}

/** Answer every ask that is still out, and stop holding. */
function answer(ctx: SessionWorld): void {
  mc(ctx).session.hold = false;
  mc(ctx).answerSessions();
  ctx.held = (ctx.held ?? 1) - 1;
}
const asked = (ctx: SessionWorld) => mc(ctx).session.asked;

async function openUpdates(ctx: SessionWorld): Promise<void> {
  await connected(ctx);
  await runPaletteCommand(ctx, "Updates");
  expect(sectionState(ctx).id).toBe("updates");
}

async function reopenUpdates(ctx: SessionWorld): Promise<void> {
  ctx.host!.dispatch("section.close");
  await settle(ctx);
  await runPaletteCommand(ctx, "Updates");
}

/** The server row offers the update and says nothing is wrong with the session. */
async function expectChangeable(ctx: SessionWorld, when: string): Promise<void> {
  const pane = await paneWords(ctx);
  expect(pane, when).toContain(UPDATE_ROW);
  expect(pane, when).not.toContain("Update unavailable");
  expect(pane, when).not.toContain("describe your session");
}

async function expectFailure(ctx: SessionWorld, failure: string): Promise<void> {
  const pane = await paneWords(ctx);
  expect(pane).toContain("This machine 1.3.0 → 1.4.0 · Update unavailable");
  expect(pane).toContain(failure);
}

/** This machine runs a server behind the app, which it updates as a service. */
function serverBehind(ctx: SessionWorld): void {
  ctx.hostOptions = {
    dismissedUpdates: memoryMutedThreads(),
    ...ctx.hostOptions,
    appVersion: APP_VERSION,
  };
  const local = fixture(ctx).local;
  local.serverVersion = "1.3.0";
  local.capabilities = { serverSelfUpdate: "boot-service" };
}

step(
  "the environment takes {int} seconds to describe the user's session",
  (ctx: SessionWorld, seconds: number) => {
    serverBehind(ctx);
    // The update ends at once, with the machine still behind: one under way would be waited
    // for, and not offered again to the page this scenario opens next.
    mc(ctx).on("server.updateServer", () => {
      throw new Error(UPDATE_ENDED);
    });
    ctx.sessionClock = new StepClock();
    ctx.sessionTakesMs = seconds * 1000;
    mc(ctx).session.timers = ctx.sessionClock;
    hold(ctx);
  },
);

step("the user opens settings", async (ctx: SessionWorld) => {
  await connected(ctx);
  // The connection asked already, for the update notice; opening the page asks too.
  const before = asked(ctx);
  await openUpdates(ctx);
  expect(asked(ctx)).toBe(before + 1);
});

step(
  "the client asks again with a longer wait, up to {int} seconds",
  async (ctx: SessionWorld, most: number) => {
    const takes = ctx.sessionTakesMs!;
    // Every reader still waiting asks again when its wait runs out.
    const readers = asked(ctx);
    let waited = 0;
    let last = 0;
    for (let attempt = 0; attempt < SESSION_WAITS_MS.length; attempt += 1) {
      const wait = clock(ctx).pending();
      expect(wait, `attempt ${attempt + 1} is waited for`).not.toBeNull();
      expect(wait!).toBeGreaterThan(last);
      expect(wait!).toBeLessThanOrEqual(most * 1000);
      // Changeable all the while.
      await expectChangeable(ctx, `${waited} ms in`);
      if (waited + wait! > takes) break;
      clock(ctx).advance(wait!);
      waited += wait!;
      last = wait!;
      expect(asked(ctx), `asked again after ${waited} ms`).toBe(readers * (attempt + 2));
    }
    expect(last, "the session was not asked for again").toBeGreaterThan(0);
    // The answer, when the host gives it.
    clock(ctx).advance(takes - waited);
    answer(ctx);
    await settle(ctx);
    expect(clock(ctx).pending(), "the read settled").toBeNull();
  },
);

step("settings stay changeable once the session arrives", async (ctx: SessionWorld) => {
  await expectChangeable(ctx, "once the session arrived");
  await chooseRow(ctx, "This machine");
  expect(mc(ctx).callsTo("server.updateServer")).toHaveLength(1);
  expect(await paneWords(ctx)).toContain(`This machine update failed: ${UPDATE_ENDED}`);
});

step(
  "only a session that is still unanswered after {int} seconds, or refused, is reported as a failure",
  async (ctx: SessionWorld, most: number) => {
    // Opening the page again asks again: an environment that never answers.
    hold(ctx);
    const before = asked(ctx);
    await reopenUpdates(ctx);
    await expectChangeable(ctx, "on opening");
    expect(asked(ctx)).toBe(before + 1);
    let last = 0;
    for (let attempt = 0; attempt < SESSION_WAITS_MS.length; attempt += 1) {
      const wait = clock(ctx).pending();
      expect(wait, `attempt ${attempt + 1} is waited for`).not.toBeNull();
      expect(wait!).toBeGreaterThan(last);
      last = wait!;
      // Not a failure until the last wait has run out.
      clock(ctx).advance(wait! - 1);
      await expectChangeable(ctx, `${wait! - 1} ms into attempt ${attempt + 1}`);
      clock(ctx).advance(1);
      if (attempt + 1 < SESSION_WAITS_MS.length) expect(asked(ctx)).toBe(before + attempt + 2);
      else expect(wait).toBe(most * 1000);
    }
    expect(clock(ctx).pending(), "nothing is asked after the last wait").toBeNull();
    expect(asked(ctx)).toBe(before + SESSION_WAITS_MS.length);
    await settle(ctx);
    await expectFailure(ctx, UNDESCRIBED);
    // The ones still out answer too late to count; a refusal is a failure at once.
    mc(ctx).session.refusal = "This session may not be described.";
    answer(ctx);
    const failed = asked(ctx);
    await reopenUpdates(ctx);
    expect(asked(ctx)).toBe(failed + 1);
    await settle(ctx);
    await expectFailure(ctx, REFUSED);
    expect(clock(ctx).pending(), "a refused session is not asked for again").toBeNull();
    // Once it answers, the update can start again.
    mc(ctx).session.refusal = null;
    await reopenUpdates(ctx);
    await settle(ctx);
    await expectChangeable(ctx, "once it answered");
  },
);

// --- A check that fails while the connection is up (settings/connections.feature) ----
//
// What the terminal shows of the session's permissions is what they mean for updating this
// machine: the server row offers the update, or names the permissions that are missing.

step("the user's environment reconnects", async (ctx: SessionWorld) => {
  serverBehind(ctx);
  useManualTimers(ctx);
  mc(ctx).sessionScopes = ["orchestration:read", "orchestration:operate", "access:write"];
  await connected(ctx);
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
});

step(
  "checking the session's permissions fails once the connection is up",
  async (ctx: SessionWorld) => {
    mc(ctx).session.refusal = "The session store is busy.";
    ctx.fake!.emitConnection("connected");
    await openUpdates(ctx);
    await settle(ctx);
    ctx.whileFailing = [await paneWords(ctx)];
  },
);

step(
  "the check succeeds on a later try while the connection stays up",
  async (ctx: SessionWorld) => {
    let before = asked(ctx);
    // The next try fails too, and does not end the trying.
    elapse(ctx, 30_000);
    await settle(ctx);
    expect(asked(ctx)).toBe(before + 1);
    ctx.whileFailing!.push(await paneWords(ctx));
    mc(ctx).session.refusal = null;
    before = asked(ctx);
    elapse(ctx, 30_000);
    await settle(ctx);
    expect(asked(ctx)).toBe(before + 1);
  },
);

step(
  "the environment's permissions are shown without the user reconnecting",
  async (ctx: SessionWorld) => {
    const pane = await paneWords(ctx);
    expect(pane).toContain(
      "Updating a server needs a session that can manage this machine and use its terminal (terminal:operate).",
    );
    expect(pane).not.toContain("refused to describe your session");
    // Answered: nothing is asked any more.
    const before = asked(ctx);
    elapse(ctx, 30_000);
    await settle(ctx);
    expect(asked(ctx)).toBe(before);
  },
);

step(
  "while it was failing the user was told the check will be tried again",
  (ctx: SessionWorld) => {
    expect(ctx.whileFailing).toHaveLength(2);
    for (const pane of ctx.whileFailing!) {
      expect(pane).toContain(
        "This environment refused to describe your session: The session store is busy. It is asked again every 30 seconds while this page is open.",
      );
    }
  },
);
