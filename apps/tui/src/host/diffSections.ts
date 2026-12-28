import { splitUnifiedDiff, withoutCut, type DiffFile } from "../diffSplit.ts";

/** One file section of the open diff. */
export interface DiffSection extends DiffFile {
  /**
   * What folding, Tab and the viewer's objects know the section by: its path, or `<path>#2` for
   * a second section of one file (git writes two when a file became a link).
   */
  readonly key: string;
  /** Another section has the same path, so counts given by path are not this one's. */
  readonly repeated: boolean;
}

export function diffSections(diff: string): DiffSection[] {
  const files = splitUnifiedDiff(withoutCut(diff));
  const count = new Map<string, number>();
  for (const { path } of files) count.set(path, (count.get(path) ?? 0) + 1);
  // A file may really be called `a.ts#2`: first sections keep their paths, whatever comes before.
  const taken = new Set(count.keys());
  const seen = new Map<string, number>();
  return files.map((file) => {
    let nth = (seen.get(file.path) ?? 0) + 1;
    let key = file.path;
    if (nth > 1) {
      while (taken.has(`${file.path}#${nth}`)) nth += 1;
      key = `${file.path}#${nth}`;
      taken.add(key);
    }
    seen.set(file.path, nth);
    return { ...file, key, repeated: count.get(file.path)! > 1 };
  });
}

/** The sections of the diff last asked about, so a fold or a key does not split it again. */
export function createDiffSections(split: (diff: string) => DiffSection[] = diffSections) {
  let held: { readonly diff: string; readonly sections: DiffSection[] } | null = null;
  return {
    of: (diff: string): ReadonlyArray<DiffSection> => {
      if (held?.diff !== diff) held = { diff, sections: split(diff) };
      return held.sections;
    },
    /** The viewer closed: a long diff is not kept for it. */
    forget: () => {
      held = null;
    },
  };
}
