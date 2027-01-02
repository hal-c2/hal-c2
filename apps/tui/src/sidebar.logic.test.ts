import { describe, expect, it } from "bun:test";

import type { TuiThreadShell as OrchestrationThreadShell } from "./orchestrationV2Adapter.ts";
import type { OrchestrationShellSnapshot } from "./connection.ts";
import {
  buildRows,
  isWorking,
  nextSidebarRefreshAt,
  onBranch,
  orderProjects,
  type Row,
  rowHeight,
  SIDEBAR_SETTLED_INITIAL_COUNT,
  SIDEBAR_SETTLED_PAGE,
  SIDEBAR_MESSAGES_SECTION_ID,
  SIDEBAR_SETTLED_SECTION_ID,
  SIDEBAR_SNOOZED_SECTION_ID,
  SIDEBAR_WORKING_SECTION_ID,
  selectionEquals,
} from "./sidebar.logic.ts";

const NOW = "2026-07-28T12:00:00.000Z";

function thread(
  id: string,
  projectId: string,
  input: Partial<OrchestrationThreadShell> = {},
): OrchestrationThreadShell {
  return {
    id,
    projectId,
    title: id,
    createdAt: "2026-07-28T10:00:00.000Z",
    updatedAt: "2026-07-28T10:00:00.000Z",
    archivedAt: null,
    settledOverride: null,
    settledAt: null,
    snoozedUntil: null,
    snoozedAt: null,
    latestUserMessageAt: null,
    latestTurn: null,
    session: null,
    hasPendingApprovals: false,
    hasPendingUserInput: false,
    ...input,
  } as OrchestrationThreadShell;
}

function shell(threads: readonly OrchestrationThreadShell[]): OrchestrationShellSnapshot {
  return {
    projects: [
      { id: "p1", title: "Alpha" },
      { id: "p2", title: "Beta" },
    ],
    threads,
  } as unknown as OrchestrationShellSnapshot;
}

const build = (
  snapshot: OrchestrationShellSnapshot,
  input: {
    expanded?: ReadonlySet<string>;
    shown?: number;
    selected?: string | null;
    filter?: string;
    projects?: ReadonlyArray<string>;
    showPlugins?: boolean;
    working?: boolean;
    /** The closed folders, with the list grouped by project. */
    closed?: ReadonlyArray<string>;
    said?: ReadonlyMap<string, string>;
  } = {},
) =>
  buildRows(
    snapshot,
    input.expanded ?? new Set([SIDEBAR_SETTLED_SECTION_ID]),
    input.shown ?? SIDEBAR_SETTLED_INITIAL_COUNT,
    input.selected ?? null,
    input.filter ?? "",
    input.projects,
    NOW,
    input.showPlugins ?? false,
    undefined,
    input.working ?? false,
    input.closed ? new Set(input.closed) : null,
    undefined,
    input.said,
  );

