// Steps for settings/scheduled-tasks.feature (@shared): the scheduled tasks
// page and its editor, against a fake MC that keeps each machine's tasks as
// HalC2.ScheduledTasks does and answers `scheduledTasks.*`.
import { expect } from "bun:test";
import {
  scheduledTaskThreadMode,
  type ScheduledTask,
  type ScheduledTaskWebhookDelivery,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { localDateTime, toggleDay } from "../../../src/host/sections/scheduledTasks.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fillField,
  fixture,
  linkMachine,
  syncMembers,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  selectRow,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { statusText } from "../threadUi.ts";
import { pressKey, settle, type World } from "../world.ts";

interface FakeTasks {
  /** Tasks by environment; "" is the MC the terminal is connected to. */
  readonly byMachine: Map<string, ScheduledTask[]>;
  next: number;
  /** Saves held back until released (a slow MC); null answers at once. */
  held: Array<() => void> | null;
  /** Why a task's flow cannot start, by task id: its `triggerError` while it is on. */
  readonly cannotStart: Map<string, string>;
  /** Each task's run log, newest first, by task id (`scheduledTasks.listWebhookDeliveries`). */
  readonly logs: Map<string, ScheduledTaskWebhookDelivery[]>;
  /** Each webhook task's URL token, by task id; a rotation makes a new one. */
  readonly tokens: Map<string, string>;
  /** Where senders reach each environment's webhooks (`webhookBaseUrl`); "" is this MC. */
  readonly advertised: Map<string, string>;
  /** What each task's runs did, oldest first, by task id: the thread and whether it was a fresh session. */
  readonly runs: Map<string, Array<{ threadId: string; freshSession: boolean; input: unknown }>>;
  /** The environment whose task the scenario follows, as `stored` reads it; "" is this MC. */
  owner: string;
  /** The label of the machine the followed task is on, when it is not this one. */
  ownerLabel: string | null;
  /** The name of the MC's time zone, which it gives with a fixed-time task; null when it cannot tell. */
  timeZone: string | null;
}

interface TasksWorld extends SettingsWorld {
  fakeTasks?: FakeTasks;
  /** A webhook task's URL before the user rotated it. */
  oldHookUrl?: string;
  /** Projects whose folder is outside any Git repository (`ScheduledTasks.outside_git?/1`). */
  outsideGit?: Set<string>;
}

const words = (text: string) => text.replace(/\s+/g, " ");

/** The tasks as the MC gives them, with the facts it makes for a client. */
const given = (fake: FakeTasks, tasks: ReadonlyArray<ScheduledTask>) =>
  tasks.map((known) => ({
    ...known,
    scheduleRevision: JSON.stringify(known.schedule),
    ...(fake.timeZone !== null && known.schedule.type === "fixed_time"
      ? { timeZone: fake.timeZone }
      : {}),
  }));

/** The MC tells the clients watching its tasks how they are now. */
const tellWatchers = (ctx: TasksWorld, environmentId?: string) =>
  mc(ctx).emitScheduledTasks(
    given(fakeTasks(ctx), stored(ctx, environmentId ?? "")),
    environmentId,
  );

const dayTime = (schedule: unknown) => JSON.stringify(schedule).replace(/"(\d:\d\d)"/, '"0$1"');

function fakeTasks(ctx: TasksWorld): FakeTasks {
  if (ctx.fakeTasks) return ctx.fakeTasks;
  const fake: FakeTasks = {
    byMachine: new Map(),
    next: 0,
    held: null,
    cannotStart: new Map(),
    logs: new Map(),
    tokens: new Map(),
    advertised: new Map(),
    runs: new Map(),
    owner: "",
    ownerLabel: null,
    timeZone: null,
  };
  ctx.fakeTasks = fake;
  const server = mc(ctx);
  const tasksOf = (environmentId: string | undefined) => {
    const key = environmentId ?? "";
    if (!fake.byMachine.has(key)) fake.byMachine.set(key, []);
    return fake.byMachine.get(key)!;
  };
  // The MC tells its watchers after every change to its own tasks.
  const broadcast = (environmentId?: string) =>
    server.emitScheduledTasks(given(fake, tasksOf(environmentId)), environmentId);
  server.onScheduledTasksSubscribe = broadcast;
  server.on("scheduledTasks.list", (_payload, environmentId) => ({
    tasks: given(fake, tasksOf(environmentId)),
  }));
  const upsert = (payload: Record<string, unknown>, environmentId: string | undefined) => {
    const tasks = tasksOf(environmentId);
    const at = tasks.findIndex((task) => task.id === payload.id);
    if (at < 0 && payload.requireExisting === true) throw new Error("Schedule task not found.");
    const {
      requireExisting: _requireExisting,
      threadId: _threadId,
      baseScheduleRevision: base,
      ...fields
    } = payload;
    // Where the MC keeps the thread: a save naming one binds it; one that says where runs go
    // but names none keeps the stored one (a first run may have bound it since the form
    // opened) unless it picks a new thread each run; an older save without either unbinds.
    const stored = at < 0 ? undefined : tasks[at];
    // `ScheduledTasks.on_base/2`
    if (base !== undefined && base !== JSON.stringify(stored?.schedule)) {
      throw new Error(
        "This task's schedule changed since it was shown. Look at the task again before you save.",
      );
    }
    const says = "threadMode" in payload || "unbindThread" in payload;
    const keeps =
      typeof payload.threadId !== "string" &&
      payload.unbindThread !== true &&
      payload.threadMode !== "new_thread" &&
      says;
    const threadId =
      typeof payload.threadId === "string"
        ? payload.threadId
        : keeps
          ? (stored?.threadId ?? null)
          : null;
    // A new worktree asked for outside Git is saved as the project's folder
    // (`ScheduledTasks.in_project_folder/2`): there is no repository to make one of.
    const asked = fields.workspaceStrategy as { type?: string } | undefined;
    if (asked?.type === "worktree" && ctx.outsideGit?.has(String(fields.projectId))) {
      fields.workspaceStrategy = { type: "root" };
    }
    // A webhook's omitted fields keep their stored values (`ScheduledTasks.webhook_input/3`).
    const trigger = fields.schedule as { type?: string; dedupe?: object } | undefined;
    if (trigger?.type === "webhook" && stored?.schedule.type === "webhook") {
      // Its grouping too, unlike the key that drops a repeat (`ScheduledTasks.keeping_group/2`).
      const { replayKey: _replayKey, ...group } = stored.schedule.dedupe ?? {};
      const dedupe = Object.entries({ ...group, ...trigger.dedupe }).filter(
        ([, value]) => value !== null,
      );
      fields.schedule = {
        ...stored.schedule,
        ...trigger,
        ...(trigger.dedupe ? { dedupe: Object.fromEntries(dedupe) } : {}),
      };
    }
    // A schedule that fires at the same times keeps its pending run.
    const pending =
      stored?.nextRunAt && dayTime(fields.schedule ?? stored.schedule) === dayTime(stored.schedule);
    const task = {
      lastRunStatus: "never",
      lastRunError: null,
      runCount: 0,
      ...stored,
      ...fields,
      threadId,
      id: payload.id ?? `task-${++fake.next}`,
      nextRunAt: !payload.enabled ? null : pending ? stored.nextRunAt : "2099-01-01T09:00:00.000Z",
    } as unknown as ScheduledTask;
    if (at < 0) tasks.push(task);
    else tasks[at] = task;
    broadcast(environmentId);
    return { task: given(fake, [task])[0] };
  };
  server.on("scheduledTasks.upsert", (payload, environmentId) => {
    if (fake.held === null) return upsert(payload, environmentId);
    return new Promise((resolve, reject) => {
      fake.held!.push(() => {
        try {
          resolve(upsert(payload, environmentId));
        } catch (error) {
          reject(error);
        }
      });
    });
  });
  // A read: the MC tells its watchers nothing.
  server.on("scheduledTasks.listWebhookDeliveries", (payload, environmentId) => {
    if (!tasksOf(environmentId).some((task) => task.id === payload.id)) {
      throw new Error("Schedule task not found.");
    }
    return { deliveries: fake.logs.get(String(payload.id)) ?? [] };
  });
  // The URL is read on its own (the list never carries it); a new one tells the watchers.
  const hookPath = (payload: Record<string, unknown>, environmentId: string | undefined) => {
    const id = String(payload.id);
    const hooked = tasksOf(environmentId).find((task) => task.id === id);
    if (hooked?.schedule.type !== "webhook") throw new Error("Schedule task not found.");
    if (!fake.tokens.has(id)) fake.tokens.set(id, `token-${++fake.next}`);
    const path = `/hooks/scheduled-tasks/${id}/${fake.tokens.get(id)}`;
    const base = fake.advertised.get(environmentId ?? "");
    return base === undefined ? { path } : { path, url: `${base}${path}` };
  };
  server.on("scheduledTasks.webhookUrl", hookPath);
  // A rotation names the URL the client showed; one the task no longer has is refused.
  server.on("scheduledTasks.rotateWebhookToken", (payload, environmentId) => {
    if (payload.path !== hookPath(payload, environmentId).path) {
      throw new Error("This task's webhook URL changed since it was shown.");
    }
    fake.tokens.set(String(payload.id), `token-${++fake.next}`);
    broadcast(environmentId);
    return hookPath(payload, environmentId);
  });
  server.on("scheduledTasks.delete", (payload, environmentId) => {
    const tasks = tasksOf(environmentId);
    const at = tasks.findIndex((task) => task.id === payload.id);
    if (at < 0) throw new Error("Schedule task not found.");
    tasks.splice(at, 1);
    broadcast(environmentId);
    return { id: payload.id };
  });
  server.on("scheduledTasks.setEnabled", (payload, environmentId) => {
    const tasks = tasksOf(environmentId);
    const at = tasks.findIndex((task) => task.id === payload.id);
    if (at < 0) throw new Error("Schedule task not found.");
    const { triggerError: _triggerError, ...task } = tasks[at]!;
    const why = payload.enabled ? fake.cannotStart.get(String(payload.id)) : undefined;
    tasks[at] = { ...task, enabled: payload.enabled, ...(why ? { triggerError: why } : {}) };
    broadcast(environmentId);
    return { task: given(fake, [tasks[at]!])[0] };
  });
  return fake;
}

const stored = (ctx: TasksWorld, environmentId = fakeTasks(ctx).owner) =>
  fakeTasks(ctx).byMachine.get(environmentId) ?? [];

/**
 * A run of the task as the MC does it: a new thread for the run, or the task's one thread
 * (bound by its first run), the second run on starting a fresh session when the task says so.
 * The request is the input of a webhook run.
 */
function runTask(ctx: TasksWorld, id: string, request?: unknown): void {
  const fake = fakeTasks(ctx);
  const tasks = stored(ctx);
  const at = tasks.findIndex((known) => known.id === id);
  const current = tasks[at]!;
  const mode = scheduledTaskThreadMode(current);
  const before = fake.runs.get(id) ?? [];
  const threadId =
    mode === "new_thread"
      ? `thread-run-${++fake.next}`
      : (current.threadId ?? `thread-run-${++fake.next}`);
  fake.runs.set(id, [
    ...before,
    { threadId, freshSession: mode === "fresh_session" && before.length > 0, input: request },
  ]);
  tasks[at] = {
    ...current,
    ...(mode === "new_thread" ? {} : { threadId }),
    runCount: current.runCount + 1,
    lastRunStatus: "succeeded",
  } as ScheduledTask;
  tellWatchers(ctx, fake.owner || undefined);
}

function task(
  id: string,
  title: string,
  projectId: string,
  fields: Record<string, unknown> = {},
): ScheduledTask {
  return {
    id,
    title,
    prompt: `Look at ${title}`,
    enabled: true,
    schedule: { type: "fixed_time", timeOfDay: "09:00" },
    projectId,
    threadId: null,
    workspaceStrategy: { type: "root" },
    modelSelection: { instanceId: "codex", model: "codex-model" },
    runtimeMode: "full-access",
    interactionMode: "default",
    nextRunAt: "2099-01-01T09:00:00.000Z",
    lastRunStatus: "succeeded",
    lastRunError: null,
    ...fields,
  } as unknown as ScheduledTask;
}

const seed = (ctx: TasksWorld, seeded: ScheduledTask, environmentId = "") => {
  const fake = fakeTasks(ctx);
  fake.byMachine.set(environmentId, [...stored(ctx, environmentId), seeded]);
};

/** Open the page as its palette entry does. */
async function openTasks(ctx: TasksWorld): Promise<void> {
  fakeTasks(ctx);
  await connected(ctx);
  if (sectionState(ctx).id === "scheduledTasks") return;
  await runPaletteCommand(ctx, "Scheduled Tasks");
  expect(sectionState(ctx).id).toBe("scheduledTasks");
}

/** Set one of the editor's text fields through its one-line field. */
async function setField(ctx: TasksWorld, label: string, value: string): Promise<void> {
  await chooseRow(ctx, label);
  await fillField(ctx, value);
}

/** A new task's editor with a title and a prompt typed in. */
async function newTask(ctx: TasksWorld, fill = true): Promise<void> {
  await openTasks(ctx);
  await chooseRow(ctx, "+ New task");
  expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
  if (!fill) return;
  await setField(ctx, "Title", "Check Sentry");
  await setField(ctx, "Prompt", "Look at the new Sentry issues.");
}

const save = (ctx: TasksWorld) => chooseRow(ctx, "Save task");

/** The one task the scenario saved, once the editor closed on it. */
function savedTask(ctx: TasksWorld): ScheduledTask {
  expect(sectionState(ctx).title).toBe("scheduled tasks");
  expect(stored(ctx)).toHaveLength(1);
  return stored(ctx)[0]!;
}

step("the user starts a new task", async (ctx: TasksWorld) => {
  await newTask(ctx, false);
});

step(
  "it starts in a new worktree from {string} fetched from origin",
  async (ctx: TasksWorld, base: string) => {
    const page = words(pageText(ctx));
    expect(page).toContain("Runs in A new worktree");
    expect(page).toContain(`Base branch ${base}`);
    expect(page).toContain("Fetch from origin yes");
    expect(await paneWords(ctx)).toContain(`Base branch ${base}`);
  },
);

step("it runs at 09:00 on weekdays with full access", async (ctx: TasksWorld) => {
  const page = words(pageText(ctx));
  expect(page).toContain("Schedule At a time of day");
  expect(page).toContain("Time 09:00");
  expect(page).toContain("Friday on");
  expect(page).toContain("Saturday off");
  expect(page).toContain("Access Full access");
  // And that is what the MC is asked to keep.
  await setField(ctx, "Title", "Check Sentry");
  await setField(ctx, "Prompt", "Look at the new Sentry issues.");
  await save(ctx);
  const saved = savedTask(ctx);
  expect(saved.schedule).toEqual({
    type: "fixed_time",
    timeOfDay: "09:00",
    weekdays: [1, 2, 3, 4, 5],
  });
  expect(saved.runtimeMode).toBe("full-access");
  expect(saved.workspaceStrategy).toEqual({
    type: "worktree",
    baseRef: "main",
    startFromOrigin: true,
  });
});

step("its model is the project's default model", (ctx: TasksWorld) => {
  // "api" defaults to Claude's model, which is not the first one listed.
  expect(savedTask(ctx).modelSelection as unknown).toEqual({
    instanceId: "claude",
    model: "claude-model",
  });
});

const WORKSPACE_ROW = {
  "a new worktree": "A new worktree",
  "the project checkout": "The project checkout",
  "a specific checkout": "A specific checkout",
} as const;

/** Press Enter on "Runs in" until it reads `label`. */
async function chooseWorkspace(ctx: TasksWorld, label: string): Promise<void> {
  for (let turn = 0; turn < 3 && !words(pageText(ctx)).includes(`Runs in ${label}`); turn += 1) {
    await chooseRow(ctx, "Runs in");
  }
  expect(words(pageText(ctx))).toContain(`Runs in ${label}`);
}

step(
  /^the user creates a task that uses (a new worktree|the project checkout|a specific checkout)$/,
  async (ctx: TasksWorld, workspace: keyof typeof WORKSPACE_ROW) => {
    await newTask(ctx);
    await chooseWorkspace(ctx, WORKSPACE_ROW[workspace]);
    if (workspace === "a specific checkout")
      await setField(ctx, "Checkout path", "/work/api-review");
    await save(ctx);
  },
);

step(
  /^each run works in (a fresh worktree from the base|the project root|the chosen checkout path)$/,
  (ctx: TasksWorld, place: string) => {
    expect(savedTask(ctx).workspaceStrategy).toEqual(
      place === "the project root"
        ? { type: "root" }
        : place === "the chosen checkout path"
          ? { type: "existing_worktree", worktreePath: "/work/api-review" }
          : { type: "worktree", baseRef: "main", startFromOrigin: true },
    );
  },
);

step(
  /^the user saves a task (without a prompt|that runs every 0 minutes|that uses a specific checkout with no path)$/,
  async (ctx: TasksWorld, problem: string) => {
    await newTask(ctx, false);
    await setField(ctx, "Title", "Check Sentry");
    if (problem !== "without a prompt")
      await setField(ctx, "Prompt", "Look at the new Sentry issues.");
    if (problem === "that runs every 0 minutes") {
      await chooseRow(ctx, "Schedule");
      await setField(ctx, "Every (minutes)", "0");
    }
    if (problem === "that uses a specific checkout with no path") {
      await chooseWorkspace(ctx, "A specific checkout");
    }
    await save(ctx);
    // The page says what to fix (the status row names the problem).
    expect(await paneWords(ctx)).toContain(
      problem === "without a prompt"
        ? "Scheduled task is incomplete Add a title, prompt, project, and model."
        : problem === "that runs every 0 minutes"
          ? "Invalid interval Enter an interval of at least one minute."
          : "Checkout path is required Enter the path of the checkout to run in.",
    );
    // Nothing reached the MC, and the editor stays open on the task.
    expect(mc(ctx).callsTo("scheduledTasks.upsert")).toEqual([]);
    expect(stored(ctx)).toEqual([]);
    expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
  },
);

step("the user saves a task on an environment that is disconnected", async (ctx: TasksWorld) => {
  // The task's editor is open on another machine when it leaves the cluster.
  const laptop = linkMachine(ctx, "Laptop");
  seed(ctx, task("task-sentry", "Check Sentry", "api"), laptop.id);
  await openTasks(ctx);
  await chooseRow(ctx, "Machine");
  expect(words(pageText(ctx))).toContain("Machine Laptop");
  await chooseRow(ctx, "Check Sentry");
  expect(sectionState(ctx).title).toBe("scheduled tasks · Check Sentry");
  laptop.online = false;
  syncMembers(ctx);
  await save(ctx);
  expect(mc(ctx).callsTo("scheduledTasks.upsert")).toEqual([]);
  expect(await paneWords(ctx)).toContain(
    "Reconnect this environment before saving The task was not saved.",
  );
  expect(sectionState(ctx).title).toBe("scheduled tasks · Check Sentry");
});

step("a paused task and a task that failed its last run", (ctx: TasksWorld) => {
  seed(ctx, task("paused", "Nightly build", "api", { enabled: false, nextRunAt: null }));
  seed(
    ctx,
    task("failed", "Check Sentry", "api", {
      lastRunStatus: "failed",
      lastRunError: "The server stopped during this run.",
    }),
  );
});

step("the user opens scheduled tasks", openTasks);

step(
  "a paused task {string} whose flow cannot start because {string}",
  (ctx: TasksWorld, title: string, why: string) => {
    seed(ctx, task("task-sentry", title, "api", { enabled: false, nextRunAt: null }));
    fakeTasks(ctx).cannotStart.set("task-sentry", why);
  },
);

step("the user resumes the task {string}", async (ctx: TasksWorld, title: string) => {
  await openTasks(ctx);
  await chooseRow(ctx, title);
  await chooseRow(ctx, "Resume task");
  await settle(ctx);
  expect(stored(ctx).find((saved) => saved.title === title)?.enabled).toBe(true);
  // Back to the list.
  await pressKey(ctx, "Esc");
  await settle(ctx);
});

step("the flow of {string} starts", async (ctx: TasksWorld, title: string) => {
  const fake = fakeTasks(ctx);
  const tasks = stored(ctx);
  const at = tasks.findIndex((saved) => saved.title === title);
  const { triggerError: _triggerError, ...started } = tasks[at]!;
  fake.cannotStart.delete(started.id);
  tasks[at] = started as ScheduledTask;
  tellWatchers(ctx);
  await settle(ctx);
});

step(
  /^the task "([^"]*)" (says|no longer says) "([^"]*)"$/,
  async (ctx: TasksWorld, title: string, says: string, why: string) => {
    const lines = words(taskLines(ctx, title).join(" "));
    const screen = await paneWords(ctx);
    if (says === "says") {
      expect(lines).toContain(why);
      expect(screen).toContain(why);
    } else {
      expect(lines).not.toContain(why);
      expect(screen).not.toContain(why);
    }
  },
);

/** The list's lines for one task: its row and the notes under it. */
function taskLines(ctx: TasksWorld, title: string): string[] {
  const lines = sectionState(ctx).lines;
  const from = lines.findIndex((line) => line.trim().startsWith(title));
  expect(from, `no "${title}" in the list:\n${pageText(ctx)}`).toBeGreaterThanOrEqual(0);
  const rest = lines.slice(from + 1);
  const next = rest.findIndex((line) => /^ {2}\S/.test(line));
  return [lines[from]!, ...rest.slice(0, next < 0 ? rest.length : next)];
}

step("the paused task says it is paused", async (ctx: TasksWorld) => {
  expect(words(taskLines(ctx, "Nightly build").join(" "))).toContain("Nightly build Paused");
  expect(words(taskLines(ctx, "Check Sentry").join(" "))).toContain("Check Sentry Next run in");
  expect(await paneWords(ctx)).toContain("Nightly build Paused");
});

step("the failed task shows its last error", async (ctx: TasksWorld) => {
  expect(words(taskLines(ctx, "Check Sentry").join(" "))).toContain(
    "Last error: The server stopped during this run.",
  );
  expect(words(taskLines(ctx, "Nightly build").join(" "))).not.toContain("Last error");
  expect(await paneWords(ctx)).toContain("Last error: The server stopped during this run.");
});

step("the failed task is badged {string}", (ctx: TasksWorld, badge: string) => {
  expect(words(taskLines(ctx, "Check Sentry").join(" "))).toContain(`· ${badge}`);
  expect(words(taskLines(ctx, "Nightly build").join(" "))).not.toContain(badge);
});

step("each task shows its prompt", async (ctx: TasksWorld) => {
  const screen = await paneWords(ctx);
  for (const title of ["Nightly build", "Check Sentry"]) {
    expect(words(taskLines(ctx, title).join(" "))).toContain(`Look at ${title}`);
    expect(screen).toContain(`Look at ${title}`);
  }
});

step(
  "tasks in projects {string} and {string}",
  (ctx: TasksWorld, first: string, second: string) => {
    const projects = fixture(ctx).projects;
    for (const project of [first, second]) {
      if (!projects.includes(project)) projects.push(project);
      seed(ctx, task(`${project}-task`, `${project} review`, project));
    }
  },
);

step(
  "the user views scheduled tasks for project {string}",
  async (ctx: TasksWorld, project: string) => {
    await openTasks(ctx);
    expect(pageText(ctx)).toContain("api review");
    expect(pageText(ctx)).toContain("web review");
    // Enter on the scope row walks the projects.
    for (
      let turn = 0;
      turn < 4 && !words(pageText(ctx)).includes(`Project ${project}`);
      turn += 1
    ) {
      await chooseRow(ctx, "Project");
    }
    expect(words(pageText(ctx))).toContain(`Project ${project}`);
  },
);

step("only the tasks for {string} are listed", async (ctx: TasksWorld, project: string) => {
  const titles = sectionState(ctx).lines.filter((line) => /^ {2}\S+ review/.test(line));
  expect(titles).toHaveLength(1);
  expect(titles[0]).toContain(`${project} review`);
  const screen = await paneWords(ctx);
  expect(screen).toContain(`${project} review`);
  expect(screen).not.toContain(project === "api" ? "web review" : "api review");
});

step("a task {string}", (ctx: TasksWorld, title: string) => {
  seed(ctx, task("task-sentry", title, "api"));
});

step("the user deletes the task", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  await chooseRow(ctx, "Check Sentry");
  await chooseRow(ctx, "Delete task");
  // Deleting asks first.
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain(
    'Delete the scheduled task "Check Sentry"?',
  );
  expect(stored(ctx)).toHaveLength(1);
  await pressKey(ctx, "y");
  await settle(ctx);
});

