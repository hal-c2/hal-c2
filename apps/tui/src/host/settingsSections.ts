import { TextAttributes, type RGBA } from "@opentui/core";

import type { TuiClient } from "../connection.ts";
import { printable } from "../controlCharacters.ts";
import { clip, clipCells } from "../format.ts";
import type { StatusKind, Store } from "../store.ts";
import { readableColour, THEME } from "../theme.ts";
import type { TuiMode } from "./layoutState.ts";
import type { PaletteCommand } from "./paletteState.ts";
import { isWebLink, type Machine, type MachineList } from "./sections/shared.ts";
import {
  chunk,
  inlineMarkdown,
  plainText,
  styled,
  wrapChunks,
  type StyledText,
} from "./styledText.ts";
import { type KeyNameOf } from "../keymap.ts";

// The settings pages the terminal can change (scheduled tasks, diagnostics,
// storage, …). Each page is a list of rows in the conversation's place: ↑/↓
// move, Enter runs the row (opens it, toggles it, or asks for its value in a
// one-line field), Esc goes back. A page that must ask first (a force kill, a
// removal) shows the question under its rows and takes y / n. The read-only
// overview with the keybinding reference stays `settingsState.ts`.
//
// A section (`sections/*.ts`) says what its page holds (`page()`); this file
// owns the selection, the window of rows that fits, the field, the question
// and what is published under `settingsSection`.

export type SectionTone = "text" | "dim" | "accent" | "error" | "warning" | "success";

/** One line of a page, as a section describes it. */
export type SectionItem =
  | {
      readonly kind: "heading";
      readonly text: string;
      /** Dim for figures that are being read again. */
      readonly tone?: "dim";
      /** A line wider than the pane: shown through the page's sideways window. */
      readonly scroll?: boolean;
    }
  /** Words for the user: wrapped to the pane, never selected. */
  | {
      readonly kind: "note";
      readonly text: string;
      readonly tone?: SectionTone;
      /** A colour of its own (CSS) in place of the tone's, drawn so that it reads. */
      readonly colour?: string | undefined;
      /** Cells to set the note in by (under the row it belongs to). */
      readonly indent?: number;
      /**
       * Words an agent or another person wrote: Markdown links in them are links the terminal
       * opens (OSC 8), web links only; anything else, and all other markup, shows as written.
       */
      readonly webLinks?: boolean;
    }
  | { readonly kind: "blank" }
  | {
      readonly kind: "row";
      /** Stable within the page: the selection follows it when the page is rebuilt. */
      readonly id: string;
      readonly label: string;
      readonly value?: string;
      readonly tone?: SectionTone;
      /** Cut a long value to the row instead of carrying it onto the next lines. */
      readonly clip?: boolean;
      /** What Enter does; a row without it is selectable but inert (a listing). */
      readonly run?: () => void;
      /** The label is a line wider than the pane: shown through the page's sideways window. */
      readonly scroll?: boolean;
      /**
       * A sideways mouse drag starting `column` cells into the label, or null for a press
       * that only runs the row. A press released where it started runs the row too.
       */
      readonly drag?: (column: number) => RowDrag | null;
    };

/** A drag of a row in progress. Escape, or anything else the page is told, cancels it. */
export interface RowDrag {
  /** The pointer is `columns` cells right of where it pressed. */
  readonly to: (columns: number) => void;
  /** Released, after having moved. */
  readonly drop: () => void;
  readonly cancel: () => void;
}

export interface SectionPage {
  readonly title: string;
  readonly items: ReadonlyArray<SectionItem>;
}

