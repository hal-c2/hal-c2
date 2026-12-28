// Several windows of one device share the stash. Whatever order they save, restore and delete
// in, and wherever a save fails, every prompt that was kept is there whole.
import { afterEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import type { ImageDecoder } from "../composerAttachments.ts";
import { type Draft, EMPTY_DRAFT } from "./draft.ts";
import {
  createPromptStash,
  filePromptStash,
  MAX_STASHED,
  stashedLabel,
  type PromptStashStore,
  type StashedPrompt,
} from "./promptStash.ts";

const folders: string[] = [];
const folder = () => {
  const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-stash-"));
  folders.push(dir);
  return NodePath.join(dir, "stash");
};

afterEach(() => {
  for (const dir of folders.splice(0)) NodeFS.rmSync(dir, { recursive: true, force: true });
});

/** mulberry32: the same orders on every run. */
const random = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

const prompt = (text: string, stashedAt: number, images = 0): Omit<StashedPrompt, "id"> => ({
  stashedAt,
  environmentId: null,
  content: { text },
  images: Array.from({ length: images }, (_, at) => ({
    name: `${at}.png`,
    mimeType: "image/png",
  })),
});

const bytesOf = (text: string, at: number) => new TextEncoder().encode(`${text}/${at}`);

describe("filePromptStash", () => {
  it("lists nothing before the first prompt, and the newest first after", () => {
    const store = filePromptStash(folder());
    expect(store.list()).toEqual([]);
    for (const [text, at] of [
      ["second", 20],
      ["first", 10],
      ["third", 30],
      ["third again", 30],
    ] as const)
      store.add(prompt(text, at), []);
    expect(store.list().map(({ content }) => content.text)).toEqual([
      "third again",
      "third",
      "second",
      "first",
    ]);
  });

  it("skips what it cannot read, and removes nothing but a prompt of its own", () => {
    const dir = folder();
    const store = filePromptStash(dir);
    store.add(prompt("kept", 1), []);
    const broken = "000000000000002-000001-00000000";
    NodeFS.mkdirSync(NodePath.join(dir, broken));
    NodeFS.writeFileSync(NodePath.join(dir, broken, "prompt.json"), "{");
    NodeFS.mkdirSync(NodePath.join(dir, "notes"));
    for (const id of ["notes", "..", "", ".", "000000000000003-000001-00000000"]) store.remove(id);
    expect(NodeFS.existsSync(NodePath.join(dir, "notes"))).toBe(true);
    expect(store.list().map(({ content }) => content.text)).toEqual(["kept"]);
  });

  it("is the user's alone to read", () => {
    const dir = folder();
    const store = filePromptStash(dir);
    store.add(prompt("private", 1, 1), [bytesOf("private", 0)]);
    const [entry] = store.list();
    const mode = (...path: string[]) =>
      NodeFS.statSync(NodePath.join(dir, entry!.id, ...path)).mode & 0o777;
    expect([mode(), mode("prompt.json"), mode("image-0")]).toEqual([0o700, 0o600, 0o600]);
  });

  it("keeps every prompt whole through three windows' changes in generated orders", () => {
    let failed = 0;
    let during = 0;
    for (let seed = 1; seed <= 60; seed += 1) {
      const next = random(seed);
      const upTo = (count: number) => Math.floor(next() * count);
      const dir = folder();
      /** What the stash must hold: each prompt's words, and how many images it has. */
      const kept = new Map<string, number>();
      let made = 0;

      const check = () => {
        const reader = filePromptStash(dir);
        const listed = reader.list();
        expect(listed.map(({ content }) => content.text).toSorted(), `seed ${seed}`).toEqual(
          [...kept.keys()].toSorted(),
        );
        for (const { id, content, images } of listed) {
          expect(images).toHaveLength(kept.get(content.text)!);
          images.forEach((_, at) =>
            expect(Uint8Array.from(reader.image(id, at))).toEqual(bytesOf(content.text, at)),
          );
        }
      };

      /** One window's change; other windows make theirs while it writes. */
      const change = (depth: number) => {
        const failsAt = next() < 0.25 ? upTo(4) : -1;
        let writes = 0;
        const store = filePromptStash(dir, (path, data) => {
          if (depth < 2 && next() < 0.4) {
            during += 1;
            change(depth + 1);
          }
          if (writes++ === failsAt) {
            NodeFS.writeFileSync(path, data.slice(0, 1));
            throw new Error("disk full");
          }
          NodeFS.writeFileSync(path, data);
          check();
        });
        const listed = store.list();
        if (listed.length > 0 && next() < 0.35) {
          const { id, content } = listed[upTo(listed.length)]!;
          store.remove(id);
          kept.delete(content.text);
          // A window that listed it earlier may ask again.
          if (next() < 0.5) store.remove(id);
        } else {
          const text = `prompt ${++made}`;
          const images = upTo(3);
          try {
            store.add(
              prompt(text, upTo(5), images),
              Array.from({ length: images }, (_, at) => bytesOf(text, at)),
            );
            kept.set(text, images);
          } catch (error) {
            expect((error as Error).message).toBe("disk full");
            failed += 1;
          }
        }
        check();
      };

      for (let step = 0; step < 12; step += 1) change(0);
      // Nothing half-saved or half-removed is left on the disk either.
      expect(NodeFS.readdirSync(dir).filter((name) => name.startsWith("."))).toEqual([]);
    }
    // The orders did reach what they are for.
    expect(failed).toBeGreaterThan(50);
    expect(during).toBeGreaterThan(100);
  });
});

describe("createPromptStash", () => {
  const decode: ImageDecoder = async () => ({
    source: new Uint8Array(4),
    imageWidth: 1,
    imageHeight: 1,
  });

  /** A composer over `store`: its draft, what it said last, and a choice from the stash's list. */
  const composer = (store: PromptStashStore) => {
    const work: Array<Promise<void>> = [];
    const at = { draft: EMPTY_DRAFT, said: "" };
    const prompt = {
      draft: () => at.draft,
      set: (update: (draft: Draft) => Draft) => void (at.draft = update(at.draft)),
      hold: () => () => {},
      page: false,
    };
    const stash = createPromptStash({
      store,
      status: (text) => void (at.said = text ?? ""),
      pick: ({ options, onChoose }) => onChoose(options[0]!.value),
      nowMs: () => 100,
      environmentId: () => null,
      decode,
      key: () => "Ctrl+S",
    });
    return Object.assign(at, {
      stash: () => stash.stash(prompt),
      restore: async () => {
        stash.open(prompt, true, (restoring) => void work.push(restoring));
        await Promise.all(work.splice(0));
      },
    });
  };

  it("restores a prompt once when one of its images cannot be read", async () => {
    const dir = folder();
    const store = filePromptStash(dir);
    store.add(prompt("look at this", 1, 2), [bytesOf("a", 0), bytesOf("a", 1)]);
    NodeFS.rmSync(NodePath.join(dir, store.list()[0]!.id, "image-0"));
    const user = composer(store);
    await user.restore();
    expect(user.said).toBe("Restored the stashed prompt, but could not read 0.png.");
    await user.restore();
    expect(user.said).toStartWith("Nothing stashed yet.");
    expect(user.draft.text).toBe("look at this");
    expect(user.draft.images.map(({ upload }) => upload.name)).toEqual(["1.png"]);
  });

  it("stashes a prompt though the oldest one cannot be discarded", () => {
    const files = filePromptStash(folder());
    for (let at = 0; at < MAX_STASHED; at += 1) files.add(prompt(`prompt ${at}`, at), []);
    const user = composer({
      ...files,
      remove: () => {
        throw new Error("permission denied");
      },
    });
    user.draft = { ...EMPTY_DRAFT, text: "one more" };
    user.stash();
    expect(user.said).toBe(
      "Stashed the prompt, but could not discard the oldest one: permission denied",
    );
    expect(user.draft.text).toBe("");
    expect(files.list()[0]!.content.text).toBe("one more");
  });
});

describe("stashedLabel", () => {
  const label = (content: Partial<StashedPrompt["content"]>, images = 0) =>
    stashedLabel({ ...prompt("", 1, images), id: "x", content: { text: "", ...content } });
  const file = { id: "f", name: "a.pdf", mimeType: "application/pdf", path: "/a.pdf" };

  it("is the prompt on one line, cut between characters", () => {
    expect(label({ text: " Fix\n\n  the   bug " })).toBe("Fix the bug");
    expect(label({ text: "👍".repeat(91) })).toBe(`${"👍".repeat(90)}…`);
  });

  it("names what a prompt with no words holds", () => {
    expect(label({}, 1)).toBe("(1 image)");
    expect(label({}, 2)).toBe("(2 images)");
    expect(label({ files: [file] })).toBe("(1 file)");
    expect(label({ files: [file] }, 1)).toBe("(2 attachments)");
    expect(label({})).toBe("(quotes and context)");
  });
});
