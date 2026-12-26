// @effect-diagnostics nodeBuiltinImport:off - fixtures on disk for a plain Node process.
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { makeCursorAcp, type CursorSdk } from "./agent.ts";
import { cliUsesHttp1, type Host, makeEditorVariables } from "./host.ts";

let home = "";
beforeEach(() => {
  home = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "cursor-host-"));
});
afterEach(() => NodeFS.rmSync(home, { recursive: true }));

const write = (file: string, text: string) => {
  NodeFS.mkdirSync(NodePath.dirname(NodePath.join(home, file)), { recursive: true });
  NodeFS.writeFileSync(NodePath.join(home, file), text);
};

describe("Cursor's CLI config", () => {
  const http1 = JSON.stringify({ network: { useHttp1ForAgent: true } });

  it("asks for HTTP/1.1 only when it says true", () => {
    const uses = (text: string) => {
      write(".cursor/cli-config.json", text);
      return cliUsesHttp1({ HOME: home });
    };
    expect(cliUsesHttp1({ HOME: home })).toBe(false);
    expect(uses(http1)).toBe(true);
    for (const other of [
      '{"network":{"useHttp1ForAgent":false}}',
      '{"network":{"useHttp1ForAgent":"true"}}',
      '{"network":null}',
      "null",
      "{}",
      "{ not json",
    ])
      expect(uses(other)).toBe(false);
  });

  it("is read from the folder Cursor keeps it in", () => {
    write("xdg/cursor/cli-config.json", http1);
    write("own/cli-config.json", "{}");
    const XDG_CONFIG_HOME = NodePath.join(home, "xdg");
    expect(cliUsesHttp1({ HOME: home, XDG_CONFIG_HOME })).toBe(true);
    const CURSOR_CONFIG_DIR = NodePath.join(home, "own");
    expect(cliUsesHttp1({ HOME: home, XDG_CONFIG_HOME, CURSOR_CONFIG_DIR })).toBe(false);
  });

  it("sets the transport before any agent runs, for text generation too", () => {
    const configured = (mode: "full-access" | "text-generation") => {
      let calls = 0;
      const sdk = { useHttp1: () => calls++ } as unknown as CursorSdk;
      makeCursorAcp({ sdk, mode, host: { env: { HOME: home } }, write: () => {} });
      return calls;
    };
    expect(configured("full-access")).toBe(0);
    write(".cursor/cli-config.json", http1);
    expect(configured("full-access")).toBe(1);
    expect(configured("text-generation")).toBe(1);
  });
});

describe("the editor variables of a project's MCP servers", () => {
  it("answer a lookup, with the thread's folder and empty unset names", () => {
    write("shop/.git/HEAD", "");
    write("shop/.cursor/mcp.json", '{"a":"${env:TOKEN}${env:SET}${workspaceFolder}"}');
    const cwd = NodePath.join(home, "shop/web");
    NodeFS.mkdirSync(cwd);
    const host: Host = { env: { HOME: home, SET: "kept" } };
    const variables = makeEditorVariables(host);
    variables(cwd);
    expect(host.env.workspaceFolder).toBe(cwd);
    expect(host.env.workspaceFolderBasename).toBe("web");
    expect(host.env.userHome).toBe(home);
    expect(host.env.TOKEN).toBe("");
    expect(host.env.SET).toBe("kept");
    // A name the file does not mention is still unset.
    expect(host.env.OTHER).toBeUndefined();
    variables(home);
    expect(host.env.workspaceFolder).toBe(home);
  });

  it("are not in the environment commands inherit", () => {
    write(".cursor/mcp.json", '{"a":"${env:TOKEN}"}');
    const host: Host = { env: { HOME: home } };
    makeEditorVariables(host)(home);
    expect({ ...host.env }).toEqual({ HOME: home });
    host.env.TOKEN = "later";
    expect(host.env.TOKEN).toBe("later");
    expect({ ...host.env }).toEqual({ HOME: home, TOKEN: "later" });
  });

  it("are given only to a session that loads the project's settings", async () => {
    const provided = async (mode: "full-access" | "text-generation", trusted: boolean) => {
      const host: Host = { env: { HOME: home } };
      const sdk = {
        envApiKey: "key",
        listModels: async () => [],
        createAgent: async () => ({ agentId: host.env.workspaceFolder ?? "none" }),
      } as unknown as CursorSdk;
      const out: Array<{ result?: { sessionId?: string } }> = [];
      const acp = makeCursorAcp({ sdk, mode, trusted, host, write: (m) => out.push(m) });
      await acp.receive({ id: 1, method: "session/new", params: { cwd: home } });
      return out[0]?.result?.sessionId;
    };
    expect(await provided("full-access", true)).toBe(home);
    expect(await provided("full-access", false)).toBe("none");
    expect(await provided("text-generation", true)).toBe("none");
  });
});
