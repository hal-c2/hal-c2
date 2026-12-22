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
  options: { machines?: Machine[]; scopes?: string[] } = {},
) {
  const calls: Array<{ method: string; payload: any; environmentId: string | undefined }> = [];
  const pending: Array<Promise<unknown>> = [];
  const host = {
    client: {
      mcCall: async (method: string, payload: unknown, environmentId?: string) => {
        calls.push({ method, payload, environmentId });
        return answers[method]?.(payload, environmentId);
      },
      ...(options.scopes ? { getSessionScopes: async () => options.scopes } : {}),
    },
    machines: async () => options.machines ?? [machine("a", "desk", true)],
    refresh: () => {},
    status: () => {},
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
  const count = (method: string) => calls.filter((call) => call.method === method).length;
  return { open, run, text, calls, count };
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
    expect(page.text()).toContain("No Claude Code or Codex projects found on desk.");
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
    expect(page.text()).toContain("No Claude Code or Codex projects found on desk.");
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
});
