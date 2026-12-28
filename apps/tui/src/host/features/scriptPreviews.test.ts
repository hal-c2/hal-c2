import { describe, expect, it } from "bun:test";
import type { TerminalAttachStreamEvent } from "@hal-c2/contracts";

import { fakeClient, shell } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiTerminalState } from "../terminalState.ts";

const URL = "http://localhost:5173";
const PAGE = `  Local: ${URL}/\r\n`;

/** A thread of a project whose script opens its URL; the test says when a start lands. */
async function project() {
  const base = shell();
  const script = {
    id: "dev",
    name: "dev",
    command: "bun dev",
    icon: "play",
    previewUrl: URL,
    autoOpenPreview: true,
  };
  const starts: Array<PromiseWithResolvers<void>> = [];
  const fake = fakeClient({
    shellSnapshot: {
      ...base,
      projects: base.projects.map((each) => ({ ...each, scripts: [script] })),
    } as never,
    terminalOpen: () => {
      const start = Promise.withResolvers<void>();
      starts.push(start);
      return start.promise as never;
    },
  });
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
  });
  fake.connect();
  host.dispatch("thread.open", { key: "local:t1" });
  host.dispatch("terminal.toggle");
  await host.settled();
  const projectId = base.projects[0]!.id;
  const terminal = () => host.state.get("terminal") as TuiTerminalState;
  const print = async (terminalId: string, data: string) => {
    fake.terminals.get(`t1:${terminalId}`)!.emit({
      type: "output",
      threadId: "t1",
      terminalId,
      createdAt: "2026-07-13T00:00:00.000Z",
      data,
    } as unknown as TerminalAttachStreamEvent);
  };
  return {
    host,
    starts,
    terminal,
    print,
    run: () => host.dispatch("project.action.run", { projectId, actionId: "dev" }),
    opened: () =>
      fake.calls.filter((call) => call.method === "openPreview").map((call) => call.args),
  };
}

describe("a script that opens its URL", () => {
  it("opens it once the terminal shows it, however the script was run", async () => {
    const { host, starts, print, run, opened } = await project();
    run();
    starts[0]!.resolve();
    await host.settled();
    expect(opened()).toEqual([]);
    await print("term-1", PAGE);
    await host.settled();
    expect(opened()).toEqual([["t1", URL]]);
    host.destroy();
  });

  it("opens a URL that came before the start was acknowledged", async () => {
    const { host, starts, print, run, opened } = await project();
    run();
    await print("term-1", PAGE);
    starts[0]!.resolve();
    await host.settled();
    expect(opened()).toEqual([["t1", URL]]);
    host.destroy();
  });

  for (const run of ["project.action.run", "script.run"]) {
    it(`does not wait for the URL of one that failed to start (${run})`, async () => {
      const { host, starts, print, run: runAction, opened } = await project();
      if (run === "script.run") host.dispatch(run, null);
      else runAction();
      starts[0]!.reject(new Error("no shell"));
      await host.settled();
      await print("term-1", PAGE);
      await host.settled();
      expect(opened()).toEqual([]);
      host.destroy();
    });
  }

  it("does not take the same address in another terminal for its own", async () => {
    const { host, starts, print, run, opened } = await project();
    run();
    starts[0]!.resolve();
    await host.settled();
    host.dispatch("terminal.new");
    await print("term-2", PAGE);
    await host.settled();
    expect(opened()).toEqual([]);
    host.destroy();
  });

  it("stops waiting when its terminal closes", async () => {
    const { host, starts, print, terminal, run, opened } = await project();
    host.dispatch("terminal.new");
    run();
    starts[0]!.resolve();
    await host.settled();
    host.dispatch("terminal.close");
    await host.settled();
    host.dispatch("terminal.new");
    await host.settled();
    expect(terminal().activeId).toBe("term-2");
    await print("term-2", PAGE);
    await host.settled();
    expect(opened()).toEqual([]);
    host.destroy();
  });
});