describe("Sidebar V2 row model", () => {
  it("schedules the next refresh at a snooze wake before the minute tick", () => {
    const nowMs = Date.parse(NOW);
    const wakeAt = nowMs + 5_000;
    expect(
      nextSidebarRefreshAt(
        shell([
          thread("snoozed", "p1", {
            snoozedAt: NOW,
            snoozedUntil: new Date(wakeAt).toISOString(),
          }),
        ]),
        nowMs,
      ),
    ).toBe(wakeAt);
  });

  it("lists a delegated subagent's thread only while it is open", () => {
    const threads = shell([
      thread("parent", "p1"),
      thread("worker", "p1", {
        lineage: {
          rootThreadId: "parent",
          parentThreadId: "parent",
          relationshipToParent: "subagent",
        } as unknown as OrchestrationThreadShell["lineage"],
      }),
    ]);
    const ids = (selected: string | null, filter = "") =>
      build(threads, { selected, filter }).map((row) => row.id as string);
    expect(ids("parent")).toEqual(["parent"]);
    expect(ids("parent", "worker")).toEqual([]);
    expect(ids("worker").sort()).toEqual(["parent", "worker"]);
  });

  it("schedules an idle refresh so relative-time labels stay current", () => {
    const nowMs = Date.parse(NOW) + 12_345;
    expect(nextSidebarRefreshAt(shell([thread("active", "p1")]), nowMs)).toBe(
      Math.floor(nowMs / 60_000) * 60_000 + 60_000,
    );
  });

  it("Given a thread pinned just now, then its age counts from its last message or run", () => {
    const at = (turn: object | null) =>
      build(
        shell([
          thread("pinned", "p1", {
            createdAt: "2026-07-28T07:00:00.000Z",
            latestUserMessageAt: "2026-07-28T08:00:00.000Z",
            latestTurn: turn as OrchestrationThreadShell["latestTurn"],
            pinnedAt: NOW,
            updatedAt: NOW,
          }),
        ]),
      )[0];

    expect(at(null)).toMatchObject({ timestamp: "2026-07-28T08:00:00.000Z" });
    expect(
      at({
        requestedAt: "2026-07-28T08:00:00.000Z",
        startedAt: "2026-07-28T08:00:01.000Z",
        completedAt: "2026-07-28T08:30:00.000Z",
      }),
    ).toMatchObject({ timestamp: "2026-07-28T08:30:00.000Z" });
  });

  it("Given active threads, then it is flat and stable by creation time", () => {
    const rows = build(
      shell([
        thread("older-but-updated", "p1", {
          createdAt: "2026-07-28T09:00:00.000Z",
          updatedAt: "2026-07-28T11:59:00.000Z",
        }),
        thread("newer", "p2", {
          createdAt: "2026-07-28T11:00:00.000Z",
          updatedAt: "2026-07-28T11:00:00.000Z",
        }),
      ]),
    );

    expect(rows.map((row) => row.id)).toEqual(["newer", "older-but-updated"]);
    expect(rows.every((row) => row.kind === "thread")).toBe(true);
    expect(rows[0]).toMatchObject({
      kind: "thread",
      section: "active",
      projectTitle: "Beta",
    });
  });

  it("Given threads the user placed by hand, then they follow the new ones in that order", () => {
    const rows = build(
      shell([
        thread("placed-second", "p1", {
          createdAt: "2026-07-28T11:00:00.000Z",
          activeOrderKey: "b",
        }),
        thread("placed-first", "p2", {
          createdAt: "2026-07-28T09:00:00.000Z",
          activeOrderKey: "a",
        }),
        thread("new", "p1", { createdAt: "2026-07-28T08:00:00.000Z" }),
      ]),
    );
    expect(rows.map((row) => row.id)).toEqual(["new", "placed-first", "placed-second"]);
  });

  it("Given a project scope and search, then both filter the same flat list", () => {
    const snapshot = shell([
      thread("alpha-login", "p1", { title: "Fix login" }),
      thread("alpha-theme", "p1", { title: "Dark theme" }),
      thread("beta-login", "p2", { title: "Login throttle" }),
    ]);

    expect(build(snapshot, { projects: ["p1"] }).map((row) => row.id)).toEqual([
      "alpha-login",
      "alpha-theme",
    ]);
    expect(build(snapshot, { filter: "beta" }).map((row) => row.id)).toEqual(["beta-login"]);
    // Each word may name the thread or its project.
    expect(build(snapshot, { filter: "alpha login" }).map((row) => row.id)).toEqual([
      "alpha-login",
    ]);
  });

  it("Given active, snoozed, and settled threads, then it builds the web shelf order", () => {
    const rows = build(
      shell([
        thread("active", "p1"),
        thread("snoozed", "p1", {
          snoozedAt: "2026-07-28T11:00:00.000Z",
          snoozedUntil: "2026-07-29T12:00:00.000Z",
        }),
        thread("settled", "p2", {
          settledOverride: "settled",
          settledAt: "2026-07-28T11:30:00.000Z",
        }),
      ]),
    );

    expect(rows.map((row) => row.id)).toEqual([
      "active",
      SIDEBAR_SNOOZED_SECTION_ID,
      SIDEBAR_SETTLED_SECTION_ID,
      "settled",
    ]);
    expect(rows[1]).toMatchObject({ kind: "section", expanded: false, count: 1 });
    expect(rows[2]).toMatchObject({ kind: "section", expanded: true, count: 1 });
  });

  it("Given a selected snoozed thread, then a collapsed shelf keeps it visible", () => {
    const rows = build(
      shell([
        thread("snoozed", "p1", {
          snoozedAt: "2026-07-28T11:00:00.000Z",
          snoozedUntil: "2026-07-29T12:00:00.000Z",
        }),
      ]),
      { selected: "snoozed" },
    );

    expect(rows.map((row) => row.id)).toEqual([SIDEBAR_SNOOZED_SECTION_ID, "snoozed"]);
  });

  it("Given more settled threads than the initial tail, then it pages and keeps a deep selection", () => {
    const settled = Array.from({ length: SIDEBAR_SETTLED_INITIAL_COUNT + 3 }, (_, index) =>
      thread(`settled-${index}`, "p1", {
        settledOverride: "settled",
        settledAt: new Date(Date.parse(NOW) - index * 1_000).toISOString(),
      }),
    );
    const rows = build(shell(settled), { selected: "settled-12" });
    const threadRows = rows.filter((row) => row.kind === "thread");

    expect(threadRows).toHaveLength(SIDEBAR_SETTLED_INITIAL_COUNT + 1);
    expect(threadRows.some((row) => row.id === "settled-12")).toBe(true);
    expect(rows.at(-1)).toMatchObject({ kind: "more", hiddenCount: 2 });
  });

  it("Given a long settled shelf, then each show more lists one more page", () => {
    const total = SIDEBAR_SETTLED_INITIAL_COUNT + SIDEBAR_SETTLED_PAGE + 5;
    const settled = Array.from({ length: total }, (_, index) =>
      thread(`settled-${index}`, "p1", {
        settledOverride: "settled",
        settledAt: new Date(Date.parse(NOW) - index * 1_000).toISOString(),
      }),
    );
    const listed = (shown: number) =>
      build(shell(settled), { shown }).filter((row) => row.kind === "thread").length;
    const more = (shown: number) => build(shell(settled), { shown }).at(-1);

    expect(listed(SIDEBAR_SETTLED_INITIAL_COUNT)).toBe(SIDEBAR_SETTLED_INITIAL_COUNT);
    expect(more(SIDEBAR_SETTLED_INITIAL_COUNT)).toMatchObject({
      kind: "more",
      hiddenCount: SIDEBAR_SETTLED_PAGE + 5,
    });
    const second = SIDEBAR_SETTLED_INITIAL_COUNT + SIDEBAR_SETTLED_PAGE;
    expect(listed(second)).toBe(second);
    expect(more(second)).toMatchObject({ kind: "more", hiddenCount: 5 });
    expect(listed(second + SIDEBAR_SETTLED_PAGE)).toBe(total);
    expect(more(second + SIDEBAR_SETTLED_PAGE)?.kind).toBe("thread");
  });

  it("Given settled plugin threads, then the shelf leaves them out unless asked, but search and the selection reach them", () => {
    const settled = (id: string, plugin = false) =>
      thread(id, "p1", {
        settledOverride: "settled",
        settledAt: "2026-07-28T11:00:00.000Z",
        ...(plugin ? { plugin: { id: "code-review", kind: "review", listed: true } } : {}),
      });
    const snapshot = shell([
      settled("mine"),
      settled("review", true),
      thread("open-review", "p1", { plugin: { id: "code-review", kind: "review", listed: true } }),
    ]);
    const shelf = (input: Parameters<typeof build>[1]) => {
      const rows = build(snapshot, input);
      const header = rows.find((row) => row.kind === "section" && row.section === "settled");
      const ids = rows.flatMap((row) =>
        row.kind === "thread" && row.section === "settled" ? [row.id] : [],
      );
      return { count: header?.kind === "section" ? header.count : 0, ids };
    };

    expect(shelf({})).toEqual({ count: 1, ids: ["mine"] });
    expect(shelf({ showPlugins: true })).toEqual({ count: 2, ids: ["mine", "review"] });
    expect(shelf({ filter: "review" })).toEqual({ count: 1, ids: ["review"] });
    expect(shelf({ selected: "review" }).ids).toContain("review");
    // Only settled ones: an active plugin thread stays where it is.
    expect(build(snapshot, {}).some((row) => row.id === "open-review")).toBe(true);
  });
});