step("it no longer runs and is no longer listed", async (ctx: TasksWorld) => {
  expect(
    mc(ctx)
      .callsTo("scheduledTasks.delete")
      .map((call) => call.payload),
  ).toEqual([{ id: "task-sentry" }]);
  expect(stored(ctx)).toEqual([]);
  expect(sectionState(ctx).title).toBe("scheduled tasks");
  expect(pageText(ctx)).not.toContain("Check Sentry");
  expect(await paneWords(ctx)).toContain("No scheduled tasks yet.");
});

step("the user follows a link to a task that was deleted", async (ctx: TasksWorld) => {
  fakeTasks(ctx);
  await openSection(ctx, "scheduledTasks", { taskId: "task-gone" });
});

step("the user is told the task is unavailable", async (ctx: TasksWorld) => {
  const message = "That scheduled task is unavailable. It may have been deleted.";
  expect(words(pageText(ctx))).toContain(message);
  expect(await paneWords(ctx)).toContain(message);
  // No editor opened: the list is shown.
  expect(sectionState(ctx).title).toBe("scheduled tasks");
});

step("the environment {string} is disconnected", (ctx: TasksWorld, label: string) => {
  linkMachine(ctx, label, false);
});

step("the user opens scheduled tasks for {string}", async (ctx: TasksWorld, label: string) => {
  await openTasks(ctx);
  for (let turn = 0; turn < 3 && !words(pageText(ctx)).includes(`Machine ${label}`); turn += 1) {
    await chooseRow(ctx, "Machine");
  }
  expect(words(pageText(ctx))).toContain(`Machine ${label}`);
});

