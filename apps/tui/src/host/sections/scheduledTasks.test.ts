import { describe, expect, it } from "bun:test";

import type { ScheduledTask, ScheduledTaskWebhookDelivery } from "@hal-c2/contracts";

import { fakeClient, project, projectTwo, shell } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

import {
  destinationAfterProjectChange,
  draftToUpsert,
  localDateTime,
  parseLocalDateTime,
  runEntry,
  scheduleLabel,
  taskToDraft,
} from "./scheduledTasks.ts";

describe("one-time run dates", () => {
  it("round-trips a date and time through the editor's text", () => {
    const at = parseLocalDateTime("2099-06-01 09:30");
    expect(at).not.toBeNull();
    expect(localDateTime(at!)).toBe("2099-06-01 09:30");
  });

  it("writes and reads years under 1000 as four digits, not the 1900s", () => {
    for (const text of ["0042-03-04 05:06", "0999-12-31 23:59"]) {
      const at = parseLocalDateTime(text);
      expect(at).not.toBeNull();
      expect(at!.getFullYear()).toBe(Number(text.slice(0, 4)));
      expect(localDateTime(at!)).toBe(text);
    }
  });

  it("refuses an impossible day", () => {
    expect(parseLocalDateTime("2026-02-30 09:00")).toBeNull();
  });

  it("refuses a time the clock skips, in a host zone that has such a night", () => {
    // Each place in 2026 where this zone's clocks go forward, the wall time half an
    // hour after the last one before the jump never happened. Run under a zone with
    // daylight saving (TZ=Europe/Berlin) to see it refused; UTC has none.
    for (let ms = Date.UTC(2026, 0, 1); ms < Date.UTC(2027, 0, 1); ms += 30 * 60_000) {
      const before = new Date(ms);
      const after = new Date(ms + 30 * 60_000);
      if (after.getTimezoneOffset() >= before.getTimezoneOffset()) continue;
      const wall = new Date(
        Date.UTC(
          before.getFullYear(),
          before.getMonth(),
          before.getDate(),
          before.getHours(),
          before.getMinutes() + 30,
        ),
      );
      const text = wall.toISOString().slice(0, 16).replace("T", " ");
      expect(parseLocalDateTime(text)).toBeNull();
    }
  });
});

describe("saving a task whose trigger has no form here", () => {
  // The trigger as read when the editor opened would undo a signature or filter another
  // client set since.
  it("leaves the webhook out so the MC keeps the one it has", () => {
    const task = {
      id: "hook",
      title: "Triage",
      prompt: "Triage it",
      enabled: true,
      schedule: { type: "webhook", signature: null, filters: [], dedupe: {} },
      projectId: "api",
      threadId: null,
      workspaceStrategy: { type: "root" },
      modelSelection: { instanceId: "codex", model: "gpt-x" },
    } as unknown as ScheduledTask;
    const draft = { ...taskToDraft(task), title: "Triage pull requests" };
    const saved = draftToUpsert(draft);
    expect("input" in saved).toBe(true);
    const input = "input" in saved ? saved.input : {};
    expect(input.title).toBe("Triage pull requests");
    expect("schedule" in input).toBe(false);
  });
});

