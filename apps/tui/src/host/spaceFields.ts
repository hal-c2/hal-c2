import {
  type SpaceBlock,
  type SpaceBlockKind,
  type SpaceComment,
  type SpaceSlide,
  WS_METHODS,
} from "@hal-c2/contracts";

import type { SpaceBlockChange } from "./spaceEdits.ts";
import { findCell, type Grid } from "./spaceTable.ts";

/**
 * The field some text was typed in, and what it was typed over. Plain data, so what the MC
 * refused can be asked for again after a restart.
 */
export type SpaceField =
  /** A block's words, from the revision and words the edit began with. */
  | {
      readonly type: "text";
      readonly kind: SpaceBlockKind;
      readonly baseRevision: number;
      readonly baseText: string;
    }
  | { readonly type: "language" }
  /** A cell, picked in the table as it was shown. */
  | { readonly type: "cell"; readonly shown: Grid; readonly row: number; readonly column: number }
  /** A new block's words. */
  | { readonly type: "block"; readonly kind: SpaceBlockKind; readonly depth: number }
  | { readonly type: "title" | "body"; readonly was: string }
  /** A new slide's title, or the body of one that was deleted meanwhile. */
  | { readonly type: "slide"; readonly part: "title" | "body" }
  | { readonly type: "comment" };

const FIELDS: ReadonlyArray<string> = [
  "text",
  "language",
  "cell",
  "block",
  "title",
  "body",
  "slide",
  "comment",
] satisfies ReadonlyArray<SpaceField["type"]>;

export const isSpaceField = (field: unknown): field is SpaceField =>
  typeof field === "object" &&
  field !== null &&
  "type" in field &&
  FIELDS.includes(String(field.type));

export const MOVED = "The table changed meanwhile: pick the place again.";
const DELETED = "This block was deleted meanwhile.";

/** Kinds shown, and so edited, as they are written. */
const asSource = (kind: SpaceBlockKind) => kind === "raw" || kind === "table" || kind === "code";

/** Whether the field is one line for text of many, its line breaks written `\n`. */
export const escapesLines = (field: SpaceField): boolean => {
  if (field.type === "text") return asSource(field.kind);
  if (field.type === "block") return field.kind === "code";
  return field.type === "body" || (field.type === "slide" && field.part === "body");
};

/**
 * An edit of the table as `block` has it: its row and column are places there, so the MC refuses
 * it once the table is at another revision.
 */
export const tableChange = (block: SpaceBlock, edit: object): SpaceBlockChange => ({
  method: WS_METHODS.spaceBlockEditTable,
  input: { edit, baseRevision: block.revision ?? 0 },
});

/** What saving `text` in `field` changes on a block or slide, or why it changes nothing. */
export function fieldChange(
  field: SpaceField,
  text: string,
  now: SpaceBlock | SpaceSlide | undefined,
): SpaceBlockChange {
  const block = now && "kind" in now ? now : undefined;
  const slide = now && "deckId" in now ? now : undefined;
  switch (field.type) {
    case "text": {
      const { baseRevision, baseText } = field;
      const input = { text, baseRevision, baseText };
      return { method: WS_METHODS.spaceBlockUpdate, input };
    }
    case "language":
      return {
        method: WS_METHODS.spaceBlockUpdate,
        input: { language: text === "" ? null : text },
      };
    case "cell": {
      if (!block) return DELETED;
      const found = findCell(field.shown, block.table?.rows ?? [], field.row, field.column);
      if (!found) return MOVED;
      const edit = { type: "setCell", ...found, text };
      return tableChange(block, edit);
    }
    case "title":
    case "body":
      // The MC has no merge for a slide: the last write would take the other one's words.
      if (slide && slide[field.type] !== field.was && slide[field.type] !== text) {
        return `This slide's ${field.type} was changed meanwhile. Save again to write over it.`;
      }
      return { method: WS_METHODS.spaceSlideUpdate, input: { [field.type]: text } };
    case "block":
    case "slide":
    case "comment":
      return "This is added, not changed.";
  }
}

/**
 * Whether the page has `text` where it was typed for. The words of a merge that failed are on
 * the block, and a save whose answer was lost may have landed.
 */
export function hasLanded(
  field: SpaceField,
  text: string,
  now: SpaceBlock | SpaceSlide | undefined,
): boolean {
  if (!now) return false;
  if ("deckId" in now) {
    return (field.type === "title" || field.type === "body") && now[field.type] === text;
  }
  switch (field.type) {
    case "text":
      return now.text === text || now.conflict?.text === text;
    case "language":
      return (now.language ?? "") === text;
    default:
      return false;
  }
}

/**
 * Whether `thing` is what adding `text`, typed in `field`, makes. The MC stores the words of a
 * new block, slide or comment as they are sent, so they are compared as they are. `blockId`
 * is the block a comment is on, which tells it from the same words said elsewhere.
 */
export function looksAdded(
  { field, text, blockId }: { field: SpaceField; text: string; blockId: string | null },
  thing: SpaceBlock | SpaceSlide | SpaceComment,
): boolean {
  if ("deckId" in thing) {
    const part = field.type === "slide" ? field.part : field.type;
    return (
      thing.title === (part === "title" ? text : "") && thing.body === (part === "body" ? text : "")
    );
  }
  if ("kind" in thing) {
    const kind = field.type === "text" || field.type === "block" ? field.kind : null;
    return thing.kind === kind && thing.text === text;
  }
  return field.type === "comment" && thing.body === text && thing.blockId === blockId;
}