step("the user is offered to reconnect {string}", async (ctx: TasksWorld, label: string) => {
  const message = `Reconnect ${label} to view its scheduled tasks.`;
  expect(words(pageText(ctx))).toContain(message);
  expect(await paneWords(ctx)).toContain(message);
  // Its tasks were not asked for, and trying again reads the machines anew.
  expect(
    mc(ctx)
      .callsTo("scheduledTasks.list")
      .filter((call) => call.environmentId),
  ).toEqual([]);
  expect(pageText(ctx)).not.toContain("+ New task");
  linkMachine(ctx, label, true);
  await chooseRow(ctx, "Try again");
  expect(pageText(ctx)).not.toContain(message);
  expect(mc(ctx).callsTo("scheduledTasks.list").at(-1)?.environmentId).toBe(`env-${label}`);
});

step(
  "the user saves a task and starts another before the save is answered",
  async (ctx: TasksWorld) => {
    const fake = fakeTasks(ctx);
    await newTask(ctx);
    fake.held = [];
    ctx.held = 1;
    await save(ctx);
    expect(pageText(ctx)).toContain("Saving…");
    expect(fake.held).toHaveLength(1);
    // Back to the list and into a new task while the MC has not answered.
    await pressKey(ctx, "Esc");
    await settle(ctx);
    await chooseRow(ctx, "+ New task");
    await setField(ctx, "Title", "Second task");
    expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
    for (const release of fake.held.splice(0)) release();
    fake.held = null;
    ctx.held = 0;
    await settle(ctx);
  },
);

step("the first task is saved and the new task stays open", async (ctx: TasksWorld) => {
  expect(stored(ctx).map((saved) => saved.title)).toEqual(["Check Sentry"]);
  // The second task's editor is still open, with what was typed and not saving.
  expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
  expect(words(pageText(ctx))).toContain("Title Second task");
  expect(pageText(ctx)).toContain("Save task");
  expect(await paneWords(ctx)).toContain("Title Second task");
  // And the list behind it has the first.
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(pageText(ctx)).toContain("Check Sentry");
});

step(
  "the project {string} has the branches {string}",
  (ctx: TasksWorld, _project: string, branches: string) => {
    const names = branches.split(",").map((name) => name.trim());
    mc(ctx);
    ctx.fake!.override("listRefs", (async () => ({
      refs: names.map((name, index) => ({
        name,
        current: index === 0,
        isDefault: index === 0,
        worktreePath: null,
      })),
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: names.length,
    })) as never);
  },
);

step(
  "the user starts a new task and types {string} as its base branch",
  async (ctx: TasksWorld, typed: string) => {
    await newTask(ctx, false);
    await chooseRow(ctx, "Base branch");
    expect(sectionState(ctx).title).toBe("scheduled tasks · Base branch");
    // Every branch is offered until the user narrows them.
    expect(pageText(ctx)).toContain("feature/login");
    await chooseRow(ctx, "Filter");
    await fillField(ctx, typed);
  },
);

step("the base branches offered are {string}", async (ctx: TasksWorld, offered: string) => {
  const wanted = offered.split(",").map((name) => name.trim());
  const rows = sectionState(ctx)
    .lines.map((line) => line.trim())
    .filter((line) => line !== "" && !line.startsWith("Filter"));
  expect(rows).toEqual(wanted);
  const screen = await paneWords(ctx);
  expect(screen).toContain(wanted[0]!);
  expect(screen).not.toContain("feature/login");
  // Choosing one sets it as the base.
  await chooseRow(ctx, wanted[0]!);
  expect(words(pageText(ctx))).toContain(`Base branch ${wanted[0]}`);
});

step("a new task that runs only on Wednesday", async (ctx: TasksWorld) => {
  await newTask(ctx);
  // Weekdays are on by default: turn the others off.
  for (const day of ["Monday", "Tuesday", "Thursday", "Friday"]) await chooseRow(ctx, day);
  const page = words(pageText(ctx));
  expect(page).toContain("Wednesday on");
  for (const day of ["Monday", "Tuesday", "Thursday", "Friday", "Saturday", "Sunday"]) {
    expect(page).toContain(`${day} off`);
  }
});

step("the user turns Wednesday off and saves it", async (ctx: TasksWorld) => {
  await chooseRow(ctx, "Wednesday");
  // The row does not turn off: a fixed-time task runs on some day.
  expect(words(pageText(ctx))).toContain("Wednesday on");
  expect(toggleDay([3], 3)).toEqual([3]);
  await save(ctx);
});

step("the task still runs on Wednesday", (ctx: TasksWorld) => {
  expect(savedTask(ctx).schedule).toEqual({
    type: "fixed_time",
    timeOfDay: "09:00",
    weekdays: [3],
  });
});

step("a task saved by an older version that runs every 10 seconds", (ctx: TasksWorld) => {
  seed(
    ctx,
    task("task-legacy", "Poll", "api", { schedule: { type: "interval", everyMs: 10_000 } }),
  );
});

