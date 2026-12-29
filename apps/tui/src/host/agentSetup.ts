// @effect-diagnostics nodeBuiltinImport:off
import * as NodeCrypto from "node:crypto";

import type { ProviderInstanceId, ThreadId } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";
import type { TerminalController, TerminalThread } from "./terminalState.ts";

// A command an agent needs run before it can be used (its sign-in, its installer), in the
// terminal drawer with no thread behind it: while one runs, the drawer shows its shell in the
// place of the selected thread's. The shell leaves when the command worked, which ends the
// job; one that failed stays, with what it said, until the user closes the drawer.

export interface AgentSetupJob {
  /** What the drawer and the status line call it: "Sign in to Claude". */
  readonly title: string;
  readonly command: string;
  readonly cwd: string;
  /** The provider instance it is for, whose environment the shell gets. */
  readonly instanceId?: string;
  readonly windows: boolean;
  /** The command worked, or the user closed its terminal. */
  readonly ended: () => void;
}

export interface AgentSetup {
  /** What the drawer shows while a job runs, else null. */
  readonly thread: () => TerminalThread | null;
  /** Runs a job; one before it is ended first. */
  readonly run: (job: AgentSetupJob) => void;
  /** Ends the job and its shell, and gives the drawer back. */
  readonly end: () => void;
  /** The drawer was shown, hidden or resized. */
  readonly drawerChanged: () => void;
}

/** The command, and then out of the shell if it worked. */
export const thenLeave = (command: string, windows: boolean): string =>
  windows ? `${command}; if ($?) { exit }` : `${command} && exit`;

export function createAgentSetup(options: {
  readonly client: Pick<TuiClient, "subscribeTerminalMetadata" | "terminalClose">;
  readonly terminal: () => Pick<
    TerminalController,
    "visible" | "toggle" | "toggleFocus" | "runAction" | "forgetThread" | "sync"
  >;
}): AgentSetup {
  const { client } = options;
  let thread: TerminalThread | null = null;
  let job: {
    readonly wasOpen: boolean;
    /** Its shells: the user can open more tabs beside the first. */
    readonly shells: Set<string>;
    first: string | null;
    readonly unfollow: () => void;
    readonly ended: () => void;
  } | null = null;

  const end = () => {
    const ending = job;
    const shown = thread;
    if (ending === null || shown === null) return;
    // First, so that hiding the drawer below does not end it again.
    job = null;
    ending.unfollow();
    const terminal = options.terminal();
    if (!ending.wasOpen && terminal.visible()) terminal.toggle();
    thread = null;
    for (const id of ending.shells) {
      void client.terminalClose(shown.threadId as ThreadId, id).catch(() => {});
    }
    terminal.forgetThread(shown.threadId);
    terminal.sync();
    ending.ended();
  };

  const run = (next: AgentSetupJob) => {
    end();
    const terminal = options.terminal();
    const wasOpen = terminal.visible();
    const threadId = `agent-setup-${NodeCrypto.randomUUID()}`;
    const shells = new Set<string>();
    const over = (terminalId: string) => {
      if (job?.shells === shells && terminalId === job.first) end();
    };
    thread = {
      threadId,
      title: next.title,
      cwd: next.cwd,
      worktreePath: null,
      ...(next.instanceId === undefined
        ? {}
        : { providerInstanceId: next.instanceId as ProviderInstanceId }),
    };
    const unfollow = client.subscribeTerminalMetadata((event) => {
      if (event.type === "remove") {
        if (event.threadId === threadId) over(event.terminalId);
        return;
      }
      const told = event.type === "snapshot" ? event.terminals : [event.terminal];
      const mine = told.filter((terminal) => terminal.threadId === threadId);
      for (const shell of mine) {
        shells.add(shell.terminalId);
        if (job?.shells === shells) job.first ??= shell.terminalId;
        if (shell.status === "exited") over(shell.terminalId);
      }
      // The MC came back without it: the shell went with the MC that ran it.
      if (event.type === "snapshot" && mine.length === 0) {
        for (const id of [...shells]) over(id);
      }
    });
    job = { wasOpen, shells, first: null, unfollow, ended: next.ended };
    terminal.sync();
    terminal.runAction({ name: next.title, command: thenLeave(next.command, next.windows) });
    terminal.toggleFocus();
  };

  return {
    thread: () => thread,
    run,
    end,
    drawerChanged: () => {
      if (job !== null && !options.terminal().visible()) end();
    },
  };
}
