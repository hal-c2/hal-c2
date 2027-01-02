// Steps for updates that reach several machines or outlive the call that asked for them
// (settings/providers-panel, providers/provider-setup, settings/updates): Update all on the
// Providers page, what an open client shows when an update ends, and a server update whose
// connection is lost.
import { expect } from "bun:test";

import { ClusterDisconnectedError } from "../../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import { createHost } from "../../../src/host/host.ts";
import { LOST_UPDATE_MS } from "../../../src/host/sections/updates.ts";
import type { TuiSettingsSectionState } from "../../../src/host/settingsSections.ts";
import { step } from "../../steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  linkMachine,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { fakeClient } from "../fakeClient.ts";
import { statusText } from "../threadUi.ts";
import { settle } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface EverywhereWorld extends SettingsWorld {
  /** The server update that is out. */
  heldUpdate?: { arrived: Promise<void>; release: (error?: Error) => void };
  /** What the client waits for before it gives up on a lost update. */
  waits?: Array<{ ms: number; run: () => void }>;
  /** What the Providers page says next to Refresh before Update all is pressed. */
  updateAll?: ReadonlyArray<string>;
  /** The environment the client is not on now, with a session of its own there. */
  server?: ReturnType<typeof fakeClient>;
}

const words = (text: string) => text.replace(/\s+/g, " ");
const NAMES: Record<string, string> = { codex: "Codex", claudeAgent: "Claude" };
/** A provider as its machine lists it: behind its latest release unless said otherwise. */
const listed = (driver: string, more: Record<string, unknown> = {}) => ({
  instanceId: driver,
  driver,
  displayName: NAMES[driver],
  enabled: true,
  versionAdvisory: {
    status: "behind_latest",
    currentVersion: "0.50.0",
    latestVersion: "0.51.0",
    canUpdate: true,
  },
  ...more,
});
const upToDate = (driver: string) =>
  listed(driver, {
    versionAdvisory: { status: "current", currentVersion: "0.51.0", latestVersion: "0.51.0" },
    updateState: { status: "succeeded", message: null },
  });