/** Open the editor of the scenario's one task from the list. */
async function editTheTask(ctx: TasksWorld): Promise<void> {
  await openTasks(ctx);
  expect(stored(ctx)).toHaveLength(1);
  const { title } = stored(ctx)[0]!;
  await chooseRow(ctx, title);
  expect(sectionState(ctx).title).toBe(`scheduled tasks · ${title}`);
}

step("the user edits it", editTheTask);
step("the user edits the task", editTheTask);

step("the editor says saving raises the interval to a minute", async (ctx: TasksWorld) => {
  const message =
    "This task runs more often than once a minute. Saving raises its interval to one minute.";
  expect(words(pageText(ctx))).toContain(message);
  expect(await paneWords(ctx)).toContain(message);
  expect(words(pageText(ctx))).toContain("Every (minutes) 1");
});

step("saving it runs every minute", async (ctx: TasksWorld) => {
  await save(ctx);
  expect(savedTask(ctx).schedule).toEqual({ type: "interval", everyMs: 60_000 });
  expect(words(pageText(ctx))).toContain("Every 1 min");
});

// HAL-C2 #2790: the task editor lists the task's run log.
const QUEUED = "Skipped: its last prompt is still waiting in the thread's queue.";
const RUNS = [
  { id: "skip", title: "Skipped", status: "Busy", at: "2026-06-01T09:00:00.000Z" },
  { id: "manual", title: "Run now", status: "Failed", at: "2026-05-31T14:30:00.000Z" },
  { id: "scheduled", title: "On schedule", status: "Succeeded", at: "2026-05-31T09:00:00.000Z" },
];

step(
  "the task {string} ran on its schedule, failed when run by hand with {string}, and then skipped a run because its last prompt was still queued",
  (ctx: TasksWorld, title: string, error: string) => {
    seed(ctx, task("task-sentry", title, "api", { lastRunStatus: "failed", lastRunError: error }));
    const [skip, manual, scheduled] = RUNS;
    fakeTasks(ctx).logs.set("task-sentry", [
      {
        id: skip!.id,
        receivedAt: skip!.at,
        outcome: "busy",
        detail: QUEUED,
        status: null,
        error: null,
      },
      {
        id: manual!.id,
        receivedAt: manual!.at,
        outcome: "accepted",
        trigger: "manual",
        detail: null,
        status: "failed",
        error,
      },
      {
        id: scheduled!.id,
        receivedAt: scheduled!.at,
        outcome: "accepted",
        trigger: "scheduled",
        detail: null,
        status: "succeeded",
        error: null,
      },
    ] as ScheduledTaskWebhookDelivery[]);
  },
);

step("the user edits the task {string}", async (ctx: TasksWorld, title: string) => {
  await openTasks(ctx);
  await chooseRow(ctx, title);
  expect(sectionState(ctx).title).toBe(`scheduled tasks · ${title}`);
});

/** The page from its "Recent runs" heading on, once the log has loaded. */
async function recentRuns(ctx: TasksWorld): Promise<string> {
  await settle(ctx);
  const page = words(pageText(ctx));
  const at = page.indexOf("Recent runs");
  expect(at).toBeGreaterThanOrEqual(0);
  return page.slice(at);
}

step(
  "its recent runs list, newest first, the skipped run, the failed run by hand and the run on its schedule, each with its time",
  async (ctx: TasksWorld) => {
    const runs = await recentRuns(ctx);
    const where = RUNS.map((run) => {
      const line = `${run.title} · ${run.status} · ${localDateTime(new Date(run.at))}`;
      expect(runs).toContain(line);
      return runs.indexOf(line);
    });
    expect(where).toEqual([...where].sort((a, b) => a - b));
    // On screen too, once the user moves down to it.
    await selectRow(ctx, "Delete task");
    expect(await paneWords(ctx)).toContain("Recent runs");
  },
);

step(
  /^the (skipped|failed) run says "([^"]*)"$/,
  async (ctx: TasksWorld, which: string, why: string) => {
    const run = RUNS[which === "skipped" ? 0 : 1]!;
    const runs = await recentRuns(ctx);
    const line = `${run.title} · ${run.status} · ${localDateTime(new Date(run.at))}`;
    // The reason sits under its own run.
    expect(runs).toContain(`${line} ${why}`);
  },
);

// HAL-C2 #2849: an open editor lists a skipped run once the MC tells it the tasks changed.
const LAST_RUN_AT = "2026-06-01T09:00:00.000Z";
const SKIPPED_AT = "2026-06-01T09:01:00.000Z";

step(
  /^the task "([^"]*)" (ran on its schedule and its prompt still waits in its thread's queue|runs on a webhook and is still running its last request)$/,
  (ctx: TasksWorld, title: string, how: string) => {
    const hook = how.startsWith("runs on a webhook");
    seed(
      ctx,
      task("task-sentry", title, "api", hook ? { schedule: WEBHOOK, nextRunAt: null } : {}),
    );
    fakeTasks(ctx).logs.set("task-sentry", [
      {
        id: "last",
        receivedAt: LAST_RUN_AT,
        outcome: "accepted",
        trigger: hook ? "webhook" : "scheduled",
        detail: null,
        status: hook ? "running" : "succeeded",
        error: null,
      },
    ] as ScheduledTaskWebhookDelivery[]);
  },
);

step(
  /^(its next run on its schedule comes|another request reaches its webhook)$/,
  async (ctx: TasksWorld, how: string) => {
    expect(await recentRuns(ctx)).not.toContain("Skipped");
    const why = how.startsWith("its next run")
      ? QUEUED
      : "The task is still running its last request. Send it again later.";
    const fake = fakeTasks(ctx);
    fake.logs.set("task-sentry", [
      {
        id: "skip",
        receivedAt: SKIPPED_AT,
        outcome: "busy",
        detail: why,
        status: null,
        error: null,
      },
      ...(fake.logs.get("task-sentry") ?? []),
    ] as ScheduledTaskWebhookDelivery[]);
    // The MC tells its watchers the tasks changed; nothing reopens the editor.
    tellWatchers(ctx);
  },
);

step(
  "its recent runs list the skipped run first, saying {string}, without the editor being reopened",
  async (ctx: TasksWorld, why: string) => {
    expect(sectionState(ctx).title).toBe("scheduled tasks · Check Sentry");
    const runs = await recentRuns(ctx);
    const skipped = `Skipped · Busy · ${localDateTime(new Date(SKIPPED_AT))} ${why}`;
    expect(runs).toContain(skipped);
    expect(runs.indexOf(skipped)).toBeLessThan(runs.indexOf(localDateTime(new Date(LAST_RUN_AT))));
  },
);

// HAL-C2 #2865: the same on a task of another machine of the cluster.
step(
  "the task {string} on the machine {string} ran on its schedule and its prompt still waits in its thread's queue",
  (ctx: TasksWorld, title: string, label: string) => {
    seed(ctx, task("task-sentry", title, "api"), linkMachine(ctx, label).id);
    fakeTasks(ctx).logs.set("task-sentry", [
      {
        id: "last",
        receivedAt: LAST_RUN_AT,
        outcome: "accepted",
        trigger: "scheduled",
        detail: null,
        status: "succeeded",
        error: null,
      },
    ] as ScheduledTaskWebhookDelivery[]);
  },
);

step(
  "the user edits the task {string} on {string}",
  async (ctx: TasksWorld, title: string, label: string) => {
    await openTasks(ctx);
    await chooseRow(ctx, "Machine");
    expect(words(pageText(ctx))).toContain(`Machine ${label}`);
    await chooseRow(ctx, title);
    expect(sectionState(ctx).title).toBe(`scheduled tasks · ${title}`);
  },
);

step("its next run on its schedule comes on {string}", async (ctx: TasksWorld, label: string) => {
  expect(await recentRuns(ctx)).not.toContain("Skipped");
  fakeTasks(ctx).logs.set("task-sentry", [
    {
      id: "skip",
      receivedAt: SKIPPED_AT,
      outcome: "busy",
      detail: QUEUED,
      status: null,
      error: null,
    },
    ...(fakeTasks(ctx).logs.get("task-sentry") ?? []),
  ] as ScheduledTaskWebhookDelivery[]);
  // The machine's MC tells its watchers the tasks changed; nothing reopens the editor.
  const environmentId = linkMachine(ctx, label).id;
  tellWatchers(ctx, environmentId);
});

step(
  /^only the tasks of "([^"]*)" are followed, until the user leaves the page$/,
  async (ctx: TasksWorld, label: string) => {
    const laptop = linkMachine(ctx, label).id;
    expect(mc(ctx).scheduledTaskWatchers(laptop)).toBe(1);
    expect(mc(ctx).scheduledTaskWatchers()).toBe(0);
    await pressKey(ctx, "Esc");
    await pressKey(ctx, "Esc");
    expect(sectionState(ctx).id).not.toBe("scheduledTasks");
    expect(mc(ctx).scheduledTaskWatchers(laptop)).toBe(0);
  },
);

// HAL-C2 #2637: the editor has no webhook form; it carries the trigger through.
const WEBHOOK = {
  type: "webhook",
  signature: { header: "X-Hub-Signature-256", encoding: "hex", prefix: "sha256=" },
  filters: [{ path: "body.action", op: "equals", value: "opened" }],
};

// The address the terminal reached its MC at; a webhook's URL is made on it.
const ORIGIN = "http://mc.example:3780";

step("a scheduled task that runs on a webhook", (ctx: TasksWorld) => {
  ctx.hostOptions = { ...ctx.hostOptions, origin: ORIGIN };
  seed(ctx, task("task-hook", "Triage", "api", { schedule: WEBHOOK, nextRunAt: null }));
});

step("the user opens the task for editing", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  expect(words(pageText(ctx))).toContain("On a webhook");
  await chooseRow(ctx, "Triage");
  expect(sectionState(ctx).title).toBe("scheduled tasks · Triage");
});

step("the editor says it cannot change the task's trigger", async (ctx: TasksWorld) => {
  const page = words(pageText(ctx));
  expect(page).toContain("Schedule On a webhook");
  expect(page).toContain(
    "This app cannot change this trigger to another or edit its signature; saving keeps them.",
  );
  expect(page).not.toContain("Monday");
  expect(await paneWords(ctx)).toContain("This app cannot change this trigger to another");
});

step("the user renames the task and saves it", async (ctx: TasksWorld) => {
  await setField(ctx, "Title", "Triage pull requests");
  await save(ctx);
});

step("the task still runs on its webhook", (ctx: TasksWorld) => {
  const saved = savedTask(ctx);
  expect(saved.title).toBe("Triage pull requests");
  expect(saved.schedule as unknown).toEqual(WEBHOOK);
});