describe("settled threads the shell left out", () => {
  const leftOut = [
    { projectId: "p1", plugin: false, count: 30 },
    { projectId: "p1", plugin: true, count: 400 },
    { projectId: "p2", plugin: false, count: 5 },
  ];
  const snapshot = {
    ...shell([thread("s1", "p1", { settledOverride: "settled", settledAt: NOW })]),
    settledLeftOut: leftOut,
  } as unknown as OrchestrationShellSnapshot;
  const shelf = (input: Parameters<typeof build>[1], from = snapshot) => {
    const rows = build(from, input);
    const header = rows.find((row) => row.kind === "section" && row.section === "settled");
    const more = rows.at(-1);
    return [
      header?.kind === "section" ? header.count : 0,
      more?.kind === "more" ? more.hiddenCount : 0,
    ];
  };

  it("are counted, and offered, with those listed", () => {
    expect(shelf({})).toEqual([36, 35]);
    expect(shelf({ projects: ["p2"] })).toEqual([5, 5]);
    expect(shelf({ showPlugins: true })).toEqual([436, 435]);
    expect(shelf({}, { ...snapshot, threads: [] })).toEqual([35, 35]);
  });

  it("count under a filter only when it names their project", () => {
    expect(shelf({ filter: "alpha" })).toEqual([431, 430]);
    expect(shelf({ filter: "nothing like it" })).toEqual([0, 0]);
  });
});

