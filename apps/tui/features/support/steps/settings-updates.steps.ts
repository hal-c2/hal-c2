// Steps for settings/updates.feature (@shared): the offer to update a server
// behind this app, the Updates page (one server, every machine, the copied
// command) and provider updates per machine. The fake MC answers
// `server.updateServer`, `server.refreshProviders` and `server.updateProvider`.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { createHost } from "../../../src/host/host.ts";
import { memoryMutedThreads } from "../../../src/host/mutedThreads.ts";
import {
  manualUpdateCommand,
  providerOutcome,
  type TuiUpdateNotice,
} from "../../../src/host/sections/updates.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  linkMachine,
  mc,
  pageText,
  paneWords,
  sectionState,
  syncMembers,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { clickObject, pressKey, settle, snapshot } from "../world.ts";

const APP_VERSION = "1.4.0";
const OLD_VERSION = "1.3.0";

const words = (text: string) => text.replace(/\s+/g, " ");
const notice = (ctx: SettingsWorld) =>
  ctx.host!.state.get("updateNotice") as TuiUpdateNotice | null;
const updates = (ctx: SettingsWorld) => mc(ctx).callsTo("server.updateServer");

/** This app is 1.4.0; the dismissals it keeps outlive the client (a file on a real device). */
function app(ctx: SettingsWorld, version = APP_VERSION): void {
  ctx.hostOptions = {
    dismissedUpdates: memoryMutedThreads(),
    ...ctx.hostOptions,
    appVersion: version,
  };
}

/** The MC the terminal is connected to is `label`, one version behind, updating as a service. */
function serverBehind(ctx: SettingsWorld, label: string, selfUpdate: string | null): void {
  app(ctx);
  const local = fixture(ctx).local;
  local.label = label;
  local.serverVersion = OLD_VERSION;
  local.capabilities = selfUpdate === null ? {} : { serverSelfUpdate: selfUpdate };
}

/** A server takes the update and comes back on the version it was asked for. */
function serversUpdate(ctx: SettingsWorld, failing: ReadonlyArray<string> = []): void {
  mc(ctx).on("server.updateServer", (payload, environmentId) => {
    const link = fixture(ctx).links.find((known) => known.id === environmentId);
    if (link && failing.includes(link.label)) {
      throw new Error("The desktop app could not be reached.");
    }
    if (link) {
      link.serverVersion = payload.targetVersion;
      syncMembers(ctx);
    } else fixture(ctx).local.serverVersion = payload.targetVersion;
    return { targetVersion: payload.targetVersion, method: "boot-service" };
  });
}

async function openUpdates(ctx: SettingsWorld): Promise<void> {
  await connected(ctx);
  await runPaletteCommand(ctx, "Updates");
  expect(sectionState(ctx).id).toBe("updates");
}

step("the app is newer than the server on {string}", (ctx: SettingsWorld, label: string) => {
  serverBehind(ctx, label, "boot-service");
});

step("the user opens a thread on {string}", async (ctx: SettingsWorld, _label: string) => {
  await connected(ctx);
  expect((ctx.host!.state.get("page") as { kind: string }).kind).toBe("thread");
});

step("the user is offered to update {string}", async (ctx: SettingsWorld, label: string) => {
  await settle(ctx);
  expect(notice(ctx)).toMatchObject({
    label,
    serverVersion: OLD_VERSION,
    targetVersion: APP_VERSION,
  });
  // Over the conversation, where the user is.
  const text = `${label} is on ${OLD_VERSION}, behind this app (${APP_VERSION}).`;
  expect(words(await snapshot(ctx))).toContain(text);
  expect((ctx.host!.state.get("page") as { kind: string }).kind).toBe("thread");
  // The offer leads to the update itself.
  await clickObject(ctx, "updateNoticeAction");
  expect(sectionState(ctx).id).toBe("updates");
  expect(await paneWords(ctx)).toContain(
    `${label} ${OLD_VERSION} → ${APP_VERSION} · Update server`,
  );
});

step(
  "the user updates {string} and it reconnects on {string}",
  async (ctx: SettingsWorld, label: string, version: string) => {
    serverBehind(ctx, label, "boot-service");
    app(ctx, version);
    serversUpdate(ctx);
    await openUpdates(ctx);
    expect(notice(ctx)?.label).toBe(label);
    await chooseRow(ctx, label);
  },
);