step('a task "Release notes" saved to run once at 2099-06-01T09:00:30Z', (ctx: TasksWorld) => {
  seed(
    ctx,
    task("task-once", "Release notes", "api", {
      schedule: { type: "once", runAt: "2099-06-01T09:00:30.000Z" },
    }),
  );
});

step("the user changes that task's prompt and saves it", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  expect(words(pageText(ctx))).toContain("Once,");
  await chooseRow(ctx, "Release notes");
  const page = words(pageText(ctx));
  expect(page).toContain("Schedule Once, at a date and time");
  // The editor shows the run in this machine's time, which is not 2099-06-01 everywhere.
  expect(page).toContain(`Runs at ${localDateTime(new Date("2099-06-01T09:00:30.000Z"))}`);
  expect(page).not.toContain("Monday");
  await chooseRow(ctx, "Prompt");
  await fillField(ctx, "Draft the release notes");
  await save(ctx);
});

step("the task still runs once at 2099-06-01T09:00:30Z", (ctx: TasksWorld) => {
  const saved = savedTask(ctx);
  expect(saved.prompt).toBe("Draft the release notes");
  expect(saved.schedule).toEqual({ type: "once", runAt: "2099-06-01T09:00:30.000Z" });
});

step("the user edits the task and another client deletes it", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  await chooseRow(ctx, "Check Sentry");
  expect(sectionState(ctx).title).toBe("scheduled tasks · Check Sentry");
  expect(pageText(ctx)).not.toContain("no longer exists");
  // The MC tells its watchers the task is gone.
  fakeTasks(ctx).byMachine.set("", []);
  mc(ctx).emitScheduledTasks([]);
  await settle(ctx);
});

step("the editor says the task no longer exists", async (ctx: TasksWorld) => {
  const message = "This task no longer exists. It was deleted from another client.";
  expect(words(pageText(ctx))).toContain(message);
  expect(await paneWords(ctx)).toContain(message);
  // The editor stays open with what the user had, and saving is refused by the MC.
  expect(sectionState(ctx).title).toBe("scheduled tasks · Check Sentry");
  expect(pageText(ctx)).not.toContain("Delete task");
  await selectRow(ctx, "Save task");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(words(pageText(ctx))).toContain("Schedule task not found.");
  expect(stored(ctx)).toEqual([]);
});

// HAL-C2 #2850: the editor reads the URL itself; rotating it asks first.
const hookUrl = (ctx: TasksWorld) =>
  `${ORIGIN}/hooks/scheduled-tasks/task-hook/${fakeTasks(ctx).tokens.get("task-hook")}`;

/** The page without its spaces and line breaks: a long URL wraps where the pane ends. */
const unwrapped = (ctx: TasksWorld) => pageText(ctx).replace(/\s+/g, "");

const statusLine = (ctx: TasksWorld) =>
  ctx.host!.state.get("status") as { readonly kind: string; readonly text: string };

step("the editor shows the task's webhook URL", async (ctx: TasksWorld) => {
  await settle(ctx);
  const url = hookUrl(ctx);
  expect(unwrapped(ctx)).toContain(`URL${url}`);
  // The task list never carried it.
  expect(JSON.stringify(stored(ctx))).not.toContain(fakeTasks(ctx).tokens.get("task-hook")!);
  expect(await paneWords(ctx)).toContain("Copy URL");
});

step("the user can copy the URL", async (ctx: TasksWorld) => {
  await chooseRow(ctx, "Copy URL");
  expect(ctx.clipboard?.at(-1)).toBe(hookUrl(ctx));
  expect(statusLine(ctx)).toEqual({ kind: "success", text: "Webhook URL copied." });
});

// HAL-C2 #2872: a webhook task on another machine, with that machine's webhook address or none.
const remoteHook = (ctx: TasksWorld, base: string | null) => {
  ctx.hostOptions = { ...ctx.hostOptions, origin: ORIGIN };
  const laptop = linkMachine(ctx, "Laptop");
  seed(ctx, task("task-hook", "Triage", "api", { schedule: WEBHOOK, nextRunAt: null }), laptop.id);
  if (base !== null) fakeTasks(ctx).advertised.set(laptop.id, base);
};

const remotePath = (ctx: TasksWorld) =>
  `/hooks/scheduled-tasks/task-hook/${fakeTasks(ctx).tokens.get("task-hook")}`;

step(
  /^a webhook task on another machine whose webhook address is "([^"]+)"$/,
  (ctx: TasksWorld, base: string) => remoteHook(ctx, base),
);

step("a webhook task on another machine with no webhook address", (ctx: TasksWorld) =>
  remoteHook(ctx, null),
);

step("the user opens that task for editing", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  await chooseRow(ctx, "Machine");
  expect(words(pageText(ctx))).toContain("Machine Laptop");
  await chooseRow(ctx, "Triage");
  expect(sectionState(ctx).title).toBe("scheduled tasks · Triage");
  await settle(ctx);
});

step(/^the editor shows the task's URL at "([^"]+)"$/, async (ctx: TasksWorld, base: string) => {
  await settle(ctx);
  expect(unwrapped(ctx)).toContain(`URL${base}${remotePath(ctx)}`);
  expect(pageText(ctx)).not.toContain("Send requests to this path");
});

step("the user can copy that URL", async (ctx: TasksWorld) => {
  const base = [...fakeTasks(ctx).advertised.values()][0];
  await chooseRow(ctx, "Copy URL");
  expect(ctx.clipboard?.at(-1)).toBe(`${base}${remotePath(ctx)}`);
  expect(statusLine(ctx)).toEqual({ kind: "success", text: "Webhook URL copied." });
});

step("the editor shows the task's URL path", async (ctx: TasksWorld) => {
  await settle(ctx);
  expect(unwrapped(ctx)).toContain(`URL${remotePath(ctx)}`);
  expect(unwrapped(ctx)).not.toContain(`${ORIGIN}${remotePath(ctx)}`);
});

step(
  "the editor says to send requests to that path at the other machine's address",
  (ctx: TasksWorld) => {
    expect(words(pageText(ctx))).toContain("Send requests to this path at Laptop's address.");
  },
);

step("the user rotates the task's URL and confirms", async (ctx: TasksWorld) => {
  await settle(ctx);
  const old = hookUrl(ctx);
  expect(unwrapped(ctx)).toContain(`URL${old}`);
  ctx.oldHookUrl = old;
  await chooseRow(ctx, "Rotate URL");
  // Rotating asks first: every sender using the URL stops working.
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain(
    "Every sender using the current one stops working.",
  );
  expect(mc(ctx).callsTo("scheduledTasks.rotateWebhookToken")).toHaveLength(0);
  await pressKey(ctx, "y");
  await settle(ctx);
});

step("the editor shows the task's new webhook URL", async (ctx: TasksWorld) => {
  expect(mc(ctx).callsTo("scheduledTasks.rotateWebhookToken")).toHaveLength(1);
  const url = hookUrl(ctx);
  expect(url).not.toBe(ctx.oldHookUrl);
  expect(unwrapped(ctx)).toContain(`URL${url}`);
  expect(unwrapped(ctx)).not.toContain(ctx.oldHookUrl!);
  expect(statusLine(ctx).kind).toBe("success");
  expect(statusLine(ctx).text).toContain("Webhook URL rotated.");
});

// --- a refused send keeps its reason (upstream #32115) ---------------------------------------

step("the local time zone of the MC is used for times of day", () => {});

step("a scheduled task requests a fresh session in its bound thread", (ctx: TasksWorld) => {
  seed(
    ctx,
    task("task-fresh", "Check CI", "demo", { threadId: "t1", threadMode: "fresh_session" }),
  );
});

// What the MC stores when a due send is refused (`Handoff.too_big/1`, in `lastRunError`).
const TOO_BIG =
  "This message does not fit in the model's context window, even in a new conversation: its text takes about 1250 tokens, and 750 of the 1000 are free once the agent has room to work. Shorten it.";

step("the MC refuses the send", async (ctx: TasksWorld) => {
  const tasks = stored(ctx);
  tasks[0] = { ...tasks[0]!, lastRunStatus: "failed", lastRunError: TOO_BIG } as ScheduledTask;
  tellWatchers(ctx);
  await settle(ctx);
});

step(
  "the task's last error still gives the specific reason when reopened",
  async (ctx: TasksWorld) => {
    // Leave the page and open it again: the MC's list is read anew.
    await openTasks(ctx);
    await pressKey(ctx, "Esc");
    await settle(ctx);
    await openTasks(ctx);
    const lines = words(taskLines(ctx, "Check CI").join(" "));
    expect(lines).toContain("Last error: This message does not fit in the model's context window");
    expect(await paneWords(ctx)).toContain("does not fit in the model's context window");
  },
);

// --- a new worktree outside Git runs in the project folder (upstream #36821) -------------------

step("a project folder is outside any Git repository", (ctx: TasksWorld) => {
  ctx.outsideGit = new Set(["demo"]);
});

step("the user saves a scheduled task requesting a new worktree", async (ctx: TasksWorld) => {
  await newTask(ctx);
  // A new task starts in a new worktree.
  await chooseWorkspace(ctx, "A new worktree");
  await save(ctx);
  expect(mc(ctx).callsTo("scheduledTasks.upsert")).toHaveLength(1);
});

step("the task is saved to run in the project folder", (ctx: TasksWorld) => {
  expect(savedTask(ctx).workspaceStrategy).toEqual({ type: "root" });
});

step("its runs start there", async (ctx: TasksWorld) => {
  // Reopened, the editor says the task runs in the project checkout, and offers no base
  // branch to make a worktree from.
  await chooseRow(ctx, "Check Sentry");
  const page = words(pageText(ctx));
  expect(page).toContain("Runs in The project checkout");
  expect(page).not.toContain("Base branch");
  expect(await paneWords(ctx)).toContain("Runs in The project checkout");
});

// Upstream #30326: where a task's runs go is chosen in the editor.
const lastUpsert = (ctx: TasksWorld) => {
  const call = mc(ctx).callsTo("scheduledTasks.upsert").at(-1)!;
  // The save went to the MC that owns the task.
  expect(call.environmentId).toBe(fakeTasks(ctx).owner || undefined);
  return call.payload as Record<string, unknown>;
};

const DESTINATIONS = {
  "New thread each run": "new_thread",
  "One thread": "continue",
  "One thread, fresh session each run": "fresh_session",
} as const;

