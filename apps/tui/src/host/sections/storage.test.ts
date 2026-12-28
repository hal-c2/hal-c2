import { describe, expect, it } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import { reclaimRows } from "./storage.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";
import type { StoreSpaceStatus } from "@hal-c2/contracts";

function boot() {
  const fake = fakeClient({
    getServerConfig: (async () => ({
      settings: {},
      environment: { environmentId: "here", label: "Here", capabilities: { storageCleanup: true } },
    })) as never,
  });
  const document = { settings: { theme: "dark" } as Record<string, unknown>, version: 4 };
  let staleOnce = true;
  /** What a write waits for before the MC takes it. */
  const writes = { wait: (_settings: any): Promise<void> | null => null };
  fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
  fake.settings.on("hal-c2.writeSettings", async (payload) => {
    await writes.wait(payload.settings);
    // Another client wrote first: the MC asks for the change again.
    if (staleOnce) {
      staleOnce = false;
      document.version += 1;
      throw new Error("settings changed");
    }
    if (payload.version !== document.version) throw new Error("settings changed");
    document.settings = payload.settings;
    document.version += 1;
    return { version: document.version };
  });
  const host = createHost({ client: fake.client, size: { columns: 120, rows: 40 }, log: () => {} });
  const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
  return { fake, host, document, page, writes };
}

describe("storage settings", () => {
  it("turns a rule on, keeping the other settings and retrying a stale write", async () => {
    const { fake, host, document, page } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "storage" });
    await host.settled();
    expect(page().lines.join("\n")).toMatch(/Delete merged worktrees\s+off/);

    host.dispatch("section.activate", { id: "rule-worktreeOnMerge" });
    await host.settled();
    expect(document.settings).toEqual({ theme: "dark", storageCleanup: { worktreeOnMerge: true } });
    expect(fake.settings.callsTo("hal-c2.writeSettings")).toHaveLength(2);
    expect(page().lines.join("\n")).toMatch(/Delete merged worktrees\s+on/);
    host.destroy();
  });

  it("takes a number of days through the field, and blank turns the rule off", async () => {
    const { fake, host, document, page } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "storage" });
    await host.settled();
    host.dispatch("section.activate", { id: "rule-logsAfterDays" });
    expect(host.state.get("mode")).toBe("sectionInput");
    host.dispatch("section.input.submit", { text: "30" });
    await host.settled();
    expect(document.settings.storageCleanup).toEqual({ logsAfterDays: 30 });
    expect(page().lines.join("\n")).toMatch(/Delete old rotated logs\s+after 30 days/);

    host.dispatch("section.activate", { id: "rule-logsAfterDays" });
    host.dispatch("section.input.submit", { text: "" });
    await host.settled();
    expect(document.settings.storageCleanup).toEqual({ logsAfterDays: null });
    host.destroy();
  });

  it("two quick changes of a rule end on the last one", async () => {
    const { fake, host, document } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "storage" });
    await host.settled();
    // The first save is still reading the settings when the second is entered.
    const first = fake.settings.hold("hal-c2.readSettings");
    for (const text of ["30", "60"]) {
      host.dispatch("section.activate", { id: "rule-logsAfterDays" });
      host.dispatch("section.input.submit", { text });
    }
    await first.arrived;
    // Time for the second to overtake the first, if it did not wait.
    await new Promise((done) => setTimeout(done, 0));
    first.release();
    await host.settled();
    expect(document.settings.storageCleanup).toEqual({ logsAfterDays: 60 });
    host.destroy();
  });
});

describe("the storage page after a change", () => {
  const RULE = "rule-threadDirectoriesOnMerge";
  const shown = (page: () => TuiSettingsSectionState) =>
    /Delete registered directories of merged threads\s+(\S+)/.exec(page().lines.join("\n"))?.[1];
  const opened = async () => {
    const booted = boot();
    booted.fake.connect();
    booted.host.dispatch("section.open", { id: "storage" });
    await booted.host.settled();
    return booted;
  };
  /** Keeps the write that turns the rule on out until it is let go. */
  const heldBack = (writes: ReturnType<typeof boot>["writes"]) => {
    const arrived = Promise.withResolvers<void>();
    const gate = Promise.withResolvers<void>();
    writes.wait = (settings) => {
      if (settings.storageCleanup?.threadDirectoriesOnMerge !== true) return null;
      arrived.resolve();
      return gate.promise;
    };
    return { arrived: arrived.promise, release: gate.resolve };
  };
  const turnOn = (host: ReturnType<typeof createHost>) => {
    host.dispatch("section.activate", { id: RULE });
    host.dispatch("section.confirm.yes");
  };

  it("shows the last of two quick changes, so the next press undoes it", async () => {
    const { host, document, page, writes } = await opened();
    // The page is read again after the first save, before the second one is written.
    const second = heldBack(writes);
    host.dispatch("section.activate", { id: "rule-worktreeOnMerge" });
    turnOn(host);
    await second.arrived;
    while (!/Delete merged worktrees\s+on/.test(page().lines.join("\n"))) await Promise.resolve();
    expect(shown(page)).toBe("off");
    second.release();
    await host.settled();
    expect(shown(page)).toBe("on");

    host.dispatch("section.activate", { id: RULE });
    await host.settled();
    expect(page().confirm).toBeNull();
    expect(document.settings.storageCleanup).toEqual({
      worktreeOnMerge: true,
      threadDirectoriesOnMerge: false,
    });
    expect(shown(page)).toBe("off");
    host.destroy();
  });

  it("shows a change that landed after the page was opened again", async () => {
    const { host, page, writes } = await opened();
    const write = heldBack(writes);
    turnOn(host);
    await write.arrived;
    host.dispatch("section.close");
    host.dispatch("section.open", { id: "storage" });
    while (shown(page) === undefined) await Promise.resolve();
    expect(shown(page)).toBe("off");
    write.release();
    await host.settled();
    expect(shown(page)).toBe("on");
    host.destroy();
  });

  it("shows how Delete now went when the page was read again meanwhile", async () => {
    const { fake, host, page } = await opened();
    fake.settings.on("hal-c2.deleteStorageNow", () => ({ entries: [], bytesRecovered: 512 }));
    const run = fake.settings.hold("hal-c2.deleteStorageNow");
    host.dispatch("section.activate", { id: "delete-now" });
    await run.arrived;
    host.dispatch("section.activate", { id: "rule-worktreeOnMerge" });
    while (!/Delete merged worktrees\s+on/.test(page().lines.join("\n"))) await Promise.resolve();
    expect(page().lines.join("\n")).toContain("running…");
    run.release();
    await host.settled();
    expect(page().lines.join("\n")).not.toContain("running…");
    expect(page().lines.join("\n")).toContain("Here: 512 B recovered");
    host.destroy();
  });
});

