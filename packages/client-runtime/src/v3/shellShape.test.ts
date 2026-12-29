import { OrchestrationProjectShell, OrchestrationV2ThreadShell } from "@hal-c2/contracts";
import * as Schema from "effect/Schema";
import { describe, expect, it } from "bun:test";

import { v2Project, v2ThreadShell } from "../state/orchestrationV2TestFixtures.ts";
import { type SettledAsk, ShellRows, ShellShapeFold, type ShellRow } from "./shellShape.ts";

const encodeProject = Schema.encodeSync(Schema.toCodecJson(OrchestrationProjectShell));
const encodeThread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2ThreadShell));

const MC = "hal_c2@a";
const project = encodeProject(v2Project) as Record<string, unknown>;
const thread = (id: string, extra: Record<string, unknown> = {}) => ({
  ...(encodeThread(v2ThreadShell) as Record<string, unknown>),
  id,
  ...extra,
});

const projectRow = (): readonly [string, string, Record<string, unknown>] => [
  v2Project.id,
  "project",
  project,
];
const threadRow = (id: string, extra: Record<string, unknown> = {}) =>
  [id, "thread", thread(id, extra)] as const;
const snapshotRow = (row: readonly [string, string, Record<string, unknown>]): ShellRow => [
  MC,
  ...row,
];

const kinds = (items: ReturnType<ShellShapeFold["rows"]>) =>
  items.map((item) =>
    "threadId" in item
      ? `${item.kind}:${item.threadId}`
      : "projectId" in item
        ? `${item.kind}:${item.projectId}`
        : item.kind,
  );

describe("ShellShapeFold reset", () => {
  const seeded = () => {
    const fold = new ShellShapeFold(MC);
    fold.shell([
      snapshotRow(projectRow()),
      snapshotRow(threadRow("t-kept")),
      snapshotRow(threadRow("t-gone")),
      snapshotRow(threadRow("t-archived", { archivedAt: "2026-06-20T00:00:00.000Z" })),
    ]);
    return fold;
  };

  it("removes the rows a reset frame does not name, and updates the ones it does", () => {
    const fold = seeded();
    const items = fold.rows(MC, [projectRow(), threadRow("t-kept"), threadRow("t-new")], true);

    expect(kinds(items).toSorted()).toEqual([
      "project.updated",
      "thread.removed:t-archived",
      "thread.removed:t-gone",
      "thread.updated",
      "thread.updated",
    ]);
    // A removal says where the thread was, so the sidebar's archive loses it too.
    expect(
      items.find((item) => "threadId" in item && item.threadId === "t-archived"),
    ).toMatchObject({
      location: "archive",
    });
  });

  it("leaves the rows alone on a frame that is not a reset", () => {
    const fold = seeded();
    expect(kinds(fold.rows(MC, [threadRow("t-new")]))).toEqual(["thread.updated"]);
  });

  it("forgets a row a reset removed, and one a later row deleted", () => {
    const fold = seeded();
    fold.rows(MC, [threadRow("t-kept", { deletedAt: "2026-06-20T00:00:00.000Z" })]);
    fold.rows(MC, [projectRow()], true);
    // Nothing is left to remove the second time.
    expect(kinds(fold.rows(MC, [projectRow()], true))).toEqual(["project.updated"]);
  });

  it("ignores the rows of another MC", () => {
    const fold = seeded();
    expect(fold.rows("hal_c2@b", [], true)).toEqual([]);
    expect(kinds(fold.rows(MC, [projectRow()]))).toEqual(["project.updated"]);
  });
});