/** Open the destination picker, which lists the ways runs go and the project's threads. */
async function openDestination(ctx: TasksWorld): Promise<void> {
  await chooseRow(ctx, "Destination");
  expect(sectionState(ctx).title).toBe("scheduled tasks · Destination");
}

step(
  /^the user creates the task "Check Sentry" with the destination "([^"]+)"$/,
  async (ctx: TasksWorld, destination: keyof typeof DESTINATIONS) => {
    await newTask(ctx);
    // A new task starts with a thread each run.
    expect(words(pageText(ctx))).toContain("Destination New thread each run");
    await openDestination(ctx);
    // The picker lists every way runs go, and what is picked is what the row then says.
    for (const label of Object.keys(DESTINATIONS)) expect(pageText(ctx)).toContain(label);
    await chooseRow(ctx, destination);
    expect(sectionState(ctx).title).toBe("scheduled tasks · new task");
    expect(words(pageText(ctx))).toContain(`Destination ${destination}`);
    await save(ctx);
    expect(lastUpsert(ctx)["threadMode"]).toBe(DESTINATIONS[destination]);
  },
);

step("it has run twice", (ctx: TasksWorld) => {
  const id = savedTask(ctx).id;
  runTask(ctx, id);
  runTask(ctx, id);
  expect(fakeTasks(ctx).runs.get(id)).toHaveLength(2);
});

/** The task's runs, once the scenario has run it. */
const runsOf = (ctx: TasksWorld) => fakeTasks(ctx).runs.get(stored(ctx)[0]!.id)!;

step("each run started its own thread", (ctx: TasksWorld) => {
  const [first, second] = runsOf(ctx);
  expect(first!.threadId).not.toBe(second!.threadId);
  expect(stored(ctx)[0]!.threadId).toBeNull();
});

step(
  "both runs went into the thread its first run started, in one conversation",
  (ctx: TasksWorld) => {
    const [first, second] = runsOf(ctx);
    expect(second!.threadId).toBe(first!.threadId);
    expect(String(stored(ctx)[0]!.threadId)).toBe(first!.threadId);
    expect([first!.freshSession, second!.freshSession]).toEqual([false, false]);
  },
);

step("both runs went into that thread, the second starting a fresh session", (ctx: TasksWorld) => {
  const [first, second] = runsOf(ctx);
  expect(second!.threadId).toBe(first!.threadId);
  expect(String(stored(ctx)[0]!.threadId)).toBe(first!.threadId);
  expect([first!.freshSession, second!.freshSession]).toEqual([false, true]);
});

// Upstream #31379: a task's thread is moved from its editor, not by deleting the task.
const THREAD_AT = "2026-05-31T09:00:00.000Z";

/** The task "Check Sentry" bound to a thread, with three past runs, on this MC or a machine's. */
function seedBoundTask(ctx: TasksWorld, title: string, thread: string, machine: string | null) {
  const threads: Array<[string, string]> = [];
  fixture(ctx).threads = threads;
  // The merged shell names another machine's projects `${machineId}:${projectId}`.
  const own = (project: string) =>
    machine === null ? project : `${linkMachine(ctx, machine).id}:${project}`;
  for (const name of [thread, "Ops log", "Release notes"]) threads.push([own("api"), name]);
  // Another project's thread is no destination for this task.
  threads.push([own("web"), "Web log"]);
  fixture(ctx).projects.push("web");
  // This machine's thread of the same name in a project of the same id is no destination either.
  if (machine !== null) threads.push(["api", "Local log"]);
  const environmentId = machine === null ? "" : linkMachine(ctx, machine).id;
  fakeTasks(ctx).owner = environmentId;
  fakeTasks(ctx).ownerLabel = machine;
  seed(
    ctx,
    task("task-sentry", title, "api", {
      threadId: `thread-${thread}`,
      threadMode: "continue",
      runCount: 3,
      lastRunAt: THREAD_AT,
      schedule: { type: "interval", everyMs: 3_600_000 },
      prompt: "Look at the new Sentry issues.",
    }),
    environmentId,
  );
  fakeTasks(ctx).logs.set(
    "task-sentry",
    [3, 2, 1].map((n) => ({
      id: `run-${n}`,
      receivedAt: `2026-05-3${n}T09:00:00.000Z`,
      outcome: "accepted",
      trigger: "scheduled",
      detail: null,
      status: "succeeded",
      error: null,
    })) as ScheduledTaskWebhookDelivery[],
  );
}

step(
  /^the task "([^"]+)" runs into the thread "([^"]+)" and has run three times$/,
  (ctx: TasksWorld, title: string, thread: string) => seedBoundTask(ctx, title, thread, null),
);

step(
  /^the task "([^"]+)" on the machine "([^"]+)" runs into the thread "([^"]+)" and has run three times$/,
  (ctx: TasksWorld, title: string, machine: string, thread: string) =>
    seedBoundTask(ctx, title, thread, machine),
);

step(
  /^the user picks the thread "([^"]+)" in the same project as its destination$/,
  async (ctx: TasksWorld, thread: string) => {
    await openTasks(ctx);
    const label = fakeTasks(ctx).ownerLabel;
    if (label !== null) {
      await chooseRow(ctx, "Machine");
      expect(words(pageText(ctx))).toContain(`Machine ${label}`);
    }
    await chooseRow(ctx, "Check Sentry");
    expect(words(pageText(ctx))).toContain("Destination One thread: Sentry triage");
    await openDestination(ctx);
    // Only this project's threads: the other project's is not offered.
    expect(pageText(ctx)).toContain(`Thread: ${thread}`);
    expect(pageText(ctx)).not.toContain("Web log");
    // Nor another machine's thread of a project with the same id.
    expect(pageText(ctx)).not.toContain("Local log");
    await chooseRow(ctx, `Thread: ${thread}`);
    expect(words(pageText(ctx))).toContain(`Destination One thread: ${thread}`);
    await save(ctx);
  },
);

step(/^its next run goes into "([^"]+)"$/, (ctx: TasksWorld, thread: string) => {
  const saved = savedTask(ctx);
  expect(lastUpsert(ctx)).toMatchObject({
    threadId: `thread-${thread}`,
    threadMode: "continue",
  });
  runTask(ctx, saved.id);
  expect(fakeTasks(ctx).runs.get(saved.id)!.at(-1)!.threadId).toBe(`thread-${thread}`);
});

step("it keeps its schedule, prompt and three past runs", async (ctx: TasksWorld) => {
  // The save changed the thread alone; the three runs it ran before are still its log.
  const saved = stored(ctx)[0]!;
  expect(saved.schedule).toEqual({ type: "interval", everyMs: 3_600_000 });
  expect(saved.prompt).toBe("Look at the new Sentry issues.");
  expect(saved.runCount).toBe(4);
  await chooseRow(ctx, "Check Sentry");
  const runs = await recentRuns(ctx);
  expect(runs.match(/On schedule · Succeeded/g)).toHaveLength(3);
});

step(
  /^the destination can be searched among the project's threads or set back to "([^"]+)"$/,
  async (ctx: TasksWorld, back: string) => {
    await openDestination(ctx);
    await chooseRow(ctx, "Filter");
    await fillField(ctx, "release");
    // Narrowed to the one match.
    expect(pageText(ctx)).toContain("Thread: Release notes");
    expect(pageText(ctx)).not.toContain("Thread: Sentry triage");
    expect(pageText(ctx)).not.toContain("Thread: Ops log");
    await chooseRow(ctx, "Filter");
    await fillField(ctx, "");
    await chooseRow(ctx, back);
    expect(words(pageText(ctx))).toContain(`Destination ${back}`);
    await save(ctx);
    expect(lastUpsert(ctx)).toMatchObject({
      threadMode: "new_thread",
      threadId: null,
    });
    expect(stored(ctx)[0]!.threadId).toBeNull();
  },
);

// Upstream #15085: a webhook trigger, chosen in the editor, runs the prompt on a request.
step("a task whose trigger is a webhook", async (ctx: TasksWorld) => {
  ctx.hostOptions = { ...ctx.hostOptions, origin: ORIGIN };
  await newTask(ctx);
  // The trigger is one of the editor's choices, after the timed ones.
  for (
    let turn = 0;
    turn < 4 && !words(pageText(ctx)).includes("Schedule On a webhook");
    turn += 1
  ) {
    await chooseRow(ctx, "Schedule");
  }
  expect(words(pageText(ctx))).toContain("Schedule On a webhook");
  await save(ctx);
  expect(savedTask(ctx).schedule).toEqual({ type: "webhook" });
});

step("something sends the task's secret URL a request", async (ctx: TasksWorld) => {
  const id = stored(ctx)[0]!.id;
  await chooseRow(ctx, "Check Sentry");
  await settle(ctx);
  // The editor shows the secret URL a sender uses; the MC runs the task it reaches, with
  // the request as the run's input.
  const url = `${ORIGIN}/hooks/scheduled-tasks/${id}/${fakeTasks(ctx).tokens.get(id)}`;
  expect(unwrapped(ctx)).toContain(`URL${url}`);
  expect(await paneWords(ctx)).toContain("Copy URL");
  runTask(ctx, id, { body: { action: "opened" } });
});

step("the prompt runs with the request as its input", (ctx: TasksWorld) => {
  const [run] = runsOf(ctx);
  expect(run!.input).toEqual({ body: { action: "opened" } });
  expect(stored(ctx)[0]!.runCount).toBe(1);
  expect(stored(ctx)[0]!.prompt).toBe("Look at the new Sentry issues.");
});

// Upstream #22194: the run log says which filter turned a request away.
const FILTERED = "Filter 2 (body.action) did not match.";

step(
  /^a webhook task with two filters, the second on "([^"]+)"$/,
  (ctx: TasksWorld, path: string) => {
    seed(
      ctx,
      task("task-hook", "Triage", "api", {
        schedule: {
          type: "webhook",
          filters: [
            { path: "headers.x-github-event", op: "equals", value: "pull_request" },
            { path, op: "equals", value: "opened" },
          ],
        },
        nextRunAt: null,
        runCount: 0,
        lastRunStatus: "never",
      }),
    );
  },
);

step("a request matches the first filter but not the second", (ctx: TasksWorld) => {
  const hooked = stored(ctx)[0]!;
  const filters = (
    hooked.schedule as unknown as { filters: Array<{ path: string; value: string }> }
  ).filters;
  const request: Record<string, string> = {
    "headers.x-github-event": "pull_request",
    "body.action": "closed",
  };
  // The MC logs the first filter that failed, and a filtered request is not a run.
  const failed = filters.findIndex((filter) => request[filter.path] !== filter.value);
  expect(failed).toBe(1);
  fakeTasks(ctx).logs.set("task-hook", [
    {
      id: "delivery",
      receivedAt: SKIPPED_AT,
      outcome: "filtered",
      detail: `Filter ${failed + 1} (${filters[failed]!.path}) did not match.`,
      status: null,
      error: null,
    },
  ] as ScheduledTaskWebhookDelivery[]);
});

