import type { SpaceDeck, SpaceSlide } from "@hal-c2/contracts";

/** A deck of the open Space as its stream has it now. */
export interface DeckNow {
  readonly deck: SpaceDeck | undefined;
  readonly slide: (id: string) => SpaceSlide | undefined;
}

export interface SpaceDeckSaves {
  /**
   * Runs `write`, an edit of a slide, and rejects when the deck is a project's file and the
   * file won over it. The MC takes such an edit and the file's change in one step and answers
   * as it does any edit, and a deck keeps no versions: without this the words would be gone.
   */
  readonly save: <T extends { readonly slide: SpaceSlide }>(
    spaceId: string,
    deckId: string,
    write: () => Promise<T>,
  ) => Promise<T>;
  /** The Space's stream moved, or another Space was opened. */
  readonly changed: () => void;
}

/**
 * Watches what becomes of an edit on the Space's stream. While another Space is open it is not
 * known: the edit stays on its way, its words kept, until this one is followed again.
 */
export function createSpaceDeckSaves(
  /** The deck, or null while that Space is not open and known. */
  now: (spaceId: string, deckId: string) => DeckNow | null,
): SpaceDeckSaves {
  const waiting = new Set<() => void>();
  return {
    save: async (spaceId, deckId, write) => {
      const before = now(spaceId, deckId)?.deck?.file;
      const reply = await write();
      if (!before) return reply;
      const { slide: sent } = reply;
      let seen = false;
      const check = (): "waits" | "landed" | "lost" => {
        const at = now(spaceId, deckId);
        if (!at) return "waits";
        const slide = at.slide(sent.id);
        const same = slide?.title === sent.title && slide.body === sent.body;
        if (same) return "landed";
        const wonAt = at.deck?.file?.conflictAt ?? null;
        if (wonAt !== null && wonAt !== before.conflictAt) return "lost";
        // Neither: the edit has not come by yet, or it did and was merged or changed since.
        if (slide) {
          seen = true;
          return slide.updatedAt >= sent.updatedAt ? "landed" : "waits";
        }
        return seen || !at.deck ? "landed" : "waits";
      };
      await new Promise<void>((resolve, reject) => {
        const look = () => {
          const came = check();
          if (came === "waits") return;
          waiting.delete(look);
          if (came === "landed") resolve();
          else {
            reject(
              new Error(
                "The file changed under your edit, and the deck took the file. What you typed is kept here, not saved.",
              ),
            );
          }
        };
        waiting.add(look);
        look();
      });
      return reply;
    },
    changed: () => {
      for (const look of waiting) look();
    },
  };
}
