import { describe, expect, it } from "bun:test";

import {
  callFailed,
  commandDisplayText,
  commandScript,
  summarizeToolCalls,
  workspaceRelative,
} from "./toolSummary.ts";

describe("commandDisplayText", () => {
  it.each([
    ["bash -lc 'git status'", "git status"],
    ['/bin/zsh -c "echo \\"hi\\""', 'echo "hi"'],
    ["sh -c 'echo '\\''it'\\'''", "echo 'it'"],
    ["sh -c ls", "ls"],
    ["bun test\n  --watch", "bun test"],
    ["bun   run    build", "bun run build"],
    // Not a wrapper: a shell running a script file.
    ["bash ./build.sh", "bash ./build.sh"],
  ])("shows %j as %j", (command, shown) => {
    expect(commandDisplayText(command)).toBe(shown);
  });
});

describe("workspaceRelative", () => {
  it("keeps paths outside the workspace whole", () => {
    expect(workspaceRelative("/workspace/shop/src/cart.ts", "/workspace/shop/")).toBe(
      "src/cart.ts",
    );
    expect(workspaceRelative("/workspace/shopping/cart.ts", "/workspace/shop")).toBe(
      "/workspace/shopping/cart.ts",
    );
    expect(workspaceRelative("/workspace/shop/cart.ts", null)).toBe("/workspace/shop/cart.ts");
  });

  it("reads a Windows path with either slash, in either case", () => {
    expect(workspaceRelative("C:\\repo\\src\\a.ts", "C:\\repo")).toBe("src/a.ts");
    expect(workspaceRelative("c:/Repo/src/A.ts", "C:\\repo\\")).toBe("src/A.ts");
    expect(workspaceRelative("\\\\host\\share\\a.ts", "\\\\host\\share")).toBe("a.ts");
    expect(workspaceRelative("C:\\repository\\a.ts", "C:\\repo")).toBe("C:\\repository\\a.ts");
    // Elsewhere a backslash is part of the name, and case tells two folders apart.
    expect(workspaceRelative("/w/a\\b.ts", "/w")).toBe("a\\b.ts");
    expect(workspaceRelative("/W/a.ts", "/w")).toBe("/W/a.ts");
  });
});

describe("callFailed", () => {
  it("is a declined call, a command that exited non-zero, or a HAL-C2 tool's error", () => {
    expect(callFailed({ type: "file_change", status: "declined" })).toBe(true);
    expect(callFailed({ type: "command_execution", status: "completed", exitCode: 0 })).toBe(false);
    expect(callFailed({ type: "command_execution", status: "completed", exitCode: 127 })).toBe(
      true,
    );
    const error = { isError: true, content: [{ type: "text", text: "thread not found" }] };
    expect(
      callFailed({ type: "dynamic_tool", toolName: "hal_c2_thread_read", output: error }),
    ).toBe(true);
    // Another server's answer is its own business.
    expect(callFailed({ type: "dynamic_tool", toolName: "linear.search", output: error })).toBe(
      false,
    );
  });
});

describe("summarizeToolCalls", () => {
  it("names a change over a look, in the order they happened", () => {
    const read = { type: "file_search", pattern: "a.ts", results: [{ fileName: "a.ts" }] };
    expect(
      summarizeToolCalls([{ type: "web_search" }, read, { type: "file_change", fileName: "a.ts" }])
        .text,
    ).toBe("Searched the web 1 time, changed 1 file, and performed 1 other action");
  });

  it("names the integrations only when every source is one", () => {
    const via = (name: string, kind: string) => ({
      type: "dynamic_tool",
      toolName: "go",
      toolSource: { key: name, name, kind },
    });
    expect(summarizeToolCalls([via("Slack", "integration"), via("Browser", "browser")]).text).toBe(
      "Used Slack and Browser",
    );
  });
});

describe("commandScript", () => {
  it.each([
    ['/bin/zsh -lc "bun test cart"', "bun test cart"],
    ["bash -c 'cd app\n  ls *.ts'", "cd app\n  ls *.ts"],
    // Between double quotes a backslash escapes only what the shell reads there.
    ['zsh -lc "grep \\d a.txt \\$HOME \\\\ \\`x\\`"', "grep \\d a.txt $HOME \\ `x`"],
    ['bash -c "one \\\ntwo"', "one two"],
    // Not certainly a wrapper around one script: all of it is shown.
    ["bash -c 'echo $0' name", "bash -c 'echo $0' name"],
    ["bash -lc 'a' && rm b", "bash -lc 'a' && rm b"],
    ['zsh -lc "echo "hi""', 'zsh -lc "echo "hi""'],
    ["ssh host -c 'ls'", "ssh host -c 'ls'"],
    ["fish -c 'ls'", "fish -c 'ls'"],
    ["bash -c ''", "bash -c ''"],
  ])("reads %j as %j", (command, script) => {
    expect(commandScript(command)).toBe(script);
  });
});
