import type { SpaceBlock } from "@hal-c2/contracts";

/** What the user typed that the MC did not take, kept until it is saved or dropped. */
export interface SpaceDraft {
  readonly id: string;
  readonly spaceId: string;
  readonly pageId: string;
  /** The block it was typed for, or the one a new block was to go after. */
  readonly blockId: string | null;
  readonly text: string;
  /** Opens the field it was typed in, with `text` in it; submitting that replaces this draft. */
  readonly again: (text: string) => void;
}

/** Where typed text was meant to go: a draft before it is one. */
export type SpaceTyped = Omit<SpaceDraft, "id">;

/** One change to a block, or why there is none to make. */
export type SpaceBlockChange = { readonly method: string; readonly input: object } | string;

export interface SpaceEdits {
  /**
   * Changes a block, behind the changes to it still on their way. `make` is given the block
   * as it is stored by then, never the copy the user was shown.
   */
  readonly change: (
    block: SpaceBlock,
    make: (now: SpaceBlock) => SpaceBlockChange,
    typed?: SpaceTyped,
  ) => void;
  /** Keeps typed text the MC refused, saying why. */
  readonly keep: (typed: SpaceTyped, why: string) => void;
  /** Forgets the draft `again` reopened, its text being on its way once more. */
  readonly resent: (again: SpaceTyped["again"]) => void;
  readonly drop: (id: string) => void;
  /** The drafts of a Space, but for those the MC turned out to have. */
  readonly drafts: (spaceId: string) => ReadonlyArray<SpaceDraft>;
}

export function createSpaceEdits(options: {
  readonly call: (method: string, payload: unknown) => Promise<{ readonly block: SpaceBlock }>;
  /** The block as the Space's stream holds it; undefined once it or its Space is gone. */
  readonly stored: (blockId: string) => SpaceBlock | undefined;
  readonly spaceId: () => string | null;
  readonly refused: (why: string) => void;
  readonly reason: (error: unknown) => string;
  readonly changed: () => void;
}): SpaceEdits {
  const tails = new Map<string, Promise<void>>();
  // The last reply for a block, until the stream has caught up with it.
  const replied = new Map<string, SpaceBlock>();
  let drafts: SpaceDraft[] = [];
  let made = 0;

  const latest = (block: SpaceBlock): SpaceBlock => {
    const stored = options.stored(block.id) ?? block;
    const reply = replied.get(block.id);
    if (reply && (reply.revision ?? 0) > (stored.revision ?? 0)) return reply;
    replied.delete(block.id);
    return stored;
  };

  const keep: SpaceEdits["keep"] = (typed, why) => {
    made += 1;
    drafts.push({ ...typed, id: String(made) });
    options.refused(why);
    options.changed();
  };
  const resent: SpaceEdits["resent"] = (again) => {
    const left = drafts.filter((draft) => draft.again !== again);
    if (left.length === drafts.length) return;
    drafts = left;
    options.changed();
  };

  return {
    change: (block, make, typed) => {
      const spaceId = options.spaceId();
      if (typed) resent(typed.again);
      const failed = (why: string) => (typed ? keep(typed, why) : options.refused(why));
      const run = async () => {
        const change = make(latest(block));
        if (typeof change === "string") {
          failed(change);
          return;
        }
        try {
          const payload = { spaceId, blockId: block.id, ...change.input };
          const reply = await options.call(change.method, payload);
          if (reply?.block) replied.set(block.id, reply.block);
        } catch (error) {
          failed(options.reason(error));
        }
      };
      const before = tails.get(block.id);
      const tail = before ? before.then(run) : run();
      tails.set(block.id, tail);
      void tail.then(() => {
        if (tails.get(block.id) === tail) tails.delete(block.id);
      });
    },
    keep,
    resent,
    drop: (id) => {
      drafts = drafts.filter((draft) => draft.id !== id);
      options.changed();
    },
    drafts: (spaceId) => {
      // The words of a merge that failed are on the block, and a save whose answer was
      // lost may have landed: neither is lost, so neither is kept here.
      drafts = drafts.filter((draft) => {
        const block = draft.blockId === null ? undefined : options.stored(draft.blockId);
        return !block || (block.text !== draft.text && block.conflict?.text !== draft.text);
      });
      return drafts.filter((draft) => draft.spaceId === spaceId);
    },
  };
}
