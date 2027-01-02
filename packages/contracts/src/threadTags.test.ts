import * as DateTime from "effect/DateTime";
import * as Schema from "effect/Schema";

import { expect, it } from "../../shared/src/testing/effect.ts";
import { OrchestrationV2Command, OrchestrationV2SideChatSummary } from "./orchestrationV2.ts";
import { MAX_THREAD_TAG_LENGTH, ThreadTag } from "./threadTags.ts";

const decodeCommand = Schema.decodeUnknownSync(OrchestrationV2Command);
const encodeCommand = Schema.encodeSync(OrchestrationV2Command);
const decodeSideChat = Schema.decodeUnknownSync(OrchestrationV2SideChatSummary);
const decode = Schema.decodeUnknownSync(ThreadTag);

it("takes a tag of one line, trimmed", () => {
  for (const tag of ["demo", "customer demo", "🔒", "s".repeat(MAX_THREAD_TAG_LENGTH)]) {
    expect(decode(` ${tag} `)).toBe(tag);
  }
});

it("refuses a tag that is empty, too long or more than one line", () => {
  const long = "s".repeat(MAX_THREAD_TAG_LENGTH + 1);
  for (const tag of ["", " ", long, "a\nb", "a\tb", "a\u2028b", "a\u2029b"]) {
    expect(() => decode(tag)).toThrow();
  }
});

it("takes off a tag over today's bounds, and puts none on", () => {
  const set = (tag: string, tagged: boolean) =>
    decodeCommand({ type: "thread.tag.set", commandId: "c", threadId: "t", tag, tagged });
  for (const tag of ["s".repeat(MAX_THREAD_TAG_LENGTH + 1), "a\nb"]) {
    const command = set(tag, false);
    expect(command).toMatchObject({ tag, tagged: false });
    expect(encodeCommand(command)).toMatchObject({ tag, tagged: false });
    expect(() => set(tag, true)).toThrow();
  }
  expect(set(" demo ", true)).toMatchObject({ tag: "demo", tagged: true });
});

it("reads a side chat's own tags, and a summary without any", () => {
  const chat = {
    threadId: "t",
    title: "Aside",
    createdAt: DateTime.makeUnsafe(0),
    pendingRuntimeRequests: [],
  };
  expect(decodeSideChat({ ...chat, tags: ["own", 3] }).tags).toEqual(["own"]);
  expect(decodeSideChat(chat).tags).toBeUndefined();
});
