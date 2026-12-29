import type { SpaceFilesListResult } from "@hal-c2/contracts";

import { oneLine } from "../format.ts";
import { pathLine } from "../controlCharacters.ts";
import type { SpaceFileKind } from "./spaceFileKinds.ts";

/** A page, deck or image of a project whose file is gone, which its Space still has. */
export interface GoneFile {
  readonly projectId: string;
  readonly relativePath: string;
  readonly kind: SpaceFileKind;
  /** Its Space, as its own machine knows it. */
  readonly spaceId: string;
  readonly id: string;
  readonly title: string;
}

/** What `space.files.list` says is gone; an older MC names none, or pages alone. */
const goneIn = (projectId: string, result: SpaceFilesListResult): ReadonlyArray<GoneFile> => [
  ...(result.missing ?? []).map(({ relativePath, page }) => ({
    projectId,
    relativePath,
    kind: "page" as const,
    spaceId: page.spaceId,
    id: page.pageId,
    title: page.title,
  })),
  ...(result.decks ?? []).flatMap(({ relativePath, missing, deck }) =>
    missing && deck
      ? [
          {
            projectId,
            relativePath,
            kind: "deck" as const,
            spaceId: deck.spaceId,
            id: deck.deckId,
            title: deck.title,
          },
        ]
      : [],
  ),
  ...(result.images ?? []).flatMap(({ relativePath, missing, image }) =>
    missing && image
      ? [
          {
            projectId,
            relativePath,
            kind: "image" as const,
            spaceId: image.spaceId,
            id: image.imageId,
            title: image.name,
          },
        ]
      : [],
  ),
];

/** The key of its row in its project's section: by what it is, so two gone from one path stay apart. */
export const goneFileKey = (projectId: string, gone: Pick<GoneFile, "kind" | "id">): string =>
  `gone:${projectId}|${gone.kind === "page" ? "" : `${gone.kind}:`}${gone.id}`;

/** What is left of it, in words. */
export const goneFileNote = (gone: GoneFile): string =>
  `gone, its ${gone.kind} “${oneLine(gone.title)}” is kept`;

/** Its row there. The path is written out, for the folders it was in may be gone too. */
export const goneFileText = (gone: GoneFile): string =>
  `${pathLine(gone.relativePath)} · ${goneFileNote(gone)}`;

export interface GoneFiles {
  /** What the MC last said of a project. */
  readonly know: (projectId: string, result: SpaceFilesListResult) => void;
  readonly of: (projectId: string) => ReadonlyArray<GoneFile>;
  /** The one a row's key is of (what follows its `gone:`). */
  readonly at: (id: string) => GoneFile | undefined;
  /** The row of the page, deck or image, while its file is listed as gone. */
  readonly keyOf: (projectId: string, kind: SpaceFileKind, id: string) => string | null;
}

/** What is left of each project's files that are gone. */
export function createGoneFiles(): GoneFiles {
  const known = new Map<string, ReadonlyArray<GoneFile>>();
  const of = (projectId: string) => known.get(projectId) ?? [];
  return {
    know: (projectId, result) => void known.set(projectId, goneIn(projectId, result)),
    of,
    // Matched whole, not taken apart: a project's id may hold a `|` itself.
    at: (id) => {
      for (const [projectId, files] of known) {
        const found = files.find((gone) => goneFileKey(projectId, gone) === `gone:${id}`);
        if (found) return found;
      }
      return undefined;
    },
    keyOf: (projectId, kind, id) =>
      of(projectId).some((gone) => gone.kind === kind && gone.id === id)
        ? goneFileKey(projectId, { kind, id })
        : null,
  };
}
