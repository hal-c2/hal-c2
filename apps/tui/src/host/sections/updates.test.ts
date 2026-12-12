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
  links?: ReadonlyArray<{
    id: string;
    label: string;
    serverVersion: string;
    capabilities: Record<string, unknown>;
    scopes: ReadonlyArray<string>;
  }>;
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
  fake.settings.on("hal-c2.environmentLinks", () =>
    (options.links ?? []).map((link) => ({
      environment: {
        environmentId: link.id,
        label: link.label,
        serverVersion: link.serverVersion,
        capabilities: link.capabilities,
      },
      origin: `http://${link.id}.example:3773`,
      online: true,
      scopes: [...link.scopes],
    })),
  );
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

const pageWords = (page: TuiSettingsSectionState) =>
  page.lines.join("\n").replace(/\s+/g, " ");

describe("TUI server update scope gating", () => {
  it("disables server updates, hides Update all, and keeps provider updates working when missing access:write", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: ["orchestration:read", "orchestration:operate", "terminal:operate"],
      links: [
        {
          id: "env-workstation",
          label: "workstation",
          serverVersion: "1.3.0",
          capabilities: { serverSelfUpdate: "boot-service" },
          scopes: [
            "orchestration:read",
            "orchestration:operate",
            "access:write",
            "terminal:operate",
          ],
        },
      ],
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
    expect(words).toContain("workstation 1.3.0 → 1.4.0 · Update unavailable");
    expect(words).toContain("(access:write)");
    expect(words).not.toContain("Update all machines");

    // Activating the blocked server rows is a no-op (never calls server.updateServer).
    host.dispatch("section.activate", { id: "server-local" });
    host.dispatch("section.activate", { id: "server-env-workstation" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);

    // Provider updates stay gated on orchestration:operate and still run.
    host.dispatch("section.activate", { id: "provider-local\u0000codex" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateProvider").length).toBe(1);
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);
  });

  it("gates a linked machine when its link lacks terminal:operate while leaving the local server updatable", async () => {
    const { fake, host } = bootUpdates({
      sessionScopes: [
        "orchestration:read",
        "orchestration:operate",
        "access:write",
        "terminal:operate",
      ],
      links: [
        {
          id: "env-workstation",
          label: "workstation",
          serverVersion: "1.3.0",
          capabilities: { serverSelfUpdate: "boot-service" },
          scopes: ["orchestration:read", "orchestration:operate", "access:write"],
        },
      ],
    });
    const page = await openUpdates(host);
    const words = pageWords(page);
    expect(words).toContain("server 1.3.0 → 1.4.0 · Update server");
    expect(words).toContain("workstation 1.3.0 → 1.4.0 · Update unavailable");
    expect(words).toContain("(terminal:operate)");
    expect(words).not.toContain("Update all machines");

    host.dispatch("section.activate", { id: "server-env-workstation" });
    await host.settled();
    expect(fake.settings.callsTo("server.updateServer")).toEqual([]);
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
});
