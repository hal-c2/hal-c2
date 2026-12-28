import type { SpaceBlock } from "@hal-c2/contracts";

/** A collapsed section: its `details` block, the `details_end` that closes it, and whether it is open. */
export interface SpaceSection {
  readonly id: string;
  readonly endId: string;
  readonly summary: string;
  readonly open: boolean;
}

export interface SpaceSections {
  /** The section a `details` block opens or a `details_end` closes. */
  readonly at: ReadonlyMap<string, SpaceSection>;
  /** The blocks inside a closed section, its end among them. */
  readonly hidden: ReadonlySet<string>;
  /** The sections around a block, innermost first. */
  readonly around: (blockId: string) => SpaceSection[];
}

/**
 * The sections of a page's blocks, in one pass down the page. `chosen` holds the ones the
 * user opened or closed; the rest are as the page wrote them (`<details open>`). An opening
 * without its end, or an end without its opening, is no section and hides nothing.
 */
export function pageSections(
  blocks: ReadonlyArray<SpaceBlock>,
  chosen: ReadonlyMap<string, boolean>,
): SpaceSections {
  const at = new Map<string, SpaceSection>();
  const openings: SpaceBlock[] = [];
  for (const block of blocks) {
    if (block.kind === "details") openings.push(block);
    else if (block.kind === "details_end") {
      const opening = openings.pop();
      if (!opening) continue;
      const section = {
        id: opening.id,
        endId: block.id,
        summary: opening.text,
        open: chosen.get(opening.id) ?? (opening.marker ?? "").startsWith("<details open>"),
      };
      at.set(opening.id, section);
      at.set(block.id, section);
    }
  }
  const hidden = new Set<string>();
  // The section right around each block that is in one; its own is around neither of its ends.
  const parents = new Map<string, SpaceSection>();
  const inside: SpaceSection[] = [];
  let closed = 0;
  for (const block of blocks) {
    const section = at.get(block.id);
    if (closed > 0) hidden.add(block.id);
    if (section?.endId === block.id) {
      inside.pop();
      if (!section.open) closed -= 1;
    }
    const parent = inside.at(-1);
    if (parent) parents.set(block.id, parent);
    if (section?.id === block.id) {
      inside.push(section);
      if (!section.open) closed += 1;
    }
  }
  return {
    at,
    hidden,
    around: (blockId) => {
      const out: SpaceSection[] = [];
      for (let next = parents.get(blockId); next; next = parents.get(next.id)) out.push(next);
      return out;
    },
  };
}
