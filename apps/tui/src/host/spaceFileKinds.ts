// What a project's files are in its Space: pages, slide decks and images, as the `spaces`
// section of its hal-c2.json says, and what the client calls each.

import type {
  SpaceDeck,
  SpaceFileOpenResult,
  SpaceFilesListResult,
  SpaceFilesScanResult,
  SpaceImage,
  SpacePage,
} from "@hal-c2/contracts";

import { clip, oneLine } from "../format.ts";
import { pathLine } from "../controlCharacters.ts";

export type SpaceFileKind = "page" | "deck" | "image";

const NAMES: Record<SpaceFileKind, string> = {
  page: "page",
  deck: "slide deck",
  image: "image",
};

/** What the kind is called in a sentence: "slide deck". */
export const kindName = (kind: SpaceFileKind): string => NAMES[kind];

/** What opening the file is called; `worktree` when the project's copy of it is what opens. */
export function openFileTitle(kind: SpaceFileKind, worktree: boolean): string {
  if (kind === "page") return worktree ? "Edit the project's copy as a page" : "Edit as a page";
  const what = kind === "deck" ? "as a slide deck" : "as an image of the project's Space";
  return worktree ? `Open the project's copy ${what}` : `Open ${what}`;
}

/** Each file the MC lists that is there, and what it opens as. */
export const listedFiles = (result: SpaceFilesListResult): ReadonlyMap<string, SpaceFileKind> =>
  new Map<string, SpaceFileKind>([
    ...result.files.map((file) => [file.relativePath, "page"] as const),
    ...(["deck", "image"] as const).flatMap((kind) =>
      (result[`${kind}s`] ?? [])
        .filter((file) => !file.missing)
        .map((file) => [file.relativePath, kind] as const),
    ),
  ]);

/** Whether this MC opens files of every kind; an older one opens pages, by a method of their own. */
export const opensEveryKind = (result: SpaceFilesListResult): boolean =>
  result.decks !== undefined || result.images !== undefined;

/** What a file opened as, its Space as its own machine knows it. */
export type OpenedFile = { readonly spaceId: string; readonly created: boolean } & (
  | { readonly kind: "page"; readonly thing: SpacePage }
  | { readonly kind: "deck"; readonly thing: SpaceDeck }
  | { readonly kind: "image"; readonly thing: SpaceImage }
);

/** What the MC opened, or null for a kind this client does not know. */
export function openedFile(result: SpaceFileOpenResult): OpenedFile | null {
  const { spaceId, created, kind, page, deck, image } = result;
  if (kind === "page" && page) return { spaceId, created, kind, thing: page };
  if (kind === "deck" && deck) return { spaceId, created, kind, thing: deck };
  if (kind === "image" && image) return { spaceId, created, kind, thing: image };
  return null;
}

/** What the status line says once `path` is open. */
export function openedText(path: string, { kind, thing, created }: OpenedFile): string {
  const title = oneLine("name" in thing ? thing.name : thing.title);
  const is = `the ${kindName(kind)} “${title}”`;
  return created ? `Opened ${pathLine(path)} as ${is}.` : `${pathLine(path)} is ${is}.`;
}

export const unknownKindText = (path: string, kind: string): string =>
  `${pathLine(path)} opens as “${clip(oneLine(kind), 40)}”, which this client does not know, so nothing was opened. A newer client may.`;

/** The section's own entries for decks and images, which a scan keeps; "" when it has none. */
export function keptEntries(result: SpaceFilesScanResult): string {
  const others = (result.others ?? []).map(({ path, kind }) => `${pathLine(path)} (${kind})`);
  return clip(oneLine(others.join(", ")), 120);
}
