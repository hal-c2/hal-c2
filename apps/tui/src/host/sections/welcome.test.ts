import { describe, expect, it } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { fakeClient, project, shell } from "../../../features/support/fakeClient.ts";
import type { OrchestrationShellSnapshot } from "../../connection.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";
import { memoryWelcome } from "../welcomeSetting.ts";

// The Welcome page on the whole host: when it comes up, and what happens to a choice when the
// machine changes under it. What it looks like is in navigation/welcome-wizard.feature.

const agent = (driver: string, over: Record<string, unknown> = {}) => ({
  instanceId: driver,
  driver,
  enabled: true,
  installed: true,
  status: "ready",
  auth: { status: "authenticated" },
  models: [],
  ...over,
});
const signedOut = { status: "error", auth: { status: "unauthenticated" } };
const noCodex = agent("codex", { installed: false, status: "error" });

const candidate = (title: string) => ({
  path: `/work/${title}`,
  title,
  sources: ["codex"],
  threadCount: 4,
  lastActiveAt: new Date(Date.now() - 86_400_000).toISOString(),
  git: { branch: "main" },
});

function boot(options: { providers?: unknown[]; fresh?: boolean; scopes?: string[] } = {}) {
  const machine = { providers: options.providers ?? [agent("codex")] };
  const terminalClosed: string[] = [];
  const fake = fakeClient({
    terminalClose: async (threadId) => void terminalClosed.push(threadId),
    getServerConfig: async () =>
      ({
        settings: DEFAULT_SERVER_SETTINGS,
        providers: machine.providers,
        cwd: "/home/user",
        environment: {
          environmentId: "local",
          label: "desk",
          serverVersion: "1.4.0",
          platform: { os: "linux", arch: "x64" },
          capabilities: {},
        },
      }) as never,
  });
  if (options.scopes) fake.settings.sessionScopes = options.scopes;
  fake.settings.on("server.refreshProviders", () => ({ providers: machine.providers }));
  fake.settings.on("agentSessions.scan", () => ({ candidates: [candidate("api")] }));
  fake.settings.on("projects.mutate", () => ({}));
  fake.settings.on("agentSessions.import", () => ({
    importedCount: 4,
    createdCount: 4,
    skippedCount: 0,
  }));
  const welcome = memoryWelcome(options.fresh ?? true);
  const clipboard: string[] = [];
  const host = createHost({
    client: fake.client,
    size: { columns: 120, rows: 50 },
    log: () => {},
    welcome,
    copyToClipboard: (text) => {
      clipboard.push(text);
      return true;
    },
  });
  const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
  return {
    ...fake,
    host,
    welcome,
    clipboard,
    machine,
    terminalClosed,
    page,
    text: () => page().lines.join("\n"),
    status: () => (host.state.get("status") as { text: string }).text,
    run: async (id: string) => {
      host.dispatch("section.activate", { id });
      await host.settled();
    },
    /** The MC answers for the first time, with this workspace. */
    first: async (snapshot: OrchestrationShellSnapshot = shell([], [])) => {
      fake.emitConnection("connected");
      fake.emitShell(snapshot);
      await host.settled();
    },
  };
}

/** Lets what is already answered be heard, without waiting for what is held. */
const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("when the Welcome page comes up", () => {
  it("waits for the workspace, and asks nothing of the MC before it", async () => {
    const { host, page, emitConnection, settings, first } = boot();
    emitConnection("connected");
    await host.settled();
    expect(page().open).toBe(false);
    expect(settings.callsTo("agentSessions.scan")).toEqual([]);
    await first();
    expect(page().id).toBe("welcome");
    host.destroy();
  });

  it("stays away from a workspace with work in it, for good", async () => {
    for (const snapshot of [
      shell([], [project] as never),
      { ...shell([], []), settledLeftOut: ["t9"] } as never,
    ]) {
      const { host, page, first, welcome, settings } = boot();
      await first(snapshot);
      expect(page().open).toBe(false);
      expect(welcome.isFresh()).toBe(false);
      expect(settings.callsTo("agentSessions.scan")).toEqual([]);
      host.destroy();
    }
  });

  it("does not come back once it was left with Escape, nor over another page", async () => {
    const left = boot();
    await left.first();
    left.host.dispatch("section.back");
    expect(left.page().open).toBe(false);
    expect(left.welcome.isFresh()).toBe(false);
    left.host.destroy();

    const busy = boot();
    busy.host.dispatch("section.open", { id: "updates" });
    await busy.first();
    expect(busy.page().id).toBe("updates");
    expect(busy.welcome.isFresh()).toBe(true);
    busy.host.destroy();
  });

  it("is not for a device that has been through it", async () => {
    const { host, page, first } = boot({ fresh: false });
    await first();
    expect(page().open).toBe(false);
    host.destroy();
  });
});

