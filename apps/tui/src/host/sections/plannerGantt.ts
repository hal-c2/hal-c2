// The planner's Gantt view drawn in cells: a row per task, a bar of █ (done) and ▒ (to do)
// across a date axis, ◆ for a dated milestone, ▼ and │ for today, and an arrow from a task
// to each task that waits for it. Mirrors the gantt of `plugins/planner/ui/PlannerPage.qml`
// (same range, one row per task) with the terminal's cells for its pixels.
// Pure, and only the window of cells in view is built (←/→ slide it): a redraw costs
// rows × WINDOW, never rows × the days of the plan.
import { padClip } from "../../format.ts";
import type { Plan, PlanItem } from "./plannerView.ts";

const DAY = 86_400_000;

/** Days since 1970-01-01 of a `YYYY-MM-DD` date, or null for anything else. */
export function dayOf(date: string | null | undefined): number | null {
  if (typeof date !== "string" || !/^\d{4}-\d\d-\d\d/.test(date)) return null;
  const ms = Date.parse(`${date.slice(0, 10)}T00:00:00Z`);
  return Number.isNaN(ms) ? null : Math.floor(ms / DAY);
}

export const isoOf = (day: number) => new Date(day * DAY).toISOString().slice(0, 10);

/** `date` moved by `days`, or null when it is no date. */
export function shiftDate(date: string, days: number): string | null {
  const day = dayOf(date);
  return day === null ? null : isoOf(day + days);
}

/** Days one cell spans, by the view's zoom. */
const CELL_DAYS: Record<string, number> = { day: 1, week: 2, month: 7, quarter: 14 };
/** Cells between two date labels on the axis. */
const LABEL_EVERY = 6;
const TITLE_WIDTH = 24;
/** Cells of the chart in view: with the title they fit an 80-column pane. */
export const WINDOW = 44;
/** Cells one ←/→ slides the window. */
export const SLIDE = 7;

export interface Chart {
  /** The first and last day drawn. */
  readonly first: number;
  readonly last: number;
  /** Days in a cell, and the cells from `first` to `last`. */
  readonly cell: number;
  readonly cells: number;
  readonly today: number;
}

/**
 * The days the chart covers: from a Monday two weeks before the earliest date of any task
 * (its baseline's too, however long ago) or today, to six weeks past the latest. `extra`
 * are dates the chart must reach besides, such as a proposal's. `grid` is the first day of a
 * chart drawn before: the cells stay where they were on it, however the dates moved.
 */
export function chartOf(
  plan: Plan,
  zoom: string,
  extra: ReadonlyArray<string | null | undefined> = [],
  grid?: number,
): Chart {
  const today = dayOf(plan.today) ?? Math.floor(Date.now() / DAY);
  let low = today;
  let high = today;
  const dates = (plan.items ?? [])
    .flatMap((item) => [item.start, item.due, item.baseline?.start, item.baseline?.due])
    .concat(extra);
  for (const date of dates) {
    const day = dayOf(date);
    if (day === null) continue;
    low = Math.min(low, day);
    high = Math.max(high, day);
  }
  const early = low - 14;
  // 1970-01-01 was a Thursday.
  const monday = early - ((((early + 3) % 7) + 7) % 7);
  const last = high + 42;
  const cell = CELL_DAYS[zoom] ?? CELL_DAYS.week!;
  const first =
    grid === undefined ? monday : grid - Math.max(0, Math.ceil((grid - monday) / cell)) * cell;
  return { first, last, cell, cells: Math.ceil((last - first + 1) / cell), today };
}

/** The cell of a day, counted from the chart's first day (it may lie outside the window). */
export const cellOf = (chart: Chart, day: number) => Math.floor((day - chart.first) / chart.cell);

/** The first cell of a window that stays inside the chart. */
export const clampLeft = (chart: Chart, left: number) =>
  Math.max(0, Math.min(Math.max(0, chart.cells - WINDOW), left));

