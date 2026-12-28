import { describe, expect, it } from "bun:test";

import type { TuiFileText } from "../connection.ts";
import {
  createFilesController,
  TRUNCATED_READ_ONLY,
  type FilesControllerOptions,
  type TuiFilesState,
} from "./filesState.ts";
import { plainText } from "./styledText.ts";
import { setTerminalReorders } from "./textDirection.ts";

const START = "line\n".repeat(4);

/** The browser on `/w`, reading every file as `file` (or with it) and recording the status row and clipboard. */
function viewerOf(file: TuiFileText | ((path: string) => TuiFileText | null)) {
  const said: Array<{ text: string; kind: string | undefined }> = [];
  const copied: string[] = [];
  const written: string[] = [];
  const listed: string[] = [];
  let state: TuiFilesState | null = null;
  const options: FilesControllerOptions = {
    client: {
      listEntries: async (cwd) => {
        listed.push(cwd);
        return [{ path: "a.ts", kind: "file" }] as never;
      },
      readFile: async (_cwd, path) => (typeof file === "function" ? file(path) : file),
      writeFile: async (_cwd, path) => {
        written.push(path);
      },
    },
    cwd: () => "/w",
    height: () => 20,
    width: () => 80,
    setOpen: () => {},
    publish: (next) => {
      state = next;
    },
    status: (text, kind) => said.push({ text, kind }),
    copy: (text) => {
      copied.push(text);
      return true;
    },
  };
  const files = createFilesController(options);
  return { files, said, copied, written, listed, state: () => state };
}

describe("a file opened alone", () => {
  const alone = { path: "src/app.ts", alone: true };

  it("does not list the workspace, which it never shows", async () => {
    const { files, listed, state } = viewerOf({ contents: START, truncated: false });
    files.dispatch("files.view", alone);
    await files.settled();
    expect(state()?.viewer?.path).toBe("src/app.ts");
    files.dispatch("files.back", undefined);
    expect(state()?.open).toBe(false);
    expect(listed).toEqual([]);
  });

  it("lists it once the browser is asked for, so closing that file finds the tree", async () => {
    const { files, listed, state } = viewerOf({ contents: START, truncated: false });
    files.dispatch("files.view", alone);
    files.dispatch("files.view", { path: "a.ts" });
    await files.settled();
    files.dispatch("files.back", undefined);
    expect(state()).toMatchObject({ open: true, viewer: null, status: "ready" });
    expect(listed).toEqual(["/w"]);
  });
});

describe("copying the open file", () => {
  it("says only the first 1 MB was copied when the MC read only that much", async () => {
    const { files, said, copied } = viewerOf({ contents: START, truncated: true });
    files.dispatch("files.view", { path: "logs/big.log" });
    await files.settled();
    files.dispatch("files.viewer.copy", undefined);
    expect(copied).toEqual([START]);
    expect(said.at(-1)).toEqual({
      text: "File contents copied: only the first 1 MB of logs/big.log.",
      kind: "warning",
    });
  });

  it("says the file was copied when it was read whole", async () => {
    const { files, said, copied } = viewerOf({ contents: START, truncated: false });
    files.dispatch("files.view", { path: "src/app.ts" });
    await files.settled();
    files.dispatch("files.viewer.copy", undefined);
    expect(copied).toEqual([START]);
    expect(said.at(-1)).toEqual({ text: "File contents copied.", kind: "success" });
  });
});

describe("a rendered Markdown file", () => {
  it("wraps its paragraphs, a right-to-left one from the right", async () => {
    const contents = `${"word ".repeat(30)}\n\n${"שלום ".repeat(3)}\n`;
    const { files, state } = viewerOf({ contents, truncated: false });
    files.dispatch("files.view", { path: "notes.md" });
    await files.settled();
    const rows = state()!.viewer!.rendered!.map(plainText);
    expect(rows.join(" ").match(/word/g)).toHaveLength(30);
    expect(rows.every((row) => row.length <= 76)).toBe(true);
    expect(rows.at(-1)).toBe("םולש םולש םולש".padStart(76));
  });

  it("wraps a long quote", async () => {
    const { files, state } = viewerOf({ contents: `> ${"word ".repeat(30)}`, truncated: false });
    files.dispatch("files.view", { path: "notes.md" });
    await files.settled();
    const rows = state()!.viewer!.rendered!.map(plainText);
    expect(rows.join(" ").match(/word/g)).toHaveLength(30);
    expect(rows.every((row) => row.length <= 76)).toBe(true);
  });

  it("leaves a table's right-to-left cells to a terminal that turns them itself", async () => {
    const contents = "| a | b |\n|---|---|\n| שלום עולם | say שלום |\n";
    const cells = async () => {
      const { files, state } = viewerOf({ contents, truncated: false });
      files.dispatch("files.view", { path: "notes.md" });
      await files.settled();
      return state()!
        .viewer!.rendered!.map(plainText)
        .find((row) => /[א-ת]/.test(row))!
        .split("│")
        .map((cell) => cell.trim());
    };
    expect(await cells()).toEqual(["", "םלוע םולש", "say םולש", ""]);
    setTerminalReorders(true);
    try {
      expect(await cells()).toEqual(["", "שלום עולם", "say שלום", ""]);
    } finally {
      setTerminalReorders(false);
    }
  });
});

