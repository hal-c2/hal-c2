// Steps for settings/background-service.feature (@shared): the client tells
// the MC what the user is looking at, and the background activity page sets
// custom intervals.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { CLIENT_ACTIVITY_TTL_MS, REPORT_ANSWER_MS } from "../../../src/host/clientActivity.ts";
import { effectivePolicy, readActivity } from "../../../src/host/sections/backgroundActivity.ts";
import { manualInterval, type ManualInterval } from "../manualInterval.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  mc,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { findObject, pressKey, settle } from "../world.ts";

const words = (text: string) => text.replace(/\s+/g, " ");
const reports = (ctx: SettingsWorld) => mc(ctx).callsTo("server.reportClientActivity");

step("the user opens a thread in the client", async (ctx: SettingsWorld) => {
  mc(ctx).on("server.reportClientActivity", () => null);
  // The client starts on its one thread, "Thread one" in /workspace/project-one.
  await connected(ctx);
  expect((ctx.host!.state.get("page") as { kind: string; threadId?: string }).threadId).toBe("t1");
});

step(
  "the client tells the MC it is watching that thread's git status",
  async (ctx: SettingsWorld) => {
    await settle(ctx);
    expect(reports(ctx)).toHaveLength(1);
    const report = reports(ctx)[0]!.payload as Record<string, any>;
    expect(report.scopes).toEqual([
      { type: "thread", threadId: "t1" },
      { type: "vcs-status", cwd: "/workspace/project-one" },
    ]);
    expect(report).toMatchObject({ visible: true, focused: true, ttlMs: CLIENT_ACTIVITY_TTL_MS });
    expect(typeof report.clientId).toBe("string");
    // The report lapses on the MC unless renewed: the renewal sends it again.
    ctx.host!.dispatch("clientActivity.renew");
    await settle(ctx);
    expect(reports(ctx)).toHaveLength(2);
    expect((reports(ctx)[1]!.payload as Record<string, any>).clientId).toBe(report.clientId);
  },
);

// --- Reports the MC does not get to answer (mc/platform/background-and-cleanup.feature) ----------

interface ReportWorld extends SettingsWorld {
  /** The host's waits for an answer, by the report each is for; the clock is the scenario's. */
  waits?: Set<{ readonly at: number; readonly run: () => void }>;
  /** When each report was sent, on that clock. */
  sentAt?: number[];
  clock?: number;
  renewal?: ManualInterval;
}

const RENEWED_EVERY_MS = 30_000;

/** Moves the scenario's clock on: what was due by then runs, in its order. */
async function pass(ctx: ReportWorld, ms: number): Promise<void> {
  const end = ctx.clock! + ms;
  for (;;) {
    const next = [...ctx.waits!].sort((a, b) => a.at - b.at)[0];
    if (!next || next.at > end) break;
    ctx.clock = next.at;
    ctx.waits!.delete(next);
    next.run();
    await flushed(ctx);
  }
  ctx.clock = end;
}

/** Everything but the report nobody answers has landed. */
const flushed = async (ctx: ReportWorld) => {
  for (let turn = 0; turn < 5; turn += 1) await Promise.resolve();
  await settle(ctx);
};

const checkoutOf = (report: { payload: unknown } | undefined) =>
  (report?.payload as { scopes: Array<{ type: string; cwd?: string }> } | undefined)?.scopes.find(
    (scope) => scope.type === "vcs-status",
  )?.cwd;