/** The cells a task covers: a milestone sits on its due date, a task spans its dates. */
function span(chart: Chart, item: PlanItem): { from: number; to: number } | null {
  if (item.kind === "milestone") {
    const due = dayOf(item.due);
    return due === null ? null : { from: cellOf(chart, due), to: cellOf(chart, due) };
  }
  const start = dayOf(item.start ?? item.due);
  const end = dayOf(item.due ?? item.start);
  if (start === null || end === null) return null;
  return { from: cellOf(chart, Math.min(start, end)), to: cellOf(chart, Math.max(start, end)) };
}

export type DragKind = "move" | "end";

/**
 * What a press on the chart's cell `cell` drags: the end of a task with both dates from its
 * last cell, else the whole bar, and nothing off the bar. A one-cell bar is moved: nothing
 * else could move it, while its end can also be set as a date in the task's panel.
 */
export function dragKind(chart: Chart, item: PlanItem, cell: number): DragKind | null {
  const at = span(chart, item);
  if (at === null || cell < at.from || cell > at.to) return null;
  const ends = item.kind !== "milestone" && dayOf(item.start) !== null && dayOf(item.due) !== null;
  return ends && at.from < at.to && cell === at.to ? "end" : "move";
}

/**
 * The dates a drag of `days` gives the task, or null when it changes none: a move shifts
 * the dates the task has (a milestone has its due date), an end drag only the due date,
 * never to before the start. The rules of `PlannerPage.qml`'s `reschedule`.
 */
export function dragDates(
  item: PlanItem,
  kind: DragKind,
  days: number,
): { start?: string; due?: string } | null {
  const start = item.kind === "milestone" ? null : dayOf(item.start);
  const due = dayOf(item.due);
  if (days === 0) return null;
  if (kind === "end") {
    if (start === null || due === null) return null;
    const next = Math.max(start, due + days);
    return next === due ? null : { due: isoOf(next) };
  }
  if (start === null && due === null) return null;
  return {
    ...(start === null ? {} : { start: isoOf(start + days) }),
    ...(due === null ? {} : { due: isoOf(due + days) }),
  };
}

/** The cell the window opens on: a week before today, or before the first task when later. */
export function startCell(plan: Plan, chart: Chart): number {
  let first = chart.today;
  for (const item of plan.items ?? []) {
    const day = dayOf(item.start ?? item.due);
    if (day !== null) first = Math.min(first, day);
  }
  return clampLeft(chart, cellOf(chart, Math.max(first, chart.today - 28) - 7));
}

/** The window's cells: a dot each, a │ where today is. */
function blank(chart: Chart, left: number): string[] {
  const cells = Array.from({ length: WINDOW }, () => "·");
  const today = cellOf(chart, chart.today) - left;
  if (today >= 0 && today < WINDOW) cells[today] = "│";
  return cells;
}

/** One task drawn into the window's `cells`; `ghost` is the bar a proposal would give it (░). */
function draw(chart: Chart, left: number, item: PlanItem, cells: string[], ghost = false) {
  const at = span(chart, item);
  if (at === null) return;
  if (item.kind === "milestone") {
    if (at.from >= left && at.from < left + WINDOW) cells[at.from - left] = "◆";
    return;
  }
  const length = at.to - at.from + 1;
  const done = Math.round((length * (item.derivedProgress ?? item.progress ?? 0)) / 100);
  // Only the cells in view are visited, however long the task is.
  for (let cell = Math.max(at.from, left); cell <= Math.min(at.to, left + WINDOW - 1); cell += 1)
    cells[cell - left] = ghost ? "░" : cell - at.from < done ? "█" : "▒";
}

const prefix = (title: string) => `${padClip(title, TITLE_WIDTH)}  `;
/** The column of a task's line its first cell is in. */
export const BAR_COLUMN = TITLE_WIDTH + 2;

