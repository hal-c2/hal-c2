import type { SpaceBlock, SpaceComment, SpaceSlide } from "@hal-c2/contracts";

import { MAX_SPACE_DRAFTS, spaceDraftId, type SpaceDraftStore } from "./spaceDraftStore.ts";
import { fieldChange, hasLanded, looksAdded, type SpaceField } from "./spaceFields.ts";

/** Text typed for a page or a deck: what is needed to save it, and to ask for it again. */
export interface SpaceTyped {
  /** The machine whose MC holds the Space; null until this client knows. */
  readonly machineId: string | null;
  readonly spaceId: string;
  /** The page, or the deck. */
  readonly pageId: string;
  /** The block or slide it was typed for, or the one a new one was to go after. */
  readonly blockId: string | null;
  readonly field: SpaceField;
  readonly text: string;
}

/** What the user typed that the MC did not take, kept until it is saved or dropped. */
export interface SpaceDraft extends SpaceTyped {
  readonly id: string;
  /**
   * Once `text` was sent as something new: what the page or deck already had that looks the
   * same. Anything else there that does is that text, landed.
   */
  readonly before?: { readonly text: string; readonly ids: ReadonlyArray<string> } | undefined;
}

/** Typed text on its way: with `id`, the draft that was opened again, which it replaces. */
export type SpaceSaving = SpaceTyped & Partial<Pick<SpaceDraft, "id" | "before">>;

/** One change to a block or slide, or why there is none to make. */
export type SpaceBlockChange = { readonly method: string; readonly input: object } | string;

/** What a page or a deck is made of. */
export type SpacePart = SpaceBlock | SpaceSlide;

type Reply = { readonly block?: SpaceBlock; readonly slide?: SpaceSlide } | undefined;

export interface SpaceEdits {
  /**
   * Changes a block, behind the changes to it still on their way. `make` is given the block
   * as it is stored by then, never the copy the user was shown. Resolves to whether it was
   * changed; never rejects.
   */
  readonly change: (
    block: SpaceBlock,
    make: (now: SpaceBlock) => SpaceBlockChange,
    /** The Space the block is in: the open one, unless the change began in another. */
    space?: { readonly machineId: string | null; readonly spaceId: string | null },
  ) => Promise<boolean>;
  /** Saves typed text in the block or slide it was typed for, `shown` when it opened. */
  readonly save: (typed: SpaceSaving, shown: SpacePart | undefined) => void;
  /**
   * Saves typed text as something new: `add` rejects when it was not made, and is not asked
   * again for a text that turned out to have landed.
   */
  readonly add: (typed: SpaceSaving, add: () => Promise<unknown>) => void;
  /** A block or slide as last stored or answered, whichever is newer: of the open Space, or `spaceId`. */
  readonly latest: <T extends SpacePart>(part: T, spaceId?: string | null) => T;
  readonly drop: (id: string) => void;
  /** The drafts of a Space, but for those the MC turned out to have. */
  readonly drafts: (machineId: string | null, spaceId: string) => ReadonlyArray<SpaceDraft>;
  /** Reads again what this device keeps: another client may have saved or dropped some. */
  readonly reload: () => void;
}

const LOST = "It is kept only until this client closes";

// A slide has no revision; the MC's times sort as text.
const newer = (a: SpacePart, b: SpacePart) =>
  "kind" in a && "kind" in b
    ? (a.revision ?? 0) > (b.revision ?? 0)
    : String(a.updatedAt) > String(b.updatedAt);

