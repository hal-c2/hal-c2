import type { SpaceFilesListResult } from "@hal-c2/contracts";

/** A page of a project whose file is gone, as `space.files.list` names it apart from the files. */
export type GoneFile = NonNullable<SpaceFilesListResult["missing"]>[number];

/** The key of its row in its project's section: by page, so two gone from one path stay apart. */
export const goneFileKey = (projectId: string, gone: GoneFile): string =>
  `gone:${projectId}|${gone.page.pageId}`;

/** Its row there. The path is written out, for the folders it was in may be gone too. */
export const goneFileText = (gone: GoneFile): string =>
  `${gone.relativePath} · gone, its page “${gone.page.title}” is kept`;

export interface GoneFiles {
  /** What the MC last said of a project; one older than `missing` names none. */
  readonly know: (projectId: string, result: SpaceFilesListResult) => void;
  readonly of: (projectId: string) => ReadonlyArray<GoneFile>;
  /** The one a row's key is of (what follows its `gone:`). */
  readonly at: (id: string) => GoneFile | undefined;
  /** The row of the page, while its file is listed as gone. */
  readonly keyOf: (projectId: string, pageId: string) => string | null;
}

/** The pages whose files are gone, by project. */
export function createGoneFiles(): GoneFiles {
  const known = new Map<string, ReadonlyArray<GoneFile>>();
  const of = (projectId: string) => known.get(projectId) ?? [];
  const find = (projectId: string, pageId: string) =>
    of(projectId).find((gone) => gone.page.pageId === pageId);
  return {
    know: (projectId, result) => void known.set(projectId, result.missing ?? []),
    of,
    // Matched whole, not taken apart: a project's id may hold a `|` itself.
    at: (id) => {
      for (const [projectId, files] of known) {
        const found = files.find((gone) => goneFileKey(projectId, gone) === `gone:${id}`);
        if (found) return found;
      }
      return undefined;
    },
    keyOf: (projectId, pageId) => {
      const gone = find(projectId, pageId);
      return gone ? goneFileKey(projectId, gone) : null;
    },
  };
}