/** What a section may ask of the page it is shown in. */
export interface SectionHost {
  readonly client: TuiClient;
  /**
   * The machines a page can reach: this one first, then the rest of its cluster. Asks the
   * MC again; an open page whose machines change hears `machinesChanged`.
   */
  readonly machines: () => Promise<Machine[]>;
  /** Rebuild the page from `page()` (after data arrived or the user changed something). */
  readonly refresh: () => void;
  /**
   * Ask for one line of text; `submit` gets it trimmed unless `trim` is false. A `secret`
   * is drawn as dots while it is typed.
   */
  readonly ask: (
    field: {
      readonly label: string;
      readonly value?: string;
      readonly placeholder?: string;
      readonly trim?: boolean;
      readonly secret?: boolean;
    },
    submit: (text: string) => void,
  ) => void;
  /** Ask a yes / no question before doing something that cannot be undone. */
  readonly confirm: (question: string, yes: () => void, no?: () => void) => void;
  /** Withdraw the open field or question: what it was about is gone. */
  readonly dismiss: () => void;
  /** Keep `settled()` waiting on a call this section started. */
  readonly track: <T>(promise: Promise<T>) => Promise<T>;
  /** The status row's message. */
  readonly status: (text: string, kind?: StatusKind) => void;
  readonly isOpen: () => boolean;
  /** Move the selection to a row (a page that opened on something new). */
  readonly select: (rowId: string) => void;
  readonly copyToClipboard: (text: string) => boolean;
  /**
   * Close settings and open a thread, and its project where the sidebar is filtered to others;
   * one that is not listed has no project here, and is read as it opens.
   */
  readonly openThread: (threadId: string, projectId?: string) => void;
  /** The address this terminal reached its MC at, when known. */
  readonly origin?: string | undefined;
  readonly now: () => number;
  readonly store: Store;
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName: KeyNameOf;
}

export interface SettingsSection {
  readonly id: string;
  /** The palette entries that open this section (none: opened from another page). */
  readonly commands?: () => ReadonlyArray<PaletteCommand>;
  readonly open: (payload: unknown) => void;
  readonly close?: () => void;
  readonly page: () => SectionPage;
  /** Esc: true when the section stepped back within itself (an editor closed). */
  readonly back?: () => boolean;
  /** The section's own actions (`scheduledTasks.save`, …); false when it is not one. */
  readonly dispatch?: (action: string, payload: unknown) => boolean;
  /** While open: a machine came, went or changed (read its machines again). */
  readonly machinesChanged?: () => void;
  /** While open: the cluster was read again, or a machine of it was switched off or on. */
  readonly clusterChanged?: () => void;
  /** While open, before it is drawn afresh: other threads may be named now (`namingChange`). */
  readonly namesChanged?: () => void;
}

/** A painted row of the page in view. */
export interface TuiSectionRow {
  readonly id: string;
  readonly selectable: boolean;
  readonly selected: boolean;
  readonly text: string;
  readonly line: StyledText;
}

/** Published under `settingsSection`. */
export interface TuiSettingsSectionState {
  readonly open: boolean;
  readonly id: string | null;
  readonly title: string;
  readonly hint: string;
  /** The window of rows that fits the pane, around the selection. */
  readonly rows: ReadonlyArray<TuiSectionRow>;
  /** Every line of the page as plain text, in order (plugins and tests read it). */
  readonly lines: ReadonlyArray<string>;
  readonly selectedId: string | null;
  /** Rows can be dragged: the page takes the mouse over them (`section.press` and on). */
  readonly draggable: boolean;
  /** The one-line field (mode "sectionInput"); `seq` changes each time it opens. */
  readonly input: {
    readonly label: string;
    readonly value: string;
    readonly placeholder: string;
    readonly secret: boolean;
    readonly seq: number;
  } | null;
  /** The question (mode "sectionConfirm"), wrapped to the pane. */
  readonly confirm: { readonly lines: ReadonlyArray<string>; readonly hint: string } | null;
}

export const NO_SETTINGS_SECTION: TuiSettingsSectionState = {
  open: false,
  id: null,
  title: "",
  hint: "",
  rows: [],
  lines: [],
  selectedId: null,
  draggable: false,
  input: null,
  confirm: null,
};