describe("starting", () => {
  it("does not wait for the scan: the import follows it, and its page shows the same run", async () => {
    const { host, page, first, settings, run, text } = boot();
    const scan = settings.hold("agentSessions.scan");
    const importing = settings.hold("agentSessions.import");
    void first();
    await scan.arrived;
    await flush();
    expect(page().id).toBe("welcome");
    void run("start");
    expect(page().open).toBe(false);
    expect(settings.callsTo("agentSessions.import")).toEqual([]);

    scan.release();
    await importing.arrived;
    host.dispatch("section.open", { id: "agentImport" });
    await flush();
    expect(text()).toContain("Importing 1 of 1 from");
    importing.release();
    await host.settled();
    expect(text()).toContain("Imported 4 new threads.");
    expect(settings.callsTo("agentSessions.import")).toHaveLength(1);
    host.destroy();
  });

  it("imports nothing with the box unticked, and scans nothing for a page opened later", async () => {
    const { host, first, settings, run, text } = boot();
    await first();
    await run("import");
    expect(text()).toContain("[ ] Import recent projects");
    await run("start");
    expect(settings.callsTo("agentSessions.import")).toEqual([]);
    const scans = settings.callsTo("agentSessions.scan").length;
    host.dispatch("section.open", { id: "welcome" });
    await host.settled();
    expect(text()).toContain("[ ] Import recent projects");
    expect(settings.callsTo("agentSessions.scan")).toHaveLength(scans);
    host.destroy();
  });

  it("says what could not be imported", async () => {
    const { host, first, settings, run, status } = boot();
    settings.on("agentSessions.scan", () => ({ candidates: [candidate("api"), candidate("web")] }));
    settings.on("agentSessions.import", ({ expectedWorkspaceRoot }) => {
      if (expectedWorkspaceRoot === "/work/web") throw new Error("no such folder");
      return { importedCount: 4, createdCount: 4, skippedCount: 0 };
    });
    await first();
    await run("startWithout");
    expect(status()).toBe(
      "Imported 4 new threads from 1 project. 1 project could not be imported; open Import agent sessions.",
    );
    host.destroy();
  });
});

