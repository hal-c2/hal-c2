import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import type { SentAttachment } from "../sentAttachments.ts";
import { createAttachmentsFeature } from "./attachments.ts";
import type { FeatureKit } from "./kit.ts";

let downloadsDir = "";
beforeEach(() => {
  downloadsDir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-attachments-"));
});
afterEach(() => NodeFS.rmSync(downloadsDir, { recursive: true }));

/** What the viewer has to say itself as it is handed a file: that it holds an edit. */
const VIEWER = "Close src/app.ts first";

/** The feature on a thread that holds `files`, each served from `holds` by its id. */
function featureOf(files: ReadonlyArray<Partial<SentAttachment>>, holds: Record<string, string>) {
  const said: string[] = [];
  const shown: unknown[] = [];
  const running: Promise<unknown>[] = [];
  /** Hold an answer back by its id until it is let go. */
  const held = new Map<string, Promise<void>>();
  const state = {
    detail: {
      id: "t1",
      messages: [{ attachments: files.map((file) => ({ type: "file", sizeBytes: 1, ...file })) }],
    },
  };
  const feature = createAttachmentsFeature(
    {
      store: { getState: () => state },
      client: {
        getAttachmentUrl: async (id: string) => {
          await held.get(id);
          return id in holds
            ? `data:;base64,${Buffer.from(holds[id]!, "latin1").toString("base64")}`
            : null;
        },
      },
      status: (text: string) => said.push(text),
      dispatch: (action: string, payload: object) => {
        shown.push({ action, ...payload });
        said.push(VIEWER);
      },
      track: (promise: Promise<unknown>) => {
        running.push(promise);
        return promise;
      },
    } as unknown as FeatureKit,
    { downloadsDir },
  );
  return {
    said,
    shown,
    held,
    state,
    start: (action: string, id: string) => void feature.dispatch(action, { id }),
    settled: () => Promise.all(running),
  };
}

const ESC = "\u001b";

describe("a file sent in the thread", () => {
  it("brings no control characters to the screen, in its name or its text", async () => {
    const { said, shown, start, settled } = featureOf([{ id: "a", name: `no${ESC}[2Jtes.md` }], {
      a: `one${ESC}]52;c;AAAA\u0007\ntwo\tthree`,
    });
    start("attachment.open", "a");
    await settled();
    const [document] = shown as Array<{ name: string; text: string }>;
    expect(document!.text.split("\n")).toHaveLength(2);
    // eslint-disable-next-line no-control-regex
    expect([...said, document!.name, document!.text].join(" ")).not.toMatch(/[\u0007\u001b]/);
  });

  it("shows the start of one too long for the viewer, whole characters only", async () => {
    // The limit falls inside the last character.
    const text = `${"x".repeat(1024 * 1024 - 1)}é`;
    const { said, shown, start, settled } = featureOf([{ id: "a", name: "big.log" }], {
      a: Buffer.from(text).toString("latin1"),
    });
    start("attachment.open", "a");
    await settled();
    expect(shown).toEqual([
      {
        action: "files.document",
        name: "big.log",
        text: "x".repeat(1024 * 1024 - 1),
        truncated: true,
      },
    ]);
    expect(said.at(-2)).toContain("Only the first 1 MB");
  });

  it("opens only the last one asked for, and none once another thread is open", async () => {
    const files = ["a", "b"].map((id) => ({ id, name: `${id}.txt` }));
    const { held, said, shown, start, state, settled } = featureOf(files, { a: "A", b: "B" });
    let letGo = () => {};
    held.set("a", new Promise((resolve) => (letGo = resolve)));
    start("attachment.open", "a");
    start("attachment.open", "b");
    letGo();
    await settled();
    expect(shown).toMatchObject([{ name: "b.txt" }]);
    expect(said.at(-1)).toBe(VIEWER);
    held.set("a", new Promise((resolve) => (letGo = resolve)));
    start("attachment.open", "a");
    state.detail = { ...state.detail, id: "t2" };
    letGo();
    await settled();
    expect(shown).toHaveLength(1);
  });

  it("is saved in the downloads folder whatever its name, and over nothing there", async () => {
    const names = [
      "../../up.txt",
      "C:\\Users\\up.txt",
      "/etc/up.txt",
      ".profile",
      "..",
      `a${ESC}[2J.txt`,
    ];
    const files = names.map((name, at) => ({ id: `f${at}`, name }));
    const { said, start, settled } = featureOf(
      files,
      Object.fromEntries(files.map(({ id }) => [id, id])),
    );
    for (const { id } of files) {
      start("attachment.download", id);
      await settled();
    }
    const saved = NodeFS.readdirSync(downloadsDir).toSorted();
    expect(saved).toHaveLength(names.length);
    expect(saved).toEqual(expect.arrayContaining(["attachment", "profile", "up (2).txt"]));
    expect(NodeFS.readFileSync(NodePath.join(downloadsDir, "up.txt"), "utf8")).toBe("f0");
    // eslint-disable-next-line no-control-regex
    expect([...saved, ...said].join(" ")).not.toMatch(/\u001b/);
  });

  it("says so when its machine does not have it", async () => {
    const { said, shown, start, settled } = featureOf([{ id: "a", name: "gone.txt" }], {});
    start("attachment.open", "a");
    start("attachment.download", "a");
    await settled();
    expect(shown).toEqual([]);
    expect(NodeFS.readdirSync(downloadsDir)).toEqual([]);
    expect(said.filter((text) => text.startsWith("Could not"))).toHaveLength(2);
  });
});
