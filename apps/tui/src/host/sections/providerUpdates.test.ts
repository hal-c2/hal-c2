import { describe, expect, it } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import {
  ClusterDisconnectedError,
  ClusterRpcError,
} from "../../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

const codex = (more: Record<string, unknown> = {}) => ({
  instanceId: "codex",
  driver: "codex",
  displayName: "Codex",
  versionAdvisory: { status: "behind_latest", currentVersion: "1", latestVersion: "2" },
  ...more,
});
const running = codex({ updateState: { status: "running", message: null } });
const unchanged = codex({ updateState: { status: "unchanged", message: "Still outdated." } });
const current = codex({
  versionAdvisory: { status: "current", currentVersion: "2", latestVersion: "2" },
  updateState: { status: "succeeded", message: null },
});

/** The Providers page of a terminal on "desk", with "laptop" in its cluster; both have Codex 1. */
async function openProviders(scopes: ReadonlyArray<string> | null = null) {
  const fake = fakeClient({
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers: [codex()],
        environment: { environmentId: "local", label: "desk", serverVersion: "1.0.0" },
      }) as never,
  });
  fake.settings.sessionScopes = scopes;
  fake.settings.memberProviders.set("env-laptop", [codex()]);
  fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
  const laptop = { id: "env-laptop", label: "laptop", addresses: [], connected: true };
  fake.cluster.members = [laptop] as never;
  const host = createHost({
    client: fake.client,
    size: { columns: 120, rows: 40 },
    log: () => {},
  });
  fake.connect();
  const open = async (id = "providers") => {
    host.dispatch("section.open", { id });
    await host.settled();
  };
  await open();
  const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
  return {
    host,
    open,
    settings: fake.settings,
    words: () => page().lines.join("\n").replace(/\s+/g, " "),
    status: () => host.state.get("status") as { text: string; kind: string },
    choose: (id: string) => host.dispatch("section.activate", { id }),
    /** The cluster says whether the laptop is there. */
    laptopIs: async (connected: boolean) => {
      fake.cluster.members = [{ ...laptop, connected }] as never;
      fake.emitCluster();
      await host.settled();
    },
  };
}
const LAPTOP = "provider-env-laptop\u0000codex";

