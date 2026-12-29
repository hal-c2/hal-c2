import type { SpaceId } from "@hal-c2/contracts";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { MachineOfKey, TuiClient } from "../connection.ts";
import type { SpaceDraftStore } from "./spaceDraftStore.ts";

export type SpaceClient = Pick<
  TuiClient,
  "mcCall" | "subscribeMcStream" | "subscribeSpacePresence" | "uploadToMc" | "getAttachmentImage"
>;

type Place = Omit<MachineOfKey, "client"> & { readonly client: SpaceClient };

const FILE_WON = "The deck's file had changed, and the deck took the file: this edit was not made.";

/** How long after a machine that is listed as there did not answer it is asked again. */
const RETRY_MS = 2000;

/**
 * The machines the Spaces, their pages and the projects are on. An id is its own MC's, and two
 * may use the same one, so what is on another machine goes by a key everywhere in the pane, as
 * a project of the merged list does: `<environment id>:<its id>`. A key is taken apart here
 * only, where something is asked of its machine.
 */
export interface SpaceMachines {
  readonly of: (key: string) => Place;
  /** The key of `id`, as told by the machine `near` is on. */
  readonly keyNear: (near: string, id: string) => string;
  readonly sameMachine: (one: string, other: string) => boolean;
  /**
   * Asks the machine that has the Space or project `payload` names, or for a payload naming
   * neither the one `near` is on. An edit a deck's file won over was not made, so it rejects
   * as a refused one does, and what was typed is kept. An older MC does not tell of one.
   */
  readonly call: <T>(method: string, payload: unknown, near?: string | null) => Promise<T>;
  /**
   * Follows a Space's stream, over again once its machine is back. `away` is told that another
   * machine stopped answering, and that it is back; this machine's own refusal ends in `failed`.
   */
  readonly follow: (
    spaceKey: string,
    on: {
      readonly stream: (id: SpaceId) => string;
      readonly frame: (frame: EntityStreamFrame) => void;
      readonly failed: (message: string) => void;
      readonly away: (away: boolean) => void;
    },
  ) => () => void;
  /** The machines may have changed: one that is back is followed again. */
  readonly changed: () => void;
  /** Keeps what is typed for a machine's Space under the machine and its own id for the Space. */
  readonly drafts: (store: SpaceDraftStore, here: () => string | null) => SpaceDraftStore;
}

const NAMES = ["spaceId", "toSpaceId", "projectId"] as const;

export function createSpaceMachines(
  client: SpaceClient & Pick<TuiClient, "machineOf">,
  retryMs = RETRY_MS,
): SpaceMachines {
  const of = (key: string): Place => client.machineOf?.(key) ?? { client, id: key, machine: null };
  const sameMachine = (one: string, other: string) => of(one).machine?.id === of(other).machine?.id;
  const followed = new Set<() => void>();

  /** `payload` as its machine reads it, and that machine. */
  const route = (payload: unknown, near: string | null) => {
    let at = near === null ? null : of(near);
    const own = (value: object): object => {
      const out: Record<string, unknown> = { ...value };
      for (const name of NAMES) {
        const key = out[name];
        if (typeof key !== "string") continue;
        const found = of(key);
        if (at && at.machine?.id !== found.machine?.id) {
          throw new Error(
            "That is on another machine: only what is on the same one goes together.",
          );
        }
        at = found;
        out[name] = found.id;
      }
      if (typeof out.resource === "object" && out.resource) out.resource = own(out.resource);
      return out;
    };
    const input = typeof payload === "object" && payload ? own(payload) : payload;
    return { at: at ?? of(""), input };
  };

  return {
    of,
    keyNear: (near, id) => {
      const { machine } = of(near);
      return machine ? `${machine.id}:${id}` : id;
    },
    sameMachine,
    call: async <T>(method: string, payload: unknown, near: string | null = null) => {
      const { at, input } = route(payload, near);
      try {
        const reply = await at.client.mcCall<T>(method, input);
        const { fileWon } = (reply ?? {}) as { readonly fileWon?: boolean };
        if (fileWon) throw new Error(FILE_WON);
        return reply;
      } catch (error) {
        if (at.machine && /MC unavailable/.test(error instanceof Error ? error.message : "")) {
          throw new Error(`${at.machine.label} cannot be reached.`, { cause: error });
        }
        throw error;
      }
    },
    follow: (spaceKey, on) => {
      let asked: SpaceClient | null = null;
      let stop = () => {};
      let away = false;
      let timer: ReturnType<typeof setTimeout> | null = null;
      const say = (now: boolean) => {
        if (away === now) return;
        away = now;
        on.away(now);
      };
      const end = () => {
        if (timer !== null) clearTimeout(timer);
        timer = null;
        // A frame still on its way from what was followed before is not this one's.
        asked = null;
        stop();
        stop = () => {};
      };
      const start = () => {
        end();
        const { client: from, id, machine } = of(spaceKey);
        let live = true;
        asked = from;
        const unfollow = from.subscribeMcStream(
          on.stream(id as SpaceId),
          (frame) => {
            if (!live) return;
            say(false);
            on.frame(frame);
          },
          (message) => {
            if (!live) return;
            if (!machine) {
              on.failed(message);
              return;
            }
            live = false;
            say(true);
            // It is listed as there: the list is behind, or it is starting.
            if (of(spaceKey).machine?.online) timer = setTimeout(start, retryMs);
          },
        );
        stop = () => {
          live = false;
          unfollow();
        };
      };
      let online = of(spaceKey).machine?.online ?? true;
      const check = () => {
        const now = of(spaceKey);
        const was = online;
        online = now.machine?.online ?? true;
        if (!now.machine) return;
        // Its list may say it left before its stream does, and a client taken away says nothing.
        if (!online) say(true);
        else if (now.client !== asked || (!was && away)) start();
      };
      followed.add(check);
      start();
      return () => {
        followed.delete(check);
        end();
      };
    },
    changed: () => {
      for (const check of followed) check();
    },
    drafts: (store, here) => ({
      list: () =>
        store.list().map((draft) => {
          const machineId = here();
          return machineId === null || draft.machineId === machineId || draft.machineId === null
            ? draft
            : { ...draft, machineId, spaceId: `${draft.machineId}:${draft.spaceId}` };
        }),
      save: (draft) => {
        const { id, machine } = of(draft.spaceId);
        store.save(machine ? { ...draft, machineId: machine.id, spaceId: id } : draft);
      },
      remove: store.remove,
    }),
  };
}
