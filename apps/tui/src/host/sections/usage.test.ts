import type { UsageSummary } from "@hal-c2/contracts";
import { formatDateTimeShort } from "@hal-c2/shared/usageFormat";
import { describe, expect, it } from "bun:test";
const test = it;

import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import {
  DEFAULT_USAGE_VIEW,
  memoryUsageView,
  fileUsageView,
  parseUsageView,
  USAGE_VIEW_FILE,
} from "../usageViewSetting.ts";
import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { mergeUsage, usageByProvider, usageSection } from "./usage.ts";

// Only the fields usageByProvider reads.
const bucket = (provider: string, outputTokens: number, costUsd: number, records = 1) => ({
  provider,
  costUsd,
  records,
  unpricedRecords: 0,
  totals: { uncachedInputTokens: 10, cachedInputTokens: 0, cacheCreationTokens: 0, outputTokens },
});
const source = (provider: string, label?: string, countsInTotals?: boolean) => ({
  fingerprint: { provider },
  ...(label === undefined ? {} : { label }),
  ...(countsInTotals === undefined ? {} : { countsInTotals }),
});
const summary = (sources: object[], buckets: object[]) =>
  ({ sources, buckets }) as unknown as UsageSummary;

describe("usage per provider", () => {
  it("lists a plugin source that counts among the agents, by cost and under its label", () => {
    const totals = usageByProvider(
      summary(
        [source("codex"), source("gateway", "Gateway")],
        [bucket("codex", 5, 1), bucket("gateway", 7, 3, 4)],
      ),
    );
    expect(totals.map((t) => [t.label, t.inTotals, t.requests])).toEqual([
      ["Gateway", true, 4],
      ["Codex", true, 1],
    ]);
  });

  it("puts a plugin source the agents already count after them, however costly", () => {
    const totals = usageByProvider(
      summary(
        [source("cliproxyapi", "CLIProxyAPI", false), source("codex")],
        [bucket("cliproxyapi", 9, 30, 4), bucket("codex", 5, 1)],
      ),
    );
    expect(totals.map((t) => [t.label, t.inTotals])).toEqual([
      ["Codex", true],
      ["CLIProxyAPI", false],
    ]);
  });
});

describe("usage merged across environments", () => {
  // A directory as the MC fingerprints it, read by `host` at `home`.
  const read = (provider: string, home: string, extra: object = {}) => ({
    fingerprint: { hostId: "h", provider, resolvedHomePath: home, volumeId: "disk" },
    status: "ok",
    malformedRecords: 0,
    ...extra,
  });
  const answer = (id: string, readAt: string, sources: object[], buckets: object[]) => ({
    id,
    label: id,
    summary: { readAt, sources, buckets } as unknown as UsageSummary,
  });

  it("counts a directory two environments read once, by the newer read", () => {
    const merged = mergeUsage([
      answer(
        "laptop",
        "2026-03-10T11:00:00Z",
        [read("codex", "/home/a/.codex"), read("claude", "/home/a/.claude")],
        [bucket("codex", 5, 1.5), bucket("claude", 5, 2)],
      ),
      answer(
        "server",
        "2026-03-10T11:30:00Z",
        [read("codex", "/home/a/.codex")],
        [bucket("codex", 5, 6)],
      ),
    ]);
    expect(merged.totals.map((t) => [t.provider, t.costUsd])).toEqual([
      ["codex", 6],
      ["claude", 2],
    ]);
    expect(merged.duplicates).toEqual(["laptop: /home/a/.codex"]);
  });

  it("gives the skipped records of the counted directories once, in one sum", () => {
    const shared = read("claude", "/srv/.claude", { malformedRecords: 5 });
    const merged = mergeUsage([
      answer(
        "a",
        "2026-03-10T11:00:00Z",
        [read("codex", "/a", { malformedRecords: 1 }), shared],
        [],
      ),
      answer(
        "b",
        "2026-03-10T11:00:00Z",
        [read("codex", "/b", { malformedRecords: 11 }), shared],
        [],
      ),
    ]);
    expect(merged.skippedRecords).toBe(17);
  });

  it("sums a proxy's accounts across environments and keeps it beside the totals", () => {
    const proxy = (home: string, requests: number) =>
      read("cliproxyapi", home, {
        label: "CLIProxyAPI",
        countsInTotals: false,
        accounts: [{ account: "a@example.com", requests, totalTokens: requests, costUsd: 1 }],
      });
    const merged = mergeUsage([
      answer("a", "2026-03-10T11:00:00Z", [proxy("/a", 2)], [bucket("cliproxyapi", 1, 1)]),
      answer("b", "2026-03-10T11:00:00Z", [proxy("/b", 3)], [bucket("cliproxyapi", 1, 1)]),
    ]);
    expect(merged.totals).toHaveLength(1);
    expect(merged.totals[0]!.inTotals).toBe(false);
    expect(merged.totals[0]!.label).toBe("CLIProxyAPI");
    expect(merged.totals[0]!.accounts).toEqual([
      { account: "a@example.com", requests: 5, totalTokens: 5, costUsd: 2 },
    ]);
  });
});