describe("a saved task's editor", () => {
  const hook = {
    id: "t1",
    title: "Triage",
    prompt: "Triage it",
    enabled: true,
    schedule: { type: "webhook", signature: null, filters: [], dedupe: {} },
    projectId: "p1",
    threadId: null,
    workspaceStrategy: { type: "root" },
    modelSelection: { instanceId: "codex", model: "gpt-x" },
    lastRunStatus: "never",
    runCount: 0,
    nextRunAt: null,
  } as unknown as ScheduledTask;

  /** The editor of a task, open on an MC whose sidebar lists `threads`. */
  async function editorOf(task: ScheduledTask, threads: unknown[] = [], settled = 0) {
    const fake = fakeClient();
    const mc = { task };
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [mc.task] }));
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 60 },
      log: () => {},
    });
    fake.connect();
    const list = {
      ...shell(threads as Parameters<typeof shell>[0], [project, projectTwo] as never),
      ...(settled ? { settledLeftOut: [{ projectId: "p1", plugin: false, count: settled }] } : {}),
    } as ReturnType<typeof shell>;
    fake.emitShell(list);
    const act = async (action: string, args: object = {}) => {
      host.dispatch(action, args);
      await host.settled();
    };
    await act("section.open", { id: "scheduledTasks" });
    await act("section.activate", { id: "task-t1" });
    const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    return { fake, mc, host, list, act, page, text: () => page().lines.join("\n") };
  }

  it("refuses a filter once another client put the task on a clock, and keeps what was typed", async () => {
    const { fake, mc, host, act, text } = await editorOf(hook);
    await act("section.activate", { id: "field-filter-add" });
    await act("section.input.submit", { text: "body.action equals opened" });
    mc.task = { ...hook, schedule: { type: "interval", everyMs: 3_600_000 } } as ScheduledTask;
    fake.settings.emitScheduledTasks([mc.task]);
    await act("section.activate", { id: "save" });
    expect(fake.settings.callsTo("scheduledTasks.upsert")).toHaveLength(0);
    expect(text()).toContain("no longer runs on a webhook");
    expect(text()).toContain("body.action equals opened");
    host.destroy();
  });

  /** An MC that names each schedule's revision and refuses a change made on another. */
  async function editorOfRevisions(schedule: unknown) {
    const first = { ...hook, schedule, scheduleRevision: "r1" } as unknown as ScheduledTask;
    const open = await editorOf(first);
    const upserts = () =>
      open.fake.settings
        .callsTo("scheduledTasks.upsert")
        .map((call) => call.payload as Record<string, unknown>);
    const conflict = { refuse: true };
    open.fake.settings.on("scheduledTasks.upsert", (payload) => {
      const current = open.mc.task.scheduleRevision;
      if (conflict.refuse && payload.schedule && payload.baseScheduleRevision !== current) {
        throw new Error("This task's schedule changed since it was shown.");
      }
      return { task: { ...open.mc.task, ...payload } };
    });
    const set = async (id: string, text: string) => {
      await open.act("section.activate", { id });
      await open.act("section.input.submit", { text });
    };
    /** Another client's save, which this terminal is not told of. */
    const elsewhere = (next: unknown, scheduleRevision: string) => {
      open.mc.task = { ...first, schedule: next, scheduleRevision } as ScheduledTask;
    };
    const rows = () => open.page().rows.map((row) => row.id);
    return { ...open, conflict, upserts, set, elsewhere, rows };
  }
  const daily = (timeOfDay: string) => ({ type: "fixed_time", timeOfDay });

  it("keeps what was typed when the schedule changed elsewhere, and saves it only when asked again", async () => {
    const { host, act, text, upserts, set, elsewhere } = await editorOfRevisions(daily("09:00"));
    await set("field-timeOfDay", "10:00");
    elsewhere(daily("11:00"), "r2");
    await act("section.activate", { id: "save" });
    expect(upserts()).toHaveLength(1);
    expect(text()).toContain("The task's schedule was changed elsewhere");
    expect(text()).toContain('It is now "Daily at 11:00"');
    expect(text()).toMatch(/Time\s+10:00/);
    // Changed once more before the user answers: refused again, never saved over unseen.
    elsewhere(daily("12:00"), "r3");
    await act("section.activate", { id: "save" });
    expect(text()).toContain('It is now "Daily at 12:00"');
    await act("section.activate", { id: "save" });
    expect(upserts().map((sent) => sent.baseScheduleRevision)).toEqual(["r1", "r2", "r3"]);
    expect(upserts().at(-1)!.schedule).toEqual(daily("10:00"));
    host.destroy();
  });

  it("opens the task as it is now in place of the changes, once the user says so", async () => {
    const { host, act, text, upserts, set, elsewhere, rows } = await editorOfRevisions(
      daily("09:00"),
    );
    await set("field-timeOfDay", "10:00");
    expect(rows()).not.toContain("reopen");
    elsewhere(daily("11:00"), "r2");
    await act("section.activate", { id: "save" });
    await act("section.activate", { id: "reopen" });
    await act("section.confirm.no");
    expect(text()).toMatch(/Time\s+10:00/);
    await act("section.activate", { id: "reopen" });
    await act("section.confirm.yes");
    expect(text()).toMatch(/Time\s+11:00/);
    expect(rows()).not.toContain("reopen");
    // It is the task as it is now that the next change is made on.
    await set("field-timeOfDay", "12:00");
    await act("section.activate", { id: "save" });
    expect(upserts().at(-1)!.baseScheduleRevision).toBe("r2");
    host.destroy();
  });

  it("does not offer to put a clock over a webhook the task got elsewhere", async () => {
    const { host, act, text, set, elsewhere, rows } = await editorOfRevisions(daily("09:00"));
    await set("field-timeOfDay", "10:00");
    elsewhere(hook.schedule, "r2");
    await act("section.activate", { id: "save" });
    expect(text()).toContain("which this editor cannot replace");
    expect(text()).not.toContain("Save again");
    expect(rows()).toContain("reopen");
    host.destroy();
  });

  it("says why any other save was refused", async () => {
    const { fake, host, act, text, set, rows } = await editorOfRevisions(daily("09:00"));
    fake.settings.on("scheduledTasks.upsert", () => {
      throw new Error("The disk is full.");
    });
    await set("field-timeOfDay", "10:00");
    await act("section.activate", { id: "save" });
    expect(text()).toContain("The disk is full.");
    expect(rows()).not.toContain("reopen");
    host.destroy();
  });

  it("refuses a key without a window before anything is sent, and clears both together", async () => {
    const { host, act, text, upserts, set, rows } = await editorOfRevisions(hook.schedule);
    expect(rows()).not.toContain("field-coalesceWindowSeconds");
    await set("field-coalesceKey", "{{body.id}}");
    expect(text()).toContain("give the window in seconds");
    await act("section.activate", { id: "save" });
    await set("field-coalesceWindowSeconds", "5");
    expect(text()).toContain("10 to 3600");
    await act("section.activate", { id: "save" });
    expect(upserts()).toHaveLength(0);
    await set("field-coalesceKey", "");
    expect(text()).toContain("Each request runs the task on its own.");
    await act("section.activate", { id: "save" });
    expect(upserts()[0]).toMatchObject({
      schedule: {
        type: "webhook",
        dedupe: { replayKey: null, coalesceKey: null, coalesceWindowSeconds: null },
      },
      baseScheduleRevision: "r1",
    });
    host.destroy();
  });

  it("offers no grouping on an MC that does not group", async () => {
    const { host, page } = await editorOf(hook);
    const rows = page().rows.map((row) => row.id);
    expect(rows).toContain("field-replayKey");
    expect(rows).not.toContain("field-coalesceKey");
    host.destroy();
  });

  const bound = { ...hook, threadId: "th", threadMode: "continue" } as unknown as ScheduledTask;
  const thread = (id: string, projectId: string) => ({
    id,
    projectId,
    title: `Thread ${id}`,
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
  });

  it("opens the task's thread while the sidebar is filtered to another project, and stays on it", async () => {
    const { fake, host, list, act } = await editorOf(bound, [
      thread("th", "p1"),
      thread("other", "p2"),
    ]);
    await act("sidebar.scope", { projectKeys: ["local:p2"] });
    await act("section.activate", { id: "open-thread" });
    fake.emitShell(list);
    await host.settled();
    expect(host.state.get("page")).toMatchObject({ kind: "thread", title: "Thread th" });
    host.destroy();
  });

  it("offers the task's thread when the list left it out as settled", async () => {
    const listed = await editorOf(bound, [thread("other", "p1")]);
    // Nothing was left out, so the thread is gone.
    expect(listed.page().rows.map((row) => row.id)).not.toContain("open-thread");
    listed.host.destroy();
    const { host, act, page } = await editorOf(bound, [thread("other", "p1")], 3);
    expect(page().rows.map((row) => row.id)).toContain("open-thread");
    await act("section.activate", { id: "open-thread" });
    expect(host.state.get("page")).toMatchObject({ kind: "thread", threadId: "th" });
    host.destroy();
  });
});

