import { describe, expect, it } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";
import { serverUpdateScopeReason, type TuiUpdateNotice } from "./updates.ts";

describe("serverUpdateScopeReason", () => {
  it("requires both access:write and terminal:operate", () => {
    expect(
      serverUpdateScopeReason(["orchestration:operate", "access:write", "terminal:operate"]),
    ).toBeNull();
    expect(serverUpdateScopeReason(["orchestration:operate", "terminal:operate"])).toBe(
      "Updating a server needs a session that can manage this machine and use its terminal (access:write).",
    );
    expect(serverUpdateScopeReason(["orchestration:operate", "access:write"])).toBe(
      "Updating a server needs a session that can manage this machine and use its terminal (terminal:operate).",
    );
    expect(serverUpdateScopeReason(["orchestration:operate"])).toBe(
      "Updating a server needs a session that can manage this machine and use its terminal (access:write, terminal:operate).",
    );
    expect(serverUpdateScopeReason([])).toBe(
      "Updating a server needs a session that can manage this machine and use its terminal (access:write, terminal:operate).",
    );
    expect(serverUpdateScopeReason(null)).toBeNull();
    expect(serverUpdateScopeReason(undefined)).toBeNull();
  });
});

function bootUpdates(options: {
  sessionScopes: ReadonlyArray<string> | null;
  localCapabilities?: Record<string, unknown>;
  holdSession?: boolean;
}) {
  const providers = [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      versionAdvisory: {
        status: "behind_latest",
        currentVersion: "0.50.0",
        latestVersion: "0.51.0",
        canUpdate: true,
      },
    },
  ];
  const fake = fakeClient({
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers,
        environment: {
          environmentId: "local",
          label: "server",
          serverVersion: "1.3.0",
          capabilities: options.localCapabilities ?? { serverSelfUpdate: "boot-service" },
        },
      }) as never,
  });
  fake.settings.sessionScopes = options.sessionScopes;
  fake.settings.session.hold = options.holdSession ?? false;
  fake.settings.on("server.refreshProviders", () => ({ providers }));
  fake.settings.on("server.updateProvider", () => ({
    providers: [
      {
        ...providers[0],
        updateState: { status: "succeeded", message: null },
      },
    ],
  }));
  fake.settings.on("server.updateServer", (payload: { targetVersion: string }) => ({
    targetVersion: payload.targetVersion,
  }));
  const copied: string[] = [];
  const host = createHost({
    client: fake.client,
    size: { columns: 120, rows: 40 },
    log: () => {},
    appVersion: "1.4.0",
    copyToClipboard: (text) => {
      copied.push(text);
      return true;
    },
  });
  fake.connect();
  return { fake, host, copied };
}

async function openUpdates(host: ReturnType<typeof createHost>) {
  host.dispatch("section.open", { id: "updates" });
  await host.settled();
  return host.state.get("settingsSection") as TuiSettingsSectionState;
}

const pageWords = (page: TuiSettingsSectionState) => page.lines.join("\n").replace(/\s+/g, " ");