const HINT = "↑/↓ move · Enter choose · Esc back";
const HINT_SIDEWAYS = " · ←/→ sideways";
/** Cells one ←/→ press moves a page's wide lines. */
const SIDEWAYS_STEP = 16;

const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/** `text` from display column `from` on, never splitting a character. */
export function dropCells(text: string, from: number): string {
  let used = 0;
  let rest = "";
  for (const { segment } of graphemes.segment(text)) {
    if (used >= from) rest += segment;
    used += Bun.stringWidth(segment);
  }
  return rest;
}
const LABEL_COLUMN = 20;

const toneColor = (tone: SectionTone | undefined) =>
  tone === undefined || tone === "text" ? THEME.text : THEME[tone];

/** A chunk with the link taken off, and the look of a link with it. */
const withoutLink = (part: StyledText["chunks"][number], fg: RGBA) => {
  const { link: _link, attributes, ...rest } = part;
  return {
    ...rest,
    fg,
    ...(attributes ? { attributes: attributes & ~TextAttributes.UNDERLINE } : {}),
  };
};

/** Break `text` into lines of at most `width` cells at spaces (a long word is cut). */
export function wrapWords(text: string, width: number): string[] {
  const size = Math.max(8, width);
  const lines: string[] = [];
  for (const paragraph of printable(text).split("\n")) {
    let line = "";
    for (const word of paragraph.split(/\s+/).filter(Boolean)) {
      let rest = word;
      while (Bun.stringWidth(rest) > size) {
        if (line !== "") lines.push(line);
        line = "";
        // Cut by display columns, not characters: a CJK character takes two.
        const head = clipCells(rest, size);
        lines.push(head);
        rest = rest.slice(head.length);
      }
      if (line === "") line = rest;
      else if (Bun.stringWidth(line) + 1 + Bun.stringWidth(rest) <= size) line += ` ${rest}`;
      else {
        lines.push(line);
        line = rest;
      }
    }
    lines.push(line);
  }
  return lines;
}

interface Painted {
  readonly id: string;
  readonly selectable: boolean;
  readonly text: string;
  readonly paint: (selected: boolean) => StyledText;
  readonly run?: (() => void) | undefined;
  readonly drag?: ((column: number) => RowDrag | null) | undefined;
}

/**
 * The page's lines painted to `width`. Lines marked `scroll` that do not fit are shown
 * `offset` cells in, with ‹ / › at the edges where more lies beyond; `farthest` is how
 * far they can go (0: everything fits).
 */
