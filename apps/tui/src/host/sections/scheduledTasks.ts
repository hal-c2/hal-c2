import {
  MIN_SCHEDULED_TASK_INTERVAL_MS,
  type ModelSelection,
  type ProviderInteractionMode,
  type RuntimeMode,
  type ScheduledTask,
  type ScheduledTaskThreadMode,
  type ScheduledTaskWebhookDelivery,
  type ServerProvider,
  type ServerSettings,
  scheduledTaskThreadMode,
} from "@hal-c2/contracts";
import { projectDefaultModel } from "@hal-c2/shared/projectSettings";

import { printable } from "../../controlCharacters.ts";
import { RUNTIME_MODE_META } from "../../controls.ts";
import type { ModelOption } from "../../models.ts";
import { isSideChat } from "../../orchestrationV2Adapter.ts";
import { modelsInProject, providerSwitches } from "../../projectProviders.ts";
import { organizeProjects } from "../projectCheckouts.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import {
  editedFilters,
  editedGrouping,
  editedReplayKey,
  type FilterEdit,
  filterText,
  type Grouping,
  groupingProblem,
  NO_WEBHOOK_EDITS,
  parseFilter,
  type WebhookEdits,
  webhookEdited,
  webhookUpsert,
} from "./scheduledTaskWebhook.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

// Scheduled tasks: a saved prompt the MC sends to a project on a timer. The
// page lists a machine's tasks (all projects or one), and its editor creates
// and changes them. The MC owns the schedule; this only asks it
// (`scheduledTasks.*`) and follows the listed machine's tasks as they change.

export type WorkspaceMode = "root" | "worktree" | "existing_worktree";

/** The editor's fields, as typed: text stays text until the task is saved. */
export interface TaskDraft {
  readonly editingId: string | null;
  readonly title: string;
  readonly prompt: string;
  readonly enabled: boolean;
  readonly scheduleMode: ScheduleMode;
  readonly intervalMinutes: string;
  readonly timeOfDay: string;
  /** A one-time run's local date and time, as "YYYY-MM-DD HH:MM". */
  readonly runAt: string;
  /** The saved one-time run, sent back as it was while the field still shows it. */
  readonly savedRunAt: string | null;
  /** A trigger this editor has no form for (a webhook): saved back as it was read. */
  readonly keptSchedule: ScheduledTask["schedule"] | null;
  /** What the user changed of a webhook trigger; the rest of it is the task's own. */
  readonly webhook: WebhookEdits;
  /** The saved task's schedule the user's changes are made on; null for a new task. */
  readonly base: ScheduleBase | null;
  /** 0 is Sunday; a fixed-time task runs on at least one day. */
  readonly weekdays: ReadonlyArray<number>;
  readonly projectId: string;
  /** The thread the saved task is bound to, as read; shown, never sent back as it was. */
  readonly threadId: string | null;
  /** Where runs go: a thread each run, one thread, or one thread with a fresh session each run. */
  readonly threadMode: ScheduledTaskThreadMode;
  /**
   * The thread the user picked in this editor. Only a pick is sent: a task whose first run
   * bound a thread since the editor opened keeps it (the MC reads a save with no thread so).
   */
  readonly pickedThreadId: string | null;
  readonly workspaceMode: WorkspaceMode;
  readonly baseRef: string;
  readonly startFromOrigin: boolean;
  readonly checkoutPath: string;
  readonly modelSelection: ModelSelection | null;
  readonly runtimeMode: RuntimeMode;
  readonly interactionMode: ProviderInteractionMode;
}

/** A saved schedule and which one it is (`scheduleRevision`), which an older MC does not say. */
export interface ScheduleBase {
  readonly schedule: ScheduledTask["schedule"];
  readonly revision: string | undefined;
}

const scheduleBase = (task: ScheduledTask): ScheduleBase => ({
  schedule: task.schedule,
  revision: task.scheduleRevision,
});

export type ScheduleMode = "fixed" | "interval" | "once" | "webhook" | "kept";

const SCHEDULE_ORDER: ReadonlyArray<ScheduleMode> = ["fixed", "interval", "once"];
/** A new task may also run on a webhook; a saved task's trigger is never swapped for one. */
const NEW_SCHEDULE_ORDER: ReadonlyArray<ScheduleMode> = [...SCHEDULE_ORDER, "webhook"];
const SCHEDULE_LABEL: Record<Exclude<ScheduleMode, "kept">, string> = {
  fixed: "At a time of day",
  interval: "Every few minutes",
  once: "Once, at a date and time",
  webhook: "On a webhook",
};

const THREAD_MODE_LABEL: Record<ScheduledTaskThreadMode, string> = {
  new_thread: "New thread each run",
  continue: "One thread",
  fresh_session: "One thread, fresh session each run",
};
const THREAD_MODE_ORDER: ReadonlyArray<ScheduledTaskThreadMode> = [
  "new_thread",
  "continue",
  "fresh_session",
];
const WEEKDAYS = [1, 2, 3, 4, 5];
const DAY_NAMES = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
/** Monday first, as the editor lists them. */
const DAY_ORDER = [1, 2, 3, 4, 5, 6, 0];
const TIME_OF_DAY = /^([01]?\d|2[0-3]):([0-5]\d)$/;
const LOCAL_DATE_TIME = /^(\d{4})-(\d{2})-(\d{2})[ T]([01]?\d|2[0-3]):([0-5]\d)$/;

const pad = (value: number) => String(value).padStart(2, "0");

/** A time of day with a two-digit hour: an agent may save a task at "9:05". */
const paddedTime = (time: string) => time.trim().padStart(5, "0");

/** What a timed schedule runs at, so that two written differently compare equal. */
function timing(schedule: ScheduledTask["schedule"]): string | null {
  if (schedule.type === "interval") return `every ${schedule.everyMs}`;
  if (schedule.type === "once") return `once ${schedule.runAt}`;
  if (schedule.type !== "fixed_time") return null;
  const chosen = [...new Set(schedule.weekdays)].toSorted().join("");
  return `at ${paddedTime(schedule.timeOfDay)} on ${chosen || "0123456"}`;
}

/** An instant as the editor shows it: local "YYYY-MM-DD HH:MM". */
export function localDateTime(at: Date): string {
  return `${String(at.getFullYear()).padStart(4, "0")}-${pad(at.getMonth() + 1)}-${pad(at.getDate())} ${pad(at.getHours())}:${pad(at.getMinutes())}`;
}

/** The instant a local "YYYY-MM-DD HH:MM" names, or null when it names none. */
export function parseLocalDateTime(text: string): Date | null {
  const match = LOCAL_DATE_TIME.exec(text.trim());
  if (!match) return null;
  const [year, month, day, hours, minutes] = match.slice(1).map(Number) as [
    number,
    number,
    number,
    number,
    number,
  ];
  // The Date constructor reads years 0-99 as 1900-1999; setFullYear does not.
  const at = new Date(2000, 0, 1);
  at.setFullYear(year, month - 1, day);
  at.setHours(hours, minutes, 0, 0);
  // Dates roll 2026-02-30 over into March, and a time a clock change skips
  // (02:30 on a spring-forward night) on to 03:30: neither is what was typed.
  return at.getFullYear() === year &&
    at.getMonth() === month - 1 &&
    at.getDate() === day &&
    at.getHours() === hours &&
    at.getMinutes() === minutes
    ? at
    : null;
}

/** Tomorrow at 09:00, where a new one-time run starts. */
const tomorrowMorning = () => {
  const at = new Date();
  at.setDate(at.getDate() + 1);
  at.setHours(9, 0, 0, 0);
  return localDateTime(at);
};

/** A new task: a new worktree from main fetched from origin, 09:00 on weekdays, full access. */
export function newTaskDraft(input: {
  readonly projectId: string;
  readonly modelSelection: ModelSelection | null;
}): TaskDraft {
  return {
    editingId: null,
    title: "",
    prompt: "",
    enabled: true,
    scheduleMode: "fixed",
    intervalMinutes: "15",
    timeOfDay: "09:00",
    runAt: tomorrowMorning(),
    savedRunAt: null,
    keptSchedule: null,
    webhook: NO_WEBHOOK_EDITS,
    base: null,
    weekdays: WEEKDAYS,
    projectId: input.projectId,
    threadId: null,
    threadMode: "new_thread",
    pickedThreadId: null,
    workspaceMode: "worktree",
    baseRef: "main",
    startFromOrigin: true,
    checkoutPath: "",
    modelSelection: input.modelSelection,
    runtimeMode: "full-access",
    interactionMode: "default",
  };
}