describe("provider updates on several machines", () => {
  it("starts with the providers, not with their updates", async () => {
    const { host, words } = await openProviders();
    expect((host.state.get("settingsSection") as TuiSettingsSectionState).selectedId).toBe(
      "provider-codex",
    );
    expect(words()).toContain("Update all 2 updates on 2 machines");
  });

  it("does not call an update failed that no answer came to: the machine tells the rest", async () => {
    for (const cause of [
      new ClusterDisconnectedError("disconnected", true),
      new ClusterRpcError("MC unavailable: noconnection", null),
      // An update may take longer than the MC waits for one it passed on.
      new ClusterRpcError("server.updateProvider timed out", null),
    ]) {
      const { host, settings, words, status, choose } = await openProviders();
      const answer = settings.hold("server.updateProvider");
      settings.on("server.updateProvider", () => ({}));
      choose(LAPTOP);
      await answer.arrived;
      expect(words()).toContain("Codex on laptop 1 → 2 · Updating…");
      settings.emitProviders([running], "env-laptop");
      answer.release(cause);
      await host.settled();
      expect(words()).toContain("Codex on laptop 1 → 2 · Updating…");
      expect(words()).not.toContain("Failed");
      expect(status().text).toBe(
        "Codex on laptop: no answer came about the update, which may go on there.",
      );
      settings.emitProviders([unchanged], "env-laptop");
      expect(words()).toContain("Codex on laptop Not updated: Still outdated.");
    }
  });

  it("keeps what a machine told over an older answer to the update", async () => {
    const answers = [
      new Error("npm is away."),
      { providers: [codex({ updateState: { status: "failed", message: "npm is away." } })] },
    ];
    for (const answered of answers) {
      const { host, settings, words, status, choose } = await openProviders();
      settings.on("server.updateProvider", () => answered);
      const answer = settings.hold("server.updateProvider");
      choose(LAPTOP);
      await answer.arrived;
      // Another client's update went through before this one's answer came.
      settings.emitProviders([current], "env-laptop");
      answer.release(answered instanceof Error ? answered : undefined);
      await host.settled();
      expect(words()).not.toContain("Codex on laptop");
      expect(status()?.text ?? "").not.toContain("npm is away.");
    }
  });

  it("keeps a failure told after the update that is only now answered", async () => {
    const { host, settings, words, choose } = await openProviders();
    settings.on("server.updateProvider", () => ({ providers: [current] }));
    const answer = settings.hold("server.updateProvider");
    choose(LAPTOP);
    await answer.arrived;
    settings.emitProviders([running], "env-laptop");
    settings.emitProviders([unchanged], "env-laptop");
    answer.release();
    await host.settled();
    expect(words()).toContain("Codex on laptop Not updated: Still outdated.");
  });

  it("says how an update ended when its machine told nothing of it meanwhile", async () => {
    const { host, settings, words, status, choose } = await openProviders();
    settings.on("server.updateProvider", () => ({ providers: [unchanged] }));
    const answer = settings.hold("server.updateProvider");
    choose(LAPTOP);
    await answer.arrived;
    settings.emitProviders([codex()], "env-laptop");
    answer.release();
    await host.settled();
    expect(words()).toContain("Codex on laptop Not updated: Still outdated.");
    expect(status()).toEqual({ text: "Still outdated.", kind: "error" });
  });

  it("keeps what a machine told over an older list that arrives after it", async () => {
    const { host, settings, words, choose } = await openProviders();
    settings.on("server.refreshProviders", () => ({ providers: [running] }));
    const answers = [
      settings.hold("server.refreshProviders"),
      settings.hold("server.refreshProviders"),
    ];
    choose("refresh-all");
    await Promise.all(answers.map(({ arrived }) => arrived));
    settings.emitProviders([current], "env-laptop");
    settings.emitProviders([current]);
    for (const { release } of answers) release();
    await host.settled();
    expect(words()).toContain("Every provider is on its latest release.");
  });

  it("asks an update once, also from a page opened again while it is out", async () => {
    const { host, open, settings, words, choose } = await openProviders();
    settings.on("server.updateProvider", () => ({ providers: [current] }));
    const answer = settings.hold("server.updateProvider");
    choose(LAPTOP);
    await answer.arrived;
    host.dispatch("section.close");
    host.dispatch("section.open", { id: "providers" });
    while (!words().includes("Codex on laptop")) await Promise.resolve();
    expect(words()).toContain("Codex on laptop 1 → 2 · Updating…");
    expect(words()).toContain("Update all 1 update on 1 machine");
    choose(LAPTOP);
    settings.emitProviders([current], "env-laptop");
    answer.release();
    await host.settled();
    expect(settings.callsTo("server.updateProvider")).toHaveLength(1);
    await open();
    expect(words()).not.toContain("Codex on laptop");
  });

  it("drops a machine that goes away, and takes it up again when it is back", async () => {
    const { settings, words, laptopIs } = await openProviders();
    await laptopIs(false);
    expect(words()).toContain("laptop is offline.");
    expect(words()).toContain("Update all 1 update on 1 machine");
    settings.memberProviders.set("env-laptop", [current]);
    await laptopIs(true);
    expect(words()).not.toContain("laptop is offline.");
    expect(words()).toContain("Update all 1 update on 1 machine");
  });

  it("says which machine could not check its providers, and keeps the rest", async () => {
    const { host, settings, words, status, choose } = await openProviders();
    settings.on("server.refreshProviders", (_payload, environmentId) => {
      if (environmentId) throw new Error("npm is away.");
      return { providers: [current] };
    });
    choose("refresh-all");
    await host.settled();
    expect(words()).toContain("laptop could not check its providers: npm is away.");
    expect(words()).not.toContain("Codex on desk");
    expect(status()).toEqual({ text: "1 machine could not check its providers.", kind: "error" });
  });

  it("offers none of it to a session that may not manage providers", async () => {
    const { host, settings, words, choose } = await openProviders(["orchestration:read"]);
    expect(words()).toContain("Codex on laptop 1 → 2 · This session may not update it");
    expect(words()).not.toContain("Update all");
    choose(LAPTOP);
    await host.settled();
    expect(settings.callsTo("server.updateProvider")).toEqual([]);
  });
});