step("a client in front reports it shows a checkout's status", async (ctx: ReportWorld) => {
  ctx.clock = 0;
  ctx.sentAt = [];
  ctx.waits = new Set();
  ctx.renewal = manualInterval(RENEWED_EVERY_MS);
  ctx.cleanups.push(() => ctx.renewal!.restore());
  ctx.later = (ms, run) => {
    const wait = { at: ctx.clock! + ms, run };
    // Only a wait for a report's answer is this long; the host's others are not looked at.
    if (ms === REPORT_ANSWER_MS) ctx.waits!.add(wait);
    return () => void ctx.waits!.delete(wait);
  };
  mc(ctx).on("server.reportClientActivity", () => {
    ctx.sentAt!.push(ctx.clock!);
    return null;
  });
  await connected(ctx);
  expect(ctx.sentAt).toEqual([0]);
  expect(checkoutOf(reports(ctx)[0])).toBe("/workspace/project-one");
  // Answered: nobody waits for it.
  await flushed(ctx);
  expect(ctx.waits.size).toBe(0);
});

step("the MC never answers one report while the connection stays up", async (ctx: ReportWorld) => {
  let unanswered = 1;
  mc(ctx).on("server.reportClientActivity", () => {
    ctx.sentAt!.push(ctx.clock!);
    return unanswered-- > 0 ? new Promise(() => {}) : null;
  });
  await pass(ctx, RENEWED_EVERY_MS);
  expect(ctx.renewal!.tick()).toBe(true);
  await flushed(ctx);
  expect(ctx.sentAt).toEqual([0, 30_000]);
});

step("the client gives up on it after {int} seconds", async (ctx: ReportWorld, seconds: number) => {
  await pass(ctx, seconds * 1000 - 1);
  expect(ctx.sentAt).toEqual([0, 30_000]);
  expect(ctx.waits!.size).toBe(1);
  await pass(ctx, 1);
  // Its successor was answered, so no wait is left.
  expect(ctx.waits!.size).toBe(0);
});

step("its next report reaches the MC before its leases run out", (ctx: ReportWorld) => {
  // The MC may have had nothing of the unanswered one: the lease is the first report's.
  expect(ctx.sentAt).toEqual([0, 30_000, 45_000]);
  expect(45_000).toBeLessThan(CLIENT_ACTIVITY_TTL_MS);
  expect(checkoutOf(reports(ctx).at(-1))).toBe("/workspace/project-one");
});

step("its connection is replaced while a report is on its way", async (ctx: ReportWorld) => {
  const lost = Promise.withResolvers<null>();
  mc(ctx).on("server.reportClientActivity", () => {
    ctx.sentAt!.push(ctx.clock!);
    return lost.promise;
  });
  expect(ctx.renewal!.tick()).toBe(true);
  await flushed(ctx);
  expect(ctx.sentAt).toHaveLength(2);
  ctx.fake!.emitConnection("reconnecting");
  lost.reject(new Error("connection closed"));
  await flushed(ctx);
  mc(ctx).on("server.reportClientActivity", () => {
    ctx.sentAt!.push(ctx.clock!);
    return null;
  });
  ctx.fake!.emitConnection("connected");
  await flushed(ctx);
});

step("the client's next report still reaches the MC", async (ctx: ReportWorld) => {
  // The new connection got one at once, and the renewals go on after it.
  expect(ctx.sentAt).toHaveLength(3);
  expect(ctx.renewal!.tick()).toBe(true);
  await flushed(ctx);
  expect(ctx.sentAt).toHaveLength(4);
  expect(ctx.waits!.size).toBe(0);
});

// What it refreshes is what the reports name; the MC's own half is its @mc scenarios'.
step("the MC keeps refreshing that checkout's git status", (ctx: ReportWorld) => {
  const [first, ...later] = reports(ctx);
  for (const report of later) {
    expect(checkoutOf(report)).toBe("/workspace/project-one");
    expect((report.payload as { clientId: string }).clientId).toBe(
      (first!.payload as { clientId: string }).clientId,
    );
  }
});

step(
  "the user chooses advanced background activity for the environment",
  async (ctx: SettingsWorld) => {
    fixture(ctx);
    await connected(ctx);
    await runPaletteCommand(ctx, "Background activity");
    expect(sectionState(ctx).id).toBe("backgroundActivity");
    expect(words(pageText(ctx))).toContain("Profile Balanced");
    // The profile's values cannot be set until Custom is chosen.
    expect(words(pageText(ctx))).toContain("Fetch git every 30 sec");
    await chooseRow(ctx, "Profile");
    await chooseRow(ctx, "Custom");
    expect(words(pageText(ctx))).toContain("Profile Custom (advanced), from Balanced");
  },
);