describe("saving a task's destination", () => {
  const task = {
    id: "t",
    title: "T",
    prompt: "P",
    enabled: true,
    schedule: { type: "interval", everyMs: 3_600_000 },
    projectId: "api",
    threadId: "thread-old",
    threadMode: "continue",
    workspaceStrategy: { type: "root" },
    modelSelection: { instanceId: "codex", model: "gpt-x" },
  } as unknown as ScheduledTask;
  const inputOf = (draft: ReturnType<typeof taskToDraft>) => {
    const saved = draftToUpsert(draft);
    return "input" in saved ? (saved.input as Record<string, unknown>) : {};
  };

  it("sends the checkout as typed, and asks for one when it is blank", () => {
    const worktree = { ...taskToDraft(task), workspaceMode: "existing_worktree" as const };
    const typed = inputOf({ ...worktree, checkoutPath: "/work/notes " });
    expect(typed.workspaceStrategy).toMatchObject({ worktreePath: "/work/notes " });
    expect(draftToUpsert({ ...worktree, checkoutPath: "  " })).toMatchObject({
      problem: { title: "Checkout path is required" },
    });
  });

  it("sends the mode but not the thread it was read with", () => {
    const input = inputOf(taskToDraft(task));
    expect(input.threadMode).toBe("continue");
    expect("threadId" in input).toBe(false);
  });

  it("sends the thread that was picked", () => {
    const input = inputOf({ ...taskToDraft(task), pickedThreadId: "thread-new" });
    expect(input.threadId).toBe("thread-new");
  });

  it("unbinds the thread for a new thread each run", () => {
    const input = inputOf({ ...taskToDraft(task), threadMode: "new_thread" });
    expect(input.threadMode).toBe("new_thread");
    expect(input.threadId).toBeNull();
  });

  // One the user did not change stays the MC's, with its next run, whoever changed it since.
  it.each([
    // The field shows minutes only, so an unchanged field must not round 09:00:30 to 09:00.
    { type: "once", runAt: "2027-01-01T09:00:30.000Z" },
    { type: "interval", everyMs: 100_000 },
    { type: "fixed_time", timeOfDay: "9:05" },
    { type: "fixed_time", timeOfDay: "09:05", weekdays: [5, 1] },
  ])("leaves out a schedule the user did not change: %j", (schedule) => {
    const saved = { ...task, schedule, scheduleRevision: "r1" } as unknown as ScheduledTask;
    const input = inputOf({ ...taskToDraft(saved), title: "Renamed" });
    expect(input).not.toHaveProperty("schedule");
    expect(input).not.toHaveProperty("baseScheduleRevision");
  });

  it("names the schedule a changed one was made on, unless the MC does not say", () => {
    const changed = { intervalMinutes: "5" };
    const known = { ...task, scheduleRevision: "r1" } as unknown as ScheduledTask;
    const schedule = { type: "interval", everyMs: 300_000 };
    expect(inputOf({ ...taskToDraft(known), ...changed })).toMatchObject({
      schedule,
      baseScheduleRevision: "r1",
    });
    const older = inputOf({ ...taskToDraft(task), ...changed });
    expect(older.schedule).toEqual(schedule);
    expect(older).not.toHaveProperty("baseScheduleRevision");
  });

  it("sends a task that ran more often than a minute at one minute", () => {
    const fast = { ...task, schedule: { type: "interval", everyMs: 10_000 } };
    const input = inputOf(taskToDraft(fast as unknown as ScheduledTask));
    expect(input.schedule).toEqual({ type: "interval", everyMs: 60_000 });
  });

  it("drops the bound thread when the project changes, read or picked", () => {
    const read = taskToDraft(task);
    const moved = { ...read, ...destinationAfterProjectChange(read, "web"), projectId: "web" };
    expect(moved.threadMode).toBe("new_thread");
    const input = inputOf(moved);
    expect(input.threadMode).toBe("new_thread");
    expect(input.threadId).toBeNull();

    const picked = { ...read, pickedThreadId: "thread-new" };
    expect(destinationAfterProjectChange(picked, "web").pickedThreadId).toBeNull();
    expect(destinationAfterProjectChange(read, "api")).toEqual({});
  });

  it("offers a webhook as a new task's trigger", () => {
    const input = inputOf({ ...taskToDraft(task), scheduleMode: "webhook" });
    expect(input.schedule).toEqual({ type: "webhook" });
  });
});