describe("threads found by what was said in them", () => {
  const rowsFor = (filter: string, said: ReadonlyMap<string, string>) => {
    const threads = [
      thread("named", "p1", { title: "Rate limits" }),
      thread("older", "p1", { title: "Cart" }),
      thread("newer", "p1", { title: "Tax" }),
      thread("gone", "p1", { title: "Old", archivedAt: NOW }),
    ];
    return build(shell(threads), { filter, said });
  };

  it("are listed once, below the ones the filter names, as the MC orders them", () => {
    const said = new Map(
      ["gone", "newer", "named", "older", "unknown"].map((id) => [id, `in ${id}`]),
    );
    const rows = rowsFor("rate", said);
    expect(rows.map(({ kind, id }) => `${kind} ${id}`)).toEqual([
      "thread named",
      `section ${SIDEBAR_MESSAGES_SECTION_ID}`,
      "thread newer",
      "thread older",
    ]);
    expect(rows[1]).toMatchObject({ title: "In messages", count: 2, expanded: true });
    expect(rows[2]).toMatchObject({ section: "messages", said: "in newer" });
  });

  it("have no heading when the filter names them all", () => {
    expect(rowsFor("rate", new Map([["named", "in named"]])).map(({ id }) => id)).toEqual([
      "named",
    ]);
  });
});