describe("TUI server update scope gating", () => {
  it("disables server updates, hides Update all, and keeps provider updates working when missing access:write", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: ["orchestration:read", "orchestration:operate", "terminal:operate"],
    });
    await host.settled();

    const notice = host.state.get("updateNotice") as TuiUpdateNotice | null;
    expect(notice?.blockedReason).toContain("access:write");
    expect(notice?.text).toContain("access:write");
    host.dispatch("palette.open");
    const palette = host.state.get("palette") as { commands: ReadonlyArray<{ id: string }> };
    expect(palette.commands.some((c) => c.id === "update.notice.dismiss")).toBe(true);
    expect(palette.commands.some((c) => c.id === "update.notice.open")).toBe(false);
    host.dispatch("palette.close");

    const page = await openUpdates(host);
    const words = pageWords(page);
    expect(words).toContain("server 1.3.0 → 1.4.0 · Update unavailable");
    expect(words).toContain("(access:write)");
    expect(words).not.toContain("Update all machines");

    // Activating the blocked server rows is a no-op (never calls server.updateServer).
    host.dispatch("section.activate", { id: "server-local" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);

    // Provider updates stay gated on orchestration:operate and still run.
    host.dispatch("section.activate", { id: "provider-local\u0000codex" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateProvider").length).toBe(1);
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);
  });

  it("says why on the status line when the MC rejects a provider update", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: ["orchestration:read", "orchestration:operate", "terminal:operate"],
    });
    fake.settings.on("server.updateProvider", () => {
      throw new Error("The connection to the server was lost.");
    });
    await host.settled();
    await openUpdates(host);

    host.dispatch("section.activate", { id: "provider-local\u0000codex" });
    await host.settled();
    expect(host.state.get("status")).toEqual({
      kind: "error",
      text: "The connection to the server was lost.",
    });
  });

  it("keeps manual command copy unblocked even when server-update scopes are missing", async () => {
    const { fake, host, copied } = bootUpdates({
      sessionScopes: ["orchestration:read", "orchestration:operate"],
      localCapabilities: {},
    });
    await host.settled();
    const notice = host.state.get("updateNotice") as TuiUpdateNotice | null;
    expect(notice?.blockedReason).toBeUndefined();

    const page = await openUpdates(host);
    expect(pageWords(page)).toContain("server 1.3.0 → 1.4.0 · Copy update command");
    host.dispatch("section.activate", { id: "server-local" });
    await host.settled();
    expect(copied).toEqual(["npx hal-c2@1.4.0"]);
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);
  });

  it("shows the notice before the session read lands and offers its action only once it allows", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: [
        "orchestration:read",
        "orchestration:operate",
        "access:write",
        "terminal:operate",
      ],
      holdSession: true,
    });
    await host.settled();

    // The read is still out: the notice is there, says so, and offers no Update.
    expect(fake.settings.session.asked).toBeGreaterThan(0);
    let notice = host.state.get("updateNotice") as TuiUpdateNotice | null;
    expect(notice?.text).toContain("server is on 1.3.0, behind this app (1.4.0)");
    expect(notice?.text).toContain("Checking whether this session may update it");
    expect(notice?.pending).toBe(true);
    host.dispatch("palette.open");
    let palette = host.state.get("palette") as { commands: ReadonlyArray<{ id: string }> };
    expect(palette.commands.some((c) => c.id === "update.notice.open")).toBe(false);
    expect(palette.commands.some((c) => c.id === "update.notice.dismiss")).toBe(true);
    host.dispatch("palette.close");

    fake.settings.answerSessions();
    await new Promise((resolve) => setTimeout(resolve, 0));
    notice = host.state.get("updateNotice") as TuiUpdateNotice | null;
    expect(notice?.pending).toBeUndefined();
    expect(notice?.blockedReason).toBeUndefined();
    expect(notice?.text).toContain('Update it: ^K, "Updates".');
    host.dispatch("palette.open");
    palette = host.state.get("palette") as { commands: ReadonlyArray<{ id: string }> };
    expect(palette.commands.some((c) => c.id === "update.notice.open")).toBe(true);
  });

  it("keeps a known Update offer across a reconnection while the new session read is out", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: [
        "orchestration:read",
        "orchestration:operate",
        "access:write",
        "terminal:operate",
      ],
      holdSession: true,
    });
    await host.settled();
    fake.settings.answerSessions();
    await new Promise((resolve) => setTimeout(resolve, 0));
    const asked = fake.settings.session.asked;

    // The connection drops and comes back: the server is read again, the session too.
    fake.connect();
    await host.settled();
    expect(fake.settings.session.asked).toBeGreaterThan(asked);
    const notice = host.state.get("updateNotice") as TuiUpdateNotice | null;
    expect(notice?.pending).toBeUndefined();
    expect(notice?.text).toContain('Update it: ^K, "Updates".');
    host.dispatch("palette.open");
    const palette = host.state.get("palette") as { commands: ReadonlyArray<{ id: string }> };
    expect(palette.commands.some((c) => c.id === "update.notice.open")).toBe(true);
  });

  it("asks again on reopening while an earlier opening's read is out, and drops that read's failure", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: ["orchestration:read", "orchestration:operate", "access:write"],
    });
    await host.settled();
    fake.settings.session.hold = true;
    const before = fake.settings.session.asked;
    await openUpdates(host);
    expect(fake.settings.session.asked).toBe(before + 1);

    host.dispatch("section.close");
    await openUpdates(host);
    expect(fake.settings.session.asked).toBe(before + 2);

    // The first opening's read fails; the reopened page does not show it.
    fake.settings.session.refusal = "no";
    fake.settings.answerSessions(1);
    await host.settled();
    await new Promise((resolve) => setTimeout(resolve, 0));
    let page = host.state.get("settingsSection") as TuiSettingsSectionState;
    expect(pageWords(page)).not.toContain("refused to describe your session");
    expect(pageWords(page)).toContain("Update");

    // The reopened read's own answer applies.
    fake.settings.session.refusal = null;
    fake.settings.answerSessions();
    await host.settled();
    await new Promise((resolve) => setTimeout(resolve, 0));
    page = host.state.get("settingsSection") as TuiSettingsSectionState;
    expect(pageWords(page)).not.toContain("refused to describe your session");
  });
});