describe("storage settings across a cluster", () => {
  it("does not turn the registered directories rule on here for a machine that left", async () => {
    const { fake, host, page } = boot();
    fake.cluster.members = [
      { id: "env-studio", label: "Studio", addresses: ["studio:47730"], connected: true },
    ];
    fake.connect();
    host.dispatch("section.open", { id: "storage" });
    await host.settled();
    host.dispatch("section.activate", { id: "scope" });
    await host.settled();
    host.dispatch("section.activate", { id: "rule-threadDirectoriesOnMerge" });
    expect(page().confirm!.lines.join(" ")).toContain("on Studio?");
    // Studio leaves before the user says yes, and the page falls back to this machine.
    fake.cluster.members = [];
    fake.emitCluster();
    await host.settled();
    host.dispatch("section.confirm.yes");
    await host.settled();
    const writes = fake.settings.callsTo("hal-c2.writeSettings");
    expect(writes.length).toBeGreaterThan(0);
    expect(new Set(writes.map((call) => call.environmentId))).toEqual(new Set(["env-studio"]));
    host.destroy();
  });

  it("falls back to this machine when the picked one leaves, and shows one that joins", async () => {
    const { fake, host, document, page } = boot();
    document.settings.storageCleanup = { worktreeOnMerge: true };
    fake.connect();
    host.dispatch("section.open", { id: "storage" });
    await host.settled();
    expect(page().lines.join("\n")).not.toMatch(/Applies to/);

    // A machine joins while the page is open: the scope row appears.
    fake.cluster.members = [
      { id: "env-studio", label: "Studio", addresses: ["studio:47730"], connected: true },
    ];
    fake.emitCluster();
    await host.settled();
    expect(page().lines.join("\n")).toMatch(/Applies to\s+Here/);

    // The user picks Studio, which then leaves: back to this machine's settings.
    host.dispatch("section.activate", { id: "scope" });
    await host.settled();
    expect(page().lines.join("\n")).toMatch(/Applies to\s+Studio/);
    fake.cluster.members = [];
    fake.emitCluster();
    await host.settled();
    const lines = page().lines.join("\n");
    expect(lines).not.toMatch(/Applies to/);
    expect(lines).toMatch(/Delete merged worktrees\s+on/);
    host.destroy();
  });
});

describe("settings pages follow the cluster", () => {
  it("the open subagents page shows a machine that joins", async () => {
    const { fake, host, page } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "subagents" });
    await host.settled();
    expect(page().lines.join("\n")).not.toMatch(/Machine/);
    fake.cluster.members = [
      { id: "env-studio", label: "Studio", addresses: ["studio:47730"], connected: true },
    ];
    fake.emitCluster();
    await host.settled();
    expect(page().lines.join("\n")).toMatch(/Machine\s+Here/);
    host.destroy();
  });
});

describe("reclaimRows", () => {
  const GIB = 1024 ** 3;
  const machine = (id: string) => ({
    id,
    label: id,
    local: false,
    online: true,
    version: null,
    capabilities: null,
    host: null,
    scopes: null,
  });
  const status = (free: number, suggest: boolean): StoreSpaceStatus => ({
    storeBytes: 6 * GIB,
    reclaimableBytes: free * GIB,
    givesSpaceBack: false,
    suggestReclaim: suggest,
    doctorCommand: "hal-c2-mc doctor --fix",
    canReclaim: true,
  });

  it("lists the suggested stores and failed reclaims, largest first", () => {
    const rows = reclaimRows(
      ["a", "b", "c", "d", "e"].map(machine),
      new Map([
        ["a", status(1.1, true)],
        ["b", status(2.4, true)],
        ["c", status(0.5, false)],
        ["d", null],
        ["e", { ...status(0, false), reclaimFailure: "Not enough free disk." }],
      ]),
    );
    expect(rows.map((row) => [row.machine.id, row.size, row.failure])).toEqual([
      ["b", "2.4 GiB", ""],
      ["a", "1.1 GiB", ""],
      ["e", "0.0 GiB", "Not enough free disk."],
    ]);
    // About a minute offline for every 2 GiB the store keeps.
    expect(rows[0]!.offlineMinutes).toBe(2);
  });
});