describe("a schedule in words", () => {
  const at = (timeOfDay: string, weekdays?: number[]) =>
    ({ type: "fixed_time", timeOfDay, ...(weekdays ? { weekdays } : {}) }) as never;

  it.each([
    [at("16:31"), "PDT", "Daily at 16:31 PDT"],
    [at("9:05", [0, 1, 2, 3, 4, 5, 6]), "CET", "Daily at 09:05 CET"],
    [at("09:00", [5, 4, 3, 2, 1]), "PDT", "Weekdays at 09:00 PDT"],
    [at("18:30", [6, 0]), undefined, "Sun, Sat at 18:30"],
    [at("09:00"), "P\u001b]0;pwn\u0007D\nT", "Daily at 09:00 PD T"],
    [{ type: "interval", everyMs: 900_000 }, "PDT", "Every 15 min"],
    [{ type: "interval", everyMs: 10_000 }, undefined, "Every 10 sec"],
    [{ type: "webhook" }, "PDT", "On a webhook"],
  ])("%j in %j", (schedule, zone, label) => {
    expect(scheduleLabel(schedule as never, zone)).toBe(label);
  });

  it("gives a one-time run no time zone of the MC's", () => {
    const once = { type: "once", runAt: "2099-06-01T09:00:00.000Z" } as never;
    expect(scheduleLabel(once, "PDT")).toBe(scheduleLabel(once));
  });
});