describe("the agents", () => {
  it("are neither ready nor missing until the MC has said", async () => {
    const { host, first, text, settings } = boot({
      providers: [agent("codex", { status: "warning", message: "Checking Codex availability…" })],
    });
    await first();
    expect(text()).toMatch(/Codex\s+Checking…/);
    expect(text()).toContain("waits for one ready agent");
    settings.emitProviders([agent("codex")]);
    await host.settled();
    expect(text()).toMatch(/Codex\s+Ready/);
    expect(text()).not.toContain("waits for one ready agent");
    host.destroy();
  });

  it("are not installed by a yes to a question the machine has answered itself", async () => {
    const { host, first, run, page, settings, status, terminals } = boot({ providers: [noCodex] });
    await first();
    await run("missing-codex");
    expect(page().confirm!.lines.join(" ")).toContain(
      "Install Codex on desk? This runs: curl -fsSL https://chatgpt.com/codex/install.sh | sh",
    );
    settings.emitProviders([agent("codex")]);
    await host.settled();
    expect(page().confirm).toBeNull();
    expect(status()).toBe("Codex is on this machine now.");
    host.dispatch("section.confirm.yes");
    await host.settled();
    expect(terminals.size).toBe(0);
    host.destroy();
  });

  it("are installed in a terminal after a yes, and looked at again when it is over", async () => {
    const { host, first, run, terminals, machine, emitTerminalMetadata, text } = boot({
      providers: [noCodex],
    });
    await first();
    await run("missing-codex");
    expect(terminals.size).toBe(0);
    host.dispatch("section.confirm.yes");
    await host.settled();
    const [terminal] = [...terminals.values()];
    expect(terminal!.writes.join("")).toContain("curl -fsSL https://chatgpt.com/codex/install.sh");
    const { threadId, terminalId } = terminal!;
    emitTerminalMetadata({
      type: "upsert",
      terminal: { threadId, terminalId, status: "running" },
    } as never);
    machine.providers = [agent("codex", signedOut)];
    emitTerminalMetadata({
      type: "upsert",
      terminal: { threadId, terminalId, status: "exited" },
    } as never);
    await host.settled();
    expect(text()).toMatch(/Codex\s+Sign in/);
    host.destroy();
  });

  it("have their command copied where this session may not use a terminal", async () => {
    const { host, first, run, terminals, clipboard, status } = boot({
      providers: [agent("codex", signedOut)],
      scopes: ["orchestration:read", "orchestration:operate"],
    });
    await first();
    await run("agent-codex");
    expect(clipboard).toEqual(["codex login"]);
    expect(status()).toBe("Copied codex login · Run it there, then choose Check again.");
    expect(terminals.size).toBe(0);
    host.destroy();
  });

  it("leave no shell behind when the page is left during a sign-in", async () => {
    const { host, first, run, terminals, terminalClosed, emitTerminalMetadata } = boot({
      providers: [agent("codex", signedOut)],
    });
    await first();
    await run("agent-codex");
    const { threadId, terminalId } = [...terminals.values()][0]!;
    emitTerminalMetadata({
      type: "upsert",
      terminal: { threadId, terminalId, status: "running" },
    } as never);
    host.dispatch("section.close");
    await host.settled();
    expect(terminalClosed).toEqual([threadId]);
    expect((host.state.get("terminal") as { open: boolean }).open).toBe(false);
    host.destroy();
  });

  it("can be told of a failed read, and read again", async () => {
    const { host, first, override, text, run } = boot();
    const read = override("getServerConfig", async () => {
      throw new Error("no\u001b[31m answer");
    });
    await first();
    expect(text()).toContain("Could not read the agents: ");
    expect(text()).not.toContain("\u001b");
    override("getServerConfig", read);
    await run("retry");
    expect(text()).toMatch(/Codex\s+Ready/);
    host.destroy();
  });
});

describe("the ACP Registry", () => {
  const gemini = {
    id: "gemini",
    name: "Gemini CLI",
    version: "1.2.0",
    description: "Google's agent",
    icon: null,
  };

  it("adds the agent the user confirms, once", async () => {
    const { host, first, run, settings, page, text } = boot();
    let held: Record<string, any> = {};
    settings.on("server.searchAcpRegistry", () => ({ agents: [gemini] }));
    settings.on("server.prepareAcpRegistryAgent", () => ({}));
    settings.on("hal-c2.readSettings", () => ({ settings: held, version: 1 }));
    settings.on("hal-c2.writeSettings", (payload) => {
      held = payload.settings;
      return { version: 2 };
    });
    await first();
    await run("more");
    await run("registry");
    host.dispatch("section.input.submit", { text: "gem" });
    await host.settled();
    expect(settings.callsTo("server.searchAcpRegistry")[0]!.payload).toEqual({ query: "gem" });
    expect(text()).toMatch(/Gemini CLI\s+Add/);
    await run("registry-gemini");
    expect(page().confirm!.lines.join(" ")).toContain(
      "Add Gemini CLI 1.2.0 from the ACP Registry?",
    );
    expect(settings.callsTo("server.prepareAcpRegistryAgent")).toEqual([]);
    host.dispatch("section.confirm.yes");
    await host.settled();
    expect(held.providerInstances).toEqual({
      acpRegistry_gemini_cli: {
        driver: "acpRegistry",
        displayName: "Gemini CLI",
        enabled: true,
        config: { agentId: "gemini", distribution: "auto" },
      },
    });
    expect(text()).toMatch(/Gemini CLI\s+Added/);
    // Escape goes back to the page it was searched from.
    host.dispatch("section.back");
    expect(page().id).toBe("welcome");
    expect(text()).toContain("Add more agents");
    host.destroy();
  });
});
