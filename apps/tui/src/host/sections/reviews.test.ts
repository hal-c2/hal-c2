import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { type Review, reviewsSection } from "./reviews.ts";

// A host whose `reviews` topic and `plugins.call` replies the test delivers, in any order.
function harness(watching: string[] = ["acme/api"]) {
  let topic: ((value: unknown) => void) | null = null;
  const calls: Array<{ method: string; input: any; answer: (value: unknown) => void }> = [];
  const statuses: string[] = [];
  let asked: ((text: string) => void) | null = null;
  let confirmed: (() => void) | null = null;
  const host = {
    client: {
      subscribePluginTopic: (_id: string, _name: string, on: (value: unknown) => void) => {
        topic = on;
        return () => {};
      },
      mcCall: (_method: string, params: { method: string; input: unknown }) =>
        new Promise((resolve) =>
          calls.push({ method: params.method, input: params.input, answer: resolve }),
        ),
    },
    refresh: () => {},
    select: () => {},
    status: (text: string) => statuses.push(text),
    ask: (_field: unknown, submit: (text: string) => void) => (asked = submit),
    confirm: (_question: string, yes: () => void) => (confirmed = yes),
    copyToClipboard: () => true,
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = reviewsSection(host);
  section.open({});
  const publish = (reviews: Review[]) => topic?.({ reviews, watching });
  const items = () => section.page().items;
  const texts = () =>
    items().map((item) =>
      item.kind === "row" ? `${item.label} ${item.value ?? ""}` : "text" in item ? item.text : "",
    );
  const choose = (prefix: string) => {
    const row = items().find(
      (item): item is Extract<SectionItem, { kind: "row" }> =>
        item.kind === "row" && item.label.startsWith(prefix),
    );
    if (!row) throw new Error(`no row ${prefix}: ${texts().join(" | ")}`);
    row.run?.();
  };
  const pending = (method: string) => calls.filter((call) => call.method === method);
  const answer = async (method: string, value: unknown, at = -1) => {
    pending(method).at(at)!.answer(value);
    for (let i = 0; i < 4; i += 1) await Promise.resolve();
  };
  return {
    section,
    publish,
    items,
    texts,
    choose,
    pending,
    answer,
    statuses,
    fill: (text: string) => asked?.(text),
    confirm: () => confirmed?.(),
  };
}

const review = (extra: Partial<Review> = {}): Review => ({
  key: "r13",
  number: 13,
  title: "Cache session lookups",
  repository: "acme/api",
  headBranch: "feature/13",
  baseBranch: "main",
  headSha: "head13aaaa",
  status: "waiting",
  verdict: "request-changes",
  version: "v1",
  ...extra,
});

describe("a review's findings", () => {
  test("a general finding is shown at its place, with its words when it has them", async () => {
    const h = harness();
    h.publish([review()]);
    h.choose("#13 ");
    await h.answer("review", {
      ...review(),
      general: [
        { path: "src/cache.ts", line: 3, severity: "high" },
        { path: "README.md", line: 1, body: "Say how to empty it." },
      ],
    });
    const notes = h.items().filter((item) => item.kind === "note");
    expect(notes.every((item) => typeof item.text === "string")).toBe(true);
    expect(h.texts()).toContain("src/cache.ts:3 · High");
    expect(h.texts()).toContain("README.md:1");
    expect(h.texts()).toContain("Say how to empty it.");
  });

  test("findings read before the review changed are read again", async () => {
    const h = harness();
    h.publish([review()]);
    h.choose("#13 ");
    h.publish([review({ version: "v2" })]);
    await h.answer("review", { ...review(), summary: "Old." });
    expect(h.pending("review")).toHaveLength(2);
    await h.answer("review", { ...review({ version: "v2" }), summary: "New." });
    expect(h.texts()).toContain("New.");
    expect(h.texts()).not.toContain("Old.");
  });
});

describe("dismissing a finding", () => {
  test("a dismiss that finishes after another review was opened leaves that one's findings", async () => {
    const h = harness();
    const other = review({ key: "r14", number: 14, title: "Fix retries" });
    h.publish([review(), other]);
    h.choose("#13 ");
    const comment = { id: "c1", path: "src/cache.ts", line: 3, body: "Empty it on logout." };
    await h.answer("review", { ...review(), comments: [comment] });
    h.choose("src/cache.ts:3");
    h.section.back?.();
    h.choose("#14 ");
    await h.answer("review", { ...other, summary: "Retries look right." });
    await h.answer("dismiss", {});
    // The dismiss reads #13 again; its reply must not land on #14.
    await h.answer("review", { ...review(), comments: [{ ...comment, dismissed: true }] });
    expect(h.section.page().title).toBe("#14");
    expect(h.texts()).toContain("Retries look right.");
    expect(h.texts()).not.toContain("Empty it on logout.");
  });
});

describe("starting a review", () => {
  test("a bare #12 is refused while several repositories are watched", () => {
    const h = harness(["acme/api", "acme/web"]);
    h.publish([]);
    h.choose("Start a review");
    h.fill("#12");
    expect(h.pending("start")).toHaveLength(0);
    expect(h.statuses.at(-1)).toContain("owner/name#12");
    h.fill("acme/web#12");
    expect(h.pending("start").map((call) => call.input)).toEqual([
      { repository: "acme/web", number: 12 },
    ]);
  });

  test("a bare #12 is the one repository watched", () => {
    const h = harness(["acme/api"]);
    h.publish([]);
    h.choose("Start a review");
    h.fill("#12");
    expect(h.pending("start").map((call) => call.input)).toEqual([
      { repository: "acme/api", number: 12 },
    ]);
  });
});

describe("approving an untrusted pull request", () => {
  test("the page names the commit and base an approval is of", () => {
    const h = harness();
    h.publish([review({ status: "failed", untrusted: '"stranger" is not trusted.' })]);
    h.choose("#13 ");
    expect(h.texts()).toContain("At commit head13a into main");
    h.choose("Approve and review");
    expect(h.pending("approve").map((call) => call.input)).toEqual([
      { key: "r13", headSha: "head13aaaa", baseBranch: "main" },
    ]);
  });
});

describe("discarding", () => {
  test("a review run again since the user was asked is not discarded", () => {
    const h = harness();
    h.publish([review({ threadId: "t1" })]);
    h.choose("#13 ");
    h.choose("Discard");
    h.publish([review({ threadId: "t2", status: "running", verdict: null, version: null })]);
    h.confirm();
    expect(h.pending("discard")).toHaveLength(0);
    expect(h.statuses.at(-1)).toContain("changed");
  });

  test("the review the user was asked about is discarded", async () => {
    const h = harness();
    h.publish([review({ threadId: "t1" })]);
    h.choose("#13 ");
    h.choose("Discard");
    h.confirm();
    expect(h.pending("discard").map((call) => call.input)).toEqual([
      { key: "r13", threadId: "t1" },
    ]);
    await h.answer("discard", {});
    expect(h.section.page().title).toBe("Reviews");
  });

  test("a review not started yet is discarded as having no run", () => {
    const h = harness();
    h.publish([review({ status: "ready", verdict: null, version: null })]);
    h.choose("#13 ");
    h.choose("Discard");
    h.confirm();
    expect(h.pending("discard").map((call) => call.input)).toEqual([
      { key: "r13", threadId: null },
    ]);
  });

  test("a discard that finishes after another review was opened leaves that one open", async () => {
    const h = harness();
    const other = review({ key: "r14", number: 14, title: "Fix retries" });
    h.publish([review(), other]);
    h.choose("#13 ");
    h.choose("Discard");
    h.confirm();
    h.section.back?.();
    h.choose("#14 ");
    await h.answer("discard", {});
    expect(h.section.page().title).toBe("#14");
  });
});

describe("publishing", () => {
  test("a preview read before the review changed is read again", async () => {
    const h = harness();
    h.publish([review()]);
    h.choose("#13 ");
    h.choose("Preview and publish");
    h.publish([review({ version: "v2" })]);
    await h.answer("preview", { version: "v1", verdict: "approve", body: "Old.", comments: [] }, 0);
    expect(h.texts()).not.toContain("Old.");
    await h.answer("preview", { version: "v2", verdict: "approve", body: "New.", comments: [] });
    expect(h.texts()).toContain("New.");
  });

  test("a publish leaves another review's preview alone", async () => {
    const h = harness();
    const other = review({ key: "r14", number: 14, title: "Fix retries" });
    h.publish([review(), other]);
    h.choose("#13 ");
    h.choose("Preview and publish");
    await h.answer("preview", { version: "v1", verdict: "approve", body: "Ok.", comments: [] });
    h.choose("Publish");
    h.section.back?.();
    h.section.back?.();
    h.choose("#14 ");
    h.choose("Preview and publish");
    await h.answer("publish", {});
    await h.answer("preview", { version: "v1", verdict: "approve", body: "Other.", comments: [] });
    expect(h.texts()).toContain("Other.");
  });
});