step(
  "the user is told {string} was updated and reconnected on {string}",
  async (ctx: SettingsWorld, label: string, version: string) => {
    expect(updates(ctx).map((call) => call.payload)).toEqual([{ targetVersion: version }]);
    const text = `${label} was updated and reconnected on ${version}.`;
    expect((ctx.host!.state.get("status") as { kind: string; text: string }).text).toBe(text);
    expect(await paneWords(ctx)).toContain(text);
    // It is no longer behind: the page says so and the offer is gone.
    expect(words(pageText(ctx))).toContain(`${label} ${version} · up to date`);
    expect(notice(ctx)).toBeNull();
  },
);

step(
  "{string} is hosted by the desktop app and {string} is a service",
  (ctx: SettingsWorld, desktop: string, service: string) => {
    app(ctx);
    const hosted = linkMachine(ctx, desktop);
    hosted.serverVersion = OLD_VERSION;
    hosted.capabilities = { serverSelfUpdate: "desktop-managed", desktopAppUpdate: true };
    const served = linkMachine(ctx, service);
    served.serverVersion = OLD_VERSION;
    served.capabilities = { serverSelfUpdate: "boot-service" };
    // The desktop app does not come back; the service does.
    serversUpdate(ctx, [desktop]);
  },
);

step("the user updates all machines", async (ctx: SettingsWorld) => {
  await openUpdates(ctx);
  await chooseRow(ctx, "Update all machines");
});

step(
  "the user is asked to confirm that the desktop app on {string} will relaunch",
  async (ctx: SettingsWorld, label: string) => {
    const question = `Update the HAL-C2 desktop apps on ${label}? They will close and relaunch on those machines.`;
    expect(sectionState(ctx).confirm?.lines.join(" ")).toBe(question);
    expect(await paneWords(ctx)).toContain(question);
    // Nothing is updated before the user answers.
    expect(updates(ctx)).toEqual([]);
  },
);

step(
  "{string} updates independently of {string}",
  async (ctx: SettingsWorld, service: string, desktop: string) => {
    await pressKey(ctx, "y");
    await settle(ctx);
    expect(
      updates(ctx)
        .map((call) => call.environmentId)
        .toSorted(),
    ).toEqual([`env-${desktop}`, `env-${service}`].toSorted());
    // The desktop app's update failed; the service's went through all the same.
    const screen = await paneWords(ctx);
    expect(screen).toContain(`${service} was updated and reconnected on ${APP_VERSION}.`);
    expect(screen).toContain(`${desktop} update failed: The desktop app could not be reached.`);
    expect(words(pageText(ctx))).toContain(`${service} ${APP_VERSION} · up to date`);
  },
);

step(
  "the user copies the update command for {string}",
  async (ctx: SettingsWorld, label: string) => {
    // A server started by hand cannot update itself.
    serverBehind(ctx, label, null);
    await openUpdates(ctx);
    expect(words(pageText(ctx))).toContain(
      `${label} ${OLD_VERSION} → ${APP_VERSION} · Copy update command`,
    );
    await chooseRow(ctx, label);
  },
);

step("the command for the matching version is on the clipboard", (ctx: SettingsWorld) => {
  expect(ctx.clipboard?.at(-1)).toBe(manualUpdateCommand(APP_VERSION));
  expect(ctx.clipboard?.at(-1)).toBe(`npx hal-c2@${APP_VERSION}`);
  // Nothing was asked of the server.
  expect(updates(ctx)).toEqual([]);
});

step(
  "the user dismissed the update notice for {string}",
  async (ctx: SettingsWorld, version: string) => {
    serverBehind(ctx, "server", "boot-service");
    app(ctx, version);
    await connected(ctx);
    expect(notice(ctx)?.targetVersion).toBe(version);
    await runPaletteCommand(ctx, "Dismiss the update notice");
    expect(notice(ctx)).toBeNull();
  },
);

step("the user reconnects to the same server", async (ctx: SettingsWorld) => {
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
  ctx.fake!.emitConnection("connected");
  await settle(ctx);
});

step("the notice for {string} does not return", async (ctx: SettingsWorld, version: string) => {
  expect(notice(ctx)).toBeNull();
  expect(await snapshot(ctx)).not.toContain(`behind this app (${version})`);
});

