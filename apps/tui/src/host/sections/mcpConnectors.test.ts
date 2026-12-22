import { describe, expect, it } from "bun:test";

import { complete, joinArgs, nameProblem, splitArgs } from "./mcpConnectors.ts";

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
