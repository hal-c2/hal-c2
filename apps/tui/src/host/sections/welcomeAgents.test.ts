import { describe, expect, it } from "bun:test";

import { type AgentProvider, agentsOf, needOf, signInCommand } from "./welcomeAgents.ts";

const agent = (driver: string, over: Record<string, unknown> = {}) =>
  ({
    instanceId: driver,
    driver,
    installed: true,
    status: "ready",
    auth: { status: "authenticated" },
    ...over,
  }) as AgentProvider;

describe("what an agent needs", () => {
  it("is one thing, and nothing is said of one not looked at yet", () => {
    const need = (over: Record<string, unknown>) => needOf(agent("codex", over));
    expect(need({})).toBe("ready");
    expect(need({ status: "warning", message: "Checking Codex availability…" })).toBe("checking");
    // Before the check it counts as not installed and not signed in, which nobody knows.
    expect(
      need({ status: "warning", installed: false, message: "Checking Codex availability…" }),
    ).toBe("checking");
    expect(need({ installed: false, status: "error" })).toBe("install");
    expect(need({ status: "error", auth: { status: "unauthenticated" } })).toBe("signIn");
    expect(need({ enabled: false, auth: { status: "unauthenticated" } })).toBe("disabled");
    expect(need({ status: "error", message: "crashed" })).toBe("attention");
    expect(need({ availability: "unavailable", installed: false })).toBe("attention");
  });
});

describe("the agents of a machine", () => {
  it("lists a built-in agent once, by the account that is furthest along", () => {
    const { found, missing } = agentsOf([
      agent("codex", { status: "error", auth: { status: "unauthenticated" } }),
      agent("codex", { instanceId: "codex_work", displayName: "Codex work" }),
      agent("claudeAgent", { installed: false, status: "error" }),
      agent("acpRegistry", { instanceId: "acpRegistry_b", displayName: "Beta" }),
      agent("acpRegistry", { instanceId: "acpRegistry_a", displayName: "Alpha" }),
    ]);
    expect(found.map(({ name, need }) => [name, need])).toEqual([
      ["Alpha", "ready"],
      ["Beta", "ready"],
      ["Codex work", "ready"],
    ]);
    expect(missing.map(({ label }) => label)).toEqual([
      "Antigravity",
      "Claude",
      "Cursor",
      "Grok",
      "Muse Code",
      "OpenCode",
      "Pi",
    ]);
  });

  it("shows a name from a machine as words, whatever is in it", () => {
    const [found] = agentsOf([agent("codex", { displayName: "Co\u001b[2Jdex\n two" })]).found;
    expect(found!.name).not.toMatch(/\p{Cc}/u);
  });
});

describe("the command that signs an agent in", () => {
  const command = (path: string | undefined, windows = false) =>
    signInCommand(agent("claudeAgent", { binary: { path } }), {}, windows);

  it("runs the copy the MC found, quoted for its shell", () => {
    expect(command(undefined)).toBe("claude auth login");
    expect(command("/opt/claude/bin/claude")).toBe("/opt/claude/bin/claude auth login");
    expect(command("/opt/my tools/it's/claude")).toBe(`'/opt/my tools/it'"'"'s/claude' auth login`);
    expect(command("~/my tools/claude")).toBe("~/'my tools/claude' auth login");
    expect(command("C:\\Program Files\\claude.exe", true)).toBe(
      "& 'C:\\Program Files\\claude.exe' auth login",
    );
  });

  it("types no path that holds more than a path", () => {
    expect(command("/bin/claude\nrm -rf x")).toBe("claude auth login");
    expect(command("/bin/$(touch x)")).toBe("'/bin/$(touch x)' auth login");
  });

  it("goes by the account's own settings, and leaves the Providers page its own sign-ins", () => {
    const settings = {
      providerInstances: { work: { driver: "codex", config: { binaryPath: "/w/codex" } } },
    };
    expect(signInCommand(agent("codex", { instanceId: "work" }), settings, false)).toBe(
      "/w/codex login",
    );
    expect(signInCommand(agent("cursor"), {}, false)).toBeNull();
    expect(signInCommand(agent("antigravity"), {}, false)).toBeNull();
  });
});