step("a notice for {string} does appear", async (ctx: SettingsWorld, version: string) => {
  // The app was updated since: the same device and server, a newer client.
  const newer = createHost({
    client: ctx.fake!.client,
    size: { columns: 100, rows: 40 },
    log: () => {},
    appVersion: version,
    dismissedUpdates: ctx.hostOptions!.dismissedUpdates!,
  });
  try {
    await newer.settled();
    expect(newer.state.get("updateNotice")).toMatchObject({
      label: "server",
      serverVersion: OLD_VERSION,
      targetVersion: version,
    });
  } finally {
    newer.destroy();
  }
});

const WSL = "laptop (WSL)";

step(
  "Codex is behind on {string} and on its WSL environment",
  (ctx: SettingsWorld, label: string) => {
    app(ctx);
    linkMachine(ctx, label);
    linkMachine(ctx, WSL);
    const codex = (updateState?: { status: string; message: string | null }) => ({
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      versionAdvisory: {
        status: "behind_latest",
        currentVersion: "0.50.0",
        latestVersion: "0.51.0",
        canUpdate: true,
      },
      ...(updateState ? { updateState } : {}),
    });
    mc(ctx).on("server.refreshProviders", () => ({ providers: [codex()] }));
    // The update goes through on the laptop and fails in its WSL environment.
    mc(ctx).on("server.updateProvider", (_payload, environmentId) => ({
      providers: [
        codex(
          environmentId === `env-${label}`
            ? { status: "succeeded", message: null }
            : { status: "failed", message: "npm is not installed" },
        ),
      ],
    }));
  },
);

step("the user updates Codex on both", async (ctx: SettingsWorld) => {
  await openUpdates(ctx);
  const page = words(pageText(ctx));
  expect(page).toContain("Codex on laptop 0.50.0 → 0.51.0 · Update");
  expect(page).toContain(`Codex on ${WSL} 0.50.0 → 0.51.0 · Update`);
  await chooseRow(ctx, "Update Codex on 2 machines");
});

step(
  "each machine shows whether its update succeeded, was unchanged or failed",
  async (ctx: SettingsWorld) => {
    expect(
      mc(ctx)
        .callsTo("server.updateProvider")
        .map((call) => [call.environmentId, call.payload]),
    ).toEqual([
      ["env-laptop", { provider: "codex", instanceId: "codex" }],
      [`env-${WSL}`, { provider: "codex", instanceId: "codex" }],
    ]);
    const screen = await paneWords(ctx);
    expect(screen).toContain("Codex on laptop Updated");
    expect(screen).toContain(`Codex on ${WSL} Failed: npm is not installed`);
    // An update that found nothing newer reads as such.
    expect(
      providerOutcome({
        instanceId: "codex",
        driver: "codex",
        updateState: { status: "unchanged", message: null },
      }),
    ).toEqual({ text: "Already up to date", ok: true });
  },
);

step("{string} is behind the app", (ctx: SettingsWorld, label: string) => {
  serverBehind(ctx, label, "boot-service");
  // A behind second machine too so the Updates page would offer "Update all machines"
  // if the session held server-update scopes.
  const other = linkMachine(ctx, "workstation");
  other.serverVersion = OLD_VERSION;
  other.capabilities = { serverSelfUpdate: "boot-service" };
  serversUpdate(ctx);
});

step(
  /^the user's session is missing (access:write|terminal:operate)$/,
  (ctx: SettingsWorld, missing: string) => {
    const base = [
      "orchestration:read",
      "orchestration:operate",
      "access:write",
      "terminal:operate",
    ];
    mc(ctx).sessionScopes = base.filter((scope) => scope !== missing);
  },
);

step(
  /^another machine "workstation" is behind the app and its link's session is missing (access:write|terminal:operate)$/,
  (ctx: SettingsWorld) => {
    const other = linkMachine(ctx, "workstation");
    other.serverVersion = OLD_VERSION;
    other.capabilities = { serverSelfUpdate: "boot-service" };
    serversUpdate(ctx);
  },
);

step(
  "the user looks at the update offer for {string}",
  async (ctx: SettingsWorld, _label: string) => {
    await connected(ctx);
    await settle(ctx);
  },
);

