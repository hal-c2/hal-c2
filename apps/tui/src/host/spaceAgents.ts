// The agent of the page or the slide deck in view: asked in the prompt, stopped, cleared, and
// followed to its thread. Each has one agent at a time, and the same keys work on both.

import { WS_METHODS } from "@hal-c2/contracts";

import type { PagePrompt } from "./composerState.ts";
import { agentWait, isActive, type SpaceAgent, type SpaceThread } from "./spaceAgentLine.ts";

/** What an agent is asked about, and the one asked last. */
export interface AskedOn {
  readonly on: "page" | "deck";
  readonly spaceId: string;
  readonly id: string;
  readonly agent: SpaceAgent | undefined;
}

const METHODS = {
  page: {
    ask: WS_METHODS.spacePageAskAgent,
    stop: WS_METHODS.spacePageStopAgent,
    dismiss: WS_METHODS.spacePageDismissAgent,
  },
  deck: {
    ask: WS_METHODS.spaceDeckAskAgent,
    stop: WS_METHODS.spaceDeckStopAgent,
    dismiss: WS_METHODS.spaceDeckDismissAgent,
  },
} as const;

const at = ({ on, spaceId, id }: AskedOn) =>
  on === "page" ? { spaceId, pageId: id } : { spaceId, deckId: id };

/** The ask a palette entry was made for: another may have taken its place by the time it runs. */
export const namedAsk = (payload: unknown): string | undefined => {
  const { threadId } = (payload ?? {}) as { readonly threadId?: unknown };
  return typeof threadId === "string" ? threadId : undefined;
};

const busy = (on: AskedOn["on"]) => `An agent is already working on this ${on}: s stops it.`;

export function createSpaceAgents(options: {
  /** The page or deck in view; null on every other view. */
  readonly here: () => AskedOn | null;
  readonly call: (method: string, input: unknown) => Promise<unknown>;
  /** As `call`, saying a refusal in the status line. */
  readonly send: (method: string, input: unknown) => Promise<unknown>;
  readonly status: (text: string, tone: "info") => void;
  readonly threads: () => ReadonlyArray<SpaceThread>;
  readonly moreThreads: () => boolean;
  readonly openThread: (threadId: string) => void;
  /** Gives the prompt the keys, as an ask. */
  readonly prompt: () => void;
}) {
  const { here, status } = options;
  /** Runs `fn` on the agent in view; a page or deck without one says so. */
  const withAgent = (fn: (agent: SpaceAgent, target: AskedOn) => void) => () => {
    const target = here();
    if (!target) return;
    if (target.agent) fn(target.agent, target);
    else status(`No agent was asked on this ${target.on}: A asks one.`, "info");
  };
  return {
    active: () => {
      const agent = here()?.agent;
      return agent !== undefined && isActive(agent);
    },
    ask: () => {
      const target = here();
      if (!target) return;
      if (target.agent && isActive(target.agent)) status(busy(target.on), "info");
      else options.prompt();
    },
    // Both name the ask the user saw, `asked` or the one in view, so that the MC refuses, and
    // leaves the next one alone, when it is over by the time this arrives.
    stop: (asked?: string) =>
      withAgent(({ threadId }, target) => {
        void options.send(METHODS[target.on].stop, { ...at(target), threadId: asked ?? threadId });
      })(),
    dismiss: (asked?: string) =>
      withAgent(({ threadId }, target) => {
        const ask = { ...at(target), threadId: asked ?? threadId };
        void options.send(METHODS[target.on].dismiss, ask);
      })(),
    openThread: withAgent((agent) => {
      const wait = agentWait(agent, options.threads());
      if (wait) {
        options.openThread(wait.threadId);
        return;
      }
      const listed = options.threads().some((thread) => thread.id === agent.threadId);
      if (listed || options.moreThreads()) options.openThread(agent.threadId);
      else status("The agent's thread is not available.", "info");
    }),
    /** Asks `request` with the prompt's choices; resolves to why not, or rejects as refused. */
    submit: async (request: string, input: PagePrompt): Promise<string | null> => {
      const target = here();
      if (!target) return null;
      if (target.agent && isActive(target.agent)) return busy(target.on);
      await options.call(METHODS[target.on].ask, {
        ...at(target),
        request,
        ...(input.projectId === null ? {} : { projectId: input.projectId }),
        ...(input.modelSelection === null ? {} : { modelSelection: input.modelSelection }),
        runtimeMode: input.runtimeMode,
        interactionMode: input.interactionMode,
        ...(input.attachments.length > 0 ? { attachments: input.attachments } : {}),
        ...(input.context ? { context: input.context } : {}),
      });
      return null;
    },
    commands: () => {
      const target = here();
      if (!target) return [];
      const { on, agent } = target;
      return [
        ...(agent && isActive(agent)
          ? []
          : [{ title: `Ask an agent about this ${on}`, action: "space.askAgent" }]),
        ...(agent
          ? [
              { title: "Open the agent's thread", action: "space.openAgentThread" },
              isActive(agent)
                ? {
                    title: "Stop the agent",
                    action: "space.stopAgent",
                    payload: { threadId: agent.threadId },
                  }
                : {
                    title: `Clear what the ${on} says about its agent`,
                    action: "space.dismissAgent",
                    payload: { threadId: agent.threadId },
                  },
            ]
          : []),
      ];
    },
  };
}