describe("the tokens a cost leaves out", () => {
  const of = (extra: object) =>
    usageByProvider(summary([], [{ ...bucket("codex", 90, 1, 4), ...extra }]))[0]!.unpricedTokens;

  it("are the ones the MC counted", () => {
    expect(of({ unpricedRecords: 2, unpricedTokens: 7 })).toBe(7);
  });

  it("go by the share of responses when an older server does not count them", () => {
    // 10 in and 90 out over four responses, one of them without a price.
    expect(of({ unpricedRecords: 1 })).toBe(25);
    expect(of({ records: 0 })).toBe(0);
  });

  it("are summed for each model over its days", () => {
    const day = (extra: object) => ({ ...bucket("codex", 90, 1, 4), model: "m", ...extra });
    const [total] = usageByProvider(
      summary([], [day({ unpricedRecords: 2, unpricedTokens: 7 }), day({ unpricedRecords: 1 })]),
    );
    const [[name, model]] = [...total!.models] as [[string, object]];
    expect(name).toBe("m");
    expect(model).toMatchObject({ tokens: 200, costUsd: 2, unpriced: false, unpricedTokens: 32 });
  });
});

describe("the remembered usage view", () => {
  it("keeps a choice the page offers and falls back to a week of cost for anything else", () => {
    expect(parseUsageView({ metric: "tokens", days: 90 })).toEqual({ metric: "tokens", days: 90 });
    expect(parseUsageView({ metric: "limits", days: 3 })).toEqual(DEFAULT_USAGE_VIEW);
    expect(parseUsageView(null)).toEqual(DEFAULT_USAGE_VIEW);
    expect(parseUsageView({ metric: "cost", days: 7, hidden: ["codex", 3] })).toEqual({
      ...DEFAULT_USAGE_VIEW,
      hidden: ["codex"],
    });
  });

  it("is read back from its file, and a missing file is the default", () => {
    const dir = NodeFS.mkdtempSync(NodePath.join(process.env.TMPDIR ?? ".", "usage-view-"));
    try {
      const store = fileUsageView(NodePath.join(dir, "nested", USAGE_VIEW_FILE));
      expect(store.load()).toEqual(DEFAULT_USAGE_VIEW);
      store.save({ metric: "tokens", days: 1, hidden: ["codex"] });
      expect(store.load()).toEqual({ metric: "tokens", days: 1, hidden: ["codex"] });
    } finally {
      NodeFS.rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("the usage page's reads", () => {
  // One machine whose reads are counted; `track` collects them so a test can wait on them.
  function harness(contractVersion: number | null = 6) {
    let reads = 0;
    const pending: Promise<unknown>[] = [];
    const machine = {
      id: "m",
      label: "server",
      local: true,
      online: true,
      version: null,
      capabilities: null,
      host: null,
    };
    const host = {
      client: {
        mcRead: async () => {
          reads += 1;
          return contractVersion === null
            ? { buckets: [], sources: [] }
            : { contractVersion, buckets: [], sources: [] };
        },
      },
      machines: async () => [machine],
      refresh: () => {},
      track: <T>(promise: Promise<T>) => {
        pending.push(promise);
        return promise;
      },
      now: () => Date.parse("2026-09-23T10:00:00.000Z"),
    } as unknown as SectionHost;
    const section = usageSection(host, memoryUsageView());
    section.open?.({});
    const settle = async () => {
      while (pending.length > 0) await pending.shift();
    };
    const row = (id: string) =>
      section.page().items.find((item: SectionItem) => "id" in item && item.id === id) as {
        run: () => void;
      };
    return { section, settle, row, reads: () => reads };
  }

  test("choosing the metric rebuilds from what is held, and a new window reads again", async () => {
    const usage = harness();
    await usage.settle();
    expect(usage.reads()).toBe(1);
    usage.row("metric").run();
    await usage.settle();
    expect(usage.reads()).toBe(1);
    usage.row("window").run();
    await usage.settle();
    expect(usage.reads()).toBe(2);
  });

  test("an environment on a newer format says the app is behind; an older one says it is", async () => {
    const newer = harness(7);
    await newer.settle();
    const text = (usage: ReturnType<typeof harness>) => JSON.stringify(usage.section.page().items);
    expect(text(newer)).toContain("newer format");
    expect(text(newer)).not.toContain("older server");
    const older = harness(3);
    await older.settle();
    expect(text(older)).toContain("older server version");
    const unversioned = harness(null);
    await unversioned.settle();
    expect(text(unversioned)).toContain("older server version");
  });
});

describe("a window read from several machines", () => {
  // Each read waits until the test answers it.
  function harness() {
    const asked: Array<{
      machine: string;
      days: number;
      answer: (costUsd: number) => void;
      fail: () => void;
    }> = [];
    const pending: Promise<unknown>[] = [];
    const machine = (id: string) => ({
      id,
      label: id,
      local: id === "a",
      online: true,
      version: null,
      capabilities: null,
      host: null,
    });
    const host = {
      client: {
        mcRead: (_: string, input: { sinceDay: string; untilDay: string }, id = "a") =>
          new Promise((resolve, reject) =>
            asked.push({
              machine: id,
              days: (Date.parse(input.untilDay) - Date.parse(input.sinceDay)) / 86_400_000 + 1,
              answer: (costUsd) =>
                resolve({
                  contractVersion: 6,
                  sources: [],
                  buckets: [{ ...bucket("codex", 5, costUsd), day: input.untilDay, model: "m" }],
                }),
              fail: () => reject(new Error("gone")),
            }),
          ),
      },
      machines: async () => [machine("a"), machine("b")],
      refresh: () => {},
      track: <T>(promise: Promise<T>) => {
        pending.push(promise);
        return promise;
      },
      now: () => Date.parse("2026-09-23T10:00:00.000Z"),
    } as unknown as SectionHost;
    const section = usageSection(host, memoryUsageView());
    section.open?.({});
    const turn = () => new Promise((resolve) => setImmediate(resolve));
    return {
      turn,
      text: () => JSON.stringify(section.page().items),
      nextWindow: async () => {
        const row = section
          .page()
          .items.find((item: SectionItem) => "id" in item && item.id === "window") as {
          run: () => void;
        };
        row.run();
        await turn();
      },
      read: (id: string, days: number) =>
        asked.findLast((read) => read.machine === id && read.days === days)!,
    };
  }

  test("two windows are never added up, and the first answer brings the new one", async () => {
    const usage = harness();
    await usage.turn();
    usage.read("a", 7).answer(1);
    usage.read("b", 7).answer(2);
    await usage.turn();
    expect(usage.text()).toContain("$3.00 estimated");
    await usage.nextWindow();
    expect(usage.text()).toContain("$3.00 estimated");
    expect(usage.text()).toContain("· past 7 days ·");
    usage.read("a", 30).answer(10);
    await usage.turn();
    expect(usage.text()).toContain("$10.00 estimated");
    expect(usage.text()).toContain("· past 30 days ·");
    expect(usage.text()).toContain("b is still scanning.");
    usage.read("b", 30).answer(20);
    await usage.turn();
    expect(usage.text()).toContain("$30.00 estimated");
  });

  test("a window no machine could read says so in place of the one before", async () => {
    const usage = harness();
    await usage.turn();
    usage.read("a", 7).answer(1);
    usage.read("b", 7).answer(2);
    await usage.turn();
    await usage.nextWindow();
    usage.read("a", 30).fail();
    await usage.turn();
    expect(usage.text()).toContain("$3.00 estimated");
    usage.read("b", 30).fail();
    await usage.turn();
    expect(usage.text()).not.toContain("$3.00");
    expect(usage.text()).toContain("a could not report usage.");
    expect(usage.text()).toContain("b could not report usage.");
  });
});

describe("the page of each hour", () => {
  test("the past 24 hours add up by the hour, the newest first", async () => {
    const pending: Promise<unknown>[] = [];
    const used = (provider: string, costUsd: number, hourStart?: string) => ({
      ...bucket(provider, 5, costUsd),
      day: "2026-09-23",
      model: "m",
      ...(hourStart === undefined ? {} : { hourStart }),
    });
    const [eight, nine] = ["2026-09-23T08:00:00.000Z", "2026-09-23T09:00:00.000Z"] as const;
    const host = {
      client: {
        mcRead: async () => ({
          contractVersion: 6,
          sources: [],
          buckets: [
            used("codex", 1, eight),
            used("codex", 2, nine),
            used("codex", 3, nine),
            used("claude", 4, eight),
            // One that does not say its hour is listed by its day.
            used("codex", 7),
          ],
        }),
      },
      machines: async () => [{ id: "a", label: "a", local: true, online: true }],
      refresh: () => {},
      track: <T>(promise: Promise<T>) => {
        pending.push(promise);
        return promise;
      },
      now: () => Date.parse("2026-09-23T10:00:00.000Z"),
    } as unknown as SectionHost;
    const view = memoryUsageView({ ...DEFAULT_USAGE_VIEW, metric: "cost", days: 1 });
    const section = usageSection(host, view);
    section.open({});
    while (pending.length > 0) await pending.shift();
    const rows = () =>
      section.page().items.filter((item) => item.kind === "row") as unknown as {
        id: string;
        label: string;
        value: string;
        run: () => void;
      }[];
    const each = rows().find(({ label }) => label === "Each hour")!;
    each.run();
    expect(section.page().title).toBe("usage · each hour");
    expect(rows().map(({ label, value }) => [label, value])).toEqual([
      [formatDateTimeShort(nine), "Claude $0.00 · Codex $5.00"],
      [formatDateTimeShort(eight), "Claude $4.00 · Codex $1.00"],
      ["2026-09-23", "Claude $0.00 · Codex $7.00"],
    ]);
  });
});

describe("the way to the model prices", () => {
  test("the usage page counts the models without a price, and opens them", async () => {
    const pending: Promise<unknown>[] = [];
    const used = (model: string, records: number, unpricedRecords: number) => ({
      ...bucket("codex", 5, 1, records),
      day: "2026-09-23",
      model,
      unpricedRecords,
    });
    const host = {
      client: {
        mcRead: async () => ({
          contractVersion: 6,
          sources: [],
          buckets: [
            used("priced", 2, 0),
            used("partly", 2, 2),
            used("partly", 2, 1),
            used("none", 2, 2),
            used("empty", 0, 0),
          ],
        }),
        mcCall: async () => ({ settings: {}, version: 1 }),
      },
      machines: async () => [{ id: "a", label: "a", local: true, online: true }],
      refresh: () => {},
      select: () => {},
      track: <T>(promise: Promise<T>) => {
        pending.push(promise);
        return promise;
      },
      now: () => Date.parse("2026-09-23T10:00:00.000Z"),
    } as unknown as SectionHost;
    const section = usageSection(host, memoryUsageView());
    const settle = async () => {
      while (pending.length > 0) await pending.shift();
    };
    const row = (id: string) =>
      section.page().items.find((item: SectionItem) => "id" in item && item.id === id) as
        | { value?: string; run: () => void }
        | undefined;
    section.open({});
    await settle();
    expect(row("prices")!.value).toBe("1 model without a price");
    row("prices")!.run();
    await settle();
    expect(section.page().title).toBe("model prices");
    expect(row("model:none")!.value).toBe("Set price");
    for (const model of ["priced", "partly", "empty"])
      expect(row(`model:${model}`)).toBeUndefined();
    // Esc goes back to the usage page, then out of it.
    expect(section.back!()).toBe(true);
    expect(section.page().title).toBe("usage");
    expect(section.back!()).toBe(false);
    // The palette opens the prices themselves.
    const entry = section.commands!().find((command) => command.title === "Model prices")!;
    section.open(entry.payload);
    expect(section.page().title).toBe("model prices");
  });
});
