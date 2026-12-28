import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { MAX_STASHED } from "./promptStash.ts";
import type { SpaceDraft } from "./spaceEdits.ts";
import { isSpaceField } from "./spaceFields.ts";

/** As many as prompts can be stashed; the oldest makes room for a new one. */
export const MAX_SPACE_DRAFTS = MAX_STASHED;

/** The text typed on pages and decks that no MC has taken yet, for every client of this device. */
export interface SpaceDraftStore {
  /** The oldest first. */
  readonly list: () => ReadonlyArray<SpaceDraft>;
  /** Keeps the draft in place of the one with its id, or throws and leaves that one. */
  readonly save: (draft: SpaceDraft) => void;
  readonly remove: (id: string) => void;
}

/** When it was typed, then what tells two of one moment apart: names sort by age. */
const ID = /^\d{15}-\d{6}-[0-9a-f]{8}$/;
let made = 0;

export function spaceDraftId(nowMs: number): string {
  made += 1;
  const order = String(made % 1_000_000).padStart(6, "0");
  const apart = NodeCrypto.randomBytes(4).toString("hex");
  return `${String(nowMs).padStart(15, "0")}-${order}-${apart}`;
}

/** What a draft says was there before it was sent, or nothing when that is not whole. */
function beforeOf({ before }: SpaceDraft): SpaceDraft["before"] {
  const whole =
    typeof before?.text === "string" &&
    Array.isArray(before.ids) &&
    before.ids.every((id) => typeof id === "string");
  return whole ? before : undefined;
}

/** A file for each draft, so what one client saves or drops leaves the others' alone. */
export function fileSpaceDrafts(
  dir: string,
  write: (path: string, data: string) => void = (path, data) =>
    NodeFS.writeFileSync(path, data, { mode: 0o600 }),
): SpaceDraftStore {
  const fileOf = (id: string) => NodePath.join(dir, `${id}.json`);
  const load = (id: string): SpaceDraft[] => {
    try {
      const draft = JSON.parse(NodeFS.readFileSync(fileOf(id), "utf8")) as SpaceDraft;
      const whole = [draft.text, draft.machineId, draft.spaceId, draft.pageId].every(
        (part) => typeof part === "string",
      );
      return whole && isSpaceField(draft.field) ? [{ ...draft, id, before: beforeOf(draft) }] : [];
    } catch {
      // Saved or dropped by another client since the folder was read.
      return [];
    }
  };
  return {
    list: () => {
      let names: string[] = [];
      try {
        names = NodeFS.readdirSync(dir);
      } catch {
        // Nothing was ever refused.
      }
      return names
        .filter((name) => name.endsWith(".json"))
        .map((name) => name.slice(0, -".json".length))
        .filter((id) => ID.test(id))
        .toSorted()
        .flatMap(load);
    },
    save: (draft) => {
      if (!ID.test(draft.id)) throw new Error("not a draft's id");
      NodeFS.mkdirSync(dir, { recursive: true, mode: 0o700 });
      // Whole or not at all: a client that stops halfway leaves the draft it had.
      const unfinished = NodePath.join(dir, `.${draft.id}-${process.pid}`);
      try {
        write(unfinished, JSON.stringify(draft));
        NodeFS.renameSync(unfinished, fileOf(draft.id));
      } catch (error) {
        NodeFS.rmSync(unfinished, { force: true });
        throw error;
      }
    },
    remove: (id) => {
      if (ID.test(id)) NodeFS.rmSync(fileOf(id), { force: true });
    },
  };
}