describe("a run log entry of a task that groups requests", () => {
  const entry = {
    id: "d1",
    receivedAt: "2026-06-01T09:00:00.000Z",
    outcome: "accepted",
    trigger: "webhook",
    detail: null,
    status: null,
    error: null,
  } as unknown as ScheduledTaskWebhookDelivery;

  it("is waiting while its window is open, and running once it runs", () => {
    expect(runEntry(entry)).toMatchObject({ title: "Webhook", status: "Waiting", failed: false });
    expect(runEntry(entry).detail).toContain("once its grouping window closes");
    const running = runEntry({ ...entry, status: "running", prompt: "Triage\u001b[2J\nit" });
    expect(running).toMatchObject({ status: "Running", detail: "", prompt: "Triage it" });
  });

  it("is grouped when it joined one, not a dropped duplicate", () => {
    const joined = { ...entry, outcome: "duplicate", detail: "Grouped" } as typeof entry;
    expect(runEntry({ ...joined, coalescedInto: "d0" })).toMatchObject({
      title: "Webhook",
      status: "Grouped",
    });
    expect(runEntry(joined)).toMatchObject({ title: "Skipped", status: "Duplicate" });
  });
});

describe("the webhook address row", () => {
  /** A host on a fake MC whose settings document is `document`; `fail` makes a write refuse. */
  function addressHost(document: { settings: Record<string, unknown>; version: number }) {
    const fake = fakeClient();
    const state = { fail: false };
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      if (state.fail) throw new Error("disk full");
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    const status = () => host.state.get("status") as { kind: string; text: string };
    const open = async () => {
      host.dispatch("section.open", { id: "scheduledTasks" });
      await host.settled();
    };
    const save = async (text: string) => {
      host.dispatch("section.activate", { id: "webhook-address" });
      await host.settled();
      host.dispatch("section.input.submit", { text });
      await host.settled();
    };
    return { host, page, status, open, save, state };
  }

  it("shows Not set, then the saved address, then Not set once cleared", async () => {
    const document = { settings: {} as Record<string, unknown>, version: 1 };
    const { host, page, status, open, save } = addressHost(document);
    await open();
    expect(page()).toMatch(/Webhook address\s+Not set/);

    await save("https://hooks.example.com");
    expect(document.settings.webhookBaseUrl).toBe("https://hooks.example.com");
    expect(page()).toContain("https://hooks.example.com");
    expect(status()).toEqual({ kind: "success", text: "Webhook address saved." });

    await save("");
    expect(document.settings.webhookBaseUrl).toBe("");
    expect(page()).toMatch(/Webhook address\s+Not set/);
    expect(status()).toEqual({ kind: "success", text: "Webhook address cleared." });
    host.destroy();
  });

  it("shows the address the machine already has when the section opens", async () => {
    const { host, page, open } = addressHost({
      settings: { webhookBaseUrl: "https://hooks.example.com/hal" },
      version: 1,
    });
    await open();
    expect(page()).toContain("https://hooks.example.com/hal");
    host.destroy();
  });

  it("says why a save failed and keeps the address it had", async () => {
    const { host, page, status, open, save, state } = addressHost({
      settings: { webhookBaseUrl: "https://old.example.com" },
      version: 1,
    });
    await open();
    state.fail = true;
    await save("https://new.example.com");
    expect(status().kind).toBe("error");
    expect(status().text).toContain("Could not save the webhook address: disk full");
    expect(page()).toContain("https://old.example.com");
    expect(page()).not.toContain("https://new.example.com");
    host.destroy();
  });

  it("keeps a save when the read that began before it answers late", async () => {
    const document = { settings: {} as Record<string, unknown>, version: 1 };
    const fake = fakeClient();
    let release = null as (() => void) | null;
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
    // The first read is held until after the save; it carries the old (empty) address.
    let reads = 0;
    fake.settings.on("hal-c2.readSettings", () => {
      const snapshot = { settings: { ...document.settings }, version: document.version };
      reads += 1;
      return reads === 1
        ? new Promise((resolve) => {
            release = () => resolve(snapshot);
          })
        : snapshot;
    });
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    host.dispatch("section.open", { id: "scheduledTasks" });
    await new Promise((resolve) => setTimeout(resolve, 0));
    host.dispatch("section.activate", { id: "webhook-address" });
    host.dispatch("section.input.submit", { text: "https://hooks.example.com" });
    await new Promise((resolve) => setTimeout(resolve, 0));
    release?.();
    await host.settled();
    expect(page()).toContain("https://hooks.example.com");
    host.destroy();
  });
});

