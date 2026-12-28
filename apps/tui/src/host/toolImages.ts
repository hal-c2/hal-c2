import type { ChatAttachment } from "@hal-c2/contracts";

import type { FoldableRow, TimelineRow } from "../timeline.ts";
import { workspaceRelative } from "../toolSummary.ts";

export type ToolImage = Extract<ChatAttachment, { readonly type: "image" }>;

/**
 * The images a tool call returned, which the MC saves as attachments of the thread. The one
 * image of a file the agent opened goes by its path.
 */
export function toolImages(
  item: Readonly<Record<string, unknown>> | undefined,
  workspaceRoot: string | null,
): ReadonlyArray<ToolImage> {
  if (item?.type !== "dynamic_tool" || !Array.isArray(item.attachments)) return [];
  const images = (item.attachments as ToolImage[]).filter((file) => file.type === "image");
  const path = item.viewedImagePath;
  return images.length === 1 && typeof path === "string"
    ? [{ ...images[0]!, name: workspaceRelative(path, workspaceRoot) }]
    : images;
}

/** The images the agent opened in a turn's folded work, in the order it opened them. */
export const openedImages = (
  rows: ReadonlyArray<FoldableRow>,
  workspaceRoot: string | null,
): ReadonlyArray<ToolImage> =>
  rows.flatMap((row) =>
    row.kind === "work"
      ? row.groupedEntries.flatMap(({ item }) =>
          item?.viewedImagePath === undefined ? [] : toolImages(item, workspaceRoot),
        )
      : [],
  );

/** An image and the ones shown with it, which the viewer steps through. */
export interface ImageGroup {
  readonly images: ReadonlyArray<ToolImage>;
  readonly index: number;
}

/**
 * The group of an image as the timeline shows it: the images under a folded turn, those of a
 * message, or those of the calls that ran one after the other. Null for one no row has.
 */
export function imageGroup(
  rows: ReadonlyArray<TimelineRow>,
  id: string,
  folded: (row: TimelineRow & { readonly kind: "turn-fold" }) => boolean,
  workspaceRoot: string | null,
): ImageGroup | null {
  const groupsOf = (row: TimelineRow): ReadonlyArray<ReadonlyArray<ToolImage>> => {
    if (row.kind === "message")
      return [
        (row.message.attachments ?? []).filter((file): file is ToolImage => file.type === "image"),
      ];
    if (row.kind === "work")
      return [row.groupedEntries.flatMap(({ item }) => toolImages(item, workspaceRoot))];
    if (row.kind !== "turn-fold") return [];
    return folded(row)
      ? [openedImages(row.hiddenRows, workspaceRoot)]
      : row.hiddenRows.flatMap(groupsOf);
  };
  for (const row of rows)
    for (const images of groupsOf(row)) {
      const index = images.findIndex((image) => image.id === id);
      if (index >= 0) return { images, index };
    }
  return null;
}
