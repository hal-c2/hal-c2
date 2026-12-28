import { type SpaceBlock, WS_METHODS } from "@hal-c2/contracts";

import { oneLine } from "../format.ts";
import type { AskSpec } from "./askState.ts";
import type { PickRequest } from "./composerState.ts";
import type { SpaceBlockChange } from "./spaceEdits.ts";
import { findCell, findColumn, findRow, type Grid } from "./spaceTable.ts";

/** An alert's name and colour, as GitHub gives them. A callout without one is a plain quote. */
export const ALERTS = {
  note: { label: "Note", colour: "accent" },
  tip: { label: "Tip", colour: "success" },
  important: { label: "Important", colour: "accent" },
  warning: { label: "Warning", colour: "warning" },
  caution: { label: "Caution", colour: "error" },
} as const;

/** One thing a block's menu offers. */
export interface SpaceBlockVerb {
  readonly label: string;
  readonly description?: string;
  readonly run: () => void;
}

export interface SpaceBlockMenuOptions {
  readonly menu: (spec: PickRequest) => void;
  /** Asks for a line of text whose refused save is kept: `make` says what it changes. */
  readonly ask: (
    block: SpaceBlock,
    spec: Pick<AskSpec, "label" | "placeholder">,
    value: string,
    make: (text: string) => (now: SpaceBlock) => SpaceBlockChange,
  ) => void;
  readonly change: (block: SpaceBlock, make: (now: SpaceBlock) => SpaceBlockChange) => void;
}

const MOVED = "The table changed meanwhile: pick the place again.";

const update = (input: object): SpaceBlockChange => ({
  method: WS_METHODS.spaceBlockUpdate,
  input,
});

/** What a heading, an alert, code or a table can be made into from its menu. */
export function blockVerbs(
  block: SpaceBlock,
  options: SpaceBlockMenuOptions,
): ReadonlyArray<SpaceBlockVerb> {
  const now = (is: boolean) => (is ? { description: "now" } : {});
  switch (block.kind) {
    case "heading":
      return [1, 2, 3, 4, 5, 6].map((level) => ({
        label: `Level ${level} heading`,
        ...now(level === (block.level ?? 2)),
        run: () => options.change(block, () => update({ level })),
      }));
    case "callout":
      return [
        ...Object.entries(ALERTS).map(([alert, { label }]) => ({
          label,
          ...now(block.alert === alert),
          run: () => options.change(block, () => update({ alert })),
        })),
        {
          label: "Plain quote",
          ...now(!block.alert),
          run: () => options.change(block, () => update({ alert: null })),
        },
      ];
    case "code":
      return [
        {
          label: "Change the language…",
          description: block.language ?? "none",
          run: () =>
            options.ask(
              block,
              { label: "language", placeholder: "empty for none" },
              block.language ?? "",
              (text) => () => update({ language: text === "" ? null : text }),
            ),
        },
      ];
    case "table":
      return block.table ? tableVerbs(block, block.table.rows, options) : [];
    default:
      return [];
  }
}

function tableVerbs(
  block: SpaceBlock,
  shown: Grid,
  options: SpaceBlockMenuOptions,
): ReadonlyArray<SpaceBlockVerb> {
  const pick = (title: string, labels: ReadonlyArray<string>, chosen: (index: number) => void) =>
    options.menu({
      title,
      options: labels.map((label, index) => ({ label, value: String(index) })),
      onChoose: (value) => chosen(Number(value)),
    });
  const rowNames = shown.map(
    (row, index) => oneLine(row.filter(Boolean).join(" | ")) || `Row ${index}, empty`,
  );
  const columnNames = shown[0]!.map((cell, index) => oneLine(cell) || `Column ${index + 1}`);
  const edit = (now: SpaceBlock, make: (rows: Grid) => object | null): SpaceBlockChange => {
    const made = make(now.table?.rows ?? []);
    return made ? { method: WS_METHODS.spaceBlockEditTable, input: { edit: made } } : MOVED;
  };
  const at = (type: string, find: typeof findRow, line: number, by: number) =>
    options.change(block, (now) =>
      edit(now, (rows) => {
        const found = find(shown, rows, line);
        return found === null ? null : { type, at: found + by };
      }),
    );
  return [
    {
      label: "Change a cell…",
      run: () =>
        pick("Change a cell of which row?", rowNames, (row) =>
          pick("Which cell?", columnNames, (column) =>
            options.ask(
              block,
              { label: "cell" },
              shown[row]![column] ?? "",
              (text) => (now) =>
                edit(now, (rows) => {
                  const found = findCell(shown, rows, row, column);
                  return found && { type: "setCell", ...found, text };
                }),
            ),
          ),
        ),
    },
    {
      label: "Add a row…",
      run: () =>
        pick("Add a row after which?", rowNames, (row) => at("insertRow", findRow, row, 1)),
    },
    {
      label: "Add a column…",
      run: () =>
        pick("Add a column after which?", columnNames, (column) =>
          at("insertColumn", findColumn, column, 1),
        ),
    },
    ...(shown.length > 1
      ? [
          {
            label: "Remove a row…",
            run: () =>
              pick("Remove which row?", rowNames.slice(1), (index) =>
                options.change(block, (now) =>
                  edit(now, (rows) => {
                    const row = findRow(shown, rows, index + 1);
                    return row === null ? null : { type: "deleteRow", row };
                  }),
                ),
              ),
          },
        ]
      : []),
    ...(shown[0]!.length > 1
      ? [
          {
            label: "Remove a column…",
            run: () =>
              pick("Remove which column?", columnNames, (index) =>
                options.change(block, (now) =>
                  edit(now, (rows) => {
                    const column = findColumn(shown, rows, index);
                    return column === null ? null : { type: "deleteColumn", column };
                  }),
                ),
              ),
          },
        ]
      : []),
  ];
}