describe("selection and row heights", () => {
  const activeRow = (id: string): Extract<Row, { kind: "thread" }> => ({
    kind: "thread",
    id,
    thread: thread(id, "p1"),
    section: "active",
    projectTitle: "Alpha",
    timestamp: NOW,
  });

  it("Given matching selection identity, then selectionEquals is true", () => {
    expect(selectionEquals({ kind: "thread", id: "t1" }, activeRow("t1"))).toBe(true);
  });

  it("Given an active card, then it has room for metadata while shelf rows stay compact", () => {
    expect(rowHeight(activeRow("t1"))).toBe(3);
    expect(rowHeight({ ...activeRow("t2"), section: "settled" })).toBe(1);
    expect(
      rowHeight({
        kind: "section",
        id: SIDEBAR_SETTLED_SECTION_ID,
        section: "settled",
        title: "Settled",
        count: 1,
        expanded: true,
      }),
    ).toBe(1);
  });

  describe("the Working section", () => {
    const running = { session: { status: "running" } } as Partial<OrchestrationThreadShell>;
    const ids = (rows: readonly Row[]) =>
      rows.map((row) =>
        row.kind === "thread" ? `${row.section}:${row.id}` : `${row.kind}:${row.id}`,
      );
    const opened = new Set([SIDEBAR_WORKING_SECTION_ID]);

    it("lists a running thread there, above the inbox, folded until opened", () => {
      const threads = [thread("idle", "p1"), thread("busy", "p1", running)];
      expect(ids(build(shell(threads), { working: true }))).toEqual([
        `section:${SIDEBAR_WORKING_SECTION_ID}`,
        "active:idle",
      ]);
      expect(ids(build(shell(threads), { working: true, expanded: opened }))).toEqual([
        `section:${SIDEBAR_WORKING_SECTION_ID}`,
        "working:busy",
        "active:idle",
      ]);
    });

    it("counts the threads that use a lot only while they are out of sight in it", () => {
      const heavyUse = { memory: { usedBytes: 9, limitBytes: 10 } } as never;
      const threads = shell([
        thread("calm", "p1", running),
        thread("heavy", "p1", { ...running, heavyUse }),
        thread("open", "p1", { ...running, heavyUse }),
      ]);
      const heavy = (input: Parameters<typeof build>[1]) =>
        (build(threads, { working: true, ...input })[0] as { heavy?: number }).heavy;
      expect(heavy({})).toBe(2);
      // The open thread stays listed under the closed group, and says so itself.
      expect(heavy({ selected: "open" })).toBe(1);
      expect(heavy({ expanded: opened })).toBeUndefined();
      const folder = (closed: string[]) =>
        build(threads, { closed }).find((row) => row.kind === "folder") as { heavy?: number };
      expect(folder(["p1"]).heavy).toBe(2);
      expect(folder([]).heavy).toBeUndefined();
    });

    it("keeps every thread in the inbox while the section is off", () => {
      const threads = [thread("idle", "p1"), thread("busy", "p1", running)];
      expect(ids(build(shell(threads), { working: false }))).toEqual([
        "active:busy",
        "active:idle",
      ]);
    });

    it("holds a finished thread the MC says waits on background work, and not one that asks for input", () => {
      const waiting = {
        session: { status: "ready" },
        backgroundLiveness: "working",
      } as Partial<OrchestrationThreadShell>;
      const threads = [
        thread("waits", "p1", waiting),
        thread("asks", "p1", { ...waiting, hasPendingUserInput: true }),
        thread("done", "p1", { session: { status: "ready" } } as Partial<OrchestrationThreadShell>),
      ];
      const sections = Object.fromEntries(
        build(shell(threads), { working: true, expanded: opened }).flatMap((row) =>
          row.kind === "thread" ? [[row.id, row.section]] : [],
        ),
      );
      expect(sections).toEqual({ waits: "working", asks: "active", done: "active" });
    });

    it("orders by the user's last message, not by a wake or a run, newest first", () => {
      const threads = [
        thread("old", "p1", {
          ...running,
          latestUserAuthoredMessageAt: "2026-07-28T11:00:00.000Z",
          latestUserMessageAt: "2026-07-28T11:59:00.000Z",
        }),
        thread("new", "p1", {
          ...running,
          latestUserAuthoredMessageAt: "2026-07-28T11:30:00.000Z",
          latestUserMessageAt: "2026-07-28T11:30:00.000Z",
        }),
        // An MC that does not say which messages the user typed leaves the latest message.
        thread("legacy", "p1", { ...running, latestUserMessageAt: "2026-07-28T11:45:00.000Z" }),
      ];
      expect(ids(build(shell(threads), { working: true, expanded: opened }))).toEqual([
        `section:${SIDEBAR_WORKING_SECTION_ID}`,
        "working:legacy",
        "working:new",
        "working:old",
      ]);
    });

    it("opens for a search and shows a selected thread while folded", () => {
      const threads = [thread("busy", "p1", running)];
      expect(ids(build(shell(threads), { working: true, filter: "busy" }))).toEqual([
        `section:${SIDEBAR_WORKING_SECTION_ID}`,
        "working:busy",
      ]);
      expect(ids(build(shell(threads), { working: true, selected: "busy" }))).toEqual([
        `section:${SIDEBAR_WORKING_SECTION_ID}`,
        "working:busy",
      ]);
    });

    it("draws a Working thread as a card", () => {
      const row = build(shell([thread("busy", "p1", running)]), {
        working: true,
        expanded: opened,
      }).find((entry) => entry.kind === "thread")!;
      expect(rowHeight(row)).toBe(3);
    });
  });
});

