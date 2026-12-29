import { describe, expect, test } from "bun:test";

import type { SpaceComment, SpacePageAgent } from "@hal-c2/contracts";

import { askedNote, commentLines, commentThreads } from "./spaceComments.ts";

const comment = (id: string, fields: object = {}) =>
  ({ id, body: id, resolvedAt: null, author: { type: "user" }, ...fields }) as SpaceComment;
const answerTo = (replyTo: string, id: string) => comment(id, { replyTo });
const lines = (fields: Partial<Parameters<typeof commentLines>[0]>) =>
  commentLines({
    comment: comment("c"),
    answer: false,
    author: null,
    note: "",
    marker: "> ",
    width: 40,
    ...fields,
  });

describe("comments as threads", () => {
  test("answers follow the comment they answer, however the comments arrive", () => {
    const threads = commentThreads([
      answerTo("a", "a1"),
      comment("a"),
      comment("b"),
      answerTo("b", "b1"),
      answerTo("a", "a2"),
    ]);
    expect(threads.map((entry) => entry.comment.id as string)).toEqual([
      "a",
      "a1",
      "a2",
      "b",
      "b1",
    ]);
    expect(threads.map((entry) => entry.answer)).toEqual([false, true, true, false, true]);
  });

  test("an answer whose comment is gone is still shown", () => {
    const [only] = commentThreads([answerTo("gone", "a1")]);
    expect(only).toMatchObject({ comment: { id: "a1" }, answer: false });
  });
});

describe("a comment's lines", () => {
  test("a long answer is read in whole and stays inside the width", () => {
    const body = "one two three four five six seven eight nine ten";
    const drawn = lines({ comment: comment("c", { body }), answer: true, author: "Work" });
    expect(drawn[0]).toStartWith(">     ↳ Work: one");
    expect(drawn.length).toBeGreaterThan(1);
    expect(drawn.every((line) => Bun.stringWidth(line) <= 40)).toBe(true);
    expect(drawn.map((line) => line.trim()).join(" ")).toContain("nine ten");
  });

  test("one too long for the page says how to read the rest", () => {
    const drawn = lines({ comment: comment("c", { body: "line\n".repeat(5000) }) });
    expect(drawn).toHaveLength(13);
    expect(drawn.at(-1)).toContain("w copies all of it");
    const asked = lines({
      comment: comment("c", { body: "line\n".repeat(5000) }),
      note: " · the agent waits for you",
      width: 30,
    });
    expect(asked.every((line) => Bun.stringWidth(line) <= 30)).toBe(true);
    expect(asked.map((line) => line.replace("  ┊ ", "").trim()).join(" ")).toEndWith(
      "w copies all of it · the agent waits for you",
    );
  });

  test("no control character of its words or its author's name reaches the screen", () => {
    const body = "\u001b[31mred\u0007\nnext\r";
    const drawn = lines({ comment: comment("c", { body }), author: "W\u001b]0;x\u0007\nk" });
    // oxlint-disable-next-line no-control-regex
    expect(drawn.join("")).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
  });
});

test("only the comment that asked says its agent is at work, until it has ended", () => {
  const agent = (status: string) =>
    ({ id: "p1", threadId: "t1", commentId: "c", status }) as SpacePageAgent;
  expect(askedNote(comment("c"), agent("running"), [])).toBe(" · an agent is on it");
  expect(askedNote(comment("c"), agent("stopping"), [])).toBe(" · stopping the agent…");
  expect(askedNote(comment("c"), agent("completed"), [])).toBe("");
  expect(askedNote(comment("other"), agent("running"), [])).toBe("");
});