step(
  /^its delivery is logged as filtered with "([^"]+)"$/,
  async (ctx: TasksWorld, says: string) => {
    expect(says).toBe(FILTERED);
    await openTasks(ctx);
    await chooseRow(ctx, "Triage");
    const runs = await recentRuns(ctx);
    expect(runs).toContain(`Skipped · Filtered · ${localDateTime(new Date(SKIPPED_AT))} ${says}`);
    await selectRow(ctx, "Delete task");
    expect(await paneWords(ctx)).toContain("Skipped · Filtered");
  },
);

step("it is not counted as a run", async (ctx: TasksWorld) => {
  const runs = await recentRuns(ctx);
  // Skipped, not a run of the task: nothing ran and its list row still says it never ran.
  expect(runs).not.toContain("Webhook ·");
  expect(stored(ctx)[0]!.runCount).toBe(0);
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(words(taskLines(ctx, "Triage").join(" "))).toContain("Never run");
});

// Upstream #30326: the MC deletes a one-thread task with its thread.
const DELETES = "Deleting its thread deletes this task too.";

step(
  /^the user picks the destination "([^"]+)" for the task "([^"]+)"$/,
  async (ctx: TasksWorld, destination: string, title: string) => {
    seed(ctx, task("task-sentry", title, "api"));
    await openTasks(ctx);
    await chooseRow(ctx, title);
    expect(pageText(ctx)).not.toContain(DELETES);
    await openDestination(ctx);
    await chooseRow(ctx, destination);
    expect(words(pageText(ctx))).toContain(`Destination ${destination}`);
  },
);

step("the editor says deleting its thread deletes the task too", async (ctx: TasksWorld) => {
  await selectRow(ctx, "Destination");
  expect(await paneWords(ctx)).toContain(DELETES);
});

// Upstream #31764: from a task that posts into one thread to that thread.
step(/^a task that runs in the thread "([^"]+)"$/, (ctx: TasksWorld, thread: string) => {
  fixture(ctx).threads = [
    ["api", "Something else"],
    ["api", thread],
  ];
  seed(
    ctx,
    task("task-triage", "Triage", "api", { threadId: `thread-${thread}`, threadMode: "continue" }),
  );
});

step("the user opens scheduled tasks in the terminal", (ctx: TasksWorld) => openTasks(ctx));

step(
  /^the user chooses "([^"]+)" in the task's editor$/,
  async (ctx: TasksWorld, choice: string) => {
    await chooseRow(ctx, "Triage");
    // With something typed and not saved, it asks first: a no stays in the editor.
    await setField(ctx, "Title", "Triage the night");
    await chooseRow(ctx, choice);
    expect(ctx.host!.state.get("mode")).toBe("sectionConfirm");
    await pressKey(ctx, "n");
    expect(sectionState(ctx).title).toBe("scheduled tasks · Triage the night");
    await save(ctx);
    // Saved: nothing is lost, and it opens at once.
    await chooseRow(ctx, "Triage the night");
    await chooseRow(ctx, choice);
  },
);

step(/^settings close and "([^"]+)" is open$/, async (ctx: TasksWorld, thread: string) => {
  await settle(ctx);
  expect(sectionState(ctx).open).toBe(false);
  expect(ctx.host!.state.get("mode")).toBe("compose");
  expect((ctx.host!.state.get("page") as { threadId: string }).threadId).toBe(`thread-${thread}`);
});

step("a task that starts a new thread each run", (ctx: TasksWorld) => {
  fixture(ctx).threads = [["api", "Nightly triage"]];
  seed(ctx, task("task-triage", "Triage", "api"));
});

step("the task offers no thread to open", async (ctx: TasksWorld) => {
  await openTasks(ctx);
  await chooseRow(ctx, "Triage");
  expect(words(pageText(ctx))).toContain("Destination New thread each run");
  expect(pageText(ctx)).not.toContain("Open thread");
});

// Upstream #36628: runs into a thread use the thread's model, not the one kept with the task.
step(
  /^thread "([^"]+)" uses model "([^"]+)" and the task default model is "([^"]+)"$/,
  async (ctx: TasksWorld, thread: string, model: string, taskModel: string) => {
    fixture(ctx).threads = [["api", thread, { instanceId: "codex", model: "multi-turn" }]];
    seed(ctx, task("task-bound", "Bound", "api", { threadId: `thread-${thread}` }));
    await connected(ctx);
    ctx.fake!.override("listModels", (async () => [
      { instanceId: "claude", model: "claude-model", label: taskModel, providerLabel: "Claude" },
      { instanceId: "codex", model: "codex-model", label: taskModel, providerLabel: "Codex" },
      { instanceId: "codex", model: "multi-turn", label: model, providerLabel: "Codex" },
    ]) as never);
  },
);

step(
  /^the user creates or edits a scheduled task bound to continue thread "([^"]+)"$/,
  async (ctx: TasksWorld, thread: string) => {
    await newTask(ctx);
    // Its own model, and free to change, until it is bound to the thread.
    expect(words(pageText(ctx))).toContain("Model Claude · Showcase");
    await chooseRow(ctx, "Model");
    expect(sectionState(ctx).title).toBe("scheduled tasks · Model");
    await pressKey(ctx, "Esc");
    await openDestination(ctx);
    await chooseRow(ctx, `Thread: ${thread}`);
  },
);

step(
  /^the Model picker is disabled and displays "([^"]+)"$/,
  async (ctx: TasksWorld, model: string) => {
    const locked = async (title: string) => {
      expect(words(pageText(ctx))).toContain(`Model Codex · ${model}`);
      expect(words(pageText(ctx))).toContain("Runs use the thread's model.");
      await chooseRow(ctx, "Model");
      expect(sectionState(ctx).title).toBe(title);
    };
    // The new task, then one saved bound.
    await locked("scheduled tasks · new task");
    await pressKey(ctx, "Esc");
    await chooseRow(ctx, "Bound");
    await locked("scheduled tasks · Bound");
    // A thread each run again: the task's own model shows, free to change.
    await openDestination(ctx);
    await chooseRow(ctx, "New thread each run");
    expect(words(pageText(ctx))).toContain("Model Codex · Showcase");
  },
);

// Upstream #22194, #22234: which requests a webhook task runs for.
step("a saved webhook task", (ctx: TasksWorld) => {
  ctx.hostOptions = { ...ctx.hostOptions, origin: ORIGIN };
  const schedule = {
    ...WEBHOOK,
    filters: [{ path: "headers.x-github-event", op: "equals", value: "pull_request" }],
    dedupe: { replayKey: "{{headers.x-github-delivery}}" },
  };
  seed(ctx, task("task-hook", "Triage", "api", { schedule, nextRunAt: null }));
});

step(
  /^the user adds the filter "([^"]+)" equals "([^"]+)" and saves$/,
  async (ctx: TasksWorld, path: string, value: string) => {
    await openTasks(ctx);
    await chooseRow(ctx, "Triage");
    // One it cannot read is asked for again, as it was typed.
    await chooseRow(ctx, "+ Add a filter");
    await fillField(ctx, `${path} is ${value}`);
    expect(sectionState(ctx).input?.value).toBe(`${path} is ${value}`);
    await fillField(ctx, `${path} equals ${value}`);
    expect(words(pageText(ctx))).toContain(`Filter 2 ${path} equals ${value}`);
    // Another client adds one of its own while the editor is open.
    const hooked = structuredClone(stored(ctx)[0]!) as unknown as { schedule: typeof WEBHOOK };
    hooked.schedule.filters.push({ path: "body.draft", op: "equals", value: "false" });
    fakeTasks(ctx).byMachine.set("", [hooked as unknown as ScheduledTask]);
    tellWatchers(ctx);
    await settle(ctx);
    // The user is told first; both filters show, and saving again keeps both.
    await save(ctx);
    expect(words(pageText(ctx))).toContain("The task's schedule was changed elsewhere");
    expect(words(pageText(ctx))).toContain("Filter 2 body.draft equals false");
    expect(words(pageText(ctx))).toContain(`Filter 3 ${path} equals ${value}`);
    await save(ctx);
  },
);

step(
  /^the task runs only for requests whose action is "([^"]+)"$/,
  (ctx: TasksWorld, action: string) => {
    // The MC runs a request every filter matches; the other client's filter, the key and the
    // signature are as they were.
    expect(savedTask(ctx).schedule as unknown).toEqual({
      ...WEBHOOK,
      filters: [
        { path: "headers.x-github-event", op: "equals", value: "pull_request" },
        { path: "body.draft", op: "equals", value: "false" },
        { path: "body.action", op: "equals", value: action },
      ],
      dedupe: { replayKey: "{{headers.x-github-delivery}}" },
    });
    // Only what the user changed was sent.
    expect(Object.keys(lastUpsert(ctx).schedule as object).toSorted()).toEqual(["filters", "type"]);
  },
);

step("the user edits a webhook task", async (ctx: TasksWorld) => {
  seed(ctx, task("task-hook", "Triage", "api", { schedule: WEBHOOK, nextRunAt: null }));
  await openTasks(ctx);
  await chooseRow(ctx, "Triage");
});

step(
  /^the field that drops repeated deliveries is called "([^"]+)"$/,
  async (ctx: TasksWorld, label: string) => {
    await setField(ctx, label, "{{headers.x-github-delivery}}");
    expect(words(pageText(ctx))).toContain(`${label} {{headers.x-github-delivery}}`);
    await save(ctx);
    // Saved as the key that drops a repeat, beside the filters and signature it had.
    expect(savedTask(ctx).schedule as unknown).toEqual({
      ...WEBHOOK,
      dedupe: { replayKey: "{{headers.x-github-delivery}}" },
    });
    await chooseRow(ctx, "Triage");
  },
);

step("beside it the user is told a repeated key is dropped for seven days", async (ctx: World) => {
  await selectRow(ctx, "Duplicate request key");
  expect(await paneWords(ctx)).toContain(
    "A request whose key was seen in the last seven days is dropped.",
  );
});

// Upstream #22234: the key that drops a repeat, and the pair that groups requests into one run.
const REPLAY_KEY = "{{body.delivery}}";
const COALESCE_KEY = "{{body.pull_request.number}}";