describe("onBranch", () => {
  it("finds a temporary branch by its hex, not by the beginning all of them share", () => {
    const uuid = "hal-c2/0a1b2c3d-0000-4000-8000-000000000001";
    for (const branch of ["t3-abcd1234", "hal-c2/abcd1234", "hal-c2-abcd1234"]) {
      const start = branch.slice(0, -8);
      for (const word of [start.slice(0, -1), start, "t", "cd12", `${start}ff`])
        expect([branch, word, onBranch(branch, word)]).toEqual([branch, word, false]);
      for (const word of ["abcd", `${start}ab`, branch])
        expect([branch, word, onBranch(branch, word)]).toEqual([branch, word, true]);
    }
    expect(onBranch(uuid, "0a1b2c3d-0000")).toBe(true);
    expect(onBranch(uuid, "hal-c2")).toBe(false);
  });

  it("finds any other branch by a part of its name", () => {
    expect(onBranch("feat/T3-import", "t3")).toBe(true);
    expect(onBranch("t3-abcd1234-more", "t3")).toBe(true);
    expect(onBranch("main", "t3")).toBe(false);
    expect(onBranch(null, "main")).toBe(false);
  });
});

describe("isWorking", () => {
  it("keeps a thread its agent waits on in the Working section while its dot reads Waiting", () => {
    // What the adapter makes of a finished turn held by a task it delegated (desktop: sidebar_model.rs).
    const held = thread("t1", "p1", {
      session: { status: "ready" } as never,
      waitingOnBackground: true,
      backgroundLiveness: "working",
    });
    expect(isWorking(held)).toBe(true);
  });
});

