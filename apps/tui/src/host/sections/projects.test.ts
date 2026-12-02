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

const overrides = (document: { settings: Record<string, unknown> }) =>
  (document.settings.projectSettingsOverrides as Record<string, Record<string, unknown>>)?.p1;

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
});
