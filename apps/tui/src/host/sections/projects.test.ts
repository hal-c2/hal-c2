import { describe, expect, it } from "bun:test";

import { fakeClient, project, shell } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

// features/settings/project-environment.feature: the project's page shows where
// its sessions load its environment from, says what loading runs, and changes it
// as the project's override in the MC's settings.
function boot() {
  const fake = fakeClient();
  const document = { settings: { theme: "dark" } as Record<string, unknown>, version: 1 };
  fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
  fake.settings.on("hal-c2.writeSettings", (payload) => {
    if (payload.version !== document.version) throw new Error("settings changed");
    document.settings = payload.settings;
    document.version += 1;
    return { version: document.version };
  });
  const host = createHost({ client: fake.client, size: { columns: 160, rows: 50 }, log: () => {} });
  const text = () =>
    (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
  return { fake, host, document, text };
}

const overrides = (document: { settings: Record<string, unknown> }, projectId = "p1") =>
  (document.settings.projectSettingsOverrides as Record<string, Record<string, unknown>>)?.[
    projectId
  ];

function bootCluster(options: { atticOnline?: boolean } = {}) {
  const fake = fakeClient();
  const documents = new Map<string, { settings: Record<string, unknown>; version: number }>([
    ["local", { settings: { theme: "dark" }, version: 1 }],
    ["env-attic", { settings: { theme: "light" }, version: 1 }],
  ]);
  const keyFor = (environmentId: string | undefined) => environmentId ?? "local";
  let atticOnline = options.atticOnline ?? true;
  let farmSandbox: Record<string, unknown> = { on: false };

  const clusterShell = () =>
    ({
      ...shell(undefined, [
        { ...project, id: "p1", title: "shop", machineId: "env-laptop", machine: "laptop" },
        {
          ...project,
          id: "env-attic:p-farm",
          title: "farm",
          workspaceRoot: "/work/farm",
          machineId: "env-attic",
          machine: "attic",
          agentSandbox: farmSandbox,
        },
      ] as never),
      machines: [
        { id: "env-laptop", label: "laptop", online: true },
        { id: "env-attic", label: "attic", online: atticOnline },
      ],
    }) as never;

  fake.settings.on("hal-c2.readSettings", (_payload, environmentId) => {
    const doc = documents.get(keyFor(environmentId));
    if (!doc) throw new Error(`unknown environment ${environmentId}`);
    return { settings: doc.settings, version: doc.version };
  });
  fake.settings.on("hal-c2.writeSettings", (payload, environmentId) => {
    const key = keyFor(environmentId);
    const doc = documents.get(key);
    if (!doc) throw new Error(`unknown environment ${environmentId}`);
    if (payload.version !== doc.version) throw new Error("settings changed");
    doc.settings = payload.settings;
    doc.version += 1;
    // Mirror the real MC: the owning MC's shell row reflects its own projectSettingsOverrides.
    if (key === "env-attic") {
      const tier = (
        payload.settings.projectSettingsOverrides as Record<string, Record<string, unknown>>
      )?.["p-farm"]?.agentSandbox;
      farmSandbox =
        tier === "os" || tier === true
          ? { on: true, tier: "os", driver: "bubblewrap" }
          : tier === "microvm"
            ? { on: true, tier: "microvm", driver: "microvm" }
            : { on: false };
      fake.emitShell(clusterShell());
    }
    return { version: doc.version };
  });

  const host = createHost({ client: fake.client, size: { columns: 160, rows: 50 }, log: () => {} });
  const section = () => host.state.get("settingsSection") as TuiSettingsSectionState;
  const text = () => section().lines.join("\n");
  fake.connect();
  fake.emitShell(clusterShell());
  return {
    fake,
    host,
    documents,
    section,
    text,
    setAtticOnline: (online: boolean) => {
      atticOnline = online;
      fake.emitShell(clusterShell());
    },
    setFarmSandbox: (next: Record<string, unknown>) => {
      farmSandbox = next;
      fake.emitShell(clusterShell());
    },
  };
}

describe("workspace trust", () => {
  it("shows an untrusted project, asks before trusting it, and can reverse trust", async () => {
    const { fake, host, text } = boot();
    fake.connect();
    const current = fake.latestShell();
    fake.emitShell({
      ...current,
      projects: current.projects.map((project) => ({ ...project, trusted: false })),
    });

    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Workspace trust\s+Untrusted · repository commands deferred/);

    host.dispatch("section.activate", { id: "trust" });
    expect(host.state.get("mode")).toBe("sectionConfirm");
    host.dispatch("section.confirm.yes");
    await host.settled();
    expect(fake.latestShell().projects[0]?.trusted).toBe(true);
    expect(text()).toMatch(/Workspace trust\s+Trusted · repository commands may run/);

    host.dispatch("section.activate", { id: "trust" });
    await host.settled();
    expect(fake.latestShell().projects[0]?.trusted).toBe(false);
    expect(text()).toMatch(/Workspace trust\s+Untrusted · repository commands deferred/);
    host.destroy();
  });
});