describe("following the tasks of a machine of the cluster", () => {
  const member = (connected: boolean) => ({
    id: "env-laptop",
    label: "Laptop",
    addresses: ["env-laptop.example:47730"],
    version: "1.4.0",
    connected,
  });

  // An MC clustered with a laptop; `connected` says whether the laptop is reachable.
  function boot(connected: boolean) {
    const fake = fakeClient();
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
    fake.cluster.members = [member(connected)];
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const laptop = () => fake.settings.scheduledTaskWatchers("env-laptop");
    return { fake, host, laptop, all: () => fake.settings.scheduledTaskWatchers() };
  }

  it("does not follow a machine that is offline, and follows it once a read finds it back", async () => {
    const { fake, host, laptop, all } = boot(false);
    fake.connect();
    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    host.dispatch("section.activate", { id: "machine" });
    await host.settled();
    expect(laptop()).toBe(0);
    expect(all()).toBe(0);

    fake.cluster.members = [member(true)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(1);
  });

  it("drops the watcher of a followed machine that goes offline, and takes it up again when it returns", async () => {
    const { fake, host, laptop } = boot(true);
    fake.connect();
    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    host.dispatch("section.activate", { id: "machine" });
    await host.settled();
    expect(laptop()).toBe(1);

    fake.cluster.members = [member(false)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(0);

    fake.cluster.members = [member(true)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(1);
  });
});

describe("the project a task on another machine names", () => {
  // Both machines have a project "api"; the merged shell keys the laptop's `env-laptop:api`.
  it("is the laptop's project in the task list and in the editor's Project row", async () => {
    const fake = fakeClient();
    const remoteTask = {
      id: "t1",
      title: "Check Sentry",
      prompt: "Look at Sentry",
      enabled: true,
      schedule: { type: "fixed_time", timeOfDay: "09:00" },
      projectId: "api",
      threadId: null,
      workspaceStrategy: { type: "root" },
      modelSelection: { instanceId: "codex", model: "gpt-x" },
      lastRunStatus: "never",
      runCount: 0,
      nextRunAt: "2099-01-01T09:00:00.000Z",
    } as unknown as ScheduledTask;
    fake.settings.on("scheduledTasks.list", (_payload, environmentId) => ({
      tasks: environmentId === "env-laptop" ? [remoteTask] : [],
    }));
    fake.cluster.members = [
      {
        id: "env-laptop",
        label: "Laptop",
        addresses: ["env-laptop.example:47730"],
        version: "1.4.0",
        connected: true,
      },
    ];
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const projects = [
      { ...project, id: "api", title: "This machine api" },
      { ...project, id: "env-laptop:api", title: "Laptop api" },
    ] as unknown as Parameters<typeof shell>[1];
    fake.emitShell(shell([], projects));
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");

    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    host.dispatch("section.activate", { id: "machine" });
    await host.settled();
    expect(page()).toContain("Laptop api · Look at Sentry");
    expect(page()).not.toContain("This machine api");

    host.dispatch("section.activate", { id: "task-t1" });
    await host.settled();
    expect(page()).toMatch(/Project\s+Laptop api/);
    expect(page()).not.toContain("This machine api");
    host.destroy();
  });
});

describe("the base branch picker", () => {
  /** The picker of a new task for "api", on an MC that lists `names`, `limit` at a time. */
  async function branchPicker(names: string[], limit: number) {
    const reads: string[] = [];
    const fake = fakeClient({
      listRefs: async (_cwd, query) => {
        reads.push(query ?? "all");
        const found = names.filter((name) => name.includes(query ?? ""));
        return {
          refs: found
            .slice(0, limit)
            .map((name) => ({ name, current: false, isDefault: false, worktreePath: null })),
          isRepo: true,
          hasPrimaryRemote: true,
          nextCursor: found.length > limit ? limit : null,
          totalCount: found.length,
        } as never;
      },
    });
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const section = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    const choose = async (label: string) => {
      const row = section().rows.find((one) => one.text.includes(label));
      if (!row) throw new Error(`no "${label}" in:\n${section().lines.join("\n")}`);
      host.dispatch("section.activate", { id: row.id });
      await host.settled();
    };
    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    await choose("New task");
    if (!section().rows.some((row) => row.text.includes("Base branch"))) await choose("Workspace");
    await choose("Base branch");
    const type = async (text: string) => {
      await choose("Filter");
      host.dispatch("section.input.submit", { text });
      await host.settled();
    };
    const offered = () =>
      section()
        .rows.map((row) => row.text.trim())
        .filter((text) => !text.startsWith("Filter"));
    return { host, reads, type, offered };
  }

  it("reads the branches once, however often the filter changes", async () => {
    const { host, reads, type, offered } = await branchPicker(["main", "release/2", "rework"], 10);
    await type("re");
    expect(offered()).toEqual(["release/2", "rework"]);
    await type("rel");
    expect(offered()).toEqual(["release/2"]);
    await type("");
    expect(offered()).toEqual(["main", "release/2", "rework"]);
    expect(reads).toEqual(["all"]);
    host.destroy();
  });

  it("has the MC search a list it cut short", async () => {
    const { host, reads, type, offered } = await branchPicker(["main", "next", "release/2"], 2);
    expect(offered()).toEqual(["main", "next"]);
    await type("rel");
    expect(offered()).toEqual(["release/2"]);
    expect(reads).toEqual(["all", "rel"]);
    host.destroy();
  });
});
