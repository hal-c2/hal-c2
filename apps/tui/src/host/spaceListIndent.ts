import type { SpaceBlock } from "@hal-c2/contracts";

import { listItems } from "./spaceMarkdown.ts";

/** A block and the depth it goes to. */
export interface SpaceIndentStep {
  readonly block: SpaceBlock;
  readonly depth: number;
}

/**
 * The saves that move the list item `id` and all nested under it one level in or out, or why
 * it cannot go there. The MC stores a depth at a time, so others see the list pass through
 * the steps; the item leads, so that nothing has moved when the MC refuses it.
 */
export function indentSteps(
  blocks: ReadonlyArray<SpaceBlock>,
  id: string,
  by: 1 | -1,
): ReadonlyArray<SpaceIndentStep> | string {
  const items = listItems(blocks);
  const at = blocks.findIndex((block) => block.id === id);
  const item = items[at];
  if (!item) return "Only a list item can be indented.";
  if (item.depth + by < 0) return "This item is at the list's first level.";
  if (item.depth + by > (items[at - 1]?.depth ?? -1) + 1) {
    return "An item goes one level under the item above it.";
  }
  const nested = items.findIndex((next, index) => index > at && !(next && next.depth > item.depth));
  return (
    blocks
      .slice(at, nested < 0 ? undefined : nested)
      .map((block, index) => ({ block, depth: items[at + index]!.depth + by }))
      // As stored already: an item can be stored deeper than its list lets it show.
      .filter(({ block, depth }) => (block.depth ?? 0) !== depth)
  );
}