function paint(
  items: ReadonlyArray<SectionItem>,
  width: number,
  offset = 0,
): { painted: Painted[]; farthest: number; offset: number } {
  const painted: Painted[] = [];
  const wide = items.flatMap((item) =>
    (item.kind === "heading" || item.kind === "row") && item.scroll === true
      ? [Bun.stringWidth(item.kind === "row" ? item.label : item.text)]
      : [],
  );
  // The columns a wide line gets between the two edge markers.
  const window = width - 4;
  const widest = Math.max(0, ...wide);
  const farthest = widest > width - 2 ? widest - window : 0;
  const at = Math.max(0, Math.min(farthest, offset));
  const slide = (text: string) => {
    const shown = clipCells(dropCells(text, at), window);
    return {
      before: at > 0 ? "‹" : " ",
      shown,
      after: at < farthest ? "›" : "",
    };
  };
  // Values line up after the page's longest label (within reason).
  const column = Math.min(
    Math.max(LABEL_COLUMN, Math.floor(width / 2)),
    items.reduce(
      (widest, item) =>
        item.kind === "row" && (item.value ?? "") !== ""
          ? Math.max(widest, Bun.stringWidth(item.label))
          : widest,
      LABEL_COLUMN,
    ),
  );
  items.forEach((item, index) => {
    if (item.kind === "blank") {
      painted.push({ id: `blank-${index}`, selectable: false, text: "", paint: () => styled() });
    } else if (item.kind === "heading" && item.scroll === true && farthest > 0) {
      const { before, shown, after } = slide(item.text);
      const line = styled(chunk(`  ${before}${shown}${after}`, { fg: THEME.accent }));
      painted.push({
        id: `heading-${index}`,
        selectable: false,
        text: `  ${before}${shown}${after}`,
        paint: () => line,
      });
    } else if (item.kind === "heading") {
      const text = item.scroll === true ? `  ${item.text}` : item.text;
      const line = styled(chunk(clip(text, width), { fg: THEME[item.tone ?? "accent"] }));
      painted.push({
        id: `heading-${index}`,
        selectable: false,
        text,
        paint: () => line,
      });
    } else if (item.kind === "note" && item.webLinks === true) {
      const indent = " ".repeat(2 + (item.indent ?? 0));
      const tone = toneColor(item.tone ?? "dim");
      const written = inlineMarkdown(item.text, THEME, { fg: tone }).map((part) =>
        part.link && !isWebLink(part.link.url) ? withoutLink(part, tone) : part,
      );
      wrapChunks(written, width - indent.length).forEach((parts, part) => {
        const line = styled(chunk(indent), ...parts);
        painted.push({
          id: `note-${index}-${part}`,
          selectable: false,
          text: plainText(line),
          paint: () => line,
        });
      });
    } else if (item.kind === "note") {
      const indent = " ".repeat(2 + (item.indent ?? 0));
      const fg = readableColour(item.colour) ?? toneColor(item.tone ?? "dim");
      wrapWords(item.text, width - indent.length).forEach((text, part) => {
        const line = styled(chunk(`${indent}${text}`, { fg }));
        painted.push({
          id: `note-${index}-${part}`,
          selectable: false,
          text: `${indent}${text}`,
          paint: () => line,
        });
      });
    } else if (item.scroll === true && farthest > 0) {
      const { before, shown, after } = slide(item.label);
      painted.push({
        id: item.id,
        selectable: true,
        text: `  ${before}${shown}${after}`,
        run: item.run,
        paint: (selected) =>
          styled(
            chunk(selected ? "▸ " : "  ", { fg: THEME.accent }),
            chunk(`${before}${shown}${after}`, {
              fg: selected ? THEME.accent : toneColor(item.tone),
            }),
          ),
      });
    } else {
      const value = item.value ?? "";
      const label = value === "" ? item.label : item.label.padEnd(column);
      const labelText = clip(label, width - 2);
      const valueWidth = width - 3 - Bun.stringWidth(labelText);
      // A value too long for its column goes on under itself; a clipped one is cut.
      const values =
        value === "" || valueWidth < 8
          ? []
          : item.clip === true
            ? [clip(value, valueWidth)]
            : wrapWords(value, valueWidth);
      const first = values[0] ?? "";
      painted.push({
        id: item.id,
        selectable: true,
        text: `  ${labelText}${first === "" ? "" : ` ${first}`}`,
        run: item.run,
        drag: item.drag,
        paint: (selected) =>
          styled(
            chunk(selected ? "▸ " : "  ", { fg: THEME.accent }),
            chunk(labelText, { fg: selected ? THEME.accent : THEME.text }),
            first === "" ? null : chunk(` ${first}`, { fg: toneColor(item.tone ?? "dim") }),
          ),
      });
      const indent = " ".repeat(3 + Bun.stringWidth(labelText));
      values.slice(1).forEach((text, part) => {
        const line = styled(chunk(`${indent}${text}`, { fg: toneColor(item.tone ?? "dim") }));
        painted.push({
          id: `${item.id}~${part}`,
          selectable: false,
          text: `${indent}${text}`,
          paint: () => line,
        });
      });
    }
  });
  return { painted, farthest, offset: at };
}

