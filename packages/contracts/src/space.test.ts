import { describe, expect, it } from "bun:test";
import * as Schema from "effect/Schema";

import {
  SpaceAuthor,
  SpaceBlockInsertInput,
  SpaceBlockMoveInput,
  SpaceComment,
  SpaceCreateInput,
  SpaceDeck,
  SpaceDeckAgent,
  SpaceDeckAgentRef,
  SpaceDeckAskAgentInput,
  SpaceDeckCreateInput,
  SpaceSlideDeleteResult,
  SpaceDeckSite,
  SpaceFileKind,
  SpaceFileOpenResult,
  SpaceFilesListResult,
  SpaceFilesScanResult,
  SpaceImage,
  SpacePageAgentRef,
  SpacePageAskAgentInput,
  SpacePageScheduleSetInput,
  SpacePresenceStreamEvent,
  SpacePresenceUpdateInput,
  SpaceSectionFileKind,
  SpaceSite,
  SpaceSlide,
  SpaceSlideMoveInput,
} from "./space.ts";

const decodeCreate = Schema.decodeSync(SpaceCreateInput);
const decodeMove = Schema.decodeUnknownSync(SpaceBlockMoveInput);
const decodeAuthor = Schema.decodeUnknownSync(SpaceAuthor);
const decodeDeck = Schema.decodeUnknownSync(SpaceDeckCreateInput);
const decodeComment = Schema.decodeUnknownSync(SpaceComment);
const decodeDeckEntity = Schema.decodeUnknownSync(SpaceDeck);
const decodeSlide = Schema.decodeUnknownSync(SpaceSlide);
const decodeDeckAsk = Schema.decodeUnknownSync(SpaceDeckAskAgentInput);
const decodeDeckAgent = Schema.decodeUnknownSync(SpaceDeckAgent);
const decodeSlideMove = Schema.decodeUnknownSync(SpaceSlideMoveInput);
const decodeAsk = Schema.decodeUnknownSync(SpacePageAskAgentInput);
const decodeInsert = Schema.decodeUnknownSync(SpaceBlockInsertInput);
const decodeFiles = Schema.decodeUnknownSync(SpaceFilesListResult);
const decodePresence = Schema.decodeUnknownSync(SpacePresenceStreamEvent);
const decodePlace = Schema.decodeUnknownSync(SpacePresenceUpdateInput);
const decodeScheduleSet = Schema.decodeUnknownSync(SpacePageScheduleSetInput);

