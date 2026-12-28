// The rules of HalC2.Space.Blocks.edit/4, HalC2.Space.Table and HalC2.Space.Merge that the
// fake MC (fakeSpaceMc.ts) keeps: which fields a block takes, what an edit made from an
// older revision becomes, and what a table is after one edit.
import type { SpaceAuthor } from "@hal-c2/contracts";

// oxlint-disable-next-line typescript/no-explicit-any -- The wire's shapes, as the fake MC holds them.
type Entity = Record<string, any>;
type Refuse = (reason: string, message: string) => never;

const LISTS = ["bullet", "numbered", "checklist"];
const ALERTS = ["note", "tip", "important", "warning", "caution"];

/** `text` made from `base`, put on `current`: null when both changed the same words. */
function merged(base: string, current: string, text: string): string | null {
  if (current === base || current === text) return text;
  if (text === base) return current;
  const [old, theirs, ours] = [base, current, text].map((words) => words.split(" ")) as [
    string[],
    string[],
    string[],
  ];
  if (old.length !== theirs.length || old.length !== ours.length) return null;
  const out: string[] = [];
  for (const [index, word] of old.entries()) {
    const [mine, other] = [ours[index]!, theirs[index]!];
    if (mine !== word && other !== word && mine !== other) return null;
    out.push(mine === word ? other : mine);
  }
  return out.join(" ");
}

/**
 * The fields `input` writes on `block`, or the conflict it leaves there: `refusal` is then
 * what its writer is told once those are written.
 */
