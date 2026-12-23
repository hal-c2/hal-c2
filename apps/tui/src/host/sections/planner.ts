import { padClip } from "../../format.ts";
import type {
  RowDrag,
  SectionHost,
  SectionItem,
  SectionPage,
  SettingsSection,
} from "../settingsSections.ts";
import { errorText } from "./shared.ts";
import { COUNTS, countOf, plannerSettings, type SettingsAction } from "./plannerSettingsModel.ts";
import {
  actionsFor,
  applyTracker,
  canApply,
  changedRuns,
  changeText,
  HEALTHS,
  keptChanges,
  type Run,
  runLabel,
  runTasks,
  type RunChange,
} from "./plannerRuns.ts";
import {
  BAR_COLUMN,
  barLine,
  cellOf,
  type Chart,
  chartOf,
  clampLeft,
  dragDates,
  type DragKind,
  dragKind,
  gantt,
  rangeText,
  SLIDE,
  dayOf,
  shiftDate,
  startCell,
  type Gantt,
  WINDOW,
} from "./plannerGantt.ts";
import { effectiveScopes } from "./secrets.ts";
import {
  columns,
  fieldLabel,
  fieldText,
  progressInput,
  pullRequestRef,
  FIELDS,
  GROUPINGS,
  groups,
  labelOf,
  LAYOUTS,
  moveCall,
  normal,
  type Plan,
  type PlanItem,
  type PlanView,
  sameView,
  shown as shownTasks,
  slipText,
  SORTINGS,
  STATUSES,
  statusLabel,
  tree,
  ZOOMS,
} from "./plannerView.ts";

const PLUGIN = "planner";

/** A list row's cells: the task, then each field the view picks. */
const TITLE_WIDTH = 28;
const FIELD_WIDTH: Record<string, number> = {
  status: 12,
  owner: 12,
  start: 11,
  due: 11,
  progress: 9,
  labels: 16,
  project: 14,
  links: 16,
};
const listLine = (title: string, cells: ReadonlyArray<{ field: string; text: string }>) =>
  [
    padClip(title, TITLE_WIDTH),
    ...cells.map(({ field, text }) => padClip(text, FIELD_WIDTH[field] ?? 12)),
  ]
    .join(" ")
    .trimEnd();

/** A page of choices (a view's layout, a task's state); `several` ones toggle. */
interface Choice {
  readonly title: string;
  readonly options: ReadonlyArray<{ readonly value: string; readonly label: string }>;
  readonly chosen: (value: string) => boolean;
  readonly pick: (value: string) => void;
  readonly several?: boolean;
  /** The row that opened it, selected again on the way back. */
  readonly from: string;
}

/**
 * The planner plugin's plan on one machine (`section.open` with its `environmentId`),
 * the way its saved views show it: the views to pick from, the view's filter and
 * settings (edited, then saved or reverted), and its tasks as a board of columns or a
 * list of the fields it picks. A column or group folds with Enter or Space; a task opens
 * a panel that edits it and, on a board, moves it to another column as a dragged card
 * would. A Gantt view is drawn in cells (`plannerGantt.ts`), its bars dragged with the mouse
 * or moved by a week from the task's panel, and a proposal's change drawn beside the bar it replaces on the run's
 * page. A task's panel also links a pull request by `owner/name#12` or its web address.
 * Actions start from the page
 * (on the plan) or a task's panel (on the task), and the runs page lists each run of the
 * machine with what it proposes, to apply or discard. Follows the plugin's `plan` and
 * `runs` topics, so the page redraws when either changes and only then.
 */