describe("Sidebar grouped by project", () => {
  const project = (id: string, input: object = {}) => ({ id, title: id, ...input });
  const grouped = (projects: object[], threads: OrchestrationThreadShell[]) =>
    ({ projects, threads }) as unknown as OrchestrationShellSnapshot;
  /** The list as text: "shop(2)" an open folder, "shop[2]" a closed one, "  t" a thread in one. */
  const outline = (rows: Row[]) =>
    rows.map((row) => {
      if (row.kind === "folder")
        return row.expanded ? `${row.title}(${row.count})` : `${row.title}[${row.count}]`;
      if (row.kind === "thread") return `${row.folder ? "  " : ""}${row.id}`;
      return row.id;
    });
  const running = { session: { status: "running" } } as Partial<OrchestrationThreadShell>;

  it("lists pinned threads, a folder per project in the user's order, then the shelves", () => {
    const list = grouped(
      [project("shop"), project("docs"), project("idle")],
      [
        thread("docs-1", "docs"),
        thread("shop-1", "shop"),
        thread("pin-b", "docs", { pinnedAt: NOW, pinOrderKey: "b" } as never),
        thread("pin-a", "shop", { pinnedAt: NOW, pinOrderKey: "a" } as never),
        thread("busy", "docs", {
          ...running,
          latestUserMessageAt: "2026-07-28T11:00:00.000Z",
        }),
        thread("done", "idle", { settledOverride: "settled" }),
        thread("asleep", "shop", { snoozedAt: NOW, snoozedUntil: "2026-07-29T12:00:00.000Z" }),
      ],
    );
    expect(outline(build(list, { closed: [], working: true }))).toEqual([
      "pin-a",
      "pin-b",
      "shop(1)",
      "  shop-1",
      "docs(2)",
      "  busy",
      "  docs-1",
      SIDEBAR_SNOOZED_SECTION_ID,
      SIDEBAR_SETTLED_SECTION_ID,
      "done",
    ]);
  });

  it("orders the projects by the last message or the newest thread, on whichever machine", () => {
    const at = (hour: number) => `2026-07-28T${String(hour).padStart(2, "0")}:00:00.000Z`;
    const dates = { createdAt: at(1), updatedAt: at(1) };
    const shop = { ...dates, repositoryIdentity: { canonicalKey: "git/shop" } };
    const list = grouped(
      [
        project("empty", { ...dates, createdAt: at(6), updatedAt: at(4) }),
        project("shop", shop),
        project("docs", dates),
        project("shop-far", shop),
      ],
      [
        thread("docs-1", "docs", { createdAt: at(5), latestUserMessageAt: at(5) }),
        thread("shop-1", "shop", { createdAt: at(2), latestUserMessageAt: at(2) }),
        thread("shop-2", "shop-far", { createdAt: at(3), latestUserMessageAt: at(8) }),
        // Neither a subagent's thread nor an archived one moves its project.
        thread("sub", "docs", {
          createdAt: at(9),
          lineage: { relationshipToParent: "subagent" } as never,
        }),
        thread("gone", "docs", { createdAt: at(9), archivedAt: at(10) }),
      ],
    );
    const ids = (order: Parameters<typeof orderProjects>[1]) =>
      orderProjects(list, order).map(({ id }) => id as string);
    expect(ids("updated_at")).toEqual(["shop", "shop-far", "docs", "empty"]);
    expect(ids("created_at")).toEqual(["empty", "docs", "shop", "shop-far"]);
    expect(ids("manual")).toEqual(["empty", "shop", "docs", "shop-far"]);
  });

  it("keeps the folder of a pinned project with nothing in it, and puts archived ones last", () => {
    const list = grouped(
      [
        project("old", { archivedAt: NOW }),
        project("gone", { archivedAt: NOW, pinnedAt: NOW }),
        project("shop"),
        project("web", { pinnedAt: NOW }),
      ],
      [thread("old-1", "old"), thread("shop-1", "shop")],
    );
    expect(outline(build(list, { closed: [] }))).toEqual([
      "web(0)",
      "shop(1)",
      "  shop-1",
      "old(1)",
      "  old-1",
    ]);
  });

  it("has a folder for each project of the filter, empty ones too", () => {
    const list = grouped(
      [project("shop"), project("docs"), project("web", { pinnedAt: NOW })],
      [thread("shop-1", "shop")],
    );
    expect(outline(build(list, { closed: [], projects: ["docs", "shop"] }))).toEqual([
      "shop(1)",
      "  shop-1",
      "docs(0)",
    ]);
  });

  it("puts a project's checkouts in one folder, closed when any of them was", () => {
    const repositoryIdentity = { canonicalKey: "shop" };
    const list = grouped(
      [
        project("a", { title: "shop", machine: "laptop", machineId: "1", repositoryIdentity }),
        project("b", { title: "shop", machine: "server", machineId: "2", repositoryIdentity }),
      ],
      [thread("here", "a"), thread("there", "b")],
    );
    expect(outline(build(list, { closed: [] }))).toEqual(["shop(2)", "  here", "  there"]);
    expect(outline(build(list, { closed: ["b"] }))).toEqual(["shop[2]"]);
  });

  it("closes a folder but for the open thread, and says what needs the user in it", () => {
    const list = grouped(
      [project("shop")],
      [thread("one", "shop"), thread("two", "shop", { hasPendingApprovals: true })],
    );
    expect(outline(build(list, { closed: ["shop"], selected: "one" }))).toEqual([
      "shop[2]",
      "  one",
    ]);
    const [folder] = build(list, { closed: ["shop"] });
    expect(folder).toMatchObject({ kind: "folder", status: { key: "pending-approval" } });
  });

  it("opens every folder with a match while searching, and shows no empty one", () => {
    const list = grouped(
      [project("shop"), project("docs"), project("web", { pinnedAt: NOW })],
      [thread("fix cart", "shop"), thread("tidy", "shop"), thread("write", "docs")],
    );
    expect(outline(build(list, { closed: ["shop"], filter: "cart" }))).toEqual([
      "shop(1)",
      "  fix cart",
    ]);
  });

  it("still lists a thread whose project is not known", () => {
    const list = grouped([project("shop")], [thread("lost", "elsewhere")]);
    expect(outline(build(list, { closed: [] }))).toEqual(["elsewhere(1)", "  lost"]);
  });

  it("orders a folder by the user's last message, whatever the agents do", () => {
    const at = (hour: number) => `2026-07-28T${hour}:00:00.000Z`;
    const list = grouped(
      [project("shop")],
      [
        thread("alpha", "shop", { latestUserAuthoredMessageAt: at(11) } as never),
        thread("bravo", "shop", {
          latestUserAuthoredMessageAt: at(10),
          latestUserMessageAt: at(12),
        } as never),
      ],
    );
    expect(outline(build(list, { closed: [] }))).toEqual(["shop(2)", "  alpha", "  bravo"]);
  });

  it("draws a folder and its threads on one line each", () => {
    const list = grouped(
      [project("shop")],
      [thread("one", "shop"), thread("pin", "shop", { pinnedAt: NOW })],
    );
    expect(build(list, { closed: [] }).map((row) => [row.id, rowHeight(row)])).toEqual([
      ["pin", 3],
      ["shop", 1],
      ["one", 1],
    ]);
  });
});