describe("opening a file an agent names", () => {
  it.each([
    // In the workspace: the project's own file, however it is written.
    ["src/app.ts", "src/app.ts"],
    ["/w/src/app.ts", "src/app.ts"],
    ["src/../lib/a.ts", "lib/a.ts"],
    ["../w/src/app.ts", "src/app.ts"],
    // Beside it: read where it is.
    ["../other/a.ts", "/other/a.ts"],
    ["/web/a.ts", "/web/a.ts"],
    // The MC knows its home.
    ["~/a.ts", "/home/me/a.ts"],
    ["C:\\work\\a.ts", "C:\\work\\a.ts"],
  ])("%s", async (named, shown) => {
    const asked: string[] = [];
    const { files, state } = viewerOf((path) => {
      asked.push(path);
      return {
        contents: "a\nb\nc",
        truncated: false,
        path: path.replace(/^~/, "/home/me"),
      };
    });
    files.dispatch("files.view", { path: named, line: 2 });
    await files.settled();
    expect(asked).toEqual([named.startsWith("~/") ? named : shown]);
    expect(state()!.viewer).toMatchObject({ path: shown, status: "ready", top: 1 });
  });

  it("says why it cannot be read", async () => {
    const { files, state } = viewerOf((path) => {
      if (path === "gone.ts") return null;
      throw path === "locked.ts"
        ? Object.assign(new Error("eacces"), { failure: "operation_failed" })
        : Object.assign(new Error("'src/v1.2' is not a file."), { failure: "path_not_file" });
    });
    const said = async (path: string) => {
      files.dispatch("files.view", { path });
      await files.settled();
      return state()!.viewer!.message;
    };
    expect(await said("gone.ts")).toBe(
      "failed to read file: there is no /w/gone.ts here (looked up in /w).",
    );
    expect(await said("src/v1.2")).toBe("failed to read file: 'src/v1.2' is not a file.");
    // What the MC's platform said is no help.
    expect(await said("locked.ts")).toBe("failed to read file: locked.ts (looked up in /w).");
  });
});

describe("editing the open file", () => {
  it.each([
    ["/tmp/report/menu.csv", "/tmp/report/menu.csv"],
    ["../notes/plan.md", "/notes/plan.md"],
    ["~/todo.txt", "/home/me/todo.txt"],
  ])("saves one a link led to outside the project, %s, by its full path", async (link, whole) => {
    const { files, said, written, state } = viewerOf((path) => ({
      contents: "soup",
      truncated: false,
      path: path.replace(/^~/, "/home/me"),
    }));
    files.dispatch("files.view", { path: link, linked: true });
    await files.settled();
    expect(state()!.viewer).toMatchObject({ path: whole, readOnly: null });
    files.dispatch("files.editor.open", undefined);
    files.dispatch("files.editor.set", { text: "bread" });
    files.dispatch("files.editor.done", undefined);
    await files.settled();
    expect(written).toEqual([whole]);
    expect(said.at(-1)).toEqual({ text: `Saved ${whole}.`, kind: "success" });
  });

  it("is refused when only its start was read, so a save cannot cut it short", async () => {
    const { files, said, written, state } = viewerOf({ contents: START, truncated: true });
    files.dispatch("files.view", { path: "logs/big.log" });
    await files.settled();
    expect(files.commands().map((command) => command.title)).not.toContain("Edit file here");
    files.dispatch("files.editor.open", undefined);
    files.dispatch("files.editor.set", { text: "cut" });
    files.dispatch("files.editor.done", undefined);
    await files.settled();
    expect(files.mode()).toBe("files");
    expect(state()?.viewer?.editing).toBe(false);
    expect(said.at(-1)).toEqual({ text: TRUNCATED_READ_ONLY, kind: "warning" });
    expect(written).toEqual([]);
  });
});