describe("ShellRows", () => {
  const OTHER = "hal_c2@b";
  const row = (mc: string, id: string): ShellRow => [mc, id, "thread", thread(id)];
  const ids = (rows: ReadonlyArray<ShellRow>) => rows.map(([mc, id]) => `${mc}/${id}`).sort();

  it("keeps an MC's rows across an answer that is not a reset, and adds what it carries", () => {
    const held = new ShellRows();
    held.answer(
      [
        { mc: MC, epoch: "e1", rev: 3 },
        { mc: OTHER, epoch: "f1", rev: 9 },
      ],
      [row(MC, "t1"), row(OTHER, "t2")],
    );
    expect(held.have()).toEqual({ [MC]: ["e1", 3], [OTHER]: ["f1", 9] });

    const all = held.answer(
      [
        { mc: MC, epoch: "e1", rev: 4, reset: false },
        { mc: OTHER, epoch: "f1", rev: 9, reset: false },
      ],
      [row(MC, "t3")],
    );
    expect(ids(all)).toEqual([`${MC}/t1`, `${MC}/t3`, `${OTHER}/t2`]);
    expect(held.have()).toEqual({ [MC]: ["e1", 4], [OTHER]: ["f1", 9] });
  });

  it("replaces an MC's rows on a reset, and drops an MC the answer no longer lists", () => {
    const held = new ShellRows();
    held.answer(
      [
        { mc: MC, epoch: "e1", rev: 3 },
        { mc: OTHER, epoch: "f1", rev: 9 },
      ],
      [row(MC, "t1"), row(OTHER, "t2")],
    );
    const all = held.answer([{ mc: MC, epoch: "e2", rev: 1, reset: true }], [row(MC, "t4")]);
    expect(ids(all)).toEqual([`${MC}/t4`]);
    expect(held.have()).toEqual({ [MC]: ["e2", 1] });
  });

  it("holds the rows of an MC the answer does not list, and resumes nothing from them", () => {
    const held = new ShellRows();
    const rows = [snapshotRow(projectRow()), snapshotRow(threadRow("thread-1"))];
    expect(held.answer([], rows)).toEqual(rows);
    expect(held.have()).toEqual({});
  });

  it("gives the rows of the MC that serves an environment, until it is removed", () => {
    const held = new ShellRows();
    const peer = (environmentId: string) => {
      const found = held.peer(environmentId);
      return found && [found.mc, ...ids(found.rows)];
    };
    held.answer(
      [
        { mc: MC, environment: { environmentId: "env-a" }, epoch: "e1", rev: 3 },
        { mc: OTHER, environment: { environmentId: "env-b" }, epoch: "f1", rev: 9 },
      ],
      [row(MC, "t1"), row(OTHER, "t2")],
    );
    expect(peer("env-b")).toEqual([OTHER, `${OTHER}/t2`]);
    expect(peer("env-c")).toBeNull();

    // Rows sent whole again do not lose which environment they are of.
    held.changed(OTHER, [["t3", "thread", thread("t3")]], true, { epoch: "f2", rev: 1 });
    expect(peer("env-b")).toEqual([OTHER, `${OTHER}/t3`]);
    // One that joins later says what it serves apart from its rows.
    held.serves("hal_c2@c", { environmentId: "env-c" });
    expect(peer("env-c")).toEqual(["hal_c2@c"]);

    held.forget(OTHER);
    expect(peer("env-b")).toBeNull();
    expect(peer("env-a")).toEqual([MC, `${MC}/t1`]);
  });

  it("brings an MC to the [epoch, rev] of its changed rows", () => {
    const held = new ShellRows();
    held.answer([{ mc: MC, epoch: "e1", rev: 3 }], [row(MC, "t1")]);
    held.changed(MC, [["t5", "thread", thread("t5")]], false, { epoch: "e1", rev: 5 });
    expect(held.have()).toEqual({ [MC]: ["e1", 5] });
    expect(ids(held.answer([{ mc: MC, epoch: "e1", rev: 5, reset: false }], []))).toEqual([
      `${MC}/t1`,
      `${MC}/t5`,
    ]);
  });
});

