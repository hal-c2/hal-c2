import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { agentImportSection, selectedByDefault } from "./agentImport.ts";
import type { Machine } from "./shared.ts";

const NOW = Date.parse("2026-06-01T00:00:00Z");

const machine = (id: string, label: string, local: boolean): Machine => ({
  id,
  label,
  local,
  online: true,
  version: null,
  capabilities: null,
  host: null,
});

const project = (path: string, over: Record<string, unknown> = {}) => ({
  path,
  title: path.slice(1),
  threadCount: 4,
  lastActiveAt: "2026-05-30T00:00:00Z",
  sources: ["claudeAgent"],
  git: { branch: "main" },
  ...over,
});

type Answer = (payload: any, environmentId: string | undefined) => unknown;

/** The page over a scripted MC: `answers` are its replies by method. */
function setup(
  answers: Record<string, Answer>,
  options: {
    machines?: Machine[] | (() => Promise<Machine[]>);
    scopes?: string[] | (() => Promise<string[]>);
  } = {},
) {
  const calls: Array<{ method: string; payload: any; environmentId: string | undefined }> = [];
  const pending: Array<Promise<unknown>> = [];
  const statuses: Array<{ text: string; tone: unknown }> = [];
  const { machines = [machine("a", "desk", true)], scopes } = options;
  const host = {
    client: {
      mcCall: async (method: string, payload: unknown, environmentId?: string) => {
        calls.push({ method, payload, environmentId });
        return answers[method]?.(payload, environmentId);
      },
      ...(scopes
        ? { getSessionScopes: typeof scopes === "function" ? scopes : async () => scopes }
        : {}),
    },
    machines: typeof machines === "function" ? machines : async () => machines,
    refresh: () => {},
    status: (text: string, tone: unknown) => statuses.push({ text, tone }),
    now: () => NOW,
    track: <T>(promise: Promise<T>) => {
      pending.push(promise);
      return promise;
    },
  } as unknown as SectionHost;
  const section: SettingsSection = agentImportSection(host);

  const settled = async () => {
    for (let at = 0; at < pending.length; at += 1) await pending[at];
  };
  const items = () => section.page().items;
  const text = () =>
    items()
      .map((item: SectionItem) =>
        item.kind === "row"
          ? `${item.label} ${item.value ?? ""}`
          : item.kind === "blank"
            ? ""
            : item.text,
      )
      .join("\n");
  const run = async (label: string) => {
    const row = items().find((item) => item.kind === "row" && item.label.startsWith(label));
    if (row?.kind !== "row" || !row.run) throw new Error(`no row "${label}" in:\n${text()}`);
    row.run();
    await settled();
  };
  const open = async () => {
    section.open(undefined);
    await settled();
  };
  const machinesChanged = async () => {
    section.machinesChanged!();
    await settled();
  };
  const count = (method: string) => calls.filter((call) => call.method === method).length;
  const imported = () =>
    calls.filter((call) => call.method === "agentSessions.import").map((c) => c.payload.projectId);
  return { section, open, run, text, calls, count, imported, machinesChanged, answers, statuses };
}

/** Lets what is already answered be heard, without waiting for what is not. */
const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

/** Reads that answer only when the test says, in the order they were asked. */
function held<T>() {
  const answers: Array<(value: T) => void> = [];
  const read = () => new Promise<T>((resolve) => answers.push(resolve));
  return { read, answers };
}

const scanOf =
  (...candidates: ReturnType<typeof project>[]): Answer =>
  () => ({ candidates });