step(
  /^the server update cannot be started and the user is told it needs (access:write|terminal:operate)$/,
  async (ctx: SettingsWorld, missing: string) => {
    // 1. Conversation update notice: shows the one-line reason, hides [Update], omits palette action.
    const offer = notice(ctx);
    expect(offer).not.toBeNull();
    expect(offer?.blockedReason).toContain(missing);
    expect(offer?.text).toContain(missing);
    const frame = words(await snapshot(ctx));
    expect(frame).toContain(missing);
    expect(frame).not.toContain("[Update]");
    ctx.host!.dispatch("palette.open");
    const palette = ctx.host!.state.get("palette") as { commands: ReadonlyArray<{ id: string }> };
    const paletteIds = palette.commands.map((command) => command.id);
    expect(paletteIds).not.toContain("update.notice.open");
    expect(paletteIds).toContain("update.notice.dismiss");
    ctx.host!.dispatch("palette.close");

    // 2. Updates settings page: server row is inert, shows the one-line reason,
    // and "Update all machines" is not offered.
    await openUpdates(ctx);
    const pane = await paneWords(ctx);
    expect(pane).toContain("Update unavailable");
    expect(pane).toContain(missing);
    expect(pane).not.toContain("Update all machines");
    ctx.host!.dispatch("section.activate", { id: "server-local" });
    await settle(ctx);
    expect(updates(ctx)).toEqual([]);
  },
);

step(
  /^updating "workstation" is refused and the user is told it needs (access:write|terminal:operate)$/,
  async (ctx: SettingsWorld, missing: string) => {
    await openUpdates(ctx);
    // Its row is inert and says why; the link's session decides, not this one's.
    const pane = await paneWords(ctx);
    expect(pane).toContain("workstation 1.3.0 → 1.4.0 · Update unavailable");
    expect(pane).toContain(missing);
    ctx.host!.dispatch("section.activate", { id: "server-env-workstation" });
    await settle(ctx);
    expect(updates(ctx)).toEqual([]);
  },
);

step('"server" can still be updated', async (ctx: SettingsWorld) => {
  await openUpdates(ctx);
  expect(await paneWords(ctx)).toContain("server 1.3.0 → 1.4.0 · Update server");
});

// What the MC advertises for a provider is its own business (it asks npm for the version npm
// would install, and says "unknown" when npm cannot answer); the Updates page shows that answer.
function codexAdvisory(
  ctx: SettingsWorld,
  advisory: { status: string; currentVersion: string; latestVersion: string | null },
): void {
  app(ctx);
  fixture(ctx).local.providers = [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      versionAdvisory: { ...advisory, canUpdate: advisory.status === "behind_latest" },
    },
  ];
}

step(
  "npm would install an older version than the latest published release",
  (ctx: SettingsWorld) => {
    codexAdvisory(ctx, {
      status: "behind_latest",
      currentVersion: "0.1.0",
      latestVersion: "9.8.0",
    });
  },
);

step(
  "npm finds nothing newer than the installed version it would install",
  (ctx: SettingsWorld) => {
    codexAdvisory(ctx, { status: "current", currentVersion: "0.1.0", latestVersion: "0.1.0" });
  },
);

step("the user checks a global npm provider for updates", async (ctx: SettingsWorld) => {
  await openUpdates(ctx);
});

step(
  "only the version npm would install is offered if it is newer than the installed one",
  (ctx: SettingsWorld) => {
    expect(words(pageText(ctx))).toContain("Codex on This machine 0.1.0 → 9.8.0 · Update");
  },
);

step("the provider reads as current", (ctx: SettingsWorld) => {
  const page = words(pageText(ctx));
  expect(page).toContain("Every provider is on its latest release.");
  expect(page).not.toContain("Codex on");
});

step("npm cannot check an installed provider's eligible releases", async (ctx: SettingsWorld) => {
  codexAdvisory(ctx, { status: "unknown", currentVersion: "0.1.0", latestVersion: null });
  await openUpdates(ctx);
});

step("the user sees no advertised update based on the registry tag alone", (ctx: SettingsWorld) => {
  const page = words(pageText(ctx));
  expect(page).toContain("Every provider is on its latest release.");
  expect(page).not.toContain("Codex on");
});

step("updating Codex takes longer than the MC waits", (ctx: SettingsWorld) => {
  codexAdvisory(ctx, {
    status: "behind_latest",
    currentVersion: "0.50.0",
    latestVersion: "0.51.0",
  });
  mc(ctx).on("server.updateProvider", () => ({
    providers: [
      {
        instanceId: "codex",
        driver: "codex",
        displayName: "Codex",
        updateState: { status: "failed", message: "Update timed out after 30 minutes." },
      },
    ],
  }));
});

step("the user updates Codex", async (ctx: SettingsWorld) => {
  await openUpdates(ctx);
  await chooseRow(ctx, "Codex on This machine");
  await settle(ctx);
});