export function taskToDraft(task: ScheduledTask): TaskDraft {
  const schedule = task.schedule;
  const workspace = task.workspaceStrategy;
  return {
    editingId: task.id,
    title: task.title,
    prompt: task.prompt,
    enabled: task.enabled,
    // A timed schedule would drop a webhook's URL and secret (the MC refuses one), so a
    // trigger without a form here is left out of the save and the MC keeps its own.
    scheduleMode:
      schedule.type === "interval"
        ? "interval"
        : schedule.type === "once"
          ? "once"
          : schedule.type === "fixed_time"
            ? "fixed"
            : "kept",
    // A task from an older version may run more often than a minute; saving raises it.
    intervalMinutes:
      schedule.type === "interval" ? String(Math.max(1, schedule.everyMs / 60_000)) : "15",
    timeOfDay: schedule.type === "fixed_time" ? paddedTime(schedule.timeOfDay) : "09:00",
    runAt: schedule.type === "once" ? localDateTime(new Date(schedule.runAt)) : tomorrowMorning(),
    savedRunAt: schedule.type === "once" ? schedule.runAt : null,
    keptSchedule:
      schedule.type === "interval" || schedule.type === "once" || schedule.type === "fixed_time"
        ? null
        : schedule,
    webhook: NO_WEBHOOK_EDITS,
    base: scheduleBase(task),
    weekdays:
      schedule.type === "fixed_time" && schedule.weekdays && schedule.weekdays.length > 0
        ? schedule.weekdays
        : [0, 1, 2, 3, 4, 5, 6],
    projectId: task.projectId,
    threadId: task.threadId ?? null,
    threadMode: scheduledTaskThreadMode({
      threadId: task.threadId ?? null,
      threadMode: task.threadMode,
    }),
    pickedThreadId: null,
    workspaceMode: workspace.type,
    baseRef: workspace.type === "worktree" ? workspace.baseRef : "main",
    startFromOrigin: workspace.type === "worktree" ? (workspace.startFromOrigin ?? false) : true,
    checkoutPath: workspace.type === "existing_worktree" ? workspace.worktreePath : "",
    modelSelection: task.modelSelection,
    runtimeMode: task.runtimeMode,
    interactionMode: task.interactionMode,
  };
}

/** Turn a weekday on or off; the last chosen day stays chosen. */
export function toggleDay(days: ReadonlyArray<number>, day: number): number[] {
  if (!days.includes(day)) return [...days, day];
  return days.length > 1 ? days.filter((chosen) => chosen !== day) : [...days];
}

/**
 * The destination fields to reset when the draft moves to another project. A thread of the old
 * project is no destination there, whether it was picked here or only read with the task.
 */
export function destinationAfterProjectChange(
  draft: TaskDraft,
  projectId: string,
): Partial<TaskDraft> {
  if (projectId === draft.projectId) return {};
  if (draft.pickedThreadId === null && draft.threadId === null) return {};
  return { pickedThreadId: null, threadId: null, threadMode: "new_thread" };
}

export type DraftProblem = {
  readonly title: string;
  readonly detail: string;
  /** The task is not as the editor was opened on it: opening it anew is offered. */
  readonly changedElsewhere?: boolean;
};

/**
 * The `scheduledTasks.upsert` payload for a draft, or what is wrong with it. `current` is the
 * trigger the task has now, which another client may have changed since the editor opened.
 */
export function draftToUpsert(
  draft: TaskDraft,
  current: ScheduledTask["schedule"] | null = draft.keptSchedule,
): { readonly input: Record<string, unknown> } | { readonly problem: DraftProblem } {
  const title = draft.title.trim();
  const prompt = draft.prompt.trim();
  if (title === "" || prompt === "" || draft.projectId === "" || draft.modelSelection === null) {
    return {
      problem: {
        title: "Scheduled task is incomplete",
        detail: "Add a title, prompt, project, and model.",
      },
    };
  }
  // A webhook the user did not change, or a trigger this editor cannot show, is left out, so
  // the MC keeps the one it has now, not the copy read when the editor opened.
  let schedule: Record<string, unknown> | null;
  const grouping = groupingProblem(draft.webhook);
  if (grouping !== null && (draft.scheduleMode === "kept" || draft.scheduleMode === "webhook")) {
    return { problem: { title: "Invalid request grouping", detail: grouping } };
  }
  if (draft.scheduleMode === "kept" && draft.keptSchedule !== null) {
    const edited = webhookEdited(draft.webhook);
    // Sending the webhook again would undo the schedule another client gave the task since.
    if (edited && current !== null && current.type !== "webhook") {
      return {
        problem: {
          title: "The task no longer runs on a webhook",
          detail:
            "Its trigger was changed elsewhere, so your webhook changes do not fit it. Open the task as it is now to see its trigger.",
          changedElsewhere: true,
        },
      };
    }
    schedule = edited ? webhookUpsert(current, draft.webhook) : null;
  } else if (draft.scheduleMode === "webhook") {
    // Its signature and URL are the MC's; a new webhook task starts without a signature.
    schedule = webhookUpsert(null, draft.webhook);
  } else if (draft.scheduleMode === "interval") {
    const minutes = Number(draft.intervalMinutes.trim());
    if (draft.intervalMinutes.trim() === "" || !Number.isFinite(minutes) || minutes < 1) {
      return {
        problem: {
          title: "Invalid interval",
          detail: "Enter an interval of at least one minute.",
        },
      };
    }
    schedule = {
      type: "interval",
      everyMs: Math.max(MIN_SCHEDULED_TASK_INTERVAL_MS, Math.round(minutes * 60_000)),
    };
  } else if (draft.scheduleMode === "once") {
    const at = parseLocalDateTime(draft.runAt);
    if (at === null) {
      return {
        problem: {
          title: "Invalid date and time",
          detail: "Enter the date and time as YYYY-MM-DD HH:MM, such as 2026-06-01 09:00.",
        },
      };
    }
    // The field shows minutes; a saved run at 09:00:30 stays at 09:00:30 unless it is changed.
    const saved = draft.savedRunAt;
    const kept = saved !== null && localDateTime(new Date(saved)) === localDateTime(at);
    schedule = { type: "once", runAt: kept ? saved : at.toISOString() };
  } else {
    if (!TIME_OF_DAY.test(draft.timeOfDay.trim())) {
      return {
        problem: {
          title: "Invalid time",
          detail: "Enter the time of day as HH:MM, such as 09:00.",
        },
      };
    }
    const weekdays = draft.weekdays.toSorted((a, b) => a - b);
    schedule = {
      type: "fixed_time",
      timeOfDay: paddedTime(draft.timeOfDay),
      ...(weekdays.length === 7 ? {} : { weekdays }),
    };
  }
  // A timed schedule the user left as it was is not sent either, so one another client gave
  // the task since stays.
  if (schedule !== null && draft.base !== null) {
    const typed = timing(schedule as unknown as ScheduledTask["schedule"]);
    if (typed !== null && typed === timing(draft.base.schedule)) schedule = null;
  }
  let workspaceStrategy: Record<string, unknown>;
  if (draft.workspaceMode === "existing_worktree") {
    // The folder's own name may end in a space: the MC takes a stray one off.
    const path = draft.checkoutPath;
    if (path.trim() === "") {
      return {
        problem: {
          title: "Checkout path is required",
          detail: "Enter the path of the checkout to run in.",
        },
      };
    }
    workspaceStrategy = { type: "existing_worktree", worktreePath: path };
  } else if (draft.workspaceMode === "worktree") {
    workspaceStrategy = {
      type: "worktree",
      baseRef: draft.baseRef.trim() || "main",
      startFromOrigin: draft.startFromOrigin,
    };
  } else {
    workspaceStrategy = { type: "root" };
  }
  return {
    input: {
      ...(draft.editingId === null ? {} : { id: draft.editingId, requireExisting: true }),
      title,
      prompt,
      enabled: draft.enabled,
      ...(schedule === null ? {} : { schedule }),
      // The MC refuses the change when the task's schedule is no longer the one it is made on.
      ...(schedule === null || draft.base?.revision === undefined
        ? {}
        : { baseScheduleRevision: draft.base.revision }),
      projectId: draft.projectId,
      threadMode: draft.threadMode,
      // A new thread each run unbinds; otherwise only a thread picked here is named, and the
      // MC keeps the one the task has (a first run may have bound it since the editor opened).
      ...(draft.threadMode === "new_thread"
        ? { threadId: null }
        : draft.pickedThreadId === null
          ? {}
          : { threadId: draft.pickedThreadId }),
      workspaceStrategy,
      modelSelection: draft.modelSelection,
      runtimeMode: draft.runtimeMode,
      interactionMode: draft.interactionMode,
    },
  };
}

/**
 * A schedule in words: "Weekdays at 09:00 PDT". `timeZone` is the name the task's MC gives the
 * zone its time is in; without one (an older MC) the time stands alone.
 */