describe("Space contracts", () => {
  it("tells of a deck's edit its file won over, and nothing of one that was made", () => {
    const decode = Schema.decodeUnknownSync(SpaceSlideDeleteResult);
    expect(decode({ slideId: "slide-1", fileWon: true })).toEqual({
      slideId: "slide-1",
      fileWon: true,
    } as never);
    expect(decode({ slideId: "slide-1" })).toEqual({ slideId: "slide-1" } as never);
  });

  it("updates a live page on a timed cadence, never on a webhook", () => {
    const page = { spaceId: "s", pageId: "p", instruction: "Refresh the numbers" };
    expect(
      decodeScheduleSet({ ...page, cadence: { type: "interval", everyMs: 60_000 } }).cadence,
    ).toEqual({ type: "interval", everyMs: 60_000 });
    expect(() => decodeScheduleSet({ ...page, cadence: { type: "webhook" } })).toThrow();
  });

  it("refuses a Space with a blank name", () => {
    expect(() => decodeCreate({ name: "  " })).toThrow();
  });

  it("tells moving a block first (null) from moving it last (left out)", () => {
    expect(decodeMove({ spaceId: "s", blockId: "b", afterBlockId: null })).toHaveProperty(
      "afterBlockId",
      null,
    );
    expect(decodeMove({ spaceId: "s", blockId: "b" })).not.toHaveProperty("afterBlockId");
  });

  it("refuses a deck with a blank title", () => {
    expect(() => decodeDeck({ spaceId: "s", title: " " })).toThrow();
  });

  it("tells moving a slide first (null) from moving it last (left out)", () => {
    expect(decodeSlideMove({ spaceId: "s", slideId: "x", afterSlideId: null })).toHaveProperty(
      "afterSlideId",
      null,
    );
    expect(decodeSlideMove({ spaceId: "s", slideId: "x" })).not.toHaveProperty("afterSlideId");
  });

  it("takes a footnote's label and an image's address only as Markdown writes them", () => {
    const at = { spaceId: "s", pageId: "p" };
    expect(decodeInsert({ ...at, kind: "footnote", label: "note-1" })).toHaveProperty(
      "label",
      "note-1",
    );
    expect(() => decodeInsert({ ...at, kind: "footnote", label: "two words" })).toThrow();
    expect(() => decodeInsert({ ...at, kind: "footnote", label: "[1]" })).toThrow();
    expect(decodeInsert({ ...at, kind: "image", url: "https://x.test/a.png" })).toHaveProperty(
      "url",
      "https://x.test/a.png",
    );
    expect(() => decodeInsert({ ...at, kind: "image", url: "a (b).png" })).toThrow();
    expect(() => decodeInsert({ ...at, kind: "image", url: "space-image:abc" })).toThrow();
  });

  it("reads comments, decks and slides from an MC that names no thread or author", () => {
    const at = { createdAt: "2026-12-28T00:00:00.000Z", updatedAt: "2026-12-28T00:00:00.000Z" };
    const author = { type: "user" };
    const comment = { ...at, id: "c", pageId: "p", blockId: null, body: "Why?", author };
    const first = decodeComment({ ...comment, resolvedAt: null });
    expect(first).not.toHaveProperty("replyTo");
    expect(decodeComment({ ...comment, resolvedAt: null, replyTo: "c0" })).toHaveProperty(
      "replyTo",
      "c0",
    );
    const deck = { ...at, id: "d", spaceId: "s", title: "Pitch", trashedAt: null };
    expect(decodeDeckEntity(deck)).not.toHaveProperty("updatedBy");
    const slide = { ...at, id: "x", deckId: "d", title: "One", body: "", order: "i" };
    expect(decodeSlide(slide)).not.toHaveProperty("updatedBy");
    const by = { type: "agent", threadId: "t1" };
    expect(decodeSlide({ ...slide, createdBy: author, updatedBy: by }).updatedBy).toEqual(
      by as never,
    );
  });

  it("reads a site with pictures, and one from an MC that keeps none", () => {
    const at = "2026-12-28T00:00:00.000Z";
    const site = {
      id: "t",
      spaceId: "s",
      url: "http://mc.test/sites/s/t",
      localOnly: false,
      publishedAt: at,
      behind: false,
    };
    const block = { kind: "image", text: "The plan" };
    const page = { ...site, pageId: "p", snapshot: { title: "Roadmap", blocks: [block] } };
    expect(Schema.decodeUnknownSync(SpaceSite)(page)).not.toHaveProperty("pictures");

    const picture = { id: "x", imageId: "i", mimeType: "image/png", width: 2, height: 2 };
    const slide = { title: "One", body: "", imageId: "i" };
    const deck = {
      ...site,
      deckId: "d",
      snapshot: { title: "Pitch", slides: [slide] },
      pictures: [picture],
    };
    expect(Schema.decodeUnknownSync(SpaceDeckSite)(deck)).toEqual(deck as never);
  });

  it("asks an agent on a deck as on a page, and names the deck in what it says", () => {
    const ask = { spaceId: "s", deckId: "d", request: "tighten these" };
    expect(decodeDeckAsk(ask)).toEqual(ask as never);
    expect(() => decodeDeckAsk({ ...ask, request: undefined })).toThrow();
    const agent = {
      id: "d",
      deckId: "d",
      threadId: "t1",
      request: "tighten these",
      status: "running",
      edited: false,
      error: null,
      startedAt: "2026-12-28T00:00:00.000Z",
      endedAt: null,
    };
    expect(decodeDeckAgent(agent).deckId as string).toBe("d");
    expect(() => decodeDeckAgent({ ...agent, deckId: undefined })).toThrow();
  });

  it("names the thread of an agent author", () => {
    expect(decodeAuthor({ type: "agent", threadId: "t1" })).toEqual({
      type: "agent",
      threadId: "t1",
    });
    expect(() => decodeAuthor({ type: "agent" })).toThrow();
  });

  it("takes an older client's ask, and one that chose what a turn may", () => {
    const ask = { spaceId: "s", pageId: "p", request: "tidy this" };
    expect(decodeAsk(ask)).toEqual(ask);

    const chosen = decodeAsk({
      ...ask,
      projectId: "docs",
      modelSelection: { instanceId: "codex", model: "gpt-5.5" },
      runtimeMode: "approval-required",
      interactionMode: "plan",
      attachments: [
        {
          type: "image",
          name: "sketch.png",
          mimeType: "image/png",
          sizeBytes: 68,
          dataUrl: "data:image/png;base64,AAAA",
        },
      ],
      context: { version: 1, records: [{ contextId: "c", kind: "skill", name: "review" }] },
    });
    expect(chosen.interactionMode).toBe("plan");
    expect(chosen.attachments).toHaveLength(1);
    expect(() => decodeAsk({ ...ask, interactionMode: "steer" })).toThrow();
  });

  it("reads who is on a page with and without where they are", () => {
    const older = { viewers: [{ type: "user", devices: ["Phone"] }] };
    expect(decodePresence(older)).toEqual(older);
    const placed = {
      viewers: [
        {
          type: "user",
          devices: ["Laptop", "Phone"],
          places: [
            { device: "Laptop", blockId: "b1" },
            { device: "Phone", blockId: "b2", typing: true },
          ],
        },
      ],
    };
    expect(decodePresence(placed)).toEqual(placed);
  });

  it("tells being at no block (null) from not saying which", () => {
    const at = { spaceId: "s", pageId: "p", blockId: null };
    expect(decodePlace(at)).toEqual(at);
    expect(() => decodePlace({ spaceId: "s", pageId: "p" })).toThrow();
  });

  it("keeps the files that are gone apart from those to open, and does without them", () => {
    const open = { relativePath: "a.md", kind: "page", page: null };
    const older = { config: "default", files: [open], spaceId: "s" };
    expect(decodeFiles(older).missing).toBeUndefined();

    const page = { spaceId: "s", pageId: "p", title: "Guide" };
    const gone = { relativePath: "b.md", kind: "page", page };
    const list = decodeFiles({ ...older, missing: [gone] });
    expect(list.files.map((file) => file.relativePath)).toEqual(["a.md"]);
    expect(list.missing?.map((file) => file.page.title)).toEqual(["Guide"]);
    expect(() => decodeFiles({ ...older, missing: [{ ...gone, page: null }] })).toThrow();
  });

  it("names the ask a stop or a dismissal means, or none", () => {
    const page = Schema.decodeUnknownSync(SpacePageAgentRef);
    const deck = Schema.decodeUnknownSync(SpaceDeckAgentRef);
    expect(page({ spaceId: "s", pageId: "p" })).not.toHaveProperty("threadId");
    expect(page({ spaceId: "s", pageId: "p", threadId: "t1" }).threadId as string).toBe("t1");
    expect(deck({ spaceId: "s", deckId: "d" })).not.toHaveProperty("threadId");
    expect(deck({ spaceId: "s", deckId: "d", threadId: "t1" }).threadId as string).toBe("t1");
  });

  it("lists decks and images apart from the pages, and does without them", () => {
    const older = { config: "project", files: [], spaceId: null };
    expect(decodeFiles(older)).not.toHaveProperty("decks");
    expect(decodeFiles(older)).not.toHaveProperty("images");

    const lists = {
      decks: [{ relativePath: "talk.md", missing: false, deck: null }],
      images: [
        {
          relativePath: "logo.png",
          missing: true,
          image: { spaceId: "s", imageId: "i", name: "logo.png" },
        },
      ],
    };
    expect(decodeFiles({ ...older, ...lists })).toEqual({ ...older, ...lists } as never);
  });

  it("knows only pages where an older client reads a file's kind", () => {
    const old = Schema.decodeUnknownSync(SpaceFileKind);
    expect(old("page")).toBe("page");
    expect(() => old("deck")).toThrow();
    const section = Schema.decodeUnknownSync(SpaceSectionFileKind);
    expect(["page", "deck", "image"].map((kind) => section(kind))).toEqual([
      "page",
      "deck",
      "image",
    ]);
    expect(() => section("sheet")).toThrow();

    // The scan names the others beside its pages, whatever their kind.
    const scan = Schema.decodeUnknownSync(SpaceFilesScanResult);
    const entries = [{ path: "docs/**/*.md", kind: "page" }];
    expect(scan({ status: "current", entries })).not.toHaveProperty("others");
    const others = [{ path: "talk.md", kind: "sheet" }];
    expect(scan({ status: "current", entries, others }).others).toEqual(others);
  });

  it("opens a file as a deck or an image that names it, or as a kind yet to come", () => {
    const at = "2026-12-29T00:00:00.000Z";
    const file = { projectId: "p", path: "talk.md", hash: "ab", size: 12, missing: false };
    const text = { ...file, conflictAt: null };
    const opened = Schema.decodeUnknownSync(SpaceFileOpenResult);
    const base = { spaceId: "s", created: true };
    const deck = {
      id: "d",
      spaceId: "s",
      title: "Talk",
      trashedAt: null,
      file: { ...text, head: "---\ntheme: x\n---\n" },
      createdAt: at,
      updatedAt: at,
    };
    expect(opened({ ...base, kind: "deck", deck }).deck).toEqual(deck as never);

    const image = {
      id: "i",
      spaceId: "s",
      name: "logo.png",
      mimeType: "image/png",
      width: 3,
      height: 2,
      sizeBytes: 12,
      prompt: null,
      generatedBy: null,
      trashedAt: null,
      createdBy: { type: "user" },
      createdAt: at,
      updatedAt: at,
    };
    expect(Schema.decodeUnknownSync(SpaceImage)(image)).not.toHaveProperty("file");
    const followed = { ...image, file: { ...file, path: "logo.png" } };
    expect(opened({ ...base, kind: "image", image: followed }).image?.file?.path).toBe("logo.png");
    expect(opened({ ...base, kind: "sheet" }).kind).toBe("sheet");
  });
});
