// What a page or a deck says about the agent asked on it, and whose question it waits on: the
// agent names its thread, and that thread's sidebar row knows what it asks of the user.

import type { SpaceDeckAgent, SpacePageAgent } from "@hal-c2/contracts";
import { replaceComposerContextReferences } from "@hal-c2/shared/composerContextReferences";

import { clip, oneLine, plainLines } from "../format.ts";
import type { ChildRequestKind, TuiThreadShell } from "../orchestrationV2Adapter.ts";

/** The most of an agent's request and error the page repeats; its thread has them whole. */
const REQUEST_MOST = 60;
const ERROR_MOST = 200;

/** The agent asked on a page, or on a slide deck. */
export type SpaceAgent = SpacePageAgent | SpaceDeckAgent;

/** What a thread asks of the user, and the thread to answer it in: its own, or its subagent's. */
export interface ThreadWait {
  readonly kind: ChildRequestKind;
  readonly threadId: string;
}

/** A thread as the Space pane needs it. */
export interface SpaceThread {
  readonly id: string;
  readonly title: string;
  readonly wait?: ThreadWait | null;
}

export const threadWait = (
  thread: Pick<
    TuiThreadShell,
    "id" | "childRequest" | "hasPendingApprovals" | "hasPendingSecret" | "hasPendingUserInput"
  >,
): ThreadWait | null => {
  if (thread.childRequest) return thread.childRequest;
  const kind = thread.hasPendingApprovals
    ? "approval"
    : thread.hasPendingSecret
      ? "secret"
      : thread.hasPendingUserInput
        ? "input"
        : null;
  return kind === null ? null : { kind, threadId: thread.id };
};

const WAITS: Record<ChildRequestKind, string> = {
  approval: "waits for your approval",
  secret: "waits for a secret from you",
  input: "waits for your answer",
};

// An error as a sentence's middle: a provider's own text may end its sentence already.
const errorText = (error: string | null | undefined): string =>
  clip((error ?? "").replace(/[.\s]+$/, ""), ERROR_MOST);

/** What was asked, on one line: a thread it mentions is named, without its link. */
const requestText = (request: string): string => {
  const named = replaceComposerContextReferences(request, ({ label }) => `“${label}”`);
  // Made plain first: a carriage return is a line break too.
  return clip(oneLine(plainLines(named)), REQUEST_MOST);
};

/** Whether the agent has not ended yet, so that nobody else can be asked. */
export const isActive = (agent: Pick<SpaceAgent, "status">): boolean =>
  agent.status === "running" || agent.status === "stopping";

/** The question an agent waits on; null while it works, and once it has ended. */
export const agentWait = (
  agent: SpaceAgent,
  threads: ReadonlyArray<SpaceThread>,
): ThreadWait | null =>
  agent.status === "running"
    ? (threads.find((thread) => thread.id === agent.threadId)?.wait ?? null)
    : null;

/** The line itself, with the keys that go with it. */
export const agentLine = (agent: SpaceAgent, threads: ReadonlyArray<SpaceThread>): string => {
  // A deck keeps no versions, so it names no history to go back to.
  const [on, history] = "deckId" in agent ? ["deck", ""] : ["page", " · h history"];
  const title = threads.find((thread) => thread.id === agent.threadId)?.title;
  const named = title ? `“${title}”` : "its thread";
  const open = `o opens ${named}`;
  switch (agent.status) {
    case "running": {
      const wait = agentWait(agent, threads);
      return wait
        ? `The agent ${WAITS[wait.kind]} · o opens the question in ${named} · s stops`
        : `An agent is working on “${requestText(agent.request)}” · s stops · ${open}`;
    }
    case "stopping":
      return `Stopping the agent… · s stops · ${open}`;
    case "completed":
      return `The agent finished ${agent.edited ? "and changed" : "without changing"} this ${on}. · ${open} · z clears`;
    case "failed":
      return `The agent failed: ${errorText(agent.error)}. The ${on} stays as it last wrote it.${history} · ${open} · z clears`;
    case "stopped":
      return `${agent.error ? `The agent stopped: ${errorText(agent.error)}.` : "The agent was stopped."}${history} · ${open} · z clears`;
  }
};