step(
  "the user sets git fetch to every 2 minutes and turns off pausing when locked",
  async (ctx: SettingsWorld) => {
    await chooseRow(ctx, "Fetch git");
    await fillField(ctx, "2m");
    await chooseRow(ctx, "Pause when the host is locked");
    const screen = await paneWords(ctx);
    expect(screen).toContain("Fetch git every 2 min");
    expect(screen).toContain("Pause when the host is locked off");
  },
);

step("the MC fetches git every 2 minutes, even when locked", (ctx: SettingsWorld) => {
  // What the MC was given to keep: the custom profile over the one it replaced.
  const stored = documentOf(ctx).settings.backgroundActivity;
  expect(stored).toEqual({
    schemaVersion: 1,
    profile: "custom",
    baseProfile: "balanced",
    overrides: { automaticGitFetchInterval: 120_000, pauseWhenHostLocked: false },
  });
  // And what that comes to, by the MC's rule (the preset with the overrides over it).
  const policy = effectivePolicy(readActivity(documentOf(ctx).settings));
  expect(policy.automaticGitFetchInterval).toBe(120_000);
  expect(policy.pauseWhenHostLocked).toBe(false);
  // The rest of the profile is as it was.
  expect(policy.providerHealthRefreshInterval).toBe(300_000);
  expect(policy.pauseWhenHostLowPower).toBe(true);
});

// --- Intervals ----------------------------------------------------------------------------------

/** The provider health check interval the MC holds, in seconds. */
const providerSeconds = (ctx: SettingsWorld) =>
  effectivePolicy(readActivity(documentOf(ctx).settings)).providerHealthRefreshInterval / 1000;

const field = (ctx: SettingsWorld) => findObject(ctx, "settingsSectionField").get("text");

async function clearField(ctx: SettingsWorld): Promise<void> {
  for (let guard = 0; field(ctx) !== "" && guard < 20; guard += 1) await pressKey(ctx, "Backspace");
  await settle(ctx);
}

step(
  "the provider health check interval is {int} seconds",
  async (ctx: SettingsWorld, seconds: number) => {
    documentOf(ctx).settings = {
      theme: "kept",
      backgroundActivity: {
        schemaVersion: 1,
        profile: "custom",
        baseProfile: "performance",
        overrides: { providerHealthRefreshInterval: seconds * 1000 },
      },
    };
    await connected(ctx);
    await runPaletteCommand(ctx, "Background activity");
    await chooseRow(ctx, "Check providers");
    expect(field(ctx)).toBe(String(seconds));
  },
);

step("the user deletes it and types {int}", async (ctx: SettingsWorld, seconds: number) => {
  await clearField(ctx);
  await ctx.app!.typeText(String(seconds));
  await settle(ctx);
  expect(field(ctx)).toBe(String(seconds));
});

step("nothing is saved while the user types", (ctx: SettingsWorld) => {
  expect(documentOf(ctx).writes).toEqual([]);
});