export function editedBlock(
  block: Entity,
  input: Entity,
  by: SpaceAuthor,
  at: string,
  refuse: Refuse,
): { readonly fields: Entity; readonly refusal?: string } {
  const fields: Entity = {};
  const revision = block.revision ?? 0;
  if (input.text !== undefined) {
    if (typeof input.text !== "string") refuse("invalid", "A block's text is a string.");
    if (["divider", "details_end"].includes(block.kind) && input.text !== "") {
      refuse("invalid", "This block has no text.");
    }
    const { baseRevision, baseText } = input;
    const same = baseRevision === revision && (baseText ?? block.text) === block.text;
    const text =
      baseRevision === undefined || input.text === block.text || same
        ? input.text
        : typeof baseText === "string" && baseRevision <= revision
          ? merged(baseText, block.text, input.text)
          : null;
    if (text === null) {
      const refusal = "Your words touch the same words, so they were not written.";
      if (block.conflict) return { fields: {}, refusal };
      const conflict = {
        text: input.text,
        baseText: baseText ?? null,
        currentText: block.text,
        baseRevision,
        currentRevision: revision,
        by,
        summary: input.summary ?? null,
        origin: by.type,
        at,
      };
      return { fields: { conflict }, refusal };
    }
    fields.text = text;
    if (block.kind === "table") {
      fields.table = readTable(text) ?? refuse("invalid", "A table's text is a table.");
    }
    fields.editSummary = input.summary;
    fields.editOrigin = by.type;
    if (by.type === "user") fields.conflict = undefined;
  }
  if (input.checked !== undefined) {
    if (typeof input.checked !== "boolean") refuse("invalid", "checked is true or false.");
    if (block.kind !== "checklist") refuse("invalid", "Only a checklist item can be ticked.");
    fields.checked = input.checked;
  }
  if (input.level !== undefined) {
    if (block.kind !== "heading") refuse("invalid", "Only a heading has a level.");
    if (!(Number.isInteger(input.level) && input.level >= 1 && input.level <= 6)) {
      refuse("invalid", "A heading's level is 1 to 6.");
    }
    fields.level = input.level;
  }
  if (input.language !== undefined) {
    if (block.kind !== "code") refuse("invalid", "Only a code block has a language.");
    if (input.language !== null && !/^[^\s`]+$/.test(input.language)) {
      refuse("invalid", "A code block's language is one word, or null for none.");
    }
    fields.language = input.language ?? undefined;
    if (input.language === null) fields.info = undefined;
  }
  if (input.depth !== undefined) {
    if (!LISTS.includes(block.kind)) refuse("invalid", "Only a list item has a depth.");
    if (!(Number.isInteger(input.depth) && input.depth >= 0)) {
      refuse("invalid", "A list item's depth is 0 or more.");
    }
    fields.depth = input.depth || undefined;
    fields.indent = undefined;
  }
  if (input.alert !== undefined) {
    if (block.kind !== "callout") refuse("invalid", "Only a callout has an alert.");
    if (input.alert !== null && !ALERTS.includes(input.alert)) {
      refuse("invalid", `An alert is one of ${ALERTS.join(", ")}.`);
    }
    fields.alert = input.alert ?? undefined;
  }
  return { fields: { ...fields, ...stamp(block, by, at) } };
}

/** Who last wrote a block, and the revision that made. */
export const stamp = (block: Entity, by: SpaceAuthor, at: string): Entity => ({
  updatedBy: by,
  updatedAt: at,
  revision: (block.revision ?? 0) + 1,
});

const cellsOf = (line: string) =>
  line
    .trim()
    .replace(/^\||(?<!\\)\|$/g, "")
    .split(/(?<!\\)\|/)
    .map((cell) => cell.trim().replaceAll("\\|", "|"));

/** The table those Markdown lines are, or null when they are none. */
export function readTable(text: string): Entity | null {
  const [head = "", rule = "", ...body] = text.trimEnd().split("\n");
  const marks = cellsOf(rule);
  if (!head.includes("|") || !marks.every((mark) => /^:?-+:?$/.test(mark))) return null;
  const rows = [head, ...body].map(cellsOf);
  if (rows.some((row) => row.length !== marks.length)) return null;
  const align = marks.map((mark) => {
    if (mark.startsWith(":")) return mark.endsWith(":") ? "center" : "left";
    return mark.endsWith(":") ? "right" : null;
  });
  return { align, rows, widths: marks.map((mark) => mark.length) };
}

function tableMarkdown({ align, rows, widths }: Entity): string {
  const line = (cells: string[]) => `| ${cells.join(" | ")} |`;
  const written = rows.map((row: string[]) =>
    line(row.map((cell, at) => cell.replaceAll("|", "\\|").padEnd(widths[at]))),
  );
  const rule = line(
    widths.map((width: number, at: number) => {
      const left = ["left", "center"].includes(align[at]) ? ":" : "";
      const right = ["right", "center"].includes(align[at]) ? ":" : "";
      return left + "-".repeat(width - left.length - right.length) + right;
    }),
  );
  return [written[0], rule, ...written.slice(1)].join("\n");
}

/** A table block's fields after one edit of its table. */
export function editedTable(block: Entity, edit: Entity, refuse: Refuse): Entity {
  if (block.kind !== "table") refuse("invalid", "Only a table's cells can be edited.");
  const { rows, align, widths } = structuredClone(block.table) as {
    rows: string[][];
    align: Array<string | null>;
    widths: number[];
  };
  const { type, row, column, at } = edit;
  const noColumn = () => refuse("invalid", `There is no column ${column} in this table.`);
  if (type === "setCell") {
    if (rows[row]?.[column] === undefined) {
      refuse("invalid", `There is no cell ${row}, ${column} in this table.`);
    }
    if (/[\r\n]/.test(edit.text)) refuse("invalid", "A table's cell is one line of text.");
    rows[row]![column] = edit.text.trim();
  } else if (type === "insertRow") {
    if (!(at >= 1 && at <= rows.length)) {
      refuse("invalid", `A row goes after the header, at 1 to ${rows.length}.`);
    }
    rows.splice(
      at,
      0,
      align.map(() => ""),
    );
  } else if (type === "deleteRow") {
    if (!(row >= 1 && row < rows.length)) {
      refuse("invalid", `There is no row ${row} to delete: the header stays.`);
    }
    rows.splice(row, 1);
  } else if (type === "insertColumn") {
    if (!(at >= 0 && at <= align.length)) {
      refuse("invalid", `A column goes at 0 to ${align.length}.`);
    }
    for (const cells of rows) cells.splice(at, 0, "");
    align.splice(at, 0, edit.align ?? null);
    widths.splice(at, 0, 3);
  } else if (type === "deleteColumn") {
    if (!(column >= 0 && column < align.length)) noColumn();
    if (align.length === 1) refuse("invalid", "A table keeps one column at least.");
    for (const cells of rows) cells.splice(column, 1);
    align.splice(column, 1);
    widths.splice(column, 1);
  } else {
    refuse(
      "invalid",
      "A table edit is setCell, insertRow, deleteRow, insertColumn or deleteColumn.",
    );
  }
  const table = { align, rows, widths };
  return { table, text: tableMarkdown(table) };
}
