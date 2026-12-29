import { describe, expect, it } from "bun:test";

import type { TerminalMetadataStreamEvent } from "@hal-c2/contracts";

import { createAgentSetup } from "./agentSetup.ts";

// A command run for an agent in the drawer: when it is over, and what is left behind.

function setup(open = false) {
  const state = { open };
  const log: string[] = [];
  const closed: string[] = [];
  let hear: (event: TerminalMetadataStreamEvent) => void = () => {};
  const jobs = createAgentSetup({
    client: {
      subscribeTerminalMetadata: (listener: typeof hear) => {
        hear = listener;
        return () => {
          if (hear === listener) hear = () => {};
        };
      },
      terminalClose: async (_threadId: string, terminalId: string) => void closed.push(terminalId),
    } as never,
    terminal: () =>
      ({
        visible: () => state.open,
        toggle: () => {
          state.open = !state.open;
          jobs.drawerChanged();
        },
        toggleFocus: () => {
          state.open = true;
          jobs.drawerChanged();
        },
        runAction: ({ command }: { command: string }) => log.push(command),
        forgetThread: () => {},
        sync: () => {},
      }) as never,
  });
  const run = (title: string) =>
    jobs.run({
      title,
      command: title,
      cwd: "/home/user",
      windows: false,
      ended: () => log.push(`${title} ended`),
    });
  const shell = (terminalId: string, status = "running", threadId = jobs.thread()?.threadId) =>
    hear({ type: "upsert", terminal: { threadId, terminalId, status } } as never);
  return { jobs, state, log, closed, run, shell, tell: (event: unknown) => hear(event as never) };
}

describe("a command run for an agent", () => {
  it("leaves its shell only when it worked, and is over then", () => {
    const { jobs, state, log, closed, run, shell } = setup();
    run("codex login");
    expect(log).toEqual(["codex login && exit"]);
    expect(state.open).toBe(true);
    shell("term-1");
    expect(jobs.thread()).not.toBeNull();
    shell("term-1", "exited");
    expect(jobs.thread()).toBeNull();
    expect(log.at(-1)).toBe("codex login ended");
    expect(closed).toEqual(["term-1"]);
    // The drawer was not open before it, so it goes.
    expect(state.open).toBe(false);
  });

  it("is over when the user hides the drawer or closes its terminal", () => {
    const hidden = setup();
    hidden.run("codex login");
    hidden.shell("term-1");
    hidden.state.open = false;
    hidden.jobs.drawerChanged();
    expect(hidden.jobs.thread()).toBeNull();
    expect(hidden.closed).toEqual(["term-1"]);

    const removed = setup(true);
    removed.run("codex login");
    removed.shell("term-1");
    const { threadId } = removed.jobs.thread()!;
    removed.tell({ type: "remove", threadId, terminalId: "term-1" });
    expect(removed.jobs.thread()).toBeNull();
    // It was open before, and stays.
    expect(removed.state.open).toBe(true);
  });

  it("goes on while a second tab or another thread's shell ends", () => {
    const { jobs, run, shell, tell } = setup();
    run("codex login");
    shell("term-1");
    shell("term-2");
    shell("term-2", "exited");
    shell("term-1", "exited", "t1");
    tell({ type: "remove", threadId: "t1", terminalId: "term-1" });
    expect(jobs.thread()).not.toBeNull();
  });

  it("gives way to the next one, whose shell the first cannot end", () => {
    const { jobs, log, closed, run, shell, tell } = setup();
    run("codex login");
    shell("term-1");
    const { threadId } = jobs.thread()!;
    run("claude auth login");
    expect(log).toEqual(["codex login && exit", "codex login ended", "claude auth login && exit"]);
    expect(closed).toEqual(["term-1"]);
    // Each thread numbers its own terminals, so the new shell has the old one's name.
    shell("term-1");
    tell({ type: "remove", threadId, terminalId: "term-1" });
    expect(jobs.thread()?.title).toBe("claude auth login");
  });

  it("is over when the MC comes back without its shell, not before it had one", () => {
    const { jobs, run, shell, tell } = setup();
    run("codex login");
    tell({ type: "snapshot", terminals: [] });
    expect(jobs.thread()).not.toBeNull();
    shell("term-1");
    tell({ type: "snapshot", terminals: [] });
    expect(jobs.thread()).toBeNull();
  });
});