export function scheduleLabel(schedule: ScheduledTask["schedule"], timeZone?: string): string {
  if (schedule.type === "webhook") return "On a webhook";
  if (schedule.type === "once") return `Once, ${new Date(schedule.runAt).toLocaleString()}`;
  if (schedule.type === "interval") {
    const minutes = schedule.everyMs / 60_000;
    return Number.isInteger(minutes)
      ? `Every ${minutes} min`
      : `Every ${Math.round(schedule.everyMs / 1000)} sec`;
  }
  if (schedule.type !== "fixed_time") return "Other trigger";
  const days = DAY_NAMES.filter((_, day) => schedule.weekdays?.includes(day));
  const chosen =
    days.length === 0 || days.length === 7
      ? "Daily"
      : days.length === 5 && WEEKDAYS.every((day) => schedule.weekdays?.includes(day))
        ? "Weekdays"
        : days.map((day) => day.slice(0, 3)).join(", ");
  return `${chosen} at ${timeInZone(paddedTime(schedule.timeOfDay), timeZone)}`;
}

const timeInZone = (time: string, timeZone: string | undefined) =>
  timeZone ? `${time} ${oneLine(timeZone)}` : time;

/** Another client's or a request's text as one clean line. */
const oneLine = (text: string) => printable(text).replace(/\s+/g, " ").trim();

function relative(ms: number): string {
  const minutes = Math.max(1, Math.round(Math.abs(ms) / 60_000));
  if (minutes < 60) return `${minutes} min`;
  const hours = Math.round(minutes / 60);
  if (hours < 48) return `${hours} h`;
  return `${Math.round(hours / 24)} d`;
}

/** When the task runs next: "Paused", "Next run in 3 h", "Not scheduled". */
export function whenLabel(task: ScheduledTask, nowMs: number): string {
  if (!task.enabled) return "Paused";
  const next = task.nextRunAt === null ? Number.NaN : Date.parse(String(task.nextRunAt));
  if (!Number.isFinite(next)) return "Not scheduled";
  return next <= nowMs ? "Next run now" : `Next run in ${relative(next - nowMs)}`;
}

const SKIP_LABEL: Record<string, string> = {
  busy: "Busy",
  filtered: "Filtered",
  duplicate: "Duplicate",
  paused: "Paused",
  rejected: "Rejected",
  rateLimited: "Rate limited",
};

/**
 * One entry of a task's run log (`scheduledTasks.listWebhookDeliveries`) as the editor lists it:
 * what started it or that it was skipped, how it went or why not, when, and the error or reason.
 */
export function runEntry(entry: ScheduledTaskWebhookDelivery): {
  readonly title: string;
  readonly status: string;
  readonly failed: boolean;
  readonly detail: string;
  /** The start of the prompt a grouping window's run was filled in from; "" for another run. */
  readonly prompt: string;
  readonly when: string;
} {
  const when = localDateTime(new Date(entry.receivedAt));
  const prompt = oneLine(entry.prompt ?? "");
  if (entry.coalescedInto !== undefined) {
    const detail = "It came in while an earlier request was waiting, and one run is for both.";
    return { title: "Webhook", status: "Grouped", failed: false, detail, prompt, when };
  }
  if (entry.outcome !== "accepted") {
    const status = SKIP_LABEL[entry.outcome] ?? "Turned away";
    return { title: "Skipped", status, failed: false, detail: entry.detail ?? "", prompt, when };
  }
  // An older MC logged only a webhook's runs, without a trigger.
  const title =
    entry.trigger === "scheduled"
      ? "On schedule"
      : entry.trigger === "manual"
        ? "Run now"
        : "Webhook";
  if (entry.status === null) {
    const detail = "It runs once its grouping window closes, for every request grouped with it.";
    return { title, status: "Waiting", failed: false, detail, prompt, when };
  }
  const status =
    entry.status === "succeeded" ? "Succeeded" : entry.status === "failed" ? "Failed" : "Running";
  const failed = entry.status === "failed";
  return { title, status, failed, detail: entry.error ?? "", prompt, when };
}

/** How the last run went, as the list badges it. */
export function lastRunLabel(task: ScheduledTask): string {
  switch (task.lastRunStatus) {
    case "failed":
      return "Failed";
    case "running":
      return "Running";
    case "succeeded":
      return "Succeeded";
    default:
      return "Never run";
  }
}

type Listing =
  | { readonly status: "loading" }
  | { readonly status: "ready"; readonly tasks: ReadonlyArray<ScheduledTask> }
  | { readonly status: "disconnected"; readonly message: string }
  | { readonly status: "error"; readonly message: string };

interface Editor {
  /** Tells a save that was answered late whether its editor is still the one open. */
  readonly seq: number;
  readonly machineId: string;
  draft: TaskDraft;
  /** The user changed the draft: leaving the editor would lose it. */
  changed: boolean;
  saving: boolean;
  problem: DraftProblem | null;
  /** The task was deleted elsewhere while it was open. */
  missing: boolean;
  /** The task ran more often than a minute; saving raises it. */
  readonly legacyInterval: boolean;
  /** The saved task's run log, newest first, once read; why it could not be read. */
  history: ReadonlyArray<ScheduledTaskWebhookDelivery> | null;
  historyError: string;
  /**
   * A webhook task's URL path, once read; why the last read failed (the path then may no
   * longer work, and is not offered to copy).
   */
  webhookPath: string | null;
  /** The full URL, when the task's MC advertises an address for its webhooks. */
  webhookAdvertised: string | null;
  webhookError: string;
  /** The last URL read or rotation sent: an earlier one answered late is dropped. */
  webhookSeq: number;
  /** A rotation is waiting on its answer: no other rotation or read starts meanwhile. */
  rotating: boolean;
}

interface Picker {
  readonly title: string;
  /** A filter the user can type (the base branch picker). */
  readonly filter: { readonly query: string; readonly set: (query: string) => void } | null;
  readonly loading: boolean;
  readonly options: ReadonlyArray<{ readonly label: string; readonly run: () => void }>;
}

const WORKSPACE_LABEL: Record<WorkspaceMode, string> = {
  worktree: "A new worktree",
  root: "The project checkout",
  existing_worktree: "A specific checkout",
};
const WORKSPACE_ORDER: WorkspaceMode[] = ["worktree", "root", "existing_worktree"];
const RUNTIME_ORDER = Object.keys(RUNTIME_MODE_META) as RuntimeMode[];