/** The settings page of a client opened just now on the same MC. */
async function openedAfterwards(ctx: SettingsWorld, id: string): Promise<string> {
  const later = createHost({
    client: ctx.fake!.client,
    size: { columns: 120, rows: 40 },
    log: () => {},
  });
  try {
    await later.settled();
    later.dispatch("section.open", { id });
    await later.settled();
    return (later.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
  } finally {
    later.destroy();
  }
}

/** The Providers page of a client on another environment, once the row `press` was chosen there. */
async function openedOn(fake: ReturnType<typeof fakeClient>, press: string): Promise<string> {
  const other = createHost({
    client: fake.client,
    size: { columns: 120, rows: 40 },
    log: () => {},
  });
  try {
    fake.connect();
    await other.settled();
    other.dispatch("section.open", { id: "providers" });
    await other.settled();
    other.dispatch("section.activate", { id: press });
    await other.settled();
    return words((other.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n"));
  } finally {
    other.destroy();
  }
}

// --- Checking for provider releases ---------------------------------------------------------------

interface CheckWorld extends EverywhereWorld {
  checks?: Array<{ arrived: Promise<void>; release: (error?: Error) => void }>;
}

const asksOf = (ctx: SettingsWorld) =>
  mc(ctx)
    .callsTo("server.refreshProviders")
    .map(({ payload, environmentId }) => [environmentId, payload]);

step(
  "{string} and {string} last looked up Claude's newest version before its new release",
  async (ctx: CheckWorld, one: string, two: string) => {
    const before = [upToDate("claudeAgent")];
    fixture(ctx).local.providers = before;
    fixture(ctx).local.capabilities = { providerVersionCheck: true };
    // One more is on an MC from before it could be asked.
    for (const label of [one, two, "attic"]) {
      const { id } = linkMachine(ctx, label);
      mc(ctx).memberProviders.set(id, before);
      const capabilities = label === "attic" ? {} : { providerVersionCheck: true };
      mc(ctx).configs.set(id, { environment: { environmentId: id, label, capabilities } } as never);
    }
    mc(ctx).configs.set("", {
      environment: { environmentId: "env-local", capabilities: { providerVersionCheck: true } },
    } as never);
    // Only a check looks past what each MC read within the hour.
    mc(ctx).on("server.refreshProviders", ({ latestVersionsOnly }) => ({
      providers: latestVersionsOnly === true ? [listed("claudeAgent")] : before,
    }));
    await connected(ctx);
    ctx.fake!.emitCluster();
    await openSection(ctx, "updates");
    expect(words(pageText(ctx))).toContain("Every provider is on its latest release.");
    mc(ctx).calls.length = 0;
  },
);

step("the user checks for updates", async (ctx: CheckWorld) => {
  const held = () => mc(ctx).hold("server.refreshProviders");
  ctx.checks = [held(), held(), held()];
  ctx.host!.dispatch("section.activate", { id: "check-providers" });
  await Promise.all(ctx.checks.map(({ arrived }) => arrived));
});

step(
  "{string} and {string} look up provider versions again",
  (ctx: CheckWorld, one: string, two: string) => {
    const ask = { latestVersionsOnly: true };
    expect(asksOf(ctx)).toEqual([
      [undefined, ask],
      [`env-${one}`, ask],
      [`env-${two}`, ask],
    ]);
  },
);

step("the Claude update is offered for both", async (ctx: CheckWorld) => {
  // The first answers while the second is still looking.
  ctx.checks![0]!.release();
  ctx.checks![1]!.release();
  while (!words(pageText(ctx)).includes("Checking desk…")) await Promise.resolve();
  expect(words(pageText(ctx))).toContain("Claude on laptop 0.50.0 → 0.51.0 · Update");
  expect(words(pageText(ctx))).not.toContain("Claude on desk");
  // Pressed again meanwhile, it asks nobody twice.
  ctx.host!.dispatch("section.activate", { id: "check-providers" });
  expect(asksOf(ctx)).toHaveLength(3);
});

step("the check stays busy until both have answered", async (ctx: CheckWorld) => {
  ctx.checks![2]!.release();
  await ctx.host!.settled();
  expect(words(pageText(ctx))).toContain("Claude on desk 0.50.0 → 0.51.0 · Update");
  expect(words(pageText(ctx))).not.toContain("Checking");
  expect(statusText(ctx)).toMatch(/^Checked for provider updates on .*laptop, desk\.$/);
});

// --- Update all ---------------------------------------------------------------------------------

const REFUSAL = "This machine's npm prefix is read-only.";

step("several machines have outdated providers", async (ctx: EverywhereWorld) => {
  ctx.updateAll = ["Update all 4 updates on 3 machines", "attic is offline."];
  fixture(ctx).local.providers = [listed("codex"), listed("claudeAgent")];
  linkMachine(ctx, "studio");
  linkMachine(ctx, "server");
  linkMachine(ctx, "attic", false);
  const { memberProviders } = mc(ctx);
  memberProviders.set("env-studio", [listed("codex"), upToDate("claudeAgent")]);
  memberProviders.set("env-server", [listed("codex")]);
  const listOf = (environmentId?: string) =>
    environmentId === undefined
      ? fixture(ctx).local.providers!
      : memberProviders.get(environmentId)!;
  mc(ctx).on("server.refreshProviders", (_payload, environmentId) => ({
    providers: listOf(environmentId),
  }));
  mc(ctx).on("server.updateProvider", ({ instanceId }, environmentId) => {
    if (environmentId === "env-server") throw new Error(REFUSAL);
    const providers = listOf(environmentId).map((provider) =>
      (provider as { instanceId: string }).instanceId === instanceId
        ? upToDate(instanceId)
        : provider,
    );
    if (environmentId === undefined) fixture(ctx).local.providers = providers;
    mc(ctx).emitProviders(providers, environmentId);
    return { providers };
  });
  mc(ctx).emitProviders(fixture(ctx).local.providers!);
  ctx.fake!.emitCluster();
  await settle(ctx);
});

step("the user presses Update all next to Refresh", async (ctx: EverywhereWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  const rows = sectionState(ctx).rows.map(({ id }) => id);
  expect(rows.indexOf("update-all")).toBe(rows.indexOf("refresh-all") + 1);
  for (const said of ctx.updateAll!) expect(words(pageText(ctx))).toContain(said);
  await chooseRow(ctx, "Update all");
});

step(
  "each outdated provider is updated on each connected environment",
  async (ctx: SettingsWorld) => {
    const asked = mc(ctx)
      .callsTo("server.updateProvider")
      .map(({ payload, environmentId }) => [
        environmentId,
        (payload as { instanceId: string }).instanceId,
      ]);
    expect(asked).toHaveLength(4);
    expect(asked).toEqual(
      expect.arrayContaining([
        [undefined, "codex"],
        [undefined, "claudeAgent"],
        ["env-studio", "codex"],
        ["env-server", "codex"],
      ]),
    );
    const page = words(pageText(ctx));
    const { label } = fixture(ctx).local;
    expect(page).toContain(`Codex on ${label} Updated`);
    expect(page).toContain(`Claude on ${label} Updated`);
    expect(page).toContain("Codex on studio Updated");
  },
);

step(
  "a machine that refuses shows as a failure line without stopping the rest",
  async (ctx: SettingsWorld) => {
    expect(words(pageText(ctx))).toContain(`Codex on server Failed: ${REFUSAL}`);
    expect(statusText(ctx)).toBe(`Codex on server: ${REFUSAL}`);
    // Only the machine that failed is left to update.
    expect(words(pageText(ctx))).toContain("Update all 1 update on 1 machine");
    expect(words(pageText(ctx))).not.toContain("Updating…");
  },
);

// The machines of one cluster are all reached on the session of the MC the client is on. Two
// sessions with their own permissions are two environments, and the client is on one at a time.
step(
  "{string} and {string} both have an outdated Codex",
  async (ctx: EverywhereWorld, here: string, there: string) => {
    fixture(ctx).local.label = here;
    fixture(ctx).local.providers = [listed("codex")];
    ctx.updateAll = ["Update all 1 update on 1 machine"];
    ctx.server = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [listed("codex")],
        environment: { environmentId: "env-server", label: there, capabilities: {} },
      })) as never,
    });
    ctx.server.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
    for (const { on } of [mc(ctx), ctx.server.settings]) {
      on("server.refreshProviders", () => ({ providers: [listed("codex")] }));
      on("server.updateProvider", () => ({ providers: [upToDate("codex")] }));
    }
  },
);