step(
  /^the user sets its replay key, its coalesce key and a (\d+) second window, and saves$/,
  async (ctx: TasksWorld, seconds: string) => {
    await editTheTask(ctx);
    expect(words(pageText(ctx))).toContain(
      "Group requests by — Each request runs the task on its own.",
    );
    await setField(ctx, "Duplicate request key", REPLAY_KEY);
    await setField(ctx, "Group requests by", COALESCE_KEY);
    // Half a pair is not sent; the form says what is missing.
    await save(ctx);
    expect(mc(ctx).callsTo("scheduledTasks.upsert")).toHaveLength(0);
    expect(words(pageText(ctx))).toContain("Requests are grouped for a time: give the window");
    await setField(ctx, "Wait (seconds)", seconds);
    await save(ctx);
  },
);

step(
  /^repeated deliveries are dropped and deliveries for the same item wait (\d+) seconds to run once$/,
  async (ctx: TasksWorld, seconds: string) => {
    // What the MC drops and groups by, beside the filter and signature the task had.
    const dedupe = {
      replayKey: REPLAY_KEY,
      coalesceKey: COALESCE_KEY,
      coalesceWindowSeconds: Number(seconds),
    };
    expect(savedTask(ctx).schedule as unknown).toMatchObject({
      signature: WEBHOOK.signature,
      filters: [{ path: "headers.x-github-event", op: "equals", value: "pull_request" }],
      dedupe,
    });
    expect(lastUpsert(ctx).schedule).toEqual({ type: "webhook", dedupe });
    // Opened again, the editor says so.
    await editTheTask(ctx);
    const page = words(pageText(ctx));
    expect(page).toContain(
      `Duplicate request key ${REPLAY_KEY} A request whose key was seen in the last seven days is dropped.`,
    );
    expect(page).toContain(
      `Group requests by ${COALESCE_KEY} Wait (seconds) ${seconds} Requests with the same key run the task once`,
    );
    await selectRow(ctx, "Wait (seconds)");
    expect(await paneWords(ctx)).toContain(`Wait (seconds) ${seconds}`);
  },
);

// HAL-C2 #4408: what a grouping task's run log says.
const WINDOW_AT = "2026-06-01T09:00:00.000Z";
const JOINED_AT = "2026-06-01T09:01:00.000Z";

step(
  /^a webhook task that groups requests, whose last run was filled in from "([^"]+)"$/,
  (ctx: TasksWorld, prompt: string) => {
    ctx.hostOptions = { ...ctx.hostOptions, origin: ORIGIN };
    const dedupe = { coalesceKey: COALESCE_KEY, coalesceWindowSeconds: 300 };
    const schedule = { ...WEBHOOK, dedupe };
    seed(ctx, task("task-hook", "Triage", "api", { schedule, nextRunAt: null }));
    fakeTasks(ctx).logs.set("task-hook", [
      {
        id: "ran",
        receivedAt: LAST_RUN_AT,
        outcome: "accepted",
        trigger: "webhook",
        detail: null,
        prompt,
        status: "succeeded",
        error: null,
      },
    ] as ScheduledTaskWebhookDelivery[]);
  },
);

step("a request opened a window that another joined", (ctx: TasksWorld) => {
  const { logs } = fakeTasks(ctx);
  logs.set("task-hook", [
    {
      id: "joined",
      receivedAt: JOINED_AT,
      outcome: "duplicate",
      detail: "Grouped into the run of an earlier request.",
      coalescedInto: "window",
      status: null,
      error: null,
    },
    {
      id: "window",
      receivedAt: WINDOW_AT,
      outcome: "accepted",
      trigger: "webhook",
      detail: null,
      status: null,
      error: null,
    },
    ...logs.get("task-hook")!,
  ] as ScheduledTaskWebhookDelivery[]);
});

step(
  "the first request waits for its window to close and the second is grouped with it",
  async (ctx: TasksWorld) => {
    const runs = await recentRuns(ctx);
    const at = (iso: string) => localDateTime(new Date(iso));
    expect(runs).toContain(
      `Webhook · Grouped · ${at(JOINED_AT)} It came in while an earlier request was waiting, and one run is for both.`,
    );
    expect(runs).toContain(
      `Webhook · Waiting · ${at(WINDOW_AT)} It runs once its grouping window closes`,
    );
    expect(runs).not.toContain("Running");
    expect(runs).not.toContain("Duplicate");
  },
);

step(/^the run says it was filled in from "([^"]+)"$/, async (ctx: TasksWorld, prompt: string) => {
  const line = `Webhook · Succeeded · ${localDateTime(new Date(LAST_RUN_AT))} Prompt: ${prompt}`;
  expect(await recentRuns(ctx)).toContain(line);
});

// HAL-C2 #4408: the MC refuses a schedule made on one that is no longer the task's.
step(
  /^the user changes its time to "([^"]+)" while another client changes it to "([^"]+)", and saves$/,
  async (ctx: TasksWorld, mine: string, theirs: string) => {
    await editTheTask(ctx);
    await setField(ctx, "Time", mine);
    const schedule = { type: "fixed_time", timeOfDay: theirs };
    fakeTasks(ctx).byMachine.set("", [{ ...stored(ctx)[0]!, schedule } as ScheduledTask]);
    await save(ctx);
  },
);

step(
  /^the user is told it now runs "([^"]+)", and their "([^"]+)" is still in the editor$/,
  async (ctx: TasksWorld, now: string, mine: string) => {
    expect(mc(ctx).callsTo("scheduledTasks.upsert")).toHaveLength(1);
    const page = words(pageText(ctx));
    expect(page).toContain("The task's schedule was changed elsewhere");
    expect(page).toContain(`It is now "${now}".`);
    expect(page).toContain(`Time ${mine}`);
    // On screen where the user is: the row they saved from, and the status row.
    expect(await paneWords(ctx)).toContain(`It is now "${now}".`);
    expect(statusText(ctx)).toContain("The task's schedule was changed elsewhere");
  },
);

step(
  /^the user can open the task as it is now, or save their "([^"]+)" over it$/,
  async (ctx: TasksWorld, mine: string) => {
    await chooseRow(ctx, "Open the task as it is now");
    expect(ctx.host!.state.get("mode")).toBe("sectionConfirm");
    await pressKey(ctx, "n");
    await save(ctx);
    expect(savedTask(ctx).schedule).toMatchObject({ timeOfDay: mine });
    // From the start again, taking the task as it is this time.
    const theirs = { type: "fixed_time", timeOfDay: "07:00" };
    await editTheTask(ctx);
    await setField(ctx, "Time", "08:00");
    fakeTasks(ctx).byMachine.set("", [{ ...stored(ctx)[0]!, schedule: theirs } as ScheduledTask]);
    await save(ctx);
    await chooseRow(ctx, "Open the task as it is now");
    await pressKey(ctx, "y");
    expect(words(pageText(ctx))).toContain("Time 07:00");
    expect(stored(ctx)[0]!.schedule).toMatchObject(theirs);
  },
);

// Upstream #26658: the editor says where the task's runs go.
step(
  /^the task "([^"]+)" (?:is bound to "([^"]+)"|starts a new thread for each run)$/,
  (ctx: TasksWorld, title: string, thread: string | undefined) => {
    if (thread) fixture(ctx).threads = [["api", thread]];
    const bound = thread ? { threadId: `thread-${thread}`, threadMode: "continue" } : {};
    seed(ctx, task("task-sentry", title, "api", bound));
  },
);

step(
  /^the editor says (?:its runs go to "([^"]+)"|each run starts a new thread)$/,
  async (ctx: TasksWorld, thread: string | undefined) => {
    const says = thread ? `Destination One thread: ${thread}` : "Destination New thread each run";
    expect(words(pageText(ctx))).toContain(says);
    await selectRow(ctx, "Destination");
    expect(await paneWords(ctx)).toContain(says);
  },
);

// Upstream #29851: an agent may save a time without its hour's leading zero.
const NEXT_RUN = "2099-06-01T07:05:00.000Z";

step(/^an agent scheduled a daily task at "([^"]+)"$/, (ctx: TasksWorld, timeOfDay: string) => {
  const schedule = { type: "fixed_time", timeOfDay };
  seed(ctx, task("task-sentry", "Check Sentry", "api", { schedule, nextRunAt: NEXT_RUN }));
});

step(/^its time reads "([^"]+)"$/, async (ctx: TasksWorld, time: string) => {
  expect(words(pageText(ctx))).toContain(`Time ${time} `);
  await chooseRow(ctx, "Time");
  expect(sectionState(ctx).input?.value).toBe(time);
  await pressKey(ctx, "Esc");
});

step("saving it without changes keeps its next run", async (ctx: TasksWorld) => {
  await save(ctx);
  expect(String(savedTask(ctx).nextRunAt)).toBe(NEXT_RUN);
  expect(savedTask(ctx).schedule).toEqual({ type: "fixed_time", timeOfDay: "9:05" });
});

// Upstream #23111: the zone a task's time is in is its MC's, and the MC names it.
step(
  /^the MC's time zone is "America\/Los_Angeles" and a task runs daily at (\d\d:\d\d)$/,
  (ctx: TasksWorld, timeOfDay: string) => {
    fakeTasks(ctx).timeZone = "PDT";
    seed(
      ctx,
      task("task-sentry", "Check Sentry", "api", { schedule: { type: "fixed_time", timeOfDay } }),
    );
    seed(
      ctx,
      task("task-poll", "Poll", "api", { schedule: { type: "interval", everyMs: 900_000 } }),
    );
  },
);

step("the user looks at the task from a client in another time zone", async (ctx: TasksWorld) => {
  // No name this machine could give its own zone is the MC's.
  const here = new Date().toLocaleTimeString("en-US", { timeZoneName: "short" }).split(" ").at(-1);
  expect(here).not.toBe("PDT");
  await openTasks(ctx);
});

step(/^the task reads "([^"]+)"$/, async (ctx: TasksWorld, says: string) => {
  expect(words(taskLines(ctx, "Check Sentry").join(" "))).toContain(`· ${says} ·`);
  expect(await paneWords(ctx)).toContain(says);
  // A task that runs every so often is in no time zone.
  expect(words(taskLines(ctx, "Poll").join(" "))).toContain("· Every 15 min ·");
  // The editor's time is in the same zone.
  await chooseRow(ctx, "Check Sentry");
  expect(words(pageText(ctx))).toContain("Time 16:31 PDT");
});