/** A task's line: its title, then its bar over the window. */
export function barLine(
  chart: Chart,
  left: number,
  item: PlanItem,
  title = item.title,
  ghost = false,
): string {
  const cells = blank(chart, left);
  draw(chart, left, item, cells, ghost);
  return prefix(title) + cells.join("");
}

/** The axis: a date every few cells, and a ruler with ▼ under today's. */
function axis(chart: Chart, left: number): [string, string] {
  const labels = Array.from({ length: WINDOW }, () => " ");
  const ruler = Array.from({ length: WINDOW }, () => "─");
  for (let at = 0; at < WINDOW; at += LABEL_EVERY) {
    ruler[at] = "┬";
    [...isoOf(chart.first + (left + at) * chart.cell).slice(5)].forEach((letter, offset) => {
      if (at + offset < WINDOW) labels[at + offset] = letter;
    });
  }
  const today = cellOf(chart, chart.today) - left;
  if (today >= 0 && today < WINDOW) ruler[today] = "▼";
  return [prefix("Task") + labels.join(""), prefix("") + ruler.join("")];
}

/** The days in view, the days the chart covers, and its marks. */
export const rangeText = (chart: Chart, left: number) =>
  `Showing ${isoOf(chart.first + left * chart.cell)} to ${isoOf(
    chart.first + (left + WINDOW) * chart.cell - 1,
  )} of ${isoOf(chart.first)} to ${isoOf(chart.last)} · 1 cell = ${
    chart.cell === 1 ? "1 day" : `${chart.cell} days`
  } · █ done ▒ to do ░ proposed ◆ milestone ▼ today ┐┊└─► waits for · ←/→ slide`;

export interface Gantt {
  readonly chart: Chart;
  readonly left: number;
  readonly axis: [string, string];
  readonly lines: ReadonlyArray<{ readonly item: PlanItem; readonly text: string }>;
}

/**
 * `rows` drawn on one chart from cell `left`. A task another waits for gets an arrow: ┐
 * after the end of it, ┊ down the rows between, └─► into the start of the one that waits
 * (drawn only where the cells are free).
 */
export function gantt(
  plan: Plan,
  rows: ReadonlyArray<PlanItem>,
  options: {
    readonly zoom: string;
    readonly dependencies: boolean;
    readonly left: number;
    readonly grid?: number;
  },
): Gantt {
  const chart = chartOf(plan, options.zoom, [], options.grid);
  const left = clampLeft(chart, options.left);
  const grid = rows.map(() => blank(chart, left));
  rows.forEach((item, row) => draw(chart, left, item, grid[row]!));
  if (options.dependencies) {
    const where = new Map(rows.map((item, row) => [item.id, row]));
    const put = (row: number, cell: number, mark: string) => {
      const at = cell - left;
      const found = grid[row]![at];
      if (at >= 0 && at < WINDOW && (found === "·" || found === "│")) grid[row]![at] = mark;
    };
    rows.forEach((item, to) => {
      for (const id of item.after ?? []) {
        const from = where.get(id);
        const before = from === undefined ? null : span(chart, rows[from]!);
        const after = span(chart, item);
        if (from === undefined || from === to || before === null || after === null) continue;
        const column = Math.min(before.to + 1, after.from - 1);
        const down = from < to;
        put(from, column, down ? "┐" : "┘");
        for (let row = Math.min(from, to) + 1; row < Math.max(from, to); row += 1)
          put(row, column, "┊");
        if (after.from - 1 > column) {
          put(to, column, down ? "└" : "┌");
          for (let cell = Math.max(column + 1, left); cell < after.from - 1; cell += 1)
            put(to, cell, "─");
        }
        put(to, after.from - 1, "►");
      }
    });
  }
  return {
    chart,
    left,
    axis: axis(chart, left),
    lines: rows.map((item, row) => ({ item, text: prefix(item.title) + grid[row]!.join("") })),
  };
}
