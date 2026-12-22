import { describe, expect, test } from "bun:test";

import { createReviewThreads, reviewMark, type TuiReviewHeader } from "./reviewThreads.ts";

function setup() {
  let onTopic: (value: unknown) => void = () => undefined;
  const headers: Array<TuiReviewHeader | null> = [];
  const calls: unknown[] = [];
  const previews: string[] = [];
  const threads = createReviewThreads({
    watch: (_topic, onValue) => {
      onTopic = onValue;
      return () => undefined;
    },
    call: (method, input, done) => {
      calls.push({ method, input });
      done(null);
    },
    openPreview: (key) => previews.push(key),
    marksChanged: () => undefined,
    headerChanged: (header) => headers.push(header),
  });
  return { threads, headers, calls, previews, topic: (value: unknown) => onTopic(value) };
}

const waiting = {
  key: "r1",
  repository: "acme/app",
  number: 13,
  title: "Cache",
  status: "waiting",
  verdict: "approve",
  version: 2,
};

describe("reviewMark", () => {
  test("follows the review, and says when it is sandboxed", () => {
    expect(reviewMark({ key: "r", number: 1, status: "running" })).toContain("Reviewing");
    expect(reviewMark({ key: "r", number: 1, status: "running", sandboxed: true })).toBe(
      "Reviewing · sandbox",
    );
    expect(reviewMark({ key: "r", number: 1, status: "waiting", verdict: "request-changes" })).toBe(
      "Changes",
    );
  });
});

describe("createReviewThreads", () => {
  test("a waiting review's header offers to publish, and publishing opens its preview", () => {
    const { threads, headers, previews, topic } = setup();
    topic({ t1: waiting });
    threads.show("t1");
    expect(headers.at(-1)?.verdict).toBe("Approve");
    expect(threads.canPublish()).toBe(true);
    threads.publish();
    expect(previews).toEqual(["r1"]);
  });

  test("a running sandboxed review offers to stop and delete the sandbox", () => {
    const { threads, headers, calls, topic } = setup();
    topic({ t1: { ...waiting, status: "running", verdict: null, sandboxed: true } });
    threads.show("t1");
    expect(headers.at(-1)?.stop).toBe("Stop and delete the sandbox");
    expect(headers.at(-1)?.status).toContain("in a sandbox");
    threads.stop();
    expect(calls).toEqual([{ method: "stop", input: { key: "r1" } }]);
  });

  test("a thread that is not a review has no header", () => {
    const { threads, headers, topic } = setup();
    topic({ t1: waiting });
    threads.show("t1");
    threads.show("other");
    expect(headers.at(-1)).toBeNull();
  });
});
