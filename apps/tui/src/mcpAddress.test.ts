import { describe, expect, it } from "bun:test";

import { firstRanked, mcpCommand } from "./mcpAddress.ts";

describe("the MCP address of an environment", () => {
  it("is an encrypted one before a nearer plain one, then the nearest", () => {
    const [far, lan, tailnet] = [
      "https://mc.example",
      "http://10.0.0.5:3773",
      "http://100.64.0.9:1",
    ];
    expect(firstRanked([lan, tailnet, far])).toBe(far);
    expect(firstRanked([tailnet, lan])).toBe(lan);
    expect(firstRanked([far, "https://studio.ts.net"])).toBe("https://studio.ts.net");
  });

  it("goes into a command a shell takes as it is, whatever the names in it", () => {
    expect(mcpCommand("Sam's Mac; rm", "http://[fd7a::1]:3773")).toBe(
      `claude mcp add --transport http hal-c2-sam-s-mac-rm 'http://[fd7a::1]:3773/mcp' --header "Authorization: Bearer <credential>"`,
    );
    expect(mcpCommand("作業", "http://a'$(b)")).toContain(`hal-c2 'http://a'\\''$(b)/mcp'`);
  });
});