/** A terminal's field has no blur: Enter is how the user is done with it. */
step("the user leaves the field", async (ctx: SettingsWorld) => {
  // Another client changed the same settings while the user typed: that stays.
  const document = documentOf(ctx);
  const theirs = structuredClone(document.settings);
  theirs.backgroundActivity.overrides.pauseWhenOnBattery = true;
  document.settings = theirs;
  document.version += 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the interval is saved as {int} seconds, once",
  async (ctx: SettingsWorld, seconds: number) => {
    expect(documentOf(ctx).writes).toHaveLength(1);
    expect(providerSeconds(ctx)).toBe(seconds);
    expect(documentOf(ctx).settings).toMatchObject({
      theme: "kept",
      backgroundActivity: { baseProfile: "performance", overrides: { pauseWhenOnBattery: true } },
    });
    expect(await paneWords(ctx)).toContain("Check providers every 2 min");
  },
);

step("the user clears it and leaves the field", async (ctx: SettingsWorld) => {
  await clearField(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the interval is still {int} seconds", async (ctx: SettingsWorld, seconds: number) => {
  expect(documentOf(ctx).writes).toEqual([]);
  expect(providerSeconds(ctx)).toBe(seconds);
  expect(await paneWords(ctx)).toContain(`Check providers every ${seconds / 60} min`);
});

// --- Keeping the computer awake (the MC's half is its own steps) --------------------------------

const AWAKE = "Keep the computer awake while agents work";

step(
  "the user disables keeping the computer awake during agent work",
  async (ctx: SettingsWorld) => {
    fixture(ctx);
    await connected(ctx);
    await runPaletteCommand(ctx, "Background activity");
    await chooseRow(ctx, AWAKE);
  },
);

step("the MC lets the computer sleep even during a turn", async (ctx: SettingsWorld) => {
  // What the MC was given to act on; nothing else of its settings came along.
  expect(documentOf(ctx).settings).toEqual({ keepAwakeWhileAgentsWork: false });
  expect(await paneWords(ctx)).toContain(`${AWAKE} off`);
});

step("enabling it again keeps the machine awake during active work", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, AWAKE);
  expect(documentOf(ctx).settings).toEqual({ keepAwakeWhileAgentsWork: true });
  expect(await paneWords(ctx)).toContain(`${AWAKE} on`);
});

step("an agent begins preparing a turn with the default settings", async (ctx: SettingsWorld) => {
  // The MC's settings name nothing the user has not set.
  fixture(ctx);
  expect(documentOf(ctx).settings).toEqual({});
  await connected(ctx);
});

step(
  "the MC keeps the computer awake through startup and execution",
  async (ctx: SettingsWorld) => {
    await runPaletteCommand(ctx, "Background activity");
    expect(await paneWords(ctx)).toContain(`${AWAKE} on`);
    expect(documentOf(ctx).writes).toEqual([]);
  },
);

// --- Another profile under the user's own intervals ---------------------------------------------

step("the user set git fetch to every 2 minutes", async (ctx: SettingsWorld) => {
  documentOf(ctx).settings = {
    backgroundActivity: {
      schemaVersion: 1,
      profile: "custom",
      baseProfile: "balanced",
      overrides: { automaticGitFetchInterval: 120_000 },
    },
  };
  await connected(ctx);
  await runPaletteCommand(ctx, "Background activity");
  expect(await paneWords(ctx)).toContain("Fetch git every 2 min");
});

step("the user changes the background profile to performance", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Profile");
  await chooseRow(ctx, "Performance");
});

step("git fetch is still every 2 minutes", async (ctx: SettingsWorld) => {
  expect(await paneWords(ctx)).toContain("Fetch git every 2 min");
  expect(effectivePolicy(readActivity(documentOf(ctx).settings)).automaticGitFetchInterval).toBe(
    120_000,
  );
});

step("the other intervals follow the performance profile", async (ctx: SettingsWorld) => {
  expect(await paneWords(ctx)).toContain("Profile Custom (advanced), from Performance");
  expect(providerSeconds(ctx)).toBe(60);
  // The way back: the profile they are based on, chosen again, sets every interval itself.
  await chooseRow(ctx, "Profile");
  expect(await paneWords(ctx)).toContain("resets your intervals");
  await chooseRow(ctx, "Performance");
  expect(documentOf(ctx).settings.backgroundActivity).toEqual({
    schemaVersion: 1,
    profile: "performance",
    overrides: {},
  });
  expect(await paneWords(ctx)).toContain("Fetch git every 15 sec");
});
