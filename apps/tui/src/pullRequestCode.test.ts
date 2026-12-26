import { describe, expect, it } from "bun:test";
import type { ProjectId, PullRequestDiffInput, PullRequestDiffResult } from "@hal-c2/contracts";

import { fetchPullRequestDiff, readPullRequestDiff } from "./pullRequestCode.ts";

const slice = (
  patch: string,
  over: Partial<PullRequestDiffResult> = {},
): PullRequestDiffResult => ({
  patch,
  truncated: false,
  nextCursor: null,
  ...over,
});

/** Reads the slices in order, noting the cursors they were asked for with. */
async function reading(...slices: PullRequestDiffResult[]) {
  const asked: Array<string | undefined> = [];
  const diff = await readPullRequestDiff(async (cursor) => {
    asked.push(cursor);
    return slices[asked.length - 1]!;
  });
  return { asked, diff };
}

describe("readPullRequestDiff", () => {
  it("joins the slices and keeps the counts of the files without lines", async () => {
    const stat = { path: "rates.json", additions: 2, deletions: 0 };
    const { asked, diff } = await reading(
      slice("one\n", { nextCursor: "2" }),
      slice("two\n", { truncated: true, omittedFileStats: [stat] }),
    );
    expect(asked).toEqual([undefined, "2"]);
    expect(diff).toMatchObject({ diff: "one\ntwo\n", truncated: true, files: [stat] });
    expect(diff.notice).toContain("left out the lines of some files");
  });

  it("starts over when the MC answers with the first slice again", async () => {
    const { diff } = await reading(
      slice("old\n", { nextCursor: "2" }),
      slice("new\n", { restarted: true }),
    );
    expect(diff).toEqual({ diff: "new\n", truncated: false, files: [], notice: "" });
  });

  it("gives up on one that never stops changing", async () => {
    const again = slice("new\n", { restarted: true, nextCursor: "2" });
    await expect(reading(again, again, again, again)).rejects.toThrow("keeps changing");
  });

  it("stops at a size the viewer can lay out, and says so", async () => {
    const { asked, diff } = await reading(slice("x".repeat(400_000), { nextCursor: "2" }));
    expect(asked).toHaveLength(1);
    expect(diff.truncated).toBe(true);
    expect(diff.notice).toContain("more files follow on the host");
  });
});

describe("fetchPullRequestDiff", () => {
  const input: PullRequestDiffInput = {
    projectId: "p1" as ProjectId,
    host: "gitlab.com",
    repository: "acme/shop",
    number: 5,
    cursor: "2",
  };
  const ask = (status: number, body: unknown) => {
    const sent: Request[] = [];
    const fetch = (async (url: URL | string, init?: RequestInit) => {
      sent.push(new Request(url, init));
      return Response.json(body, { status });
    }) as typeof globalThis.fetch;
    const mc = { httpBaseUrl: "http://mc.test:3780", bearerToken: "token", fetch };
    return { sent, answer: fetchPullRequestDiff(mc, input) };
  };

  it("asks the MC with the session's token", async () => {
    const { sent, answer } = ask(200, slice("diff --git a/a b/a\n"));
    expect((await answer).patch).toBe("diff --git a/a b/a\n");
    expect(sent[0]!.url).toBe("http://mc.test:3780/api/pull-requests/diff");
    expect(sent[0]!.headers.get("authorization")).toBe("Bearer token");
    expect(await sent[0]!.json()).toEqual(input);
  });

  it("fails with the MC's own reason", async () => {
    const detail = "Page 2 of the changed files was too large to read.";
    const { answer } = ask(502, {
      _tag: "PullRequestOperationError",
      operation: "diff",
      detail,
    });
    await expect(answer).rejects.toMatchObject({ detail });
  });
});