describe("ShellRows under a settled limit", () => {
  type Row = Record<string, unknown>;
  const day = (n: number) => `2026-01-${String(n).padStart(2, "0")}T00:00:00.000Z`;
  const settled = (id: string, at: number, extra: Row = {}) =>
    thread(id, { settledOverride: "settled", settledAt: day(at), projectId: "shop", ...extra });
  const shelf = (row: Row) => `${row.projectId}/${row.plugin != null}`;
  const older = (a: Row, b: Row) =>
    a.settledAt === b.settledAt
      ? String(a.id) < String(b.id)
      : String(a.settledAt) < String(b.settledAt);

  /** The MC as `HalC2.Shell.Settled` answers, over rows the test changes. */
  const mc = (rows: Map<string, Row>) => {
    const onShelf = (row: Row) => row.settledOverride === "settled" && row.pinnedAt == null;
    const counts = (left: ReadonlyArray<Row>) => {
      const of = (plugin: boolean) =>
        Object.fromEntries(
          [...Map.groupBy<string, Row>(left, (row) => String(row.projectId))].flatMap(
            ([project, held]) => {
              const n = held.filter((row) => (row.plugin != null) === plugin).length;
              return n === 0 ? [] : [[project, n]];
            },
          ),
        );
      return { settledLeftOut: of(false), settledPluginLeftOut: of(true) };
    };
    const newestFirst = (some: ReadonlyArray<Row>) =>
      some.toSorted((a, b) => (older(a, b) ? 1 : -1));
    const answerRows = (some: ReadonlyArray<Row>) => some.map((row) => [MC, row.id, "thread", row]);
    let sends = 0;
    return {
      whole: (limit: number) => {
        const left = [
          ...Map.groupBy<string, Row>([...rows.values()].filter(onShelf), shelf).values(),
        ].flatMap((shelved) => newestFirst(shelved).slice(limit));
        const sent = [...rows.values()].filter((row) => !left.includes(row));
        return { sent, told: { epoch: `e${++sends}`, rev: 1, ...counts(left) } };
      },
      answer: (payload: Row): Row => {
        if (payload.threadIds) {
          const ids = payload.threadIds as string[];
          return {
            rows: answerRows(ids.flatMap((id): Row[] => (rows.has(id) ? [rows.get(id)!] : []))),
            ...counts([]),
          };
        }
        const shelves = payload.shelves as Array<[string, boolean, string | null, string]>;
        const past = newestFirst(
          [...rows.values()].filter((row) => {
            const on = shelves.find(([p, plugin]) => shelf(row) === `${p}/${plugin}`);
            if (!onShelf(row) || !on) return false;
            return on[3] === null || older(row, { settledAt: on[2], id: on[3] });
          }),
        );
        const limit = payload.limit as number;
        return { rows: answerRows(past.slice(0, limit)), ...counts(past.slice(limit)) };
      },
    };
  };
  const sendWhole = (held: ShellRows, server: ReturnType<typeof mc>, limit = 2) => {
    const { sent, told } = server.whole(limit);
    held.changed(
      MC,
      sent.map((row) => [String(row.id), "thread", row] as const),
      true,
      told,
    );
  };
  const read = (held: ShellRows, server: ReturnType<typeof mc>, ask: SettledAsk) => {
    const payload = held.request(MC, ask);
    return payload && held.read(MC, ask, server.answer(payload)).map(([id]) => id);
  };
  const next = { projectIds: ["shop", "site"], plugin: false, limit: 2 };
  const world = (...rows: Row[]) => new Map(rows.map((row) => [String(row.id), row]));

  it("reads the next older threads, and counts what is still left out", () => {
    const held = new ShellRows();
    const server = mc(world(...[1, 2, 3, 4, 5].map((n) => settled(`t${n}`, n))));
    sendWhole(held, server);
    expect(held.leftOut(MC)).toEqual([{ projectId: "shop", plugin: false, count: 3 }]);
    expect(read(held, server, next)).toEqual(["t3", "t2"]);
    expect(held.leftOut(MC)).toEqual([{ projectId: "shop", plugin: false, count: 1 }]);
    expect(read(held, server, next)).toEqual(["t1"]);
    expect(held.leftOut(MC)).toEqual([]);
    expect(read(held, server, next)).toBeNull();
  });

  it("counts a left-out thread once it is opened by a link, and not again on its page", () => {
    const held = new ShellRows();
    const server = mc(world(...[1, 2, 3, 4, 5].map((n) => settled(`t${n}`, n))));
    sendWhole(held, server);
    expect(read(held, server, { threadIds: ["t1"] })).toEqual(["t1"]);
    expect(held.leftOut(MC)[0]!.count).toBe(2);
    expect(read(held, server, next)).toEqual(["t3", "t2"]);
    expect(held.leftOut(MC)).toEqual([]);
  });

  it("keeps a thread it read when the rows are sent whole again, until the MC lost it", () => {
    const held = new ShellRows();
    const rows = world(...[1, 2, 3, 4, 5].map((n) => settled(`t${n}`, n)));
    const server = mc(rows);
    sendWhole(held, server);
    read(held, server, next);
    rows.delete("t2");
    sendWhole(held, server);
    expect([...held.unsure(MC)].toSorted()).toEqual(["t2", "t3"]);
    const fold = new ShellShapeFold(MC);
    fold.rows(MC, [threadRow("t2"), threadRow("t3")]);
    expect(kinds(fold.rows(MC, [], true, held.unsure(MC)))).toEqual([]);

    const ask = { threadIds: [...held.unsure(MC)] };
    const news = held.read(MC, ask, server.answer(held.request(MC, ask)!));
    expect(kinds(fold.rows(MC, news)).toSorted()).toEqual(["thread.removed:t2", "thread.updated"]);
    expect(held.unsure(MC).size).toBe(0);
    expect(held.leftOut(MC)).toEqual([{ projectId: "shop", plugin: false, count: 1 }]);
  });

  it("counts nothing off for a thread that was never among those left out", () => {
    const held = new ShellRows();
    const rows = world(...[1, 2, 3, 4, 5].map((n) => settled(`t${n}`, n)));
    sendWhole(held, mc(rows));
    const arrive = (row: Row) =>
      held.changed(MC, [[String(row.id), "thread", row]], false, { epoch: "e1", rev: 2 });
    arrive(thread("new", { projectId: "shop" }));
    arrive(settled("just-settled", 9));
    expect(held.leftOut(MC)).toEqual([{ projectId: "shop", plugin: false, count: 3 }]);
    arrive({ ...rows.get("t1")!, settledOverride: null, settledAt: null, unsettledAt: day(9) });
    expect(held.leftOut(MC)).toEqual([{ projectId: "shop", plugin: false, count: 2 }]);
  });

  it("asks for no search when it holds every settled thread", () => {
    const held = new ShellRows();
    const server = mc(world(settled("t1", 1)));
    sendWhole(held, server);
    expect(held.request(MC, { query: "bill" })).toBeNull();
  });

  // Any order of pages, links, changes and whole sends: the counts are of what is missing,
  // and paging to the end finds every thread.
  it("holds and counts every thread after any order of reads and changes", () => {
    for (let seed = 1; seed <= 400; seed++) {
      let state = seed;
      const pick = (n: number) => {
        state = (Math.imul(state, 1103515245) + 12345) & 0x7fffffff;
        return (state >>> 8) % n;
      };
      let made = 0;
      const fresh = () =>
        settled(`t${++made}`, 1 + pick(12), {
          projectId: pick(3) === 0 ? "site" : "shop",
          ...(pick(4) === 0 ? { plugin: "reviews" } : {}),
          ...(pick(8) === 0 ? { pinnedAt: day(20) } : {}),
        });
      const rows = world(...Array.from({ length: 12 }, fresh));
      const server = mc(rows);
      const held = new ShellRows();
      sendWhole(held, server);
      const holds = () => {
        const all = held.answer([{ mc: MC, reset: false }], []);
        return new Set(all.flatMap(([, id, , row]) => (row.deletedAt == null ? [id] : [])));
      };
      const change = (row: Row) => {
        if (row.deletedAt == null) rows.set(String(row.id), row);
        else rows.delete(String(row.id));
        held.changed(MC, [[String(row.id), "thread", row]], false, {});
      };
      const check = (after: string) => {
        const has = holds();
        const missing = [...rows.values()].filter((row) => !has.has(String(row.id)));
        const count = held.leftOut(MC).reduce((sum, left) => sum + left.count, 0);
        expect(`${seed} ${after}: ${count}`).toBe(`${seed} ${after}: ${missing.length}`);
      };
      for (let step = 0; step < 14; step++) {
        const some = [...rows.values()][pick(rows.size)]!;
        const at = day(13 + (step % 6));
        const done = [
          () => read(held, server, { ...next, plugin: pick(3) === 0 }),
          () => read(held, server, { threadIds: [String(some.id)] }),
          () => sendWhole(held, server),
          () => change({ ...some, title: `Renamed ${step}` }),
          () => change({ ...some, settledOverride: null, settledAt: null, unsettledAt: at }),
          () => rows.size > 4 && change({ ...some, deletedAt: at }),
          () => change({ ...some, pinnedAt: some.pinnedAt == null ? at : null }),
        ];
        const what = pick(done.length);
        done[what]!();
        if (held.unsure(MC).size > 0) read(held, server, { threadIds: [...held.unsure(MC)] });
        check(`${step}/${what}`);
      }
      for (const plugin of [false, true]) while (read(held, server, { ...next, plugin }));
      expect(`${seed}: ${[...holds()].toSorted()}`).toBe(`${seed}: ${[...rows.keys()].toSorted()}`);
    }
  });
});