export function plannerSection(host: SectionHost): SettingsSection {
  let environment: string | undefined;
  let machine = "";
  let plan: Plan | null = null;
  let problem: string | null = null;
  let viewId: string | null = null;
  // The view as the user has it, and as it was saved.
  let working: PlanView | null = null;
  let base: PlanView | null = null;
  const folded = new Set<string>();
  let task: { id: string; from: string | null; row: string } | null = null;
  let editing = false;
  let choice: Choice | null = null;
  let unwatch: (() => void) | null = null;
  let unwatchRuns: (() => void) | null = null;
  let generation = 0;
  // The runs of this machine, and the page of actions or runs the user has open.
  let runs: ReadonlyArray<Run> = [];
  let pane:
    | { kind: "actions"; itemId: string | null }
    | { kind: "runs" }
    | { kind: "run"; id: string }
    | { kind: "settings" }
    | { kind: "setting"; id: string }
    | null = null;
  // Rejects with the MC's own words, which the settings show beside what was refused.
  const settingsCall = (method: string, input: Record<string, unknown>) =>
    host.track(
      host.client.mcCall<unknown>("plugins.call", { id: PLUGIN, method, input }, environment),
    );
  const newSettings = () =>
    plannerSettings(
      {
        readSettings: () => settingsCall("settings", {}) as Promise<never>,
        listBoards: () => settingsCall("boards", {}) as Promise<never>,
        boardFields: (board) => settingsCall("boardFields", { board }) as Promise<never>,
        saveActions: (input) => settingsCall("saveActions", input),
        saveSettings: (values) =>
          host.track(
            host.client.mcCall<unknown>(
              "plugins.saveSettings",
              { id: PLUGIN, settings: values },
              environment,
            ),
          ),
      },
      () => host.refresh(),
    );
  // Each machine's settings are read afresh when its page opens.
  let settings = newSettings();
  // A run just started, which the `runs` topic has not published yet.
  let starting: string | null = null;
  const applies = applyTracker();

  const changed = () => working !== null && !sameView(working, base);

  const call = (method: string, input: Record<string, unknown>): Promise<unknown> =>
    host.track(
      host.client
        .mcCall<unknown>("plugins.call", { id: PLUGIN, method, input }, environment)
        .catch((error: unknown) => {
          host.status(`Planner: ${errorText(error)}`, "error");
          return undefined;
        }),
    );

  // Takes the saved view again, keeping the user's unsaved edits of the same view.
  const adopt = () => {
    const views = plan?.views ?? [];
    const saved = views.find((view) => view.id === viewId) ?? views[0];
    const fresh = saved ? normal(saved) : null;
    if (working === null || fresh === null || working.id !== fresh.id || !changed())
      working = fresh;
    base = fresh;
    viewId = fresh?.id ?? null;
  };

  const receive = (value: unknown) => {
    if (typeof value !== "object" || value === null) return;
    plan = value as Plan;
    problem = null;
    pending.clear();
    adopt();
    host.refresh();
  };

  const edit = (changes: Partial<PlanView>) => {
    if (working) working = { ...working, ...changes };
  };

  const itemOf = (id: string) => plan?.items?.find((item) => item.id === id) ?? null;

  // The bar the mouse has, the dates drops have asked for that the plan does not show yet,
  // and whether this session may only read.
  let dragged: { id: string; kind: DragKind; days: number } | null = null;
  const pending = new Map<string, { start?: string; due?: string }>();
  let readOnly = false;

  const choose = (next: Choice) => {
    choice = next;
    host.select(`choice:${next.options.find((option) => next.chosen(option.value))?.value ?? ""}`);
  };

  const update = (id: string, fields: Record<string, unknown>) =>
    void call("updateItem", { id, fields });

  const ask = (label: string, value: string, placeholder: string, set: (text: string) => void) =>
    host.ask({ label, value, placeholder }, set);

  const saveView = () => {
    if (!working) return;
    const name = working.name;
    void call("saveView", { view: working }).then((result) => {
      if (result !== undefined) host.status(`Saved the view "${name}".`, "success");
    });
  };

  const revert = () => {
    working = base;
    host.refresh();
  };

  const saveRows = (): SectionItem[] =>
    changed()
      ? [
          { kind: "row", id: "save", label: "Save view", run: saveView },
          { kind: "row", id: "revert", label: "Revert", run: revert },
        ]
      : [];

  const taskRow = (
    item: PlanItem,
    row: string,
    from: string | null,
    label: string,
    value?: string,
    scroll = false,
  ): SectionItem & { readonly kind: "row" } => ({
    kind: "row",
    id: row,
    label,
    ...(value ? { value, clip: true } : {}),
    ...(scroll ? { scroll } : {}),
    tone: item.status === "done" || item.status === "dropped" ? "dim" : "text",
    run: () => {
      task = { id: item.id, from, row };
      host.select("status");
    },
  });

  const groupRow = (key: string, label: string, count: number): SectionItem => {
    const open = !folded.has(key);
    return {
      kind: "row",
      id: key,
      label: `${open ? "▾" : "▸"} ${label} (${count})`,
      tone: "accent",
      run: () => {
        if (open) folded.add(key);
        else folded.delete(key);
        host.refresh();
      },
    };
  };

  const boardItems = (current: Plan, view: PlanView): SectionItem[] =>
    columns(current, view).flatMap((column) => {
      const key = `group:${column.value}`;
      const shownFields = view.fields.filter(
        (field) => field !== "status" || view.groupBy !== "status",
      );
      return [
        groupRow(key, column.label, column.items.length),
        ...(folded.has(key)
          ? []
          : column.items.map((item) =>
              taskRow(
                item,
                `task:${column.value}:${item.id}`,
                column.value,
                `  ${item.title}`,
                shownFields
                  .map((field) => fieldText(current, item, field))
                  .filter((text) => text !== "")
                  .join(" · "),
              ),
            )),
      ];
    });

  const listItems = (current: Plan, view: PlanView): SectionItem[] => {
    const line = (item: PlanItem, depth: number) =>
      listLine(
        `${"  ".repeat(depth)}${item.title}`,
        view.fields.map((field) => ({ field, text: fieldText(current, item, field) })),
      );
    const items: SectionItem[] = [
      {
        kind: "heading",
        text: listLine(
          "Task",
          view.fields.map((field) => ({ field, text: fieldLabel(field) })),
        ),
        scroll: true,
      },
    ];
    if (view.groupBy === "none") {
      for (const { item, depth } of tree(current, view))
        items.push(taskRow(item, `task::${item.id}`, null, line(item, depth), undefined, true));
      return items;
    }
    for (const group of groups(current, view)) {
      const key = `group:${group.value}`;
      items.push(groupRow(key, group.label, group.items.length));
      if (folded.has(key)) continue;
      for (const item of group.items)
        items.push(
          taskRow(
            item,
            `task:${group.value}:${item.id}`,
            group.value,
            line(item, 1),
            undefined,
            true,
          ),
        );
    }
    return items;
  };

  // The chart's lines, built once per plan, view, window and dragged dates: ←/→ slide the
  // window by redrawing only its cells, and a new view or zoom opens it on today again.
  let drawn: { plan: Plan; key: string; moved: string; chart: Gantt } | null = null;
  // The day the window starts on and the chart's first day, once the user has set the window
  // by sliding or dragging; dates that move then leave it where it is.
  let pinned: { grid: number; from: number } | null = null;
  let pinnedKey = "";
  const windowOf = (current: Plan, view: PlanView, key: string) => {
    if (pinnedKey !== key) {
      pinned = null;
      pinnedKey = key;
    }
    const chart = chartOf(current, view.zoom, [], pinned?.grid);
    const left = pinned ? cellOf(chart, pinned.from) : startCell(current, chart);
    return { chart, left: clampLeft(chart, left) };
  };
  const pin = (chart: Chart, left: number) => {
    pinned = { grid: chart.first, from: chart.first + left * chart.cell };
  };

  // A drag of the task's bar from `column` of its line: the bar shows where it would land,
  // and the dates are saved once, on release, moved from what the task has by then.
  const dragBar = (item: PlanItem, chart: Chart, left: number, column: number): RowDrag | null => {
    const cell = column - BAR_COLUMN;
    if (cell < 0 || cell >= WINDOW) return null;
    const kind = dragKind(chart, item, left + cell);
    if (kind === null) return null;
    // Said once, on release, not at every cell the pointer passes.
    if (readOnly)
      return {
        to: () => {},
        drop: () => host.status("Planner: this session can only read the plan.", "error"),
        cancel: () => {},
      };
    const { id } = item;
    return {
      to: (columns) => {
        pin(chart, left);
        dragged = { id, kind, days: columns * chart.cell };
      },
      drop: () => {
        const drag = dragged;
        dragged = null;
        const latest = drag && itemOf(id);
        if (drag && !latest) host.status("Planner: that task is gone.", "error");
        const fields = latest && dragDates({ ...latest, ...pending.get(id) }, kind, drag!.days);
        if (!fields) return;
        pending.set(id, { ...pending.get(id), ...fields });
        void call("updateItem", { id, fields }).then((result) => {
          if (result !== undefined) return;
          pending.delete(id);
          host.refresh();
        });
      },
      cancel: () => {
        dragged = null;
      },
    };
  };
  const ganttItems = (current: Plan, view: PlanView): SectionItem[] => {
    const key = JSON.stringify([
      view.id,
      view.filter,
      view.sortBy,
      view.zoom,
      view.showDependencies,
    ]);
    const { chart: whole, left: at } = windowOf(current, view, key);
    const moved = JSON.stringify([dragged, [...pending], whole.first]);
    if (
      drawn === null ||
      drawn.plan !== current ||
      drawn.key !== key ||
      drawn.moved !== moved ||
      drawn.chart.left !== at
    ) {
      const rows = shownTasks(current, view).map((item) => {
        const saving = { ...item, ...pending.get(item.id) };
        return dragged?.id === item.id
          ? { ...saving, ...dragDates(saving, dragged.kind, dragged.days) }
          : saving;
      });
      drawn = {
        plan: current,
        key,
        moved,
        chart: gantt(current, rows, {
          zoom: view.zoom,
          dependencies: view.showDependencies,
          left: at,
          grid: whole.first,
        }),
      };
    }
    const { chart } = drawn;
    if (chart.lines.length === 0) return [{ kind: "note", text: "No task matches the view." }];
    return [
      { kind: "note", text: rangeText(chart.chart, chart.left) },
      { kind: "heading", text: chart.axis[0] },
      { kind: "heading", text: chart.axis[1] },
      ...chart.lines.map(({ item, text }) => ({
        ...taskRow(item, `task::${item.id}`, null, text),
        drag: (column: number) => dragBar(item, chart.chart, chart.left, column),
      })),
    ];
  };

  const mainPage = (): SectionPage => {
    const title = machine === "" ? "Planner" : `Planner · ${machine}`;
    if (problem !== null)
      return {
        title,
        items: [{ kind: "note", text: `Could not read the plan: ${problem}`, tone: "error" }],
      };
    if (plan === null) return { title, items: [{ kind: "note", text: "Reading the plan…" }] };
    if (working === null)
      return { title, items: [{ kind: "note", text: "The plan has no views." }] };
    const current = plan;
    const view = working;
    const items: SectionItem[] = [{ kind: "heading", text: "Views" }];
    for (const saved of current.views ?? []) {
      const shown = saved.id === view.id;
      items.push({
        kind: "row",
        id: `view:${saved.id}`,
        label: saved.name ?? saved.id,
        value: [labelOf(LAYOUTS, saved.layout ?? "gantt"), shown ? "shown" : ""]
          .filter(Boolean)
          .join(" · "),
        tone: shown ? "accent" : "dim",
        run: () => {
          viewId = saved.id;
          working = null;
          folded.clear();
          adopt();
          host.refresh();
        },
      });
    }
    items.push(
      { kind: "blank" },
      { kind: "heading", text: changed() ? `${view.name} (changed)` : view.name },
      {
        kind: "row",
        id: "filter",
        label: "Filter",
        value: view.filter.text === "" ? "none" : view.filter.text,
        run: () =>
          ask(
            "filter",
            view.filter.text,
            "words in a task's title, notes, owner or labels",
            (text) => {
              edit({ filter: { ...view.filter, text } });
              host.refresh();
            },
          ),
      },
      {
        kind: "row",
        id: "edit",
        label: "Edit view…",
        value: [
          labelOf(LAYOUTS, view.layout),
          labelOf(GROUPINGS, view.groupBy),
          labelOf(SORTINGS, view.sortBy),
        ].join(" · "),
        run: () => {
          editing = true;
          host.select("layout");
        },
      },
      ...saveRows(),
      {
        kind: "row",
        id: "actions",
        label: "Actions on the plan…",
        run: () => {
          pane = { kind: "actions", itemId: null };
          host.select(`action:${actionsFor(current.actions, "plan")[0]?.id ?? ""}`);
        },
      },
      {
        kind: "row",
        id: "runs",
        label: "Runs…",
        value: runs.length === 0 ? "none" : String(runs.length),
        run: () => {
          pane = { kind: "runs" };
          host.select(runs[0] ? `run:${runs[0].id}` : "runs");
        },
      },
      {
        kind: "row",
        id: "settings",
        label: "Settings…",
        run: () => {
          pane = { kind: "settings" };
          void settings.load();
          host.select("settings");
        },
      },
      { kind: "blank" },
    );
    if (view.layout === "board") items.push(...boardItems(current, view));
    else if (view.layout === "gantt") items.push(...ganttItems(current, view));
    else items.push(...listItems(current, view));
    return { title, items };
  };

  const scopeText = (action: SettingsAction) =>
    action.kind === "work" || action.scope === "item" ? "on a task" : "on the plan";

  const countRow = (key: keyof typeof COUNTS): SectionItem => ({
    kind: "row",
    id: `setting:${key}`,
    label: COUNTS[key],
    value: String(settings.values[key] ?? ""),
    run: () =>
      ask(
        COUNTS[key].toLowerCase(),
        String(settings.values[key] ?? ""),
        "a whole number",
        (text) => {
          // Cleared, it reads what it cannot be and the save is refused; typed, only a count is taken.
          if (text.trim() === "") settings.set(key, "");
          else if (countOf(text) === null)
            host.status(`${COUNTS[key]} must be a whole number of at least 1.`, "error");
          else settings.set(key, countOf(text));
        },
      ),
  });

  const textRow = (key: string, label: string, placeholder: string): SectionItem => ({
    kind: "row",
    id: `setting:${key}`,
    label,
    value: String(settings.values[key] ?? "") || "default",
    run: () =>
      ask(label.toLowerCase(), String(settings.values[key] ?? ""), placeholder, (text) =>
        settings.set(key, text.trim()),
      ),
  });

  const NONE = { value: "", label: "None" };
  const OTHER = "\u0000typed";

  /**
   * A setting picked from a list the MC served, with None for no mapping. Without a list
   * (or for a value the list lacks) the user types it in; a value not offered still shows.
   */
  const pickRow = (
    key: string,
    label: string,
    offered: ReadonlyArray<{ value: string; label: string }>,
    placeholder: string,
    shown: (value: string) => string = (value) => value,
  ): SectionItem => {
    const value = String(settings.values[key] ?? "");
    const typeIn = () =>
      ask(label.toLowerCase(), value, placeholder, (text) => settings.set(key, text.trim()));
    const known = offered.find((option) => option.value.toLowerCase() === value.toLowerCase());
    return {
      kind: "row",
      id: `setting:${key}`,
      label,
      value: value === "" ? "None" : (known?.label ?? shown(value)),
      run: () => {
        if (offered.length === 0) return typeIn();
        choose({
          title: label,
          options: [NONE, ...offered, { value: OTHER, label: "Type it in…" }],
          chosen: (each) => (known ? each === known.value : each === value),
          pick: (each) => (each === OTHER ? typeIn() : settings.set(key, each)),
          from: `setting:${key}`,
        });
      },
    };
  };

  const settingsPage = (): SectionPage => {
    const title = machine === "" ? "Planner settings" : `Planner settings · ${machine}`;
    const items: SectionItem[] = [];
    if (settings.problem) items.push({ kind: "note", text: settings.problem, tone: "error" });
    if (!settings.loaded) {
      if (!settings.problem) items.push({ kind: "note", text: "Reading the settings…" });
      return { title, items };
    }
    items.push({ kind: "heading", text: "Actions" });
    for (const [id, action] of Object.entries(settings.values.actions ?? {}))
      items.push({
        kind: "row",
        id: `setting:action:${id}`,
        label: action.label ?? id,
        value: scopeText(action),
        run: () => {
          pane = { kind: "setting", id };
          host.select("label");
        },
      });
    items.push(
      { kind: "blank" },
      { kind: "heading", text: "Running" },
      textRow("model", "Model", "a model's slug, empty for the agent's default"),
      textRow("defaultProject", "Default project", "a project's id, empty for none"),
      countRow("concurrency"),
      countRow("pollMinutes"),
      { kind: "blank" },
      { kind: "heading", text: "GitHub" },
      pickRow(
        "board",
        "GitHub Project",
        settings.boards.map((board) => ({
          value: board.id,
          label: `${board.title ?? board.id} (${board.id})`,
        })),
        "owner/number",
      ),
    );
    if (settings.boardProblem)
      items.push({ kind: "note", text: settings.boardProblem, tone: "error" });
    const dates = settings.dateFields.map((name) => ({ value: name, label: name }));
    items.push(
      pickRow("startField", "Start date field", dates, "a date field's name"),
      pickRow("targetField", "Target date field", dates, "a date field's name"),
    );
    if (settings.dateFieldsProblem)
      items.push({
        kind: "note",
        text: `The board's date fields could not be read: ${settings.dateFieldsProblem}`,
        tone: "error",
      });
    items.push({ kind: "blank" }, { kind: "heading", text: "Slack" });
    if (!settings.read.slackConnected)
      items.push({
        kind: "note",
        text: "Slack is not connected on this MC. Connect it in Settings › Integrations.",
        tone: "error",
      });
    items.push(
      pickRow(
        "slackChannel",
        "Post to Slack channel",
        (settings.read.slackChannels ?? []).map((channel) => {
          const name = `#${(channel as { name?: string }).name ?? ""}`;
          return { value: name, label: name };
        }),
        "#channel or id",
      ),
    );
    if (settings.refusal) items.push({ kind: "note", text: settings.refusal, tone: "error" });
    if (settings.dirty || settings.saving)
      items.push({
        kind: "row",
        id: "save",
        label: settings.saving ? "Saving…" : "Save settings",
        ...(settings.saving ? { tone: "dim" as const } : { run: () => void settings.save() }),
      });
    return { title, items };
  };

  const settingPage = (id: string): SectionPage => {
    const action = settings.values.actions?.[id];
    if (!action) return { title: "Action", items: [{ kind: "note", text: "No such action." }] };
    const items: SectionItem[] = [
      {
        kind: "row",
        id: "label",
        label: "Label",
        value: action.label ?? id,
        run: () =>
          ask("label", action.label ?? "", "what the action is called", (text) =>
            settings.setAction(id, "label", text),
          ),
      },
      {
        kind: "row",
        id: "prompt",
        label: "Prompt",
        value: (action.prompt ?? "").split("\n")[0] || "none",
        clip: true,
        run: () =>
          ask("prompt", action.prompt ?? "", "what the agent is told", (text) =>
            settings.setAction(id, "prompt", text),
          ),
      },
    ];
    // Work is always on one task.
    if (action.kind === "work")
      items.push({ kind: "row", id: "scope", label: "Acts", value: "on a task" });
    else
      items.push({
        kind: "row",
        id: "scope",
        label: "Acts",
        value: scopeText(action),
        run: () =>
          choose({
            title: "What it acts on",
            options: [
              { value: "item", label: "On a task" },
              { value: "plan", label: "On the plan" },
            ],
            chosen: (value) => action.scope === value,
            pick: (value) => settings.setAction(id, "scope", value),
            from: "scope",
          }),
      });
    if (settings.read.defaultActions?.[id] !== undefined)
      items.push({
        kind: "row",
        id: "reset",
        label: "Reset to the plugin's",
        run: () => {
          settings.resetPrompt(id);
          host.refresh();
        },
      });
    return { title: `Action · ${action.label ?? id}`, items };
  };

  const editPage = (view: PlanView): SectionPage => {
    const pick = (
      row: string,
      label: string,
      options: Choice["options"],
      key: "layout" | "groupBy" | "sortBy" | "zoom",
    ): SectionItem => ({
      kind: "row",
      id: row,
      label,
      value: labelOf(options, view[key]),
      run: () =>
        choose({
          title: `${view.name} · ${label}`,
          options,
          from: row,
          chosen: (value) => working?.[key] === value,
          pick: (value) => edit({ [key]: value } as Partial<PlanView>),
        }),
    });
    const fields = FIELDS.map((field) => ({ value: field, label: fieldLabel(field) }));
    return {
      title: `Edit view · ${view.name}${changed() ? " (changed)" : ""}`,
      items: [
        pick("layout", "Layout", LAYOUTS, "layout"),
        pick("groupBy", "Group by", GROUPINGS, "groupBy"),
        pick("sortBy", "Sort by", SORTINGS, "sortBy"),
        ...(view.layout === "gantt" ? [pick("zoom", "Zoom", ZOOMS, "zoom")] : []),
        {
          kind: "row",
          id: "fields",
          label: "Fields",
          value: view.fields.map(fieldLabel).join(", ") || "none",
          run: () =>
            choose({
              title: `${view.name} · Fields`,
              options: fields,
              several: true,
              from: "fields",
              chosen: (value) => working?.fields.includes(value) === true,
              pick: (value) => {
                const now = working?.fields ?? [];
                edit({
                  fields: now.includes(value)
                    ? now.filter((each) => each !== value)
                    : [...now, value],
                });
              },
            }),
        },
        ...(changed() ? [{ kind: "blank" } as const, ...saveRows()] : []),
      ],
    };
  };

  const taskPage = (item: PlanItem, opened: string | null, view: PlanView): SectionPage => {
    const current = plan!;
    // By status the task's column is its state, which the panel may have changed.
    const from = opened !== null && view.groupBy === "status" ? item.status : opened;
    const date = (row: "start" | "due", label: string): SectionItem => ({
      kind: "row",
      id: row,
      label,
      value: item[row] ?? "none",
      run: () =>
        ask(label.toLowerCase(), item[row] ?? "", "YYYY-MM-DD, empty for none", (text) =>
          update(item.id, { [row]: text === "" ? null : text }),
        ),
    });
    const items: SectionItem[] = [
      {
        kind: "row",
        id: "status",
        label: "Status",
        value: statusLabel(item.status),
        run: () =>
          choose({
            title: `${item.title} · Status`,
            options: STATUSES.map((status) => ({ value: status, label: statusLabel(status) })),
            from: "status",
            chosen: (value) => itemOf(item.id)?.status === value,
            pick: (value) => update(item.id, { status: value }),
          }),
      },
      {
        kind: "row",
        id: "owner",
        label: "Owner",
        value: item.owner || "nobody",
        run: () =>
          ask("owner", item.owner ?? "", "who does it, empty for nobody", (text) =>
            update(item.id, { owner: text === "" ? null : text }),
          ),
      },
      date("start", "Start"),
      date("due", "Due"),
      // The project as the plan names it; one the MC no longer offers reads by its id.
      ...(item.projectId
        ? [
            {
              kind: "row" as const,
              id: "project",
              label: "Project",
              value: fieldText(current, item, "project"),
            },
          ]
        : []),
      {
        kind: "row",
        id: "progress",
        label: "Progress",
        value:
          typeof item.progress === "number"
            ? `${item.progress}%`
            : `${fieldText(current, item, "progress")} from its subtasks`,
        run: () =>
          ask(
            "progress",
            typeof item.progress === "number" ? String(item.progress) : "",
            "0 to 100, empty to follow its subtasks",
            (text) => {
              const progress = progressInput(text);
              if (progress === undefined)
                host.status("Progress is a whole number from 0 to 100.", "warning");
              else update(item.id, { progress });
            },
          ),
      },
    ];
    // The Gantt chart's drag, from the keyboard: the bar a week earlier or later.
    if (view.layout === "gantt" && (item.start || item.due)) {
      for (const [id, label, days] of [
        ["earlier", "Move the bar a week earlier", -7],
        ["later", "Move the bar a week later", 7],
      ] as const)
        items.push({
          kind: "row",
          id: `shift:${id}`,
          label,
          run: () => {
            const fields: Record<string, string> = {};
            for (const key of ["start", "due"] as const) {
              const moved = item[key] ? shiftDate(item[key]!, days) : null;
              if (moved) fields[key] = moved;
            }
            update(item.id, fields);
          },
        });
    }
    items.push({
      kind: "row",
      id: "link",
      label: "Link a pull request…",
      run: () =>
        ask("pull request", "", "owner/name#12 or its web address", (text) => {
          const ref = pullRequestRef(text);
          if (ref === null) {
            host.status(
              `"${text}" is not a pull request's address and cannot be linked.`,
              "warning",
            );
            return;
          }
          void call("link", { itemId: item.id, pullRequest: ref });
        }),
    });
    items.push({
      kind: "row",
      id: "actions",
      label: "Actions…",
      run: () => {
        pane = { kind: "actions", itemId: item.id };
        host.select(`action:${actionsFor(current.actions, "item")[0]?.id ?? ""}`);
      },
    });
    const slip = slipText(item);
    if (slip) items.push({ kind: "note", text: slip, tone: "warning" });
    if (item.notes) items.push({ kind: "blank" }, { kind: "note", text: item.notes });
    // The board's columns this task can move to, as a card dragged there.
    const targets =
      view.layout === "board" && from !== null
        ? columns(current, view).filter(
            (column) => moveCall(view.groupBy, item, from, column.value) !== null,
          )
        : [];
    if (targets.length > 0) {
      items.push({ kind: "blank" }, { kind: "heading", text: "Move to" });
      for (const column of targets) {
        items.push({
          kind: "row",
          id: `move:${column.value}`,
          label: column.label,
          run: () => {
            const move = moveCall(view.groupBy, item, from!, column.value);
            if (!move) return;
            void call(move.method, move.input).then((result) => {
              if (result === undefined || task?.id !== item.id) return;
              task = null;
              host.select(`task:${column.value}:${item.id}`);
            });
          },
        });
      }
    }
    return { title: `Planner · ${item.title}`, items };
  };

  const runOf = (id: string) => runs.find((run) => run.id === id) ?? null;

  const start = (actionId: string, itemIds: string[]) =>
    void call("run", { action: actionId, itemIds }).then((result) => {
      const run = (result as { run?: { id?: string } } | undefined)?.run;
      if (!run?.id) return;
      pane = { kind: "run", id: run.id };
      const known = runOf(run.id);
      // The reply may beat the `runs` topic: the page waits for the run, and the topic opens it.
      if (known) host.select(canApply(known) ? "apply" : "discard");
      else starting = run.id;
    });

  const actionsPage = (itemId: string | null): SectionPage => {
    const item = itemId === null ? null : itemOf(itemId);
    const items: SectionItem[] = [];
    for (const action of actionsFor(plan?.actions, item ? "item" : "plan")) {
      items.push({
        kind: "row",
        id: `action:${action.id}`,
        label: action.label,
        // One that cannot run is shown, not offered.
        ...(action.problem
          ? { tone: "dim" as const, value: "no prompt" }
          : { run: () => start(action.id, item ? [item.id] : []) }),
      });
      if (action.problem) items.push({ kind: "note", text: action.problem, tone: "warning" });
    }
    if (items.length === 0) items.push({ kind: "note", text: "No action acts on this." });
    return { title: item ? `Actions · ${item.title}` : "Actions · the plan", items };
  };

  const runRow = (run: Run): SectionItem => ({
    kind: "row",
    id: `run:${run.id}`,
    label: run.label,
    value: [runLabel(run), ...runTasks(run, plan?.items)].join(" · "),
    clip: true,
    tone: run.status === "failed" ? "error" : run.status === "proposed" ? "warning" : "text",
    run: () => {
      pane = { kind: "run", id: run.id };
      host.select(canApply(run) ? "apply" : "discard");
    },
  });

  const runsPage = (): SectionPage => ({
    title: machine === "" ? "Planner runs" : `Planner runs · ${machine}`,
    items: runs.length === 0 ? [{ kind: "note", text: "No action has run." }] : runs.map(runRow),
  });

  /** The bar a proposal would give each task, drawn under the one it has now. */
  const proposalChart = (run: Run, kept: ReadonlyArray<RunChange>): SectionItem[] => {
    if (run.status !== "proposed" || plan === null) return [];
    const current = plan;
    const moves = kept.flatMap((change) => {
      const item = itemOf(change.itemId ?? "");
      const fields = change.fields ?? {};
      const dates = ["start", "due"].flatMap((key) =>
        typeof fields[key] === "string" ? [fields[key] as string] : [],
      );
      return item && change.op === "update" && dates.length > 0
        ? [{ item, proposed: { ...item, ...fields } as PlanItem, dates }]
        : [];
    });
    if (moves.length === 0) return [];
    const chart = chartOf(
      current,
      working?.zoom ?? "week",
      moves.flatMap((move) => move.dates),
    );
    const from = clampLeft(
      chart,
      Math.floor(
        (Math.min(...moves.flatMap((move) => move.dates.map((d) => dayOf(d) ?? Infinity))) -
          chart.first) /
          chart.cell,
      ) - 4,
    );
    return [
      { kind: "blank" },
      { kind: "heading", text: "On the chart" },
      { kind: "note", text: rangeText(chart, from) },
      ...moves.flatMap(({ item, proposed }): SectionItem[] => [
        { kind: "heading", text: barLine(chart, from, item), scroll: true },
        { kind: "heading", text: barLine(chart, from, proposed, "  would be", true), scroll: true },
      ]),
    ];
  };

  const runPage = (run: Run): SectionPage => {
    const key = run.id;
    const refusal = applies.refusal(key);
    const items: SectionItem[] = [
      { kind: "row", id: "state", label: "State", value: runLabel(run) },
      {
        kind: "row",
        id: "on",
        label: "On",
        value: runTasks(run, plan?.items).join(", ") || "the plan",
      },
    ];
    if (run.health)
      items.push({
        kind: "row",
        id: "health",
        label: "Health",
        value: HEALTHS[run.health] ?? run.health,
      });
    if (run.summary) items.push({ kind: "blank" }, { kind: "note", text: run.summary });
    if (run.error) items.push({ kind: "note", text: run.error, tone: "error" });
    const kept = keptChanges(run);
    const changes = run.changes ?? [];
    if (run.status === "proposed" && changes.length > 0) {
      // Each change can be dismissed, and kept again: the run applies only the kept ones.
      items.push({ kind: "blank" }, { kind: "heading", text: "Proposes" });
      for (const change of changes)
        items.push({
          kind: "row",
          id: `change:${change.id ?? ""}`,
          label: changeText(change, plan?.items),
          ...(change.dismissed ? { value: "dismissed", tone: "dim" as const } : { clip: true }),
          run: () =>
            void call("dismissChange", {
              runId: run.id,
              changeId: change.id,
              dismissed: change.dismissed !== true,
            }),
        });
    } else if (kept.length > 0) {
      items.push({ kind: "blank" }, { kind: "heading", text: "Proposes" });
      for (const change of kept)
        items.push({ kind: "note", text: changeText(change, plan?.items), indent: 2 });
    } else if (run.status === "proposed" && run.health)
      items.push({ kind: "note", text: "It proposes a status update." });
    items.push(...proposalChart(run, kept));
    if (refusal) items.push({ kind: "note", text: refusal, tone: "error" });
    items.push({ kind: "blank" });
    if (canApply(run))
      items.push({
        kind: "row",
        id: "apply",
        label: applies.applying(key) ? "Applying…" : "Apply",
        tone: "accent",
        run: () => {
          if (applies.applying(key)) return;
          applies.start(key);
          host.refresh();
          // The answer lands on the run it applied, whichever page is open by then.
          void host.track(
            host.client
              .mcCall<unknown>(
                "plugins.call",
                { id: PLUGIN, method: "apply", input: { runId: run.id } },
                environment,
              )
              .then(
                () => applies.answer(key, null),
                (error: unknown) => applies.answer(key, errorText(error)),
              )
              .then(() => host.refresh()),
          );
        },
      });
    if (run.status === "failed")
      items.push({
        kind: "row",
        id: "retry",
        label: "Retry",
        run: () => void call("retry", { runId: run.id }),
      });
    if (run.status !== "running")
      items.push({
        kind: "row",
        id: "discard",
        label: "Discard",
        run: () => {
          void call("discard", { runId: run.id }).then((result) => {
            if (result === undefined || pane?.kind !== "run" || pane.id !== run.id) return;
            pane = { kind: "runs" };
            host.select("runs");
          });
        },
      });
    return { title: `Run · ${run.label}`, items };
  };

  const stop = () => {
    generation += 1;
    unwatch?.();
    unwatch = null;
    unwatchRuns?.();
    unwatchRuns = null;
  };

  return {
    id: "planner",
    open: (payload) => {
      stop();
      const given =
        typeof payload === "object" && payload !== null ? (payload as Record<string, unknown>) : {};
      environment = typeof given.environmentId === "string" ? given.environmentId : undefined;
      machine = typeof given.machine === "string" ? given.machine : "";
      plan = null;
      problem = null;
      viewId = null;
      working = null;
      base = null;
      folded.clear();
      task = null;
      editing = false;
      choice = null;
      runs = [];
      pane = null;
      settings = newSettings();
      starting = null;
      dragged = null;
      pinned = null;
      pending.clear();
      readOnly = false;
      const asked = generation;
      void host.track(
        (host.client.getSessionScopes?.() ?? Promise.resolve(null)).then(
          (scopes) => {
            if (asked === generation && scopes)
              readOnly = !effectiveScopes(scopes).has("orchestration:operate");
          },
          // Not known: the MC decides what a drop may save.
          () => {},
        ),
      );
      unwatchRuns = host.client.subscribePluginTopic(
        PLUGIN,
        "runs",
        (value) => {
          if (asked !== generation) return;
          const next = (value as { runs?: ReadonlyArray<Run> } | null)?.runs;
          // Nothing published yet: no run has been asked for.
          const before = runs;
          runs = next ?? [];
          for (const id of changedRuns(before, runs)) applies.forget(id);
          if (pane?.kind === "run" && pane.id === starting && runOf(pane.id)) {
            // The run just started has arrived: open it the way its row would.
            starting = null;
            host.select(canApply(runOf(pane.id)!) ? "apply" : "discard");
          } else if (pane?.kind === "run" && pane.id !== starting && !runOf(pane.id))
            pane = { kind: "runs" };
          host.refresh();
        },
        environment,
      );
      unwatch = host.client.subscribePluginTopic(
        PLUGIN,
        "plan",
        (value) => {
          if (asked !== generation) return;
          if (value !== null && value !== undefined) {
            receive(value);
            return;
          }
          // Nothing published yet: ask for the plan.
          void host.track(
            host.client
              .mcCall<unknown>(
                "plugins.call",
                { id: PLUGIN, method: "plan", input: {} },
                environment,
              )
              .then(
                (result) => {
                  if (asked === generation && plan === null) receive(result);
                },
                (error: unknown) => {
                  if (asked !== generation) return;
                  problem = errorText(error);
                  host.refresh();
                },
              ),
          );
        },
        environment,
      );
    },
    close: stop,
    back: () => {
      if (pane) {
        const from = pane;
        if (from.kind === "setting") {
          pane = { kind: "settings" };
          host.select(`setting:action:${from.id}`);
        } else if (from.kind === "run") {
          pane = { kind: "runs" };
          host.select(`run:${from.id}`);
        } else {
          pane = null;
          host.select(from.kind === "actions" ? "actions" : from.kind);
        }
        return true;
      }
      if (choice) {
        const from = choice.from;
        choice = null;
        host.select(from);
        return true;
      }
      if (editing) {
        editing = false;
        host.select("edit");
        return true;
      }
      if (task) {
        const status = itemOf(task.id)?.status;
        const row =
          working?.groupBy === "status" && status ? `task:${status}:${task.id}` : task.row;
        task = null;
        host.select(row);
        return true;
      }
      return false;
    },
    // ←/→ slide the open chart's window; elsewhere the host slides the page as before.
    dispatch: (action) => {
      if (action !== "section.scrollLeft" && action !== "section.scrollRight") return false;
      const view = working;
      if (!plan || !view || view.layout !== "gantt" || choice || pane || task || editing)
        return false;
      const { chart, left } = windowOf(plan, view, pinnedKey);
      pin(chart, clampLeft(chart, left + (action === "section.scrollLeft" ? -SLIDE : SLIDE)));
      return true;
    },
    page: () => {
      if (choice) {
        const open = choice;
        return {
          title: open.title,
          items: open.options.map((option) => ({
            kind: "row",
            id: `choice:${option.value}`,
            label: option.label,
            value: open.chosen(option.value) ? (open.several ? "shown" : "chosen") : "",
            tone: "accent",
            run: () => {
              open.pick(option.value);
              if (open.several) host.refresh();
              else {
                choice = null;
                host.select(open.from);
              }
            },
          })),
        };
      }
      if (pane?.kind === "settings") return settingsPage();
      if (pane?.kind === "setting") return settingPage(pane.id);
      if (pane?.kind === "actions") return actionsPage(pane.itemId);
      if (pane?.kind === "runs") return runsPage();
      if (pane?.kind === "run") {
        const run = runOf(pane.id);
        if (run) return runPage(run);
        if (pane.id === starting)
          return {
            title: "Run",
            items: [{ kind: "note", text: "Waiting for the run…" }],
          };
        pane = null;
      }
      const item = task ? itemOf(task.id) : null;
      if (task && item && working) return taskPage(item, task.from, working);
      task = null;
      if (editing && working) return editPage(working);
      editing = false;
      return mainPage();
    },
  };
}