export function createSpaceEdits(options: {
  readonly call: (machineId: string | null, method: string, payload: unknown) => Promise<unknown>;
  /** The block or slide as the Space's stream holds it; undefined when it has none, or is not open. */
  readonly stored: (id: string, spaceId: string | null) => SpacePart | undefined;
  /** What is on the page or deck `typed` is for; undefined while this client can't tell. */
  readonly things: (typed: SpaceTyped) => ReadonlyArray<SpacePart | SpaceComment> | undefined;
  /** The open Space, whose blocks `change` changes. */
  readonly space: () => { readonly machineId: string | null; readonly spaceId: string | null };
  /** Where typed text outlives the client; without it, it is kept in memory. */
  readonly store?: SpaceDraftStore | undefined;
  readonly nowMs: () => number;
  readonly refused: (why: string) => void;
  readonly reason: (error: unknown) => string;
  readonly changed: () => void;
}): SpaceEdits {
  const { store } = options;
  // Both by Space and id: a block of another machine's may have the id of one here.
  const partKey = (spaceId: string | null, id: string) => JSON.stringify([spaceId, id]);
  const tails = new Map<string, Promise<unknown>>();
  // The last reply for a block, until the stream has caught up with it.
  const replied = new Map<string, SpacePart>();
  // Everything typed, from the moment it is sent: one still on its way is lost no more than
  // one that was refused, when the client closes. `kept` is on this device's disk.
  const typed = new Map<string, { draft: SpaceDraft; sending: boolean; kept: boolean }>();

  const latest = <T extends SpacePart>(part: T, spaceId = options.space().spaceId): T => {
    const key = partKey(spaceId, part.id);
    const stored = (options.stored(part.id, spaceId) as T | undefined) ?? part;
    const reply = replied.get(key) as T | undefined;
    if (reply && newer(reply, stored)) return reply;
    replied.delete(key);
    return stored;
  };

  /** Puts `draft` on the disk; returns why it could not. */
  const keep = (draft: SpaceDraft): string | null => {
    const entry = typed.get(draft.id);
    if (!store || !entry || draft.machineId === null) return null;
    try {
      store.save(draft);
      entry.kept = true;
      return null;
    } catch (error) {
      return options.reason(error);
    }
  };
  const forget = (id: string) => {
    typed.delete(id);
    try {
      store?.remove(id);
    } catch {
      // It is offered again next time, and can be dropped then.
    }
  };

  /** Runs `work` for `saving`, which is a draft again when `work` says why it was refused. */
  const send = (saving: SpaceSaving, work: () => Promise<string | null>) => {
    const draft = { ...saving, id: saving.id ?? spaceDraftId(options.nowMs()) };
    const { id } = draft;
    typed.set(id, { draft, sending: true, kept: typed.get(id)?.kept ?? false });
    const unkept = keep(draft);
    if (saving.id !== undefined) options.changed();
    void work().then((why) => {
      if (why === null) {
        forget(id);
        return;
      }
      typed.set(id, { draft, sending: false, kept: typed.get(id)?.kept ?? false });
      options.refused([why, ...(unkept ? [`${LOST}: ${unkept}`] : []), ...makeRoom()].join(" "));
      options.changed();
    });
  };

  /** The ids of what is there that looks like `typed` added. */
  const alike = (typed: SpaceTyped): string[] | undefined =>
    options
      .things(typed)
      ?.filter((thing) => looksAdded(typed, thing))
      .map((thing) => thing.id);
  /** Whether what was sent as something new is there, though its answer never came. */
  const arrived = (draft: SpaceSaving): boolean => {
    const { before } = draft;
    if (before?.text !== draft.text) return false;
    return alike(draft)?.some((id) => !before.ids.includes(id)) ?? false;
  };

  /** The stash's limit: the oldest drafts of this device make room. */
  const makeRoom = (): string[] => {
    const over = [...typed.values()]
      .filter((entry) => entry.kept && !entry.sending)
      .map((entry) => entry.draft.id)
      .toSorted()
      .slice(0, -MAX_SPACE_DRAFTS);
    for (const id of over) forget(id);
    return over.length === 0
      ? []
      : [`The oldest unsaved text was discarded: ${MAX_SPACE_DRAFTS} are kept.`];
  };

  /** Runs one change behind those to the same thing; resolves to why it was refused. */
  const queue = (key: string, run: () => Promise<string | null>): Promise<string | null> => {
    const before = tails.get(key);
    const tail = before ? before.then(run) : run();
    tails.set(key, tail);
    void tail.then(() => {
      if (tails.get(key) === tail) tails.delete(key);
    });
    return tail;
  };

  const write = async (
    machineId: string | null,
    target: object,
    key: string,
    change: SpaceBlockChange,
  ): Promise<string | null> => {
    if (typeof change === "string") return change;
    try {
      const payload = { ...target, ...change.input };
      const reply = (await options.call(machineId, change.method, payload)) as Reply;
      const part = reply?.block ?? reply?.slide;
      if (part) replied.set(key, part);
      return null;
    } catch (error) {
      return options.reason(error);
    }
  };

  const load = () => {
    const found = new Map((store?.list() ?? []).map((draft) => [draft.id, draft]));
    for (const [id, entry] of typed) {
      if (entry.kept && !entry.sending && !found.has(id)) typed.delete(id);
    }
    for (const [id, draft] of found) {
      if (!typed.has(id)) typed.set(id, { draft, sending: false, kept: true });
    }
  };

  return {
    change: async (block, make, { machineId, spaceId } = options.space()) => {
      const target = { spaceId, blockId: block.id };
      const key = partKey(spaceId, block.id);
      const why = await queue(key, () =>
        write(machineId, target, key, make(latest(block, spaceId))),
      );
      if (why !== null) options.refused(why);
      return why === null;
    },
    save: (saving, shown) => {
      const { machineId, spaceId, blockId, field, text } = saving;
      const id = blockId ?? "";
      const slide = field.type === "title" || field.type === "body";
      const target = { spaceId, ...(slide ? { slideId: id } : { blockId: id }) };
      const key = partKey(spaceId, id);
      send(saving, () =>
        queue(key, () => {
          const now = shown ? latest(shown, spaceId) : options.stored(id, spaceId);
          return write(machineId, target, key, fieldChange(field, text, now));
        }),
      );
    },
    add: (saving, add) => {
      const { id, text } = saving;
      if (id !== undefined && arrived(saving)) {
        forget(id);
        options.changed();
        return;
      }
      // The same text again keeps what was there before it was first sent.
      const ids = alike(saving);
      const before = saving.before?.text === text ? saving.before : ids && { text, ids };
      send({ ...saving, before }, () =>
        add().then(
          () => null,
          (error: unknown) => options.reason(error),
        ),
      );
    },
    latest,
    drop: (id) => {
      forget(id);
      options.changed();
    },
    drafts: (machineId, spaceId) => {
      const here: SpaceDraft[] = [];
      for (const { draft, sending } of typed.values()) {
        if (sending || draft.spaceId !== spaceId) continue;
        if (draft.machineId !== null && machineId !== null && draft.machineId !== machineId) {
          continue;
        }
        const now = draft.blockId === null ? undefined : options.stored(draft.blockId, spaceId);
        if (hasLanded(draft.field, draft.text, now) || arrived(draft)) forget(draft.id);
        else here.push(draft);
      }
      return here.toSorted((a, b) => (a.id < b.id ? -1 : 1));
    },
    reload: load,
  };
}