export function createSettingsSections(ctx: {
  readonly client: TuiClient;
  readonly machines: MachineList;
  readonly store: Store;
  readonly mode: () => TuiMode;
  readonly setMode: (mode: TuiMode) => void;
  readonly restingMode: () => TuiMode;
  /** The conversation pane's size: the page fills it. */
  readonly pane: () => { readonly width: number; readonly rows: number };
  readonly copyToClipboard: ((text: string) => boolean) | undefined;
  readonly openThread: (threadId: string, projectId?: string) => void;
  readonly origin?: string | undefined;
  readonly now: () => number;
  readonly keyName: KeyNameOf;
  readonly publish: (state: TuiSettingsSectionState) => void;
  /** A page opened or closed: the layout hides the detail panel under it. */
  readonly openChanged: () => void;
}) {
  const sections = new Map<string, SettingsSection>();
  const pending = new Set<Promise<unknown>>();
  let current: SettingsSection | null = null;
  let selectedId: string | null = null;
  let field: {
    label: string;
    value: string;
    placeholder: string;
    secret: boolean;
    seq: number;
    trim: boolean;
    submit: (text: string) => void;
  } | null = null;
  let question: { text: string; yes: () => void; no: (() => void) | undefined } | null = null;
  let inputSeq = 0;
  /** The page Escape goes back to from this one, for one opened from another. */
  let returnTo: string | null = null;
  let painted: Painted[] = [];
  /** The rows on screen, top to bottom. */
  let shown: Painted[] = [];
  /** A press on a draggable row, the screen column it was made at and where it is now. */
  let dragging: {
    readonly id: string;
    readonly from: number;
    readonly drag: RowDrag;
    at: number;
    moved: boolean;
  } | null = null;
  /** How far the page's wide lines are slid left (the planner's list). */
  let sideways = 0;
  let farthest = 0;

  const track = <T>(promise: Promise<T>): Promise<T> => {
    pending.add(promise);
    const done = () => pending.delete(promise);
    promise.then(done, done);
    return promise;
  };

  const syncMode = () => {
    if (!current) return;
    ctx.setMode(question ? "sectionConfirm" : field ? "sectionInput" : "section");
  };

  const publish = () => {
    if (!current) {
      ctx.publish(NO_SETTINGS_SECTION);
      return;
    }
    const pane = ctx.pane();
    // Inside the border and its padding.
    const width = Math.max(12, pane.width - 4);
    const page = current.page();
    const laid = paint(page.items, width, sideways);
    painted = laid.painted;
    sideways = laid.offset;
    farthest = laid.farthest;
    const selectable = painted.filter((row) => row.selectable);
    if (!selectable.some((row) => row.id === selectedId)) {
      selectedId = selectable[0]?.id ?? null;
    }
    const confirmLines = question ? wrapWords(question.text, width) : [];
    const chrome = 3 + (field ? 2 : 0) + (question ? confirmLines.length + 1 : 0);
    const capacity = Math.max(1, pane.rows - chrome);
    const at = Math.max(
      0,
      painted.findIndex((row) => row.id === selectedId),
    );
    // Keep the selection in view, with the lines above it (its heading) when they fit.
    const start = Math.max(0, Math.min(at - Math.floor(capacity / 2), painted.length - capacity));
    shown = painted.slice(start, start + capacity);
    ctx.publish({
      open: true,
      id: current.id,
      title: page.title,
      hint: farthest > 0 ? `${HINT}${HINT_SIDEWAYS}` : HINT,
      rows: shown.map((row) => ({
        id: row.id,
        selectable: row.selectable,
        selected: row.id === selectedId,
        text: row.text,
        line: row.paint(row.id === selectedId),
      })),
      lines: painted.map((row) => row.text),
      selectedId,
      draggable: dragging !== null || shown.some((row) => row.drag !== undefined),
      input: field
        ? {
            label: field.label,
            value: field.value,
            placeholder: field.placeholder,
            secret: field.secret,
            seq: field.seq,
          }
        : null,
      confirm: question ? { lines: confirmLines, hint: "y yes · n / Esc no" } : null,
    });
  };

  const hostFor = (id: string): SectionHost => ({
    client: ctx.client,
    machines: ctx.machines.read,
    store: ctx.store,
    refresh: () => {
      if (current?.id === id) publish();
    },
    ask: (input, submit) => {
      if (current?.id !== id) return;
      field = {
        label: input.label,
        value: input.value ?? "",
        placeholder: input.placeholder ?? "",
        secret: input.secret === true,
        seq: ++inputSeq,
        trim: input.trim !== false,
        submit,
      };
      syncMode();
      publish();
    },
    confirm: (text, yes, no) => {
      if (current?.id !== id) return;
      question = { text, yes, no };
      syncMode();
      publish();
    },
    dismiss: () => {
      if (current?.id !== id || (!field && !question)) return;
      field = null;
      question = null;
      syncMode();
      publish();
    },
    track,
    status: (text, kind) => ctx.store.setStatus(text, kind),
    isOpen: () => current?.id === id,
    select: (rowId) => {
      selectedId = rowId;
      if (current?.id === id) publish();
    },
    copyToClipboard: (text) => ctx.copyToClipboard?.(text) === true,
    openThread: ctx.openThread,
    get origin() {
      return ctx.origin;
    },
    now: ctx.now,
    keyName: ctx.keyName,
  });

  const cancelDrag = () => {
    const open = dragging;
    dragging = null;
    open?.drag.cancel();
  };

  /** Run a row, as Enter or a click does. */
  const activate = (id: string | null) => {
    if (id !== null) selectedId = id;
    const row = painted.find((candidate) => candidate.id === selectedId);
    if (id !== null) publish();
    row?.run?.();
  };

  /**
   * A press `column` cells into the line `line` of the rows, at screen column `x`. Only the
   * left button drags.
   */
  const press = (line: number, column: number, x: number, button: number) => {
    cancelDrag();
    const row = shown[line];
    if (!row?.selectable) return;
    // The label starts after the selection marker.
    const drag = button === 0 ? (row.drag?.(column - 2) ?? null) : null;
    if (drag) dragging = { id: row.id, from: x, drag, at: x, moved: false };
    else activate(row.id);
  };

  /** The pointer is at screen column `x`: true when that changed the drag. */
  const dragTo = (x: number) => {
    if (!dragging || x === dragging.at) return false;
    dragging.at = x;
    dragging.moved = true;
    dragging.drag.to(x - dragging.from);
    return true;
  };

  const release = (x: number) => {
    dragTo(x);
    const done = dragging;
    dragging = null;
    if (!done) return;
    if (done.moved) done.drag.drop();
    else {
      done.drag.cancel();
      activate(done.id);
    }
  };

  const close = () => {
    cancelDrag();
    if (!current) return;
    const closing = current;
    current = null;
    returnTo = null;
    field = null;
    question = null;
    selectedId = null;
    closing.close?.();
    publish();
    ctx.openChanged();
    const mode = ctx.mode();
    if (mode === "section" || mode === "sectionInput" || mode === "sectionConfirm") {
      ctx.setMode(ctx.restingMode());
    }
  };

  const field$ = (payload: unknown, name: string): unknown =>
    typeof payload === "object" && payload !== null
      ? (payload as Record<string, unknown>)[name]
      : undefined;

  const open = (id: string, payload: unknown) => {
    const section = sections.get(id);
    if (!section) return false;
    cancelDrag();
    if (current && current !== section) close();
    const opening = current !== section;
    current = section;
    const from = field$(payload, "returnTo");
    returnTo = typeof from === "string" && from !== id && sections.has(from) ? from : null;
    field = null;
    question = null;
    if (opening) {
      selectedId = null;
      sideways = 0;
    }
    section.open(payload);
    publish();
    if (opening) ctx.openChanged();
    syncMode();
    return true;
  };

  const move = (delta: number) => {
    const selectable = painted.filter((row) => row.selectable);
    if (selectable.length === 0) return;
    const at = selectable.findIndex((row) => row.id === selectedId);
    const next = Math.max(0, Math.min(selectable.length - 1, at + delta));
    selectedId = selectable[next]!.id;
    publish();
  };

  // The page that is open follows the machines; the others read them when they open.
  ctx.machines.follow(() => current?.machinesChanged?.());

  return {
    /** Add a section; `build` gets what it may ask of its page. */
    register: (id: string, build: (host: SectionHost) => SettingsSection) => {
      sections.set(id, build(hostFor(id)));
    },
    isOpen: () => current !== null,
    /** The mode an open page has the keys in; null when none is open. */
    mode: (): TuiMode | null =>
      current === null ? null : question ? "sectionConfirm" : field ? "sectionInput" : "section",
    close,
    /** The pane was resized, or what the open page reads changed: its rows are painted again. */
    relayout: () => {
      if (current) publish();
    },
    clusterChanged: () => current?.clusterChanged?.(),
    /** Other threads may be named now than when the open page was drawn. */
    namesChanged: () => {
      current?.namesChanged?.();
      if (current) publish();
    },
    commands: (): PaletteCommand[] =>
      [...sections.values()].flatMap((section) => [...(section.commands?.() ?? [])]),
    /** Resolves once every call a section started has landed (tests wait on it). */
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
    },
    dispatch: (action: string, payload: unknown): boolean => {
      const number = (name: string) => Number(field$(payload, name));
      // Escape drops a drag and nothing else; any other word to the page drops it first.
      const dragAction = action === "section.drag" || action === "section.release";
      if (dragging && !dragAction && action.startsWith("section.")) {
        cancelDrag();
        if (action === "section.back") {
          publish();
          return true;
        }
      }
      switch (action) {
        case "section.press":
          press(number("line"), number("column"), number("x"), number("button"));
          publish();
          return true;
        case "section.drag":
          if (dragTo(number("x"))) publish();
          return true;
        case "section.release":
          if (!dragging) return true;
          release(number("x"));
          publish();
          return true;
        case "section.open": {
          const id = field$(payload, "id");
          return typeof id === "string" ? open(id, payload) : true;
        }
        case "section.close":
          close();
          return true;
        case "section.back":
          if (!current) return true;
          if (current.back?.() === true) publish();
          else if (returnTo !== null) open(returnTo, { returned: true });
          else close();
          return true;
        case "section.scrollLeft":
        case "section.scrollRight":
          if (current?.dispatch?.(action, payload) === true) {
            publish();
            return true;
          }
          sideways += action === "section.scrollLeft" ? -SIDEWAYS_STEP : SIDEWAYS_STEP;
          publish();
          return true;
        case "section.previous":
          move(-1);
          return true;
        case "section.next":
          move(1);
          return true;
        case "section.activate": {
          const id = field$(payload, "id");
          activate(typeof id === "string" ? id : null);
          return true;
        }
        case "section.input.submit": {
          const asked = field;
          if (!asked) return true;
          field = null;
          syncMode();
          const text = field$(payload, "text");
          const typed = typeof text === "string" ? text : "";
          asked.submit(asked.trim ? typed.trim() : typed);
          publish();
          return true;
        }
        case "section.input.cancel":
          field = null;
          syncMode();
          publish();
          return true;
        case "section.confirm.yes":
        case "section.confirm.no": {
          const asked = question;
          if (!asked) return true;
          question = null;
          syncMode();
          if (action === "section.confirm.yes") asked.yes();
          else asked.no?.();
          publish();
          return true;
        }
        default:
          for (const section of sections.values()) {
            if (section.dispatch?.(action, payload) === true) return true;
          }
          return false;
      }
    },
  };
}

export type SettingsSections = ReturnType<typeof createSettingsSections>;