describe("project environment", () => {
  it("is off until chosen, cycles through its sources and back to off", async () => {
    const { fake, host, document, text } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Project environment\s+Off/);
    expect(text()).toContain("only for a checkout you trust");
    expect(text()).not.toContain("Dotenv file");

    host.dispatch("section.activate", { id: "environment" });
    await host.settled();
    expect(overrides(document)).toEqual({ projectEnvironment: "auto" });
    expect(document.settings.theme).toBe("dark");
    expect(text()).toMatch(/Project environment\s+mise and direnv/);

    host.dispatch("section.activate", { id: "environment" });
    await host.settled();
    expect(text()).toMatch(/Project environment\s+A dotenv file/);
    expect(text()).toMatch(/Dotenv file\s+\.env/);

    host.dispatch("section.activate", { id: "environment" });
    await host.settled();
    expect(overrides(document)).toEqual({ projectEnvironment: "off" });
    expect(text()).toMatch(/Project environment\s+Off/);
    host.destroy();
  });

  it("takes the dotenv file through the field", async () => {
    const { fake, host, document, text } = boot();
    document.settings = { projectSettingsOverrides: { p1: { projectEnvironment: "dotenv" } } };
    fake.connect();
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    host.dispatch("section.activate", { id: "environment-file" });
    expect(host.state.get("mode")).toBe("sectionInput");
    host.dispatch("section.input.submit", { text: ".env.a" });
    await host.settled();
    expect(overrides(document)).toEqual({
      projectEnvironment: "dotenv",
      projectEnvironmentFile: ".env.a",
    });
    expect(text()).toMatch(/Dotenv file\s+\.env\.a/);
    host.destroy();
  });
});