step(
  "the user's session on {string} may not manage providers",
  (ctx: EverywhereWorld, _there: string) => {
    // Exact grants: none of them stands for managing providers, as the older ones do.
    ctx.server!.settings.sessionScopes = [
      "orchestration:read",
      "orchestration:operate",
      "settings:write",
    ];
  },
);

step(
  "Update all and the update summary count only the Codex on {string}",
  async (ctx: EverywhereWorld, here: string) => {
    await openSection(ctx, "providers");
    expect(words(pageText(ctx))).toContain(ctx.updateAll![0]!);
    expect(words(pageText(ctx))).toContain(`Codex on ${here} 0.50.0 → 0.51.0`);
    // On the other environment there is nothing to count, and pressing its Codex asks nothing.
    const page = await openedOn(ctx.server!, "provider-local\u0000codex");
    expect(page).toContain("Codex on server 0.50.0 → 0.51.0 · This session may not update it");
    expect(page).not.toContain("Update all");
  },
);

step("only {string} is asked to update Codex", async (ctx: EverywhereWorld, here: string) => {
  expect(mc(ctx).callsTo("server.updateProvider")).toMatchObject([
    { payload: { instanceId: "codex" }, environmentId: undefined },
  ]);
  expect(words(pageText(ctx))).toContain(`Codex on ${here} Updated`);
  expect(ctx.server!.settings.callsTo("server.updateProvider")).toEqual([]);
});

// --- The end of an update, seen by every client -------------------------------------------------

const OUTDATED = "Update command completed, but HAL-C2 still detects an outdated provider version.";

function claudeIs(ctx: SettingsWorld, more: Record<string, unknown>): void {
  const providers = [listed("claudeAgent", more)];
  fixture(ctx).local.providers = providers;
  mc(ctx).emitProviders(providers);
}

step("a client is open on Settings while Claude updates", async (ctx: SettingsWorld) => {
  // Another client asked for it: this one only hears of it.
  claudeIs(ctx, {});
  mc(ctx).on("server.refreshProviders", () => ({ providers: fixture(ctx).local.providers }));
  await openSection(ctx, "providers");
  claudeIs(ctx, { updateState: { status: "running", message: "Updating provider." } });
  await settle(ctx);
  expect(words(pageText(ctx))).toContain("Claude on This machine 0.50.0 → 0.51.0 · Updating…");
});

