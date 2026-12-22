import { describe, expect, test } from "bun:test";

import { createReviewThreads, reviewMark, type TuiReviewHeader } from "./reviewThreads.ts";

const HOLD = Symbol("hold");

function setup(replies: Array<string | null | typeof HOLD> = []) {
  const held: Array<(error: string | null) => void> = [];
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
      // The MC's answers, in order; a stop is accepted unless one says why not.
      const reply = replies.length === 0 ? null : (replies.shift() ?? null);
      if (reply === HOLD) held.push(done);
      else done(reply);
    },
    openPreview: (key) => previews.push(key),
    marksChanged: () => undefined,
    headerChanged: (header) => headers.push(header),
  });
  return { threads, headers, calls, previews, held, topic: (value: unknown) => onTopic(value) };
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

  describe("the header's problem", () => {
    const running = { ...waiting, status: "running", verdict: null };

    test("a stop the MC refuses shows its refusal", () => {
      const { threads, headers, topic } = setup(["no such sandbox"]);
      topic({ t1: running });
      threads.show("t1");
      expect(headers.at(-1)?.problem).toBe("");
      threads.stop();
      expect(headers.at(-1)?.problem).toBe("no such sandbox");
      // The refused stop can be tried again.
      expect(headers.at(-1)?.stop).toBe("Stop");
    });

    test("the refusal clears when the review's status moves on", () => {
      const { threads, headers, topic } = setup(["no such sandbox"]);
      topic({ t1: running });
      threads.show("t1");
      threads.stop();
      expect(headers.at(-1)?.problem).toBe("no such sandbox");
      topic({ t1: waiting });
      expect(headers.at(-1)?.problem).toBe("");
    });

    test("the refusal stays while the status does not change", () => {
      const { threads, headers, topic } = setup(["no such sandbox"]);
      topic({ t1: running });
      threads.show("t1");
      threads.stop();
      topic({ t1: { ...running, title: "Cache v2" } });
      expect(headers.at(-1)?.problem).toBe("no such sandbox");
    });

    test("the refusal clears when a new stop starts", () => {
      const { threads, headers, held, topic } = setup(["no such sandbox", HOLD]);
      topic({ t1: running });
      threads.show("t1");
      threads.stop();
      expect(headers.at(-1)?.problem).toBe("no such sandbox");
      threads.stop();
      // The second stop is still with the MC: the old refusal is gone, and the stop is spent.
      expect(held).toHaveLength(1);
      expect(headers.at(-1)?.problem).toBe("");
      expect(headers.at(-1)?.stop).toBe("");
      held[0]?.(null);
      expect(headers.at(-1)?.problem).toBe("");
    });

    test("a failed review shows its error", () => {
      const { threads, headers, topic } = setup();
      topic({ t1: { ...waiting, status: "failed", verdict: null, error: "the agent crashed" } });
      threads.show("t1");
      expect(headers.at(-1)?.problem).toBe("the agent crashed");
    });

    test("an error left on a review that is not failed is not shown", () => {
      const { threads, headers, topic } = setup();
      topic({ t1: { ...waiting, error: "old news" } });
      threads.show("t1");
      expect(headers.at(-1)?.problem).toBe("");
    });

    test("a publish error shows", () => {
      const { threads, headers, topic } = setup();
      topic({ t1: { ...waiting, publishError: "GitHub said no" } });
      threads.show("t1");
      expect(headers.at(-1)?.problem).toBe("GitHub said no");
    });
  });
});