describe("how another machine's server updates", () => {
  const boot = () => {
    const booted = bootUpdates({ sessionScopes: null });
    booted.fake.cluster.members = [
      {
        id: "env-laptop",
        label: "laptop",
        addresses: ["laptop.example:47730"],
        version: "1.3.0",
        connected: true,
      },
    ];
    return booted;
  };

  it("holds only its own row until the machine has said", async () => {
    const { fake, host } = boot();
    const asked = Promise.withResolvers<{ serverSelfUpdate: "boot-service" }>();
    fake.settings.capabilitiesOf = () => asked.promise;
    host.dispatch("section.open", { id: "updates" });
    const words = () => pageWords(host.state.get("settingsSection") as TuiSettingsSectionState);
    while (!words().includes("laptop 1.3.0")) await Promise.resolve();
    expect(words()).toContain("laptop 1.3.0 → 1.4.0 · Checking how it updates…");
    expect(words()).toContain("server 1.3.0 → 1.4.0 · Update server");

    asked.resolve({ serverSelfUpdate: "boot-service" });
    await host.settled();
    expect(words()).toContain("laptop 1.3.0 → 1.4.0 · Update server");
  });

  it("offers the command when the machine cannot say", async () => {
    const { fake, host } = boot();
    fake.settings.capabilitiesOf = () => null;
    expect(pageWords(await openUpdates(host))).toContain(
      "laptop 1.3.0 → 1.4.0 · Copy update command",
    );
  });

  const words = (host: ReturnType<typeof createHost>) =>
    pageWords(host.state.get("settingsSection") as TuiSettingsSectionState);
  const status = (host: ReturnType<typeof createHost>) =>
    (host.state.get("status") as { text: string }).text;
  type Laptop = { version?: string; connected?: boolean };
  /** The MC tells this about the laptop from now on, and says its cluster changed. */
  const told = async ({ fake, host }: ReturnType<typeof boot>, laptop: Laptop) => {
    fake.cluster.members = [{ ...fake.cluster.members[0]!, ...laptop }];
    fake.emitCluster();
    await host.settled();
  };
  const updated = async () => {
    const booted = boot();
    booted.fake.settings.capabilitiesOf = () => ({ serverSelfUpdate: "boot-service" });
    await openUpdates(booted.host);
    booted.host.dispatch("section.activate", { id: "server-env-laptop" });
    await booted.host.settled();
    return booted;
  };

  it("asks again how a machine updates after it changed, and waits for the answer", async () => {
    const booted = boot();
    const { fake, host } = booted;
    fake.settings.capabilitiesOf = () => ({ serverSelfUpdate: "boot-service" });
    expect(pageWords(await openUpdates(host))).toContain("laptop 1.3.0 → 1.4.0 · Update server");

    // It came back as a server started by hand, which cannot update itself.
    const asked = Promise.withResolvers<Record<string, never>>();
    fake.settings.capabilitiesOf = () => asked.promise;
    fake.cluster.members = [{ ...fake.cluster.members[0]!, version: "1.3.1" }];
    fake.emitCluster();
    while (!words(host).includes("laptop 1.3.1")) await Promise.resolve();
    expect(words(host)).toContain("laptop 1.3.1 → 1.4.0 · Checking how it updates…");
    host.dispatch("section.activate", { id: "server-env-laptop" });
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);

    asked.resolve({});
    await host.settled();
    expect(words(host)).toContain("laptop 1.3.1 → 1.4.0 · Copy update command");
  });

  it("does not say a machine is back before it tells its new version", async () => {
    const booted = await updated();
    const { fake, host } = booted;
    expect(words(host)).toContain("laptop 1.3.0 → 1.4.0 · Restarting…");
    expect(words(host)).not.toContain("reconnected on");
    expect(status(host)).toBe("laptop took the update and is restarting on 1.4.0.");
    // Neither its row nor "Update all machines" asks it again.
    expect(words(host)).not.toContain("Update all machines");
    host.dispatch("section.activate", { id: "server-env-laptop" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateServer").length).toBe(1);

    await told(booted, { connected: false });
    expect(words(host)).not.toContain("reconnected on");
    await told(booted, { connected: true, version: "1.4.0" });
    expect(words(host)).toContain("laptop was updated and reconnected on 1.4.0.");
    expect(words(host)).toContain("laptop 1.4.0 · up to date");
    expect(status(host)).toBe("laptop was updated and reconnected on 1.4.0.");
  });

  it("offers the update again to a machine that came back on the version it left", async () => {
    const booted = await updated();
    await told(booted, { connected: false });
    await told(booted, { connected: true });
    expect(words(booted.host)).toContain("laptop 1.3.0 → 1.4.0 · Update server");
    expect(words(booted.host)).not.toContain("reconnected on");

    // The version it runs was only told late: the update is over after all.
    await told(booted, { version: "1.4.0" });
    expect(words(booted.host)).toContain("laptop was updated and reconnected on 1.4.0.");
  });

  it("does not take this machine's version from before its restart for the new one", async () => {
    const { fake, host } = bootUpdates({ sessionScopes: null });
    await openUpdates(host);
    host.dispatch("section.activate", { id: "server-local" });
    await host.settled();
    expect(words(host)).toContain("server 1.3.0 → 1.4.0 · Restarting…");
    expect(words(host)).not.toContain("reconnected on");

    // It came back on the version it left: nothing changed in the list, and the update is
    // offered again.
    fake.emitConnection("reconnecting");
    fake.emitConnection("connected");
    await host.settled();
    expect(words(host)).toContain("server 1.3.0 → 1.4.0 · Update server");
    expect(words(host)).not.toContain("reconnected on");
  });
});