// features/settings/agent-sandbox.feature: the project's page cycles through
// the containment tiers and takes the more hosts its agents may reach.
describe("agent sandbox", () => {
  it("cycles through off, OS and microVM, takes allowed hosts, and turns back off", async () => {
    const { fake, host, document, text } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Agent sandbox\s+Off/);
    expect(text()).not.toContain("Allowed hosts");

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(document)).toEqual({ agentSandbox: "os" });
    expect(text()).toMatch(/Agent sandbox\s+OS sandbox/);
    expect(text()).toMatch(/Allowed hosts\s+None/);

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(document)).toEqual({ agentSandbox: "microvm" });
    expect(text()).toMatch(/Agent sandbox\s+MicroVM/);

    host.dispatch("section.activate", { id: "sandbox-hosts" });
    expect(host.state.get("mode")).toBe("sectionInput");
    host.dispatch("section.input.submit", {
      text: "example.com, *.example.org\nhost:8443 example.com",
    });
    await host.settled();
    expect(overrides(document)).toEqual({
      agentSandbox: "microvm",
      agentSandboxAllowedHosts: ["example.com", "*.example.org", "host:8443"],
    });
    expect(text()).toMatch(/Allowed hosts\s+example\.com, \*\.example\.org, host:8443/);

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(document)?.agentSandbox).toBe("off");
    expect(text()).toMatch(/Agent sandbox\s+Off/);
    expect(text()).not.toContain("Allowed hosts");
    host.destroy();
  });

  it("reads a legacy environment boolean as the OS tier", async () => {
    const { fake, host, document, text } = boot();
    document.settings = { agentSandbox: true, agentSandboxAllowedHosts: ["intranet:8080"] };
    fake.connect();
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Agent sandbox\s+OS sandbox/);
    expect(text()).toMatch(/Allowed hosts\s+intranet:8080/);
    host.destroy();
  });

  // A project on another MC of the cluster: that MC names its sandbox on the row,
  // and the settings here leave it off.
  it("shows what the MC that owns the project names, with why it cannot sandbox", async () => {
    const { fake, host, text } = boot();
    fake.connect();
    fake.emitShell(
      shell(undefined, [
        {
          ...project,
          agentSandbox: {
            on: true,
            reason: "The agent sandbox needs socat, which this machine lacks.",
          },
        },
      ] as never),
    );
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Agent sandbox\s+OS sandbox/);
    expect(text()).toContain("needs socat, which this machine lacks. Its turns fail until it can.");
    host.destroy();
  });

  it("shows the microVM tier named by the MC that owns the project", async () => {
    const { fake, host, text } = boot();
    fake.connect();
    fake.emitShell(
      shell(undefined, [
        { ...project, agentSandbox: { on: true, tier: "microvm", driver: "microvm" } },
      ] as never),
    );
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();
    expect(text()).toMatch(/Agent sandbox\s+MicroVM/);
    host.destroy();
  });

  it("writes a remote project's sandbox, allowed hosts and environment to its owning MC under its own project id", async () => {
    const { fake, host, documents, section, text } = bootCluster();
    host.dispatch("section.open", { id: "projects", projectId: "env-attic:p-farm" });
    await host.settled();

    expect(section().title).toBe("project · farm · attic");
    expect(fake.settings.callsTo("hal-c2.readSettings").map((c) => c.environmentId)).toEqual([
      "env-attic",
    ]);
    expect(text()).toMatch(/Agent sandbox\s+Off/);

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(documents.get("env-attic")!, "p-farm")).toEqual({ agentSandbox: "os" });
    expect(overrides(documents.get("local")!, "p-farm")).toBeUndefined();
    expect(overrides(documents.get("local")!, "env-attic:p-farm")).toBeUndefined();
    expect(documents.get("local")!.version).toBe(1);
    expect(text()).toMatch(/Agent sandbox\s+OS sandbox/);

    host.dispatch("section.activate", { id: "sandbox-hosts" });
    host.dispatch("section.input.submit", { text: "api.internal.example" });
    await host.settled();
    expect(overrides(documents.get("env-attic")!, "p-farm")).toEqual({
      agentSandbox: "os",
      agentSandboxAllowedHosts: ["api.internal.example"],
    });
    expect(text()).toMatch(/Allowed hosts\s+api\.internal\.example/);

    host.dispatch("section.activate", { id: "environment" });
    await host.settled();
    expect(overrides(documents.get("env-attic")!, "p-farm")).toEqual({
      agentSandbox: "os",
      agentSandboxAllowedHosts: ["api.internal.example"],
      projectEnvironment: "auto",
    });
    expect(documents.get("local")!.version).toBe(1);
    expect(fake.settings.callsTo("hal-c2.writeSettings").map((c) => c.environmentId)).toEqual([
      "env-attic",
      "env-attic",
      "env-attic",
    ]);
    host.destroy();
  });

  it("still writes a local project in a cluster to this machine's MC", async () => {
    const { fake, host, documents } = bootCluster();
    host.dispatch("section.open", { id: "projects", projectId: "p1" });
    await host.settled();

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(documents.get("local")!, "p1")).toEqual({ agentSandbox: "os" });
    expect(documents.get("env-attic")!.version).toBe(1);
    expect(fake.settings.callsTo("hal-c2.writeSettings").map((c) => c.environmentId)).toEqual([
      undefined,
    ]);
    host.destroy();
  });

  it("ignores a late settings read from another MC after switching projects", async () => {
    const { fake, host, documents, text } = bootCluster();
    documents.get("local")!.settings = {
      projectSettingsOverrides: { p1: { agentSandbox: "microvm" } },
    };
    let resolveAttic!: (value: unknown) => void;
    const atticRead = new Promise((resolve) => {
      resolveAttic = resolve;
    });
    fake.settings.on("hal-c2.readSettings", (_payload, environmentId) => {
      if (environmentId === "env-attic") return atticRead;
      const doc = documents.get("local")!;
      return { settings: doc.settings, version: doc.version };
    });

    host.dispatch("section.open", { id: "projects", projectId: "env-attic:p-farm" });
    host.dispatch("section.back");
    host.dispatch("section.activate", { id: "project-p1" });
    await Promise.resolve();
    await Promise.resolve();
    expect(text()).toMatch(/Agent sandbox\s+MicroVM/);

    resolveAttic({ settings: { theme: "light" }, version: 1 });
    await host.settled();
    expect(text()).toMatch(/Agent sandbox\s+MicroVM/);
    host.destroy();
  });

  it("disables sandbox edits while the owning MC is offline and re-enables them on reconnect", async () => {
    const { fake, host, documents, text, setAtticOnline, setFarmSandbox } = bootCluster({
      atticOnline: false,
    });
    setFarmSandbox({ on: true, tier: "os", driver: "bubblewrap" });
    host.dispatch("section.open", { id: "projects", projectId: "env-attic:p-farm" });
    await host.settled();

    expect(fake.settings.callsTo("hal-c2.readSettings")).toEqual([]);
    expect(text()).toMatch(/Project environment\s+Unavailable/);
    expect(text()).toMatch(/Agent sandbox\s+OS sandbox/);
    expect(text()).toContain("attic is offline.");

    host.dispatch("section.activate", { id: "sandbox" });
    host.dispatch("section.activate", { id: "environment" });
    await host.settled();
    expect(fake.settings.callsTo("hal-c2.writeSettings")).toEqual([]);
    expect(documents.get("local")!.version).toBe(1);

    // Coming back online reads attic's settings and re-enables the toggle.
    setAtticOnline(true);
    await host.settled();
    expect(fake.settings.callsTo("hal-c2.readSettings").map((c) => c.environmentId)).toEqual([
      "env-attic",
    ]);
    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(overrides(documents.get("env-attic")!, "p-farm")).toEqual({ agentSandbox: "microvm" });
    expect(documents.get("local")!.version).toBe(1);
    host.destroy();
  });

  it("disables sandbox edits with the reason when the owning MC's settings cannot be read", async () => {
    const { fake, host, documents, text } = bootCluster();
    fake.settings.on("hal-c2.readSettings", (_payload, environmentId) => {
      if (environmentId === "env-attic") throw new Error("not permitted");
      const doc = documents.get("local")!;
      return { settings: doc.settings, version: doc.version };
    });

    host.dispatch("section.open", { id: "projects", projectId: "env-attic:p-farm" });
    await host.settled();

    expect(text()).toMatch(/Agent sandbox\s+Off/);
    expect(text()).toContain("Could not read attic's settings (not permitted).");

    host.dispatch("section.activate", { id: "sandbox" });
    await host.settled();
    expect(fake.settings.callsTo("hal-c2.writeSettings")).toEqual([]);
    expect(documents.get("local")!.version).toBe(1);
    host.destroy();
  });
});
