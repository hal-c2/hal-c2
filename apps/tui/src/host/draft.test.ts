import { describe, expect, it } from "bun:test";

import type {
  AssistantCitation,
  ChatAttachment,
  KnownComposerContextRecord,
  OrchestrationMessageContext,
} from "@hal-c2/contracts";
import { formatComposerContextReference } from "@hal-c2/shared/composerContextReferences";

import type { ComposerImageAttachment } from "../composerAttachments.ts";
import {
  afterEdit,
  attachmentCount,
  contentOf,
  draftOfMessage,
  editChanges,
  giveTo,
  holdsAnything,
  messageOf,
  withoutAttachment,
  withoutSent,
  type Draft,
  type DraftContent,
} from "./draft.ts";

const terminal = (id: string, label = id) =>
  ({
    version: 1,
    contextId: id,
    label,
    kind: "terminal-context",
    terminalId: "term-1",
    terminalLabel: "Terminal 1",
    lineStart: 1,
    lineEnd: 2,
    text: "npm ERR!",
  }) as unknown as KnownComposerContextRecord;

const file = (id: string) =>
  ({
    type: "image",
    id,
    name: `${id}.png`,
    mimeType: "image/png",
    sizeBytes: 3,
  }) as unknown as ChatAttachment;

const image = (name: string) =>
  ({
    relativePath: name,
    upload: { type: "image", name, mimeType: "image/png", sizeBytes: 3, dataUrl: `data:${name}` },
  }) as unknown as ComposerImageAttachment;

const citation = {
  version: 1,
  threadId: "thread-1",
  messageId: "message-1",
  environmentId: "env-1",
  text: "Use a queue",
  start: 0,
  end: 11,
  prefix: "",
  suffix: "",
} as AssistantCitation;

const content: DraftContent = {
  text: "Fix the build",
  images: [],
  stored: [{ attachment: file("shot"), heldBy: "desktop" }],
  contexts: [terminal("ctx-1")],
  citations: [{ id: "quote-1", citation }],
};

const sentAs = (draft: DraftContent) => {
  const message = messageOf(draft);
  return {
    text: message.text,
    attachments: message.attachments as ReadonlyArray<ChatAttachment>,
    context: message.context as OrchestrationMessageContext | undefined,
  };
};

describe("a message as a draft", () => {
  it("comes back with its files, context and quotes, and goes out as it was", () => {
    const loaded = draftOfMessage(sentAs(content), "desktop", () => "quote-2");
    expect(loaded.text).toBe("Fix the build");
    expect(loaded.stored).toEqual([...content.stored!]);
    expect(loaded.contexts?.map((record) => record.contextId as string)).toEqual(["ctx-1"]);
    expect(loaded.citations?.map((entry) => entry.citation.text)).toEqual(["Use a queue"]);
    expect(sentAs(loaded)).toEqual(sentAs(content));
    expect(editChanges(loaded, content)).toEqual({ text: false, parts: false });
  });

  it("keeps a context link inside a sentence where it is, and sends its record", () => {
    const record = terminal("ctx-1");
    const text = `See ${formatComposerContextReference(record)} for the error`;
    const message = { text, context: { version: 1 as const, records: [record] } };
    const loaded = draftOfMessage(message, null, () => "");
    expect(loaded.text).toBe(text);
    expect(loaded.contexts).toEqual([]);
    expect(messageOf(loaded).context?.records).toEqual([record]);
    // Its link deleted, the record has nothing to go with.
    expect(messageOf({ ...loaded, text: "See the error" }).context).toBeUndefined();
  });

  it("names a thread of another machine by its link alone, and one of its own with a record", () => {
    const thread = (environmentId: string) =>
      ({
        version: 1,
        contextId: `ctx-${environmentId}`,
        label: "Cart tax",
        kind: "thread",
        title: "Cart tax",
        environmentId,
        threadId: "thread-7",
      }) as unknown as KnownComposerContextRecord;
    // Two machines can hold the same thread id: only the machine tells them apart.
    const draft = { text: "Go on from", images: [], contexts: [thread("env-1"), thread("env-2")] };
    const message = messageOf(draft, [], "env-1");
    expect(message.text).toContain("hal-c2://thread/env-2/thread-7");
    expect(message.context?.records.map((record) => record.contextId as string)).toEqual([
      "ctx-env-1",
    ]);
  });

  it("is something to send with only a file, and says when a file was taken off", () => {
    const only: DraftContent = { text: "", images: [], stored: content.stored! };
    expect(holdsAnything(only)).toBe(true);
    const without = withoutAttachment(only);
    expect(attachmentCount(without)).toBe(0);
    expect(holdsAnything(without)).toBe(false);
    expect(editChanges(without, only)).toEqual({ text: false, parts: true });
  });
});

describe("a draft with an edit open over it", () => {
  const edit: Draft = {
    ...content,
    editing: {
      runId: "run-1",
      messageId: "message-1",
      stashed: { text: "my own draft", images: [image("mine.png")] },
      original: content,
    },
  };

  it("takes what is given meanwhile once the edit ends, not into the edit", () => {
    const given = giveTo(giveTo(edit, { text: "an answer", images: [image("a.png")] }), {
      text: "another",
      images: [],
    });
    expect(contentOf(given)).toEqual(contentOf(edit));
    const ended = afterEdit(given, edit.editing!.stashed);
    expect(ended.text).toBe("my own draft\n\nan answer\n\nanother");
    expect(ended.images.map((entry) => entry.relativePath)).toEqual(["mine.png", "a.png"]);
    expect(ended.editing).toBeUndefined();
  });

  it("loses only what was sent from the draft under it", () => {
    const left = withoutSent(edit, edit.editing!.stashed);
    expect(contentOf(left)).toEqual(contentOf(edit));
    expect(left.editing!.stashed).toMatchObject({ text: "", images: [] });
  });
});

describe("what is left after a send", () => {
  it("is all that was written or attached while it was sending", () => {
    const sent: DraftContent = { text: "first", images: [image("a.png")] };
    const now: Draft = { text: "first and more", images: [...sent.images, image("b.png")] };
    const left = withoutSent(now, sent);
    expect(left.text).toBe("and more");
    expect(left.images.map((entry) => entry.relativePath)).toEqual(["b.png"]);
  });
});