describe("agent session import page", () => {
  test("ticks only recently used git repositories with real work", () => {
    const ticked = (over: Record<string, unknown>) =>
      selectedByDefault(project("/a", over) as never, NOW);
    expect(ticked({})).toBe(true);
    expect(ticked({ git: null })).toBe(false);
    expect(ticked({ threadCount: 2 })).toBe(false);
    expect(ticked({ lastActiveAt: "2026-04-01T00:00:00Z" })).toBe(false);
  });

  test("says nothing was found, and on which machine", async () => {
    const page = setup({ "agentSessions.scan": scanOf() });
    await page.open();
    expect(page.text()).toContain("No Claude Code, Codex or Pi projects found on desk.");
  });

  test("shows the MC's reason for a failed scan and tries again", async () => {
    let fail = true;
    const page = setup({
      "agentSessions.scan": () => {
        if (fail) throw new Error("home is unreadable");
        return { candidates: [] };
      },
    });
    await page.open();
    expect(page.text()).toContain("Could not check desk: home is unreadable");
    fail = false;
    await page.run("Try again");
    expect(page.text()).toContain("No Claude Code, Codex or Pi projects found on desk.");
  });

  test("scans and imports on the machine chosen", async () => {
    const page = setup(
      {
        "agentSessions.scan": scanOf(project("/app", { projectId: "p1" })),
        "agentSessions.import": () => ({ importedCount: 1, createdCount: 1, skippedCount: 0 }),
      },
      { machines: [machine("a", "desk", true), machine("b", "laptop", false)] },
    );
    await page.open();
    await page.run("Machine");
    expect(page.text()).toContain("Projects on laptop");
    await page.run("Import 1 project");
    expect(page.calls.at(-1)).toMatchObject({
      method: "agentSessions.import",
      environmentId: "b",
    });
  });

  test("claims neither success nor failure when the connection drops, and finishes the rest", async () => {
    let drop = true;
    const page = setup({
      "agentSessions.scan": scanOf(
        project("/one", { projectId: "p1", threadCount: 1 }),
        project("/two", { projectId: "p2", threadCount: 1 }),
        project("/three", { projectId: "p3", threadCount: 1 }),
      ),
      "agentSessions.import": ({ projectId }) => {
        if (drop && projectId === "p2") throw new Error("disconnected");
        return { importedCount: 1, createdCount: 1, skippedCount: 0 };
      },
    });
    await page.open();
    // Ticked out of list order: what is left is told by the run, not by the ticks.
    for (const title of ["three", "two", "one"]) await page.run(`[ ] ${title}`);
    await page.run("Import 3 projects");
    expect(page.text()).toContain("does not know whether that import finished");
    expect(page.text()).not.toContain("could not be imported");
    drop = false;
    const before = page.count("agentSessions.import");
    await page.run("Try again");
    const retried = page.calls
      .filter((call) => call.method === "agentSessions.import")
      .slice(before)
      .map((call) => call.payload.projectId);
    expect(retried).toEqual(["p2", "p3"]);
  });

  test("leaving during an import and coming back starts no second one", async () => {
    let finish = (_result: unknown) => {};
    const page = setup({
      "agentSessions.scan": scanOf(project("/app", { projectId: "p1" })),
      "agentSessions.import": () => new Promise((resolve) => (finish = resolve)),
    });
    await page.open();
    void page.run("Import 1 project");
    void page.open();
    await Promise.resolve();
    expect(page.text()).toContain("Importing 1 of 1 from desk: app…");
    expect(page.count("agentSessions.scan")).toBe(1);
    expect(page.count("agentSessions.import")).toBe(1);
    finish({ importedCount: 1, createdCount: 1, skippedCount: 0 });
  });

  // Two projects ticked by default, of which the user unticks one.
  const two = scanOf(project("/one", { projectId: "p1" }), project("/two", { projectId: "p2" }));
  const imports: Answer = () => ({ importedCount: 1, createdCount: 1, skippedCount: 0 });

  test("keeps the ticks when a machine comes, on reopening, and over a switch and back", async () => {
    const machines = [machine("a", "desk", true)];
    const page = setup(
      { "agentSessions.scan": two, "agentSessions.import": imports },
      { machines },
    );
    await page.open();
    await page.run("[x] one");

    machines.push(machine("b", "laptop", false));
    await page.machinesChanged();
    expect(page.text()).toContain("[ ] one");
    expect(page.count("agentSessions.scan")).toBe(1);

    await page.open();
    expect(page.text()).toContain("[ ] one");

    await page.run("Machine");
    await page.run("Machine");
    expect(page.text()).toContain("Projects on desk");
    expect(page.text()).toContain("[ ] one");

    await page.run("Scan again");
    expect(page.text()).toContain("[x] one");
  });

  test("falls back to the local machine when the chosen one leaves", async () => {
    const machines = [machine("a", "desk", true), machine("b", "laptop", false)];
    const page = setup({ "agentSessions.scan": two }, { machines });
    await page.open();
    await page.run("Machine");
    machines.pop();
    await page.machinesChanged();
    expect(page.text()).toContain("Projects on desk");
  });

  test("scans again when a machine change finds the last scan failed", async () => {
    let fail = true;
    const page = setup({
      "agentSessions.scan": (payload, environmentId) => {
        if (fail) throw new Error("not connected");
        return two(payload, environmentId);
      },
    });
    await page.open();
    fail = false;
    await page.machinesChanged();
    expect(page.text()).toContain("Projects on desk");
  });

  /** An import of two of three projects that the connection cut at the first of them. */
  const dropped = async () => {
    const link = { down: false };
    const page = setup({
      "agentSessions.scan": scanOf(
        project("/one", { projectId: "p1" }),
        project("/two", { projectId: "p2" }),
        project("/three", { projectId: "p3" }),
      ),
      "agentSessions.import": () => {
        if (link.down) throw new Error("disconnected");
        return { importedCount: 1, createdCount: 1, skippedCount: 0 };
      },
    });
    const scan = page.answers["agentSessions.scan"]!;
    page.answers["agentSessions.scan"] = (payload, environmentId) => {
      if (link.down) throw new Error("not connected");
      return scan(payload, environmentId);
    };
    await page.open();
    await page.run("[x] one");
    link.down = true;
    await page.run("Import 2 projects");
    return { page, link };
  };

  test("imports what was left once a retry gets through, however many failed", async () => {
    const { page, link } = await dropped();
    await page.run("Try again");
    // Leaving and coming back, or a machine changing, neither drops nor runs it.
    await page.open();
    await page.machinesChanged();
    await page.run("Try again");
    expect(page.text()).toContain("Could not check desk: not connected");

    link.down = false;
    await page.open();
    await page.machinesChanged();
    expect(page.imported()).toEqual(["p2"]);
    await page.run("Try again");
    expect(page.imported()).toEqual(["p2", "p2", "p3"]);
  });

  test("Scan again drops what a failed retry had left", async () => {
    const { page, link } = await dropped();
    await page.run("Try again");
    link.down = false;
    await page.run("Scan again");
    expect(page.text()).toContain("[x] one");
    expect(page.imported()).toEqual(["p2"]);
  });

  test("names the projects refused before the connection dropped", async () => {
    const page = setup({
      "agentSessions.scan": scanOf(
        project("/one", { projectId: "p1" }),
        project("/two", { projectId: "p2" }),
      ),
      "agentSessions.import": ({ projectId }) => {
        throw new Error(projectId === "p1" ? "folder moved" : "disconnected");
      },
    });
    await page.open();
    await page.run("Import 2 projects");
    expect(page.text()).toContain("one: folder moved");
    expect(page.text()).not.toContain("two: disconnected");
  });

  test("says up front that a read-only session cannot import", async () => {
    const page = setup(
      { "agentSessions.scan": scanOf(project("/app")) },
      { scopes: ["orchestration:read"] },
    );
    await page.open();
    expect(page.text()).toContain("Read only: importing needs");
    expect(page.text()).not.toContain("Import 1 project");
    expect(page.text()).not.toContain("[x]");
  });

  test("a session that may not add projects imports only into the ones there are", async () => {
    const page = setup(
      { "agentSessions.scan": scanOf(project("/new"), project("/old", { projectId: "p1" })) },
      { scopes: ["orchestration:read", "orchestration:operate"] },
    );
    await page.open();
    expect(page.text()).toContain("adding one needs terminal:operate on desk");
    await page.run("Select all");
    expect(page.text()).toContain("[x] old");
    expect(page.text()).toContain("Import 1 project");
    expect(page.text()).not.toContain("] new");
  });

  test("says when the scan stopped at its limit", async () => {
    const page = setup({
      "agentSessions.scan": () => ({ candidates: [project("/app")], truncated: true }),
    });
    await page.open();
    expect(page.text()).toContain("Scan limit reached.");
  });

  test("says a machine is offline without asking it", async () => {
    const page = setup(
      { "agentSessions.scan": two },
      { machines: [{ ...machine("a", "desk", true), online: false }] },
    );
    await page.open();
    expect(page.text()).toContain("desk is offline.");
    expect(page.count("agentSessions.scan")).toBe(0);
  });

  test("does not call threads new or already imported when the MC does not say", async () => {
    const page = setup({
      "agentSessions.scan": scanOf(project("/app", { projectId: "p1" })),
      "agentSessions.import": () => ({ importedCount: 3, skippedCount: 0 }),
    });
    await page.open();
    await page.run("Import 1 project");
    expect(page.text()).toContain("3 sessions are threads in HAL-C2.");
    expect(page.text()).not.toContain("new thread");
    expect(page.text()).not.toContain("already imported");
    expect(page.statuses.at(-1)).toEqual({
      text: "3 sessions are threads in HAL-C2.",
      tone: "success",
    });
  });

  test("counts apart the projects whose MC says which threads are new", async () => {
    const page = setup({
      "agentSessions.scan": scanOf(
        project("/one", { projectId: "p1" }),
        project("/two", { projectId: "p2" }),
      ),
      "agentSessions.import": ({ projectId }) =>
        projectId === "p1"
          ? { importedCount: 2, createdCount: 0, skippedCount: 0 }
          : { importedCount: 3, skippedCount: 0 },
    });
    await page.open();
    await page.run("Import 2 projects");
    expect(page.text()).toContain("2 sessions were already imported.");
    expect(page.text()).toContain("3 other sessions are threads in HAL-C2.");
    expect(page.text()).not.toContain("Everything was already imported");
  });

  /** A drop during the first of two imports, then a scan that returns only the first. */
  const lostSight = async (truncated: boolean) => {
    const link = { down: false };
    let found = [project("/one", { projectId: "p1" }), project("/two", { projectId: "p2" })];
    const page = setup({
      "agentSessions.scan": () => ({ candidates: found, truncated }),
      "agentSessions.import": () => {
        if (link.down) throw new Error("disconnected");
        return { importedCount: 1, createdCount: 1, skippedCount: 0 };
      },
    });
    await page.open();
    link.down = true;
    await page.run("Import 2 projects");
    link.down = false;
    const all = found;
    found = all.slice(0, 1);
    await page.run("Try again");
    const comeBack = () => (found = all);
    return { page, comeBack };
  };

  test("keeps a project a truncated scan left out among what a retry covers", async () => {
    const { page, comeBack } = await lostSight(true);
    expect(page.text()).toContain("two: not found, and the scan stopped at its limit.");
    expect(page.statuses.at(-1)?.tone).toBe("error");
    // Still left out: nothing to run, and nothing claimed.
    await page.run("Try again");
    expect(page.text()).toContain("two: not found, and the scan stopped at its limit.");
    expect(page.text()).not.toContain("There were no sessions to import.");
    expect(page.statuses.at(-1)?.tone).toBe("error");
    comeBack();
    await page.run("Try again");
    expect(page.imported()).toEqual(["p1", "p1", "p2"]);
  });

  test("says a project a complete scan does not list was not found, with no retry", async () => {
    const { page } = await lostSight(false);
    expect(page.text()).toContain("two: not found on desk.");
    expect(page.text()).toContain("Imported 1 new thread.");
    expect(page.text()).not.toContain("Try again");
    expect(page.statuses.at(-1)?.tone).toBe("error");
    await page.run("Scan again");
    expect(page.text()).not.toContain("two");
  });

  test("shows the machines and scans without waiting for the scopes", async () => {
    const scopes = held<string[]>();
    const page = setup(
      {
        "agentSessions.scan": scanOf(
          project("/new"),
          project("/old", { projectId: "p1" }),
          project("/kept", { projectId: "p2" }),
        ),
      },
      { scopes: scopes.read },
    );
    page.section.open(undefined);
    await flush();
    expect(page.text()).toContain("[x] new");
    const untick = page.section
      .page()
      .items.find((item) => item.kind === "row" && item.label === "[x] old");
    if (untick?.kind === "row") untick.run!();

    scopes.answers[0]!(["orchestration:read", "orchestration:operate"]);
    await flush();
    expect(page.text()).toContain("Import 1 project");
    expect(page.text()).toContain("[ ] old");
    expect(page.text()).toContain("[x] kept");
  });

  test("keeps the newer machine list and scopes when an older read answers last", async () => {
    const machines = held<Machine[]>();
    const scopes = held<string[]>();
    const page = setup(
      { "agentSessions.scan": scanOf(project("/app", { projectId: "p1" })) },
      { machines: machines.read, scopes: scopes.read },
    );
    page.section.open(undefined);
    page.section.open(undefined);
    page.section.machinesChanged!();
    machines.answers[2]!([machine("a", "newest", true)]);
    scopes.answers[1]!(["orchestration:read"]);
    await flush();
    machines.answers[0]!([machine("a", "oldest", true)]);
    machines.answers[1]!([machine("a", "older", true)]);
    scopes.answers[0]!(["orchestration:operate"]);
    await flush();
    expect(page.text()).toContain("Machine newest");
    expect(page.text()).toContain("Read only");
  });

  const runnable = (page: ReturnType<typeof setup>) =>
    page.section.page().items.flatMap((item) => (item.kind === "row" && item.run ? [item.id] : []));

  test("keeps the report on screen when the machine goes offline", async () => {
    const machines = [machine("a", "desk", true)];
    const page = setup(
      {
        "agentSessions.scan": scanOf(
          project("/one", { projectId: "p1" }),
          project("/two", { projectId: "p2" }),
        ),
        "agentSessions.import": ({ projectId }) => {
          if (projectId === "p2") throw new Error("disconnected");
          return { importedCount: 1, createdCount: 1, skippedCount: 0 };
        },
      },
      { machines },
    );
    await page.open();
    await page.run("Import 2 projects");
    machines[0] = { ...machines[0]!, online: false };
    await page.machinesChanged();
    expect(page.text()).toContain("desk is offline.");
    expect(page.text()).toContain("does not know whether that import finished");
    expect(page.text()).toContain("Imported 1 new thread.");
    expect(page.text()).toContain("Try again");
    expect(page.text()).toContain("Scan again");
    expect(runnable(page)).toEqual([]);
    machines[0] = { ...machines[0]!, online: true };
    await page.machinesChanged();
    expect(runnable(page)).toContain("retry");
  });

  test("does not say a running import goes on while its machine is offline", async () => {
    const machines = [machine("a", "desk", true)];
    const page = setup(
      {
        "agentSessions.scan": scanOf(project("/app", { projectId: "p1" })),
        "agentSessions.import": () => new Promise(() => {}),
      },
      { machines },
    );
    await page.open();
    void page.run("Import 1 project");
    machines[0] = { ...machines[0]!, online: false };
    page.section.machinesChanged!();
    await flush();
    expect(page.text()).toContain("desk is offline.");
    expect(page.text()).toContain("Still waiting to hear about app, 1 of 1.");
    expect(page.text()).not.toContain("the import goes on");
  });

  for (const method of ["projects.mutate", "agentSessions.import"]) {
    test(`does not know how it went when ${method} times out`, async () => {
      let late = true;
      const answer =
        (result: unknown): Answer =>
        () => {
          if (late) throw new Error(`${method} timed out`);
          return result;
        };
      const page = setup({
        "agentSessions.scan": scanOf(project("/one"), project("/two")),
        "projects.mutate": () => ({}),
        "agentSessions.import": () => ({ importedCount: 1, createdCount: 1, skippedCount: 0 }),
      });
      page.answers[method] = answer({ importedCount: 1, createdCount: 1, skippedCount: 0 });
      await page.open();
      await page.run("Import 2 projects");
      expect(page.text()).toContain("desk did not answer in time while importing one.");
      expect(page.text()).toContain("does not know whether that import finished");
      expect(page.count(method)).toBe(1);
      late = false;
      await page.run("Try again");
      expect(page.text()).toContain("Imported 2 new threads.");
    });
  }
});
