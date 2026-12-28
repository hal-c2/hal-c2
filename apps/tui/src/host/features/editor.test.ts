import { describe, expect, it } from "bun:test";
import * as NodeFSP from "node:fs/promises";

import type { TuiFileText } from "../../connection.ts";
import { LINKED_READ_ONLY } from "../openedFile.ts";
import { createEditorFeature } from "./editor.ts";
import type { FeatureKit } from "./kit.ts";

const text = (contents: string): TuiFileText => ({ contents, truncated: false });

/** Follows a citation of `plan.md`, found in the checkouts the agent entered if not in `/repo`. */
async function follow(
  readFile: (path: string) => TuiFileText | null,
  onEdit: (file: string) => Promise<void> = async () => {},
  path = "plan.md",
  found: ReadonlyArray<string> = [],
) {
  const asked: string[] = [];
  const statuses: string[] = [];
  const menus: string[] = [];
  const opened: string[] = [];
  const pending: Array<Promise<unknown>> = [];
  const kit = {
    client: {
      readFile: async (_cwd: string, path: string) => {
        asked.push(path);
        return readFile(path);
      },
      searchFiles: async () => ({ paths: found, truncated: false }),
    },
    workspace: () => ({ projectId: "p1", cwd: "/repo" }),
    status: (message: string) => statuses.push(message),
    menu: ({ title }: { title: string }) => menus.push(title),
    track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
  } as unknown as FeatureKit;
  createEditorFeature(kit, {
    env: { EDITOR: "vim" },
    runEditor: async (_command, file) => {
      opened.push(await NodeFSP.readFile(file, "utf8"));
      await onEdit(file);
    },
  }).dispatch("file.edit", { path, line: null, checkouts: ["/one", "/two"] });
  await Promise.all(pending);
  return { asked, last: statuses.at(-1), menus, opened };
}

describe("opening a cited file", () => {
  it("takes one the workspace does not have from the first checkout that does", async () => {
    const { asked, opened } = await follow((path) =>
      path === "/two/plan.md" ? text("two") : null,
    );
    expect(asked).toEqual(["plan.md", "/one/plan.md", "/two/plan.md"]);
    expect(opened).toEqual(["two"]);
  });

  it("opens the one file whose path ends in what no checkout has", async () => {
    const read = (path: string) => (path === "docs/plan.md" ? text("the plan") : null);
    const { opened } = await follow(read, undefined, "plan.md", ["docs/plan.md"]);
    expect(opened).toEqual(["the plan"]);
    const several = await follow(read, undefined, "plan.md", ["docs/plan.md", "old/plan.md"]);
    expect(several.opened).toEqual([]);
    expect(several.last).toBe("Could not read plan.md.");
  });

  it("takes one named in full from where it is, for writing only in the project", async () => {
    for (const [path, read, writable] of [
      ["/repo/docs/plan.md", "docs/plan.md", true],
      ["/two/docs/plan.md", "/two/docs/plan.md", true],
      ["../notes/plan.md", "/notes/plan.md", false],
      ["/two/../notes/plan.md", "/notes/plan.md", false],
    ] as const) {
      const { asked, last, opened } = await follow(() => text("plan"), undefined, path);
      expect([...new Set(asked)]).toEqual([read]);
      expect(opened).toEqual(writable ? ["plan"] : []);
      if (!writable) expect(last).toBe(LINKED_READ_ONLY);
    }
  });

  it("shows why one that is there cannot be read, and opens no other", async () => {
    const { asked, last, opened } = await follow((path) => {
      if (path === "plan.md") throw new Error("Could not read '/repo/plan.md': eacces");
      return text("another file");
    });
    expect(asked).toEqual(["plan.md"]);
    expect(last).toBe("Could not edit plan.md: Could not read '/repo/plan.md': eacces");
    expect(opened).toEqual([]);
  });

  it("stops at a checkout whose copy cannot be read", async () => {
    const { asked, last } = await follow((path) => {
      if (path === "/one/plan.md") throw new Error("'/one/plan.md' is not a text file.");
      return path === "/two/plan.md" ? text("two") : null;
    });
    expect(asked).toEqual(["plan.md", "/one/plan.md"]);
    expect(last).toBe("Could not edit plan.md: '/one/plan.md' is not a text file.");
  });

  it("keeps an edit whose file cannot be read again", async () => {
    let edited = false;
    const { menus } = await follow(
      () => {
        if (edited) throw new Error("MC unavailable: noconnection");
        return text("before");
      },
      async (file) => {
        edited = true;
        await NodeFSP.writeFile(file, "after");
      },
    );
    expect(menus).toEqual(["conflict · plan.md"]);
  });
});
