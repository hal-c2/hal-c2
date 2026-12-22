import { describe, expect, it } from "bun:test";

import { complete, joinArgs, nameProblem, splitArgs } from "./mcpConnectors.ts";
import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

describe("MCP connector arguments", () => {
  it("keeps an argument with spaces, quotes or backslashes whole across a round trip", () => {
    const args = ["--root", "/home/me/My Projects", 'say "hi"', "a\\b", ""];
    expect(splitArgs(joinArgs(args))).toEqual(args);
  });
});

describe("MCP connector validity", () => {
  it("refuses HAL-C2's own name, a bad name and a taken one", () => {
    expect(nameProblem("hal-c2")).not.toBeNull();
    expect(nameProblem("-x")).not.toBeNull();
    expect(nameProblem("github", ["github"])).not.toBeNull();
    expect(nameProblem("github")).toBeNull();
  });

  it("needs a command for stdio and an http(s) address for HTTP", () => {
    expect(complete({ id: "1", name: "a", command: "x" })).toBe(true);
    expect(complete({ id: "1", name: "a" })).toBe(false);
    expect(complete({ id: "1", name: "a", transport: "http", url: "ftp://x" })).toBe(false);
    expect(complete({ id: "1", name: "a", transport: "http", url: "https://x" })).toBe(true);
  });
});

describe("MCP connectors page across machines", () => {
  it("drops the last machine's failed read when the machine changes", async () => {
    const fake = fakeClient();
    fake.cluster.members = [
      {
        id: "env-b",
        label: "Other",
        addresses: ["b.example:47730"],
        version: "1.4.0",
        connected: true,
      },
    ];
    // This machine's read fails; the other's waits until released.
    let release: (reply: unknown) => void = () => {};
    const held = new Promise((resolve) => (release = resolve));
    fake.settings.on("mcpConnectors.projectConfigs", () => ({ projects: [] }));
    fake.settings.on("hal-c2.readSettings", (_payload, environmentId) => {
      if (environmentId === undefined) throw new Error("local settings unreadable");
      return held;
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const text = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    fake.connect();
    host.dispatch("section.open", { id: "mcpConnectors" });
    await host.settled();
    expect(text()).toContain("local settings unreadable");

    host.dispatch("section.activate", { id: "machine" });
    await new Promise<void>((resolve) => setImmediate(resolve));
    expect(text()).not.toContain("local settings unreadable");
    expect(text()).toContain("Reading the MCP connectors");

    release({ settings: {}, version: 1 });
    await host.settled();
    expect(text()).toContain("No connectors yet");
  });
});