step("the update finishes without changing Claude's version", async (ctx: SettingsWorld) => {
  claudeIs(ctx, { updateState: { status: "unchanged", message: OUTDATED } });
  await settle(ctx);
});

step("the client stops showing Claude as updating", async (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).not.toContain("Updating…");
  expect(words(pageText(ctx))).toContain(`Claude on This machine Not updated: ${OUTDATED}`);
  expect(mc(ctx).callsTo("server.updateProvider")).toEqual([]);
});

step("it shows what a client opened afterwards shows", async (ctx: SettingsWorld) => {
  for (const id of ["providers", "updates"]) {
    if (sectionState(ctx).id !== id) continue;
    expect(words(pageText(ctx))).toBe(words(await openedAfterwards(ctx, id)));
  }
  expect(words(await openedAfterwards(ctx, "updates"))).toContain(`Not updated: ${OUTDATED}`);
});

// --- A server update whose connection is lost ---------------------------------------------------

step(
  "the user started updating {string} and it has begun downloading",
  async (ctx: EverywhereWorld, label: string) => {
    const waits: NonNullable<EverywhereWorld["waits"]> = (ctx.waits = []);
    ctx.hostOptions = {
      ...ctx.hostOptions,
      appVersion: "1.4.0",
      after: (ms, run) => {
        const wait = { ms, run };
        waits.push(wait);
        return () => void (waits.includes(wait) && waits.splice(waits.indexOf(wait), 1));
      },
    };
    Object.assign(fixture(ctx).local, {
      label,
      serverVersion: "1.3.0",
      capabilities: { serverSelfUpdate: "boot-service" },
    });
    // The MC answers once the new version runs, which it never gets to say.
    mc(ctx).on("server.updateServer", () => ({ targetVersion: "1.4.0" }));
    ctx.heldUpdate = mc(ctx).hold("server.updateServer");
    await openSection(ctx, "updates");
    ctx.held = (ctx.held ?? 0) + 1;
    await chooseRow(ctx, label);
    await ctx.heldUpdate.arrived;
    expect(words(pageText(ctx))).toContain(`${label} 1.3.0 → 1.4.0 · Updating…`);
  },
);

step("the client's connection to {string} drops", async (ctx: EverywhereWorld, _label: string) => {
  ctx.fake!.emitConnection("reconnecting");
  ctx.heldUpdate!.release(new ClusterDisconnectedError("disconnected", true));
  ctx.held! -= 1;
  await settle(ctx);
});

step(
  "the client waits for {string} to come back on the new version",
  async (ctx: EverywhereWorld, label: string) => {
    expect(await paneWords(ctx)).toContain(
      `${label} 1.3.0 · Waiting for it to come back on 1.4.0…`,
    );
    expect(words(pageText(ctx))).not.toContain("failed");
    expect(statusText(ctx)).toBe(
      `${label} has not said how its update went. Waiting for it to come back on 1.4.0.`,
    );
    // However long it is away: the wait for its version starts once it is back.
    expect(ctx.waits!.filter(({ ms }) => ms === LOST_UPDATE_MS)).toEqual([]);
  },
);

step("it offers no retry while it waits", async (ctx: EverywhereWorld) => {
  await chooseRow(ctx, "server");
  expect(mc(ctx).callsTo("server.updateServer")).toHaveLength(1);
  expect(words(pageText(ctx))).not.toContain("· Update server");
});

step(
  "if {string} comes back on the old version and never reports the new one, the update is reported failed",
  async (ctx: EverywhereWorld, label: string) => {
    ctx.fake!.emitConnection("connected");
    await settle(ctx);
    // Back, and still downloading as far as anyone knows.
    expect(words(pageText(ctx))).toContain("Waiting for it to come back on 1.4.0…");
    const wait = ctx.waits!.find(({ ms }) => ms === LOST_UPDATE_MS);
    expect(wait, "nothing ends the wait").toBeDefined();
    wait!.run();
    await settle(ctx);
    const failure = `${label} update failed: it is still on 1.3.0.`;
    expect(await paneWords(ctx)).toContain(failure);
    expect(statusText(ctx)).toBe(failure);
    expect(words(pageText(ctx))).toContain(`${label} 1.3.0 → 1.4.0 · Update server`);
  },
);