export function scheduledTasksSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  /** The machine whose tasks are listed; null until the machines are read (this one). */
  let machineId: string | null = null;
  const listings = new Map<string, Listing>();
  /** Each machine's webhook address (`webhookBaseUrl`), once read; "" when it has none. */
  const webhookBases = new Map<string, string>();
  /** The latest read or save of each machine's address; an older answer must not overwrite it. */
  const webhookSeq = new Map<string, number>();
  const nextWebhookSeq = (machineId: string) => {
    const seq = (webhookSeq.get(machineId) ?? 0) + 1;
    webhookSeq.set(machineId, seq);
    return seq;
  };
  let projectScope: string | null = null;
  let editor: Editor | null = null;
  let picker: Picker | null = null;
  let models: ReadonlyArray<ModelOption> = [];
  let providers: ReadonlyArray<ServerProvider> = [];
  /** This machine's settings as last read, for what each project has turned off. */
  let settingsHere: ServerSettings | null = null;
  /** A task to open once the list has loaded (a link to it), and whether it was gone. */
  let linkedTaskId: string | null = null;
  let linkMissing = false;
  let editorSeq = 0;
  let generation = 0;
  /** The follow of the listed machine's tasks, keyed by the machine and whether it was reachable. */
  let following: { readonly key: string; readonly stop: () => void } | null = null;
  /** Branch reads, so a slow one for an earlier filter does not replace a later one. */
  let branchGeneration = 0;

  const local = () => machines.find((machine) => machine.local) ?? null;
  const selected = () => machines.find((machine) => machine.id === machineId) ?? local() ?? null;
  const selectedId = () => selected()?.id ?? "local";
  /** The environment a call addresses: nothing for this machine. */
  const target = (id: string) =>
    machines.find((m) => m.id === id)?.local === false ? id : undefined;
  const projects = () => host.store.getState().shell?.projects ?? [];
  const pickable = () => organizeProjects(projects()).pickable;
  /** The projects a task made here can run in: this MC does not know another machine's. */
  const pickableHere = () => {
    const home = host.store.getState().shell?.machines?.[0]?.id;
    return pickable().filter(({ machineId }) => machineId === undefined || machineId === home);
  };
  /**
   * The merged shell names a project on this machine by its own id and one on another machine
   * `${machineId}:${projectId}`; a task carries its own MC's id.
   */
  const shellProjectKey = (machine: string, projectId: string) =>
    machines.find((m) => m.id === machine)?.local === false ? `${machine}:${projectId}` : projectId;
  const projectTitle = (machine: string, id: string) =>
    projects().find((project) => project.id === shellProjectKey(machine, id))?.title ?? id;

  const openLinked = () => {
    const listing = listings.get(selectedId());
    if (linkedTaskId === null || listing?.status !== "ready") return;
    const task = listing.tasks.find((candidate) => candidate.id === linkedTaskId);
    linkedTaskId = null;
    if (task) edit(task);
    else linkMissing = true;
  };

  const setTasks = (id: string, tasks: ReadonlyArray<ScheduledTask>) => {
    listings.set(id, { status: "ready", tasks });
    // An open editor learns that its task was deleted elsewhere.
    if (editor && editor.machineId === id && editor.draft.editingId !== null && !editor.saving) {
      editor.missing = !tasks.some((task) => task.id === editor!.draft.editingId);
    }
    openLinked();
    // A change to the tasks may be a run of the one edited (its log moved on), or a new
    // URL for it (the list never carries the URL).
    if (editor && editor.machineId === id) {
      readHistory(editor);
      void readWebhook(editor);
    }
    host.refresh();
  };

  /** Reads the open editor's run log; a new task has none. */
  const readHistory = (open: Editor) => {
    const id = open.draft.editingId;
    if (id === null) return;
    void host.track(
      client
        .mcCall<{ readonly deliveries: ReadonlyArray<ScheduledTaskWebhookDelivery> }>(
          "scheduledTasks.listWebhookDeliveries",
          { id },
          target(open.machineId),
        )
        .then(
          (result) => {
            if (editor !== open) return;
            open.history = result.deliveries ?? [];
            open.historyError = "";
            host.refresh();
          },
          (cause: unknown) => {
            if (editor !== open) return;
            open.historyError = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  const isWebhook = (open: Editor) =>
    open.draft.editingId !== null && open.draft.keptSchedule?.type === "webhook";

  /**
   * Reads the open webhook task's URL path, resolving to it (null when the read failed or a
   * later one replaced it). The URL is read by the editor alone: the task list never carries
   * it. None starts while a rotation waits: its answer is newer.
   */
  const readWebhook = (open: Editor): Promise<string | null> => {
    const id = open.draft.editingId;
    if (!isWebhook(open) || id === null || open.rotating) return Promise.resolve(null);
    const seq = ++open.webhookSeq;
    const current = () => editor === open && open.webhookSeq === seq;
    return host.track(
      client
        .mcCall<{
          readonly path: string;
          readonly url?: string;
        }>("scheduledTasks.webhookUrl", { id }, target(open.machineId))
        .then(
          (result) => {
            if (!current()) return null;
            open.webhookPath = result.path;
            open.webhookAdvertised = result.url || null;
            open.webhookError = "";
            host.refresh();
            return result.path;
          },
          (cause: unknown) => {
            if (!current()) return null;
            open.webhookError = errorText(cause);
            host.refresh();
            return null;
          },
        ),
    );
  };

  /**
   * Gives the open webhook task a new URL, naming the one shown so the MC refuses it when the
   * task has another by now. One at a time; a refusal reads the URL the task has now.
   */
  const rotateWebhook = (open: Editor) => {
    const id = open.draft.editingId;
    const path = open.webhookPath;
    if (id === null || path === null || open.rotating) return;
    open.rotating = true;
    const seq = ++open.webhookSeq;
    host.refresh();
    void host.track(
      client
        .mcCall<{
          readonly path: string;
          readonly url?: string;
        }>("scheduledTasks.rotateWebhookToken", { id, path }, target(open.machineId))
        .then(
          (result) => {
            open.rotating = false;
            host.status(
              "Webhook URL rotated. Give every sender the new URL; the old one no longer works.",
              "success",
            );
            if (editor === open && open.webhookSeq === seq) {
              open.webhookPath = result.path;
              open.webhookAdvertised = result.url || null;
              open.webhookError = "";
            }
            host.refresh();
          },
          (cause: unknown) => {
            open.rotating = false;
            host.status(`Could not rotate the webhook URL: ${errorText(cause)}`, "error");
            if (editor === open) void readWebhook(open);
            host.refresh();
          },
        ),
    );
  };

  /**
   * Copies the URL the task has now: read again first, since a task on another machine does
   * not tell this terminal when its URL changes.
   */
  const copyWebhook = async (open: Editor) => {
    if (open.rotating) {
      host.status("The webhook URL is being rotated; copy it once that finishes.", "warning");
      return;
    }
    const path = await readWebhook(open);
    if (path === null) {
      const why = open.webhookError || "it changed while it was read; copy it again";
      host.status(`Could not copy the webhook URL: ${why}`, "error");
      return;
    }
    if (host.copyToClipboard(webhookUrl(open, path))) host.status("Webhook URL copied.", "success");
    else host.status("This terminal cannot copy; the URL is on the page.", "warning");
  };

  /** Whether the editor's task is on the machine this terminal reached. */
  const onConnected = (open: Editor) =>
    machines.find((machine) => machine.id === open.machineId)?.local === true;

  /**
   * The URL to give a sender: at the address the task's MC advertises, else the path on the MC
   * this terminal reached when it is its task, else the path alone.
   */
  const webhookUrl = (open: Editor, path: string) =>
    open.webhookAdvertised ??
    (host.origin && onConnected(open) ? `${host.origin.replace(/\/+$/, "")}${path}` : path);

  const readWebhookBase = (machine: Machine) => {
    const asked = generation;
    const seq = nextWebhookSeq(machine.id);
    return host.track(
      readSettings(client, machine).then(
        (document) => {
          if (asked !== generation || seq !== webhookSeq.get(machine.id)) return;
          const base = document.settings.webhookBaseUrl;
          webhookBases.set(machine.id, typeof base === "string" ? base : "");
          host.refresh();
        },
        () => undefined,
      ),
    );
  };

  /** Where senders reach the machine's webhooks: saved on that machine, read by its tasks. */
  const editWebhookBase = (machine: Machine) =>
    host.ask(
      {
        label: `Webhook address for ${machine.label}`,
        value: webhookBases.get(machine.id) ?? "",
        placeholder: "https://hooks.example.com",
      },
      (text) => {
        const asked = generation;
        const seq = nextWebhookSeq(machine.id);
        void host.track(
          changeSettings(client, machine, (current) => ({ ...current, webhookBaseUrl: text })).then(
            () => {
              if (asked !== generation) return;
              if (seq === webhookSeq.get(machine.id)) webhookBases.set(machine.id, text);
              host.status(text ? "Webhook address saved." : "Webhook address cleared.", "success");
              host.refresh();
            },
            (cause: unknown) => {
              if (asked !== generation) return;
              host.status(`Could not save the webhook address: ${errorText(cause)}`, "error");
            },
          ),
        );
      },
    );

  const unfollow = () => {
    following?.stop();
    following = null;
  };

  /**
   * Follows the listed machine's tasks, this machine's or a cluster member's, in place of
   * the one followed before: an open editor then shows a change (a run, a skip, an edit)
   * as it happens. A machine that is not reachable is not followed; the next read of the
   * machines follows it once it is.
   */
  const follow = (machine: Machine | null) => {
    const key = machine?.online ? machine.id : null;
    if (following?.key === key) return;
    unfollow();
    if (!machine || key === null) return;
    following = {
      key,
      stop: client.subscribeScheduledTasks(
        (tasks) => setTasks(machine.id, tasks),
        target(machine.id),
      ),
    };
  };

  const readTasks = (machine: Machine) => {
    if (!machine.online) {
      listings.set(machine.id, {
        status: "disconnected",
        message: `Reconnect ${machine.label} to view its scheduled tasks.`,
      });
      host.refresh();
      return;
    }
    const asked = generation;
    if (!listings.has(machine.id)) listings.set(machine.id, { status: "loading" });
    void readWebhookBase(machine);
    void host.track(
      client
        .mcCall<{ readonly tasks: ReadonlyArray<ScheduledTask> }>(
          "scheduledTasks.list",
          {},
          target(machine.id),
        )
        .then(
          (result) => {
            if (asked === generation) setTasks(machine.id, result.tasks ?? []);
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            listings.set(machine.id, { status: "error", message: errorText(cause) });
            host.refresh();
          },
        ),
    );
  };

  const load = () => {
    const asked = ++generation;
    void host.track(
      Promise.all([
        host.machines(),
        client.listModels().catch(() => []),
        client.getServerConfig().catch(() => null),
      ]).then(([nextMachines, nextModels, config]) => {
        if (asked !== generation) return;
        machines = nextMachines;
        models = nextModels;
        providers = config?.providers ?? [];
        settingsHere = config?.settings ?? null;
        const machine = selected();
        // Lives until the section closes, opens anew or another machine is listed.
        follow(machine);
        if (machine) readTasks(machine);
        host.refresh();
      }),
    );
  };

  /** What a task in the project can run on, without the providers it turned off. */
  const modelsFor = (projectId: string) =>
    modelsInProject(models, providers, providerSwitches(settingsHere ?? {}, projectId));

  /**
   * What a new task in the project runs on: the default its new threads have, as its MC says
   * it (not a fallback that stands in for it for now), else as the settings here do.
   */
  const defaultModel = (projectId: string): ModelSelection | null => {
    const project = projects().find((candidate) => candidate.id === projectId);
    const configured =
      project?.newThreadFallback?.defaultModelSelection ??
      project?.newThreadModelSelection ??
      (settingsHere
        ? projectDefaultModel(settingsHere, projectId as never, project)
        : project?.defaultModelSelection);
    const offered = modelsFor(projectId);
    const off =
      providerSwitches(settingsHere ?? {}, projectId)[configured?.instanceId ?? ""] === false;
    if (configured && !off) return configured;
    const first = offered[0];
    return first ? ({ instanceId: first.instanceId, model: first.model } as ModelSelection) : null;
  };

  const openEditor = (draft: TaskDraft, legacyInterval: boolean) => {
    editor = {
      seq: ++editorSeq,
      machineId: selectedId(),
      draft,
      changed: false,
      saving: false,
      problem: null,
      missing: false,
      legacyInterval,
      history: null,
      historyError: "",
      webhookPath: null,
      webhookAdvertised: null,
      webhookError: "",
      webhookSeq: 0,
      rotating: false,
    };
    picker = null;
    linkMissing = false;
    readHistory(editor);
    void readWebhook(editor);
    host.refresh();
    host.select("field-title");
  };

  const edit = (task: ScheduledTask) =>
    openEditor(
      taskToDraft(task),
      task.schedule.type === "interval" && task.schedule.everyMs < MIN_SCHEDULED_TASK_INTERVAL_MS,
    );

  const create = () => {
    const detail = host.store.getState().detail;
    const offered = pickableHere();
    const known = (id: string | null | undefined) => offered.find((project) => project.id === id);
    const projectId = String(
      (known(projectScope) ?? known(detail?.projectId) ?? offered[0])?.id ?? "",
    );
    openEditor(newTaskDraft({ projectId, modelSelection: defaultModel(projectId) }), false);
  };

  const change = (patch: Partial<TaskDraft>) => {
    if (!editor) return;
    editor.draft = { ...editor.draft, ...patch };
    editor.changed = true;
    editor.problem = null;
    host.refresh();
  };

  // `kind` is "warning" for a draft the user has to correct (nothing was sent), "error" for a
  // failed save.
  const fail = (target: Editor, problem: DraftProblem, kind: "warning" | "error" = "error") => {
    target.saving = false;
    if (editor === target) {
      target.problem = problem;
      host.refresh();
    }
    // The page says how to fix it; the status row names the problem.
    host.status(problem.title, kind);
  };

  const upsertLocally = (id: string, task: ScheduledTask) => {
    const listing = listings.get(id);
    const tasks = listing?.status === "ready" ? listing.tasks : [];
    setTasks(
      id,
      tasks.some((known) => known.id === task.id)
        ? tasks.map((known) => (known.id === task.id ? task : known))
        : [...tasks, task],
    );
  };

  const send = (saving: Editor) => {
    const built = draftToUpsert(saving.draft, storedTask(saving)?.schedule);
    if ("problem" in built) {
      fail(saving, built.problem, "warning");
      return;
    }
    return client
      .mcCall<{ readonly task: ScheduledTask }>(
        "scheduledTasks.upsert",
        built.input,
        target(saving.machineId),
      )
      .then(
        (result) => {
          saving.saving = false;
          // A task the user opened while this save was on its way stays open.
          if (editor === saving) editor = null;
          upsertLocally(saving.machineId, result.task);
          host.status("Scheduled task saved.", "success");
          host.refresh();
        },
        async (cause: unknown) =>
          fail(
            saving,
            (built.input.baseScheduleRevision === undefined
              ? null
              : await changedElsewhere(saving)) ?? {
              title: "Could not save scheduled task",
              detail: errorText(cause),
            },
          ),
      );
  };

  /**
   * After a refused save: what to say when the task's schedule is no longer the one the user
   * changed, or null when it still is and the save failed for another reason. What the user
   * typed stays, now as a change to the schedule shown, so only their next save replaces it.
   */
  const changedElsewhere = async (saving: Editor): Promise<DraftProblem | null> => {
    const listed = await client
      .mcCall<{ readonly tasks: ReadonlyArray<ScheduledTask> }>(
        "scheduledTasks.list",
        {},
        target(saving.machineId),
      )
      .catch(() => null);
    if (listed === null) return null;
    setTasks(saving.machineId, listed.tasks);
    const task = listed.tasks.find(({ id }) => id === saving.draft.editingId);
    saving.missing = task === undefined;
    if (!task || task.scheduleRevision === saving.draft.base?.revision) return null;
    saving.draft = { ...saving.draft, base: scheduleBase(task) };
    const again = draftToUpsert(saving.draft, task.schedule);
    if ("problem" in again) return again.problem;
    const title = "The task's schedule was changed elsewhere";
    const label = `It is now "${scheduleLabel(task.schedule, task.timeZone)}"`;
    const kept = saving.draft.scheduleMode === "kept";
    // A clock never replaces a webhook, whose URL and secret would be lost.
    const detail =
      !kept && timing(task.schedule) === null
        ? `${label}, which this editor cannot replace. Your changes are still below.`
        : `${kept ? "Your changes are still below, on top of its trigger as it is now." : `${label}. Your changes are still below.`} Save again to use yours, or open the task as it is now.`;
    return { title, detail, changedElsewhere: true };
  };

  /** Drops the user's changes for the task as its machine has it now, once they say so. */
  const reopen = (open: Editor) =>
    host.confirm("Open the task as it is now without saving your changes to it?", () => {
      const task = storedTask(open);
      if (task) edit(task);
      else host.status("This task no longer exists.", "error");
    });

  const save = () => {
    const saving = editor;
    if (!saving || saving.saving) return;
    saving.problem = null;
    saving.saving = true;
    host.refresh();
    const machine = machines.find((candidate) => candidate.id === saving.machineId);
    if (!machine || machine.local) {
      void host.track(Promise.resolve(send(saving)));
      return;
    }
    // Another machine may have dropped off since the editor opened: ask again.
    void host.track(
      host.machines().then((next) => {
        machines = next;
        if (next.find((candidate) => candidate.id === saving.machineId)?.online !== true) {
          fail(saving, {
            title: "Reconnect this environment before saving",
            detail: "The task was not saved.",
          });
          return;
        }
        return send(saving);
      }),
    );
  };

  const mutate = (
    method: string,
    payload: Record<string, unknown>,
    machine: string,
    done: (result: { readonly task?: ScheduledTask }) => void,
    failure: string,
  ) => {
    void host.track(
      client
        .mcCall<{ readonly task?: ScheduledTask }>(method, payload, target(machine))
        .then(done, (cause: unknown) => host.status(`${failure}: ${errorText(cause)}`, "error")),
    );
  };

  const remove = (id: string, machine: string) =>
    mutate(
      "scheduledTasks.delete",
      { id },
      machine,
      () => {
        if (editor?.draft.editingId === id) editor = null;
        const listing = listings.get(machine);
        if (listing?.status === "ready") {
          setTasks(
            machine,
            listing.tasks.filter((task) => task.id !== id),
          );
        }
        host.status("Scheduled task deleted.", "success");
        host.refresh();
      },
      "Could not delete scheduled task",
    );

  const setEnabled = (id: string, machine: string, enabled: boolean) =>
    mutate(
      "scheduledTasks.setEnabled",
      { id, enabled },
      machine,
      (result) => {
        if (result.task) upsertLocally(machine, result.task);
        // Saved already, so not a change the user still has to save.
        if (editor?.draft.editingId === id) editor.draft = { ...editor.draft, enabled };
        host.refresh();
        if (enabled && result.task?.triggerError) {
          host.status(`Scheduled task resumed, but: ${result.task.triggerError}`, "error");
        } else {
          host.status(enabled ? "Scheduled task resumed." : "Scheduled task paused.", "success");
        }
      },
      "Could not update scheduled task",
    );

  const runNow = (id: string, machine: string) =>
    mutate(
      "scheduledTasks.runNow",
      { id },
      machine,
      (result) => {
        if (result.task) upsertLocally(machine, result.task);
        host.status("Scheduled task started.", "success");
      },
      "Could not run scheduled task",
    );

  const pick = (next: Picker) => {
    picker = next;
    host.refresh();
  };
  const picked = () => {
    picker = null;
    host.refresh();
  };

  /**
   * The base branch picker: the project's branches, narrowed by what the user types. They are
   * read once, as it opens; only a list the MC cut short is searched by the MC.
   */
  const pickBranch = () => {
    if (!editor) return;
    const cwd = projects().find((project) => project.id === editor!.draft.projectId)?.workspaceRoot;
    const read = cwd ? client.listRefs(cwd) : Promise.resolve(null);
    const narrow = (query: string) => {
      const asked = ++branchGeneration;
      const typed = query.trim();
      const show = (names: ReadonlyArray<string>, loading = false) =>
        pick({
          title: "Base branch",
          filter: { query, set: narrow },
          loading,
          options: names.map((name) => ({
            label: name,
            run: () => {
              change({ baseRef: name });
              picked();
              host.select("field-baseRef");
            },
          })),
        });
      const found = (names: ReadonlyArray<string>) => {
        if (asked === branchGeneration && picker?.title === "Base branch") show(names);
      };
      show([], true);
      void host.track(
        read
          .then((all) => (cwd && typed && all?.nextCursor ? client.listRefs(cwd, typed) : all))
          .then(
            (result) =>
              found(
                (result?.refs ?? [])
                  .map((ref) => ref.name)
                  .filter((name) => name.toLowerCase().includes(typed.toLowerCase())),
              ),
            () => found([]),
          ),
      );
    };
    narrow("");
  };

  const threadTitle = (id: string) =>
    host.store.getState().shell?.threads.find((thread) => thread.id === id)?.title ?? id;

  /** The task being edited as its machine has it now, once listed. */
  const storedTask = (open: Editor) => {
    const listing = listings.get(open.machineId);
    return listing?.status === "ready"
      ? listing.tasks.find((task) => task.id === open.draft.editingId)
      : undefined;
  };

  /**
   * The one thread the draft's runs go into, or null (a thread each run, or none made yet). A
   * first run may have bound one since the editor opened, and a save that picks none keeps it.
   */
  const boundThread = (open: Editor): string | null => {
    const { threadMode, pickedThreadId, threadId, projectId } = open.draft;
    if (threadMode === "new_thread") return null;
    const task = storedTask(open);
    const kept = task && task.projectId === projectId ? (task.threadId ?? null) : null;
    return pickedThreadId ?? kept ?? threadId;
  };

  /** Where runs go, as the editor says it: "One thread: Ops log". */
  const destinationLabel = (open: Editor) => {
    const label = THREAD_MODE_LABEL[open.draft.threadMode];
    const bound = boundThread(open);
    return bound === null ? label : `${label}: ${threadTitle(bound)}`;
  };

  /** Leaves settings for the thread the saved task runs in, asking first when that loses edits. */
  const openThread = (open: Editor, threadId: string, projectId: string) => {
    const leave = () => host.openThread(threadId, projectId);
    if (!open.changed) return leave();
    host.confirm("Open the thread without saving your changes to this task?", leave);
  };

  /**
   * The destination picker: the ways runs go, then the task's project's threads, on the task's own
   * machine, narrowed by what the user types.
   */
  const DESTINATION = "Destination";
  const pickDestination = (query: string) => {
    if (!editor) return;
    const open = editor;
    const draft = open.draft;
    const needle = query.toLowerCase();
    const done = () => {
      picked();
      host.select("field-destination");
    };
    const options: Array<{ label: string; run: () => void }> = THREAD_MODE_ORDER.filter((mode) =>
      THREAD_MODE_LABEL[mode].toLowerCase().includes(needle),
    ).map((mode) => ({
      label: THREAD_MODE_LABEL[mode],
      run: () => {
        change({
          threadMode: mode,
          ...(mode === "new_thread" ? { pickedThreadId: null, threadId: null } : {}),
        });
        done();
      },
    }));
    // The merged shell names another machine's projects `${machineId}:${projectId}` and carries
    // that machine's threads under them; the task's project is its own MC's id.
    const projectKey = shellProjectKey(open.machineId, draft.projectId);
    for (const thread of host.store.getState().shell?.threads ?? []) {
      if (thread.projectId !== projectKey || thread.archivedAt || isSideChat(thread)) continue;
      if (!thread.title.toLowerCase().includes(needle)) continue;
      options.push({
        label: `Thread: ${thread.title}`,
        run: () => {
          change({
            threadMode: draft.threadMode === "fresh_session" ? "fresh_session" : "continue",
            pickedThreadId: thread.id,
            threadId: thread.id,
          });
          done();
        },
      });
    }
    pick({
      title: DESTINATION,
      filter: { query, set: pickDestination },
      loading: false,
      options,
    });
  };

  const text = (
    id: string,
    label: string,
    value: string,
    field: keyof TaskDraft,
    placeholder = "",
    shown = value,
  ): SectionItem => ({
    kind: "row",
    id: `field-${id}`,
    label,
    value: value === "" ? "—" : shown,
    run: () => host.ask({ label, value, placeholder }, (next) => change({ [field]: next })),
  });

  const editorPage = (open: Editor): SectionItem[] => {
    const draft = open.draft;
    const here = machines.find((machine) => machine.id === open.machineId)?.local !== false;
    const items: SectionItem[] = [];
    if (open.missing) {
      items.push({
        kind: "note",
        text: "This task no longer exists. It was deleted from another client.",
        tone: "error",
      });
    }
    if (open.legacyInterval) {
      items.push({
        kind: "note",
        text: "This task runs more often than once a minute. Saving raises its interval to one minute.",
        tone: "warning",
      });
    }
    if (open.problem) {
      items.push({ kind: "note", text: open.problem.title, tone: "error" });
      items.push({ kind: "note", text: open.problem.detail });
      if (open.problem.changedElsewhere) {
        items.push({
          kind: "row",
          id: "reopen",
          label: "Open the task as it is now",
          run: () => reopen(open),
        });
      }
    }
    items.push(text("title", "Title", draft.title, "title", "Check Sentry"));
    items.push(text("prompt", "Prompt", draft.prompt, "prompt", "What the agent should do"));
    items.push({
      kind: "row",
      id: "field-project",
      label: "Project",
      value: projectTitle(open.machineId, draft.projectId) || "—",
      // Another machine's projects are not listed here; its task keeps its project.
      ...(here
        ? {
            run: () =>
              pick({
                title: "Project",
                filter: null,
                loading: false,
                options: pickableHere().map((project) => ({
                  label: project.title,
                  run: () => {
                    change({
                      projectId: project.id,
                      ...destinationAfterProjectChange(draft, project.id),
                      ...(draft.editingId === null
                        ? { modelSelection: defaultModel(project.id) }
                        : {}),
                    });
                    picked();
                    host.select("field-project");
                  },
                })),
              }),
          }
        : {}),
    });
    const bound = boundThread(open);
    // Runs into a thread use the thread's own model, not the one kept with the task.
    const model =
      bound === null
        ? draft.modelSelection
        : (host.store.getState().shell?.threads.find((thread) => thread.id === bound)
            ?.modelSelection ?? null);
    const offered = modelsFor(draft.projectId);
    const modelOption = [...offered, ...models].find(
      (option) => option.instanceId === model?.instanceId && option.model === model?.model,
    );
    items.push({
      kind: "row",
      id: "field-model",
      label: "Model",
      value: model
        ? modelOption
          ? `${modelOption.providerLabel} · ${modelOption.label}`
          : `${model.instanceId} · ${model.model}`
        : bound === null
          ? "—"
          : "The thread's model",
      ...(here && bound === null
        ? {
            run: () =>
              pick({
                title: "Model",
                filter: null,
                loading: false,
                options: offered.map((option) => ({
                  label: `${option.providerLabel} · ${option.label}`,
                  run: () => {
                    // Keep the options (reasoning, …) when the model itself is unchanged.
                    const same =
                      model?.instanceId === option.instanceId && model.model === option.model;
                    if (!same) {
                      change({
                        modelSelection: {
                          instanceId: option.instanceId,
                          model: option.model,
                        } as ModelSelection,
                      });
                    }
                    picked();
                    host.select("field-model");
                  },
                })),
              }),
          }
        : {}),
    });
    if (bound !== null) {
      items.push({
        kind: "note",
        text: "Runs use the thread's model. Change it in the thread.",
        tone: "dim",
      });
    }
    items.push({ kind: "blank" });
    const mode = draft.scheduleMode;
    if (mode === "kept") {
      items.push({
        kind: "row",
        id: "field-scheduleMode",
        label: "Schedule",
        value: draft.keptSchedule === null ? "Other trigger" : scheduleLabel(draft.keptSchedule),
      });
      items.push({
        kind: "note",
        text: isWebhook(open)
          ? "This app cannot change this trigger to another or edit its signature; saving keeps them."
          : "This app cannot change this trigger yet; saving keeps it.",
        tone: "dim",
      });
      if (isWebhook(open)) {
        items.push(...webhookRules(open, storedTask(open)?.schedule ?? draft.keptSchedule));
      }
      if (isWebhook(open) && !open.missing) items.push(...webhookItems(open));
    } else {
      items.push({
        kind: "row",
        id: "field-scheduleMode",
        label: "Schedule",
        value: SCHEDULE_LABEL[mode],
        run: () => {
          const order = draft.editingId === null ? NEW_SCHEDULE_ORDER : SCHEDULE_ORDER;
          change({ scheduleMode: order[(order.indexOf(mode) + 1) % order.length]! });
        },
      });
    }
    if (mode === "fixed") {
      const shown = timeInZone(draft.timeOfDay, storedTask(open)?.timeZone);
      items.push(text("timeOfDay", "Time", draft.timeOfDay, "timeOfDay", "09:00", shown));
      for (const day of DAY_ORDER) {
        items.push({
          kind: "row",
          id: `field-day-${day}`,
          label: `  ${DAY_NAMES[day]}`,
          value: draft.weekdays.includes(day) ? "on" : "off",
          tone: draft.weekdays.includes(day) ? "success" : "dim",
          run: () => change({ weekdays: toggleDay(draft.weekdays, day) }),
        });
      }
    } else if (mode === "once") {
      items.push(text("runAt", "Runs at", draft.runAt, "runAt", "2026-06-01 09:00"));
    } else if (mode === "interval") {
      items.push(
        text("intervalMinutes", "Every (minutes)", draft.intervalMinutes, "intervalMinutes", "15"),
      );
    } else if (mode === "webhook") {
      items.push(...webhookRules(open, null));
      items.push({
        kind: "note",
        text: "Saving gives the task a secret URL. Open the task to copy it.",
        tone: "dim",
      });
    }
    items.push({ kind: "blank" });
    items.push({
      kind: "row",
      id: "field-destination",
      label: "Destination",
      value: destinationLabel(open),
      run: () => pickDestination(""),
    });
    if (draft.threadMode !== "new_thread") {
      items.push({
        kind: "note",
        text: "Deleting its thread deletes this task too.",
        tone: "dim",
      });
    }
    const task = storedTask(open);
    const posts = task && scheduledTaskThreadMode(task) !== "new_thread" ? task.threadId : null;
    if (task && posts) {
      const { shell } = host.store.getState();
      const listed = shell?.threads.find((thread) => thread.id === posts);
      const projectId = shellProjectKey(open.machineId, task.projectId);
      // A settled thread the list left out is read once it is opened.
      if (listed || shell?.settledLeftOut?.some((left) => left.projectId === projectId)) {
        items.push({
          kind: "row",
          id: "open-thread",
          label: "Open thread",
          value: listed?.title ?? "",
          run: () => openThread(open, posts, listed?.projectId ?? projectId),
        });
      }
    }
    items.push({
      kind: "row",
      id: "field-workspaceMode",
      label: "Runs in",
      value: WORKSPACE_LABEL[draft.workspaceMode],
      run: () =>
        change({
          workspaceMode:
            WORKSPACE_ORDER[
              (WORKSPACE_ORDER.indexOf(draft.workspaceMode) + 1) % WORKSPACE_ORDER.length
            ]!,
        }),
    });
    if (draft.workspaceMode === "worktree") {
      items.push({
        kind: "row",
        id: "field-baseRef",
        label: "Base branch",
        value: draft.baseRef,
        run: pickBranch,
      });
      items.push({
        kind: "row",
        id: "field-startFromOrigin",
        label: "Fetch from origin",
        value: draft.startFromOrigin ? "yes" : "no",
        run: () => change({ startFromOrigin: !draft.startFromOrigin }),
      });
    } else if (draft.workspaceMode === "existing_worktree") {
      items.push(
        text(
          "checkoutPath",
          "Checkout path",
          draft.checkoutPath,
          "checkoutPath",
          "/path/to/checkout",
        ),
      );
    }
    items.push({
      kind: "row",
      id: "field-runtimeMode",
      label: "Access",
      value: RUNTIME_MODE_META[draft.runtimeMode]?.label ?? draft.runtimeMode,
      run: () =>
        change({
          runtimeMode:
            RUNTIME_ORDER[(RUNTIME_ORDER.indexOf(draft.runtimeMode) + 1) % RUNTIME_ORDER.length]!,
        }),
    });
    items.push({ kind: "blank" });
    items.push({
      kind: "row",
      id: "save",
      label: open.saving ? "Saving…" : "Save task",
      tone: "accent",
      run: save,
    });
    const id = draft.editingId;
    if (id !== null && !open.missing) {
      items.push({
        kind: "row",
        id: "toggle",
        label: draft.enabled ? "Pause task" : "Resume task",
        run: () => setEnabled(id, open.machineId, !draft.enabled),
      });
      items.push({
        kind: "row",
        id: "run",
        label: "Run now",
        run: () => runNow(id, open.machineId),
      });
      items.push({
        kind: "row",
        id: "delete",
        label: "Delete task",
        tone: "error",
        run: () =>
          host.confirm(`Delete the scheduled task "${draft.title}"? It stops running.`, () =>
            remove(id, open.machineId),
          ),
      });
      items.push({ kind: "blank" });
      items.push(...historyItems(open));
    }
    return items;
  };

  /** Asks for a filter as text; one it cannot read is asked for again, as it was typed. */
  const askFilter = (typed: string, from: FilterEdit["from"]) =>
    host.ask(
      {
        label: from === null ? "Add a filter" : "Filter (empty removes it)",
        value: typed,
        placeholder: "body.action equals opened",
      },
      (text) => {
        if (!editor) return;
        const add = (to: FilterEdit["to"]) => {
          const edits = editor!.draft.webhook;
          change({ webhook: { ...edits, filters: [...edits.filters, { from, to }] } });
        };
        if (text === (from === null ? "" : filterText(from))) return;
        if (text === "") return add(null);
        const parsed = parseFilter(text);
        if ("filter" in parsed) return add(parsed.filter);
        host.status(parsed.problem, "warning");
        askFilter(text, from);
      },
    );

  /**
   * Whether the task's MC groups requests: one that does names every schedule's revision too. A
   * machine without a task to tell by answers when the task is saved.
   */
  const groupsRequests = (open: Editor) => {
    const listing = listings.get(open.machineId);
    return (
      listing?.status !== "ready" ||
      listing.tasks.every((task) => task.scheduleRevision !== undefined)
    );
  };

  /** The key and the window that group requests into one run; the key's removal takes both. */
  const groupingRules = (grouping: Grouping, edits: WebhookEdits): SectionItem[] => {
    const set = (next: Grouping) => {
      if (!editor || (next.key === grouping.key && next.window === grouping.window)) return;
      change({ webhook: { ...editor.draft.webhook, grouping: next } });
    };
    const label = "Group requests by";
    const items: SectionItem[] = [
      {
        kind: "row",
        id: "field-coalesceKey",
        label,
        value: oneLine(grouping.key) || "—",
        run: () =>
          host.ask(
            { label, value: grouping.key, placeholder: "{{body.pull_request.number}}" },
            (key) => set(key === "" ? { key, window: "" } : { ...grouping, key }),
          ),
      },
    ];
    if (grouping.key === "") {
      items.push({ kind: "note", text: "Each request runs the task on its own.", tone: "dim" });
      return items;
    }
    const wait = "Wait (seconds)";
    items.push(
      {
        kind: "row",
        id: "field-coalesceWindowSeconds",
        label: wait,
        value: grouping.window || "—",
        run: () =>
          host.ask({ label: wait, value: grouping.window, placeholder: "300" }, (window) =>
            set({ ...grouping, window }),
          ),
      },
      {
        kind: "note",
        text: "Requests with the same key run the task once, this long after the first, with the latest request.",
        tone: "dim",
      },
    );
    const problem = groupingProblem(edits);
    if (problem !== null) items.push({ kind: "note", text: problem, tone: "error" });
    return items;
  };

  /** Which requests a webhook task runs for, and the keys that drop and group them. */
  const webhookRules = (open: Editor, schedule: ScheduledTask["schedule"] | null) => {
    const edits = open.draft.webhook;
    const filters = editedFilters(schedule, edits);
    const replayKey = editedReplayKey(schedule, edits);
    const items: SectionItem[] = filters.map((filter, index) => ({
      kind: "row",
      id: `field-filter-${index}`,
      label: `Filter ${index + 1}`,
      value: filterText(filter),
      run: () => askFilter(filterText(filter), filter),
    }));
    items.push({
      kind: "row",
      id: "field-filter-add",
      label: "+ Add a filter",
      run: () => askFilter("", null),
    });
    items.push({
      kind: "note",
      text:
        filters.length === 0
          ? "Every request runs the task."
          : "Only a request every filter matches runs the task.",
      tone: "dim",
    });
    items.push({
      kind: "row",
      id: "field-replayKey",
      label: "Duplicate request key",
      value: oneLine(replayKey) || "—",
      run: () =>
        host.ask(
          {
            label: "Duplicate request key",
            value: replayKey,
            placeholder: "{{headers.x-github-delivery}}",
          },
          (typed) => {
            if (editor && typed !== replayKey) {
              change({ webhook: { ...editor.draft.webhook, replayKey: typed } });
            }
          },
        ),
    });
    items.push({
      kind: "note",
      text: "A request whose key was seen in the last seven days is dropped.",
      tone: "dim",
    });
    if (groupsRequests(open)) items.push(...groupingRules(editedGrouping(schedule, edits), edits));
    return items;
  };

  /** A webhook task's URL, to copy, and the way to give it a new one. */
  const webhookItems = (open: Editor): SectionItem[] => {
    const path = open.webhookPath;
    if (path === null) {
      const note = open.webhookError
        ? `Could not load the webhook URL: ${open.webhookError}`
        : "Loading the webhook URL…";
      return [{ kind: "note", text: note, tone: open.webhookError ? "error" : "dim" }];
    }
    const url = webhookUrl(open, path);
    const items: SectionItem[] = [{ kind: "note", text: `URL ${url}` }];
    // Without an advertised address this terminal knows only the address of the MC it reached.
    if (url === path) {
      const machine = machines.find((candidate) => candidate.id === open.machineId);
      items.push({
        kind: "note",
        text: `Send requests to this path at ${machine?.label ?? "the task's machine"}'s address.`,
        tone: "dim",
      });
    }
    // A failed read leaves the URL read before, which may no longer work: not offered.
    if (open.webhookError) {
      items.push({
        kind: "note",
        text: `Could not refresh the webhook URL: ${open.webhookError}. This URL may no longer work.`,
        tone: "error",
      });
    } else {
      items.push({
        kind: "row",
        id: "webhook-copy",
        label: "Copy URL",
        run: () => void host.track(copyWebhook(open)),
      });
    }
    if (open.rotating) {
      items.push({ kind: "note", text: "Rotating the webhook URL…", tone: "dim" });
      return items;
    }
    items.push({
      kind: "row",
      id: "webhook-rotate",
      label: "Rotate URL",
      tone: "error",
      run: () =>
        host.confirm(
          "Give this task a new webhook URL? Every sender using the current one stops working.",
          () => rotateWebhook(open),
        ),
    });
    return items;
  };

  /** What the saved task ran lately and the runs it skipped, newest first. */
  const historyItems = (open: Editor): SectionItem[] => {
    const items: SectionItem[] = [{ kind: "heading", text: "Recent runs" }];
    if (open.history === null) {
      const note = open.historyError
        ? `Could not load recent runs: ${open.historyError}`
        : "Loading…";
      return [...items, { kind: "note", text: note, tone: open.historyError ? "error" : "dim" }];
    }
    if (open.history.length === 0)
      return [...items, { kind: "note", text: "No runs yet.", tone: "dim" }];
    for (const entry of open.history.map(runEntry)) {
      items.push({
        kind: "note",
        text: `${entry.title} · ${entry.status} · ${entry.when}`,
        tone: entry.failed ? "error" : "text",
      });
      if (entry.detail) items.push({ kind: "note", text: entry.detail, tone: "dim", indent: 2 });
      if (entry.prompt) {
        items.push({ kind: "note", text: `Prompt: ${entry.prompt}`, tone: "dim", indent: 2 });
      }
    }
    return items;
  };

  const pickerPage = (open: Picker): SectionItem[] => {
    const items: SectionItem[] = [];
    if (open.filter) {
      const filter = open.filter;
      items.push({
        kind: "row",
        id: "picker-filter",
        label: "Filter",
        value: filter.query === "" ? "type to narrow the list" : filter.query,
        run: () =>
          host.ask({ label: "Filter", value: filter.query, placeholder: "name" }, filter.set),
      });
    }
    if (open.loading) items.push({ kind: "note", text: "Loading…" });
    else if (open.options.length === 0) items.push({ kind: "note", text: "Nothing matches." });
    open.options.forEach((option, index) => {
      items.push({ kind: "row", id: `picker-${index}`, label: option.label, run: option.run });
    });
    return items;
  };

  const listPage = (): SectionItem[] => {
    const items: SectionItem[] = [];
    const machine = selected();
    if (machines.length > 1 && machine) {
      items.push({
        kind: "row",
        id: "machine",
        label: "Machine",
        value: machine.label,
        run: () => {
          const next = machines[(machines.indexOf(machine) + 1) % machines.length]!;
          machineId = next.id;
          linkMissing = false;
          follow(next);
          readTasks(next);
          host.refresh();
        },
      });
    }
    const scoped = projects().find((project) => project.id === projectScope);
    items.push({
      kind: "row",
      id: "project",
      label: "Project",
      value: scoped ? scoped.title : "All projects",
      run: () => {
        const ids: Array<string | null> = [
          null,
          ...pickable().map((project) => String(project.id)),
        ];
        projectScope = ids[(ids.indexOf(projectScope) + 1) % ids.length] ?? null;
        host.refresh();
      },
    });
    const listing: Listing = listings.get(selectedId()) ?? { status: "loading" };
    if (listing.status === "disconnected") {
      items.push({ kind: "blank" });
      items.push({ kind: "note", text: listing.message, tone: "warning" });
      items.push({ kind: "row", id: "retry", label: "Try again", run: load });
      return items;
    }
    if (machine) {
      // Read by the editor of each webhook task on the machine, on every machine.
      items.push({
        kind: "row",
        id: "webhook-address",
        label: "Webhook address",
        value: webhookBases.get(machine.id) || "Not set",
        tone: webhookBases.get(machine.id) ? "text" : "dim",
        run: () => editWebhookBase(machine),
      });
    }
    if (machine?.local !== false) {
      items.push({ kind: "row", id: "new", label: "+ New task", tone: "accent", run: create });
    }
    items.push({ kind: "blank" });
    if (linkMissing) {
      items.push({
        kind: "note",
        text: "That scheduled task is unavailable. It may have been deleted.",
        tone: "error",
      });
    }
    if (listing.status === "loading") {
      items.push({ kind: "note", text: "Loading scheduled tasks…" });
      return items;
    }
    if (listing.status === "error") {
      items.push({ kind: "note", text: listing.message, tone: "error" });
      return items;
    }
    const tasks = listing.tasks.filter(
      (task) => projectScope === null || task.projectId === projectScope,
    );
    if (tasks.length === 0) {
      items.push({ kind: "note", text: "No scheduled tasks yet." });
    }
    const now = host.now();
    for (const task of tasks) {
      items.push({
        kind: "row",
        id: `task-${task.id}`,
        label: task.title,
        value: `${whenLabel(task, now)} · ${scheduleLabel(task.schedule, task.timeZone)} · ${lastRunLabel(task)}`,
        tone: task.lastRunStatus === "failed" ? "error" : task.enabled ? "text" : "dim",
        run: () => edit(task),
      });
      items.push({
        kind: "note",
        indent: 2,
        text: `${projectTitle(selectedId(), task.projectId)} · ${task.prompt}`,
      });
      if (task.enabled && task.triggerError) {
        items.push({ kind: "note", indent: 2, text: task.triggerError, tone: "error" });
      }
      if (task.lastRunStatus === "failed" && task.lastRunError) {
        items.push({
          kind: "note",
          indent: 2,
          text: `Last error: ${task.lastRunError}`,
          tone: "error",
        });
      }
    }
    return items;
  };

  const field = (payload: unknown, name: string): unknown =>
    typeof payload === "object" && payload !== null
      ? (payload as Record<string, unknown>)[name]
      : undefined;

  return {
    id: "scheduledTasks",
    machinesChanged: () => load(),
    // It lists threads by their titles.
    namesChanged: () => {
      if (picker?.title === DESTINATION) pickDestination(picker.filter?.query ?? "");
    },
    commands: () => [
      {
        id: "section.scheduledTasks",
        title: "Scheduled Tasks",
        keywords: "schedule timer cron recurring automation settings",
        action: "section.open",
        payload: { id: "scheduledTasks" },
      },
    ],
    open: (payload) => {
      unfollow();
      listings.clear();
      webhookBases.clear();
      webhookSeq.clear();
      editor = null;
      picker = null;
      linkMissing = false;
      const environmentId = field(payload, "environmentId");
      const taskId = field(payload, "taskId");
      const projectId = field(payload, "projectId");
      machineId = typeof environmentId === "string" ? environmentId : null;
      linkedTaskId = typeof taskId === "string" ? taskId : null;
      projectScope = typeof projectId === "string" ? projectId : null;
      load();
    },
    close: () => {
      generation += 1;
      unfollow();
      editor = null;
      picker = null;
    },
    back: () => {
      if (picker) {
        picker = null;
        return true;
      }
      if (editor) {
        editor = null;
        return true;
      }
      return false;
    },
    page: () => {
      if (picker) return { title: `scheduled tasks · ${picker.title}`, items: pickerPage(picker) };
      if (editor) {
        return {
          title: `scheduled tasks · ${editor.draft.editingId === null ? "new task" : editor.draft.title}`,
          items: editorPage(editor),
        };
      }
      return { title: "scheduled tasks", items: listPage() };
    },
  };
}
