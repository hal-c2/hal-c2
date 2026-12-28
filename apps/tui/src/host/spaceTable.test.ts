import { describe, expect, test } from "bun:test";

import { findCell, findColumn, findRow, type Grid } from "./spaceTable.ts";

const TABLE: Grid = [
  ["Step", "Owner"],
  ["MC", "Ada"],
  ["TUI", "Bo"],
];

describe("a place picked in a table that changed meanwhile", () => {
  test("is found where it moved to", () => {
    const added = [TABLE[0]!, ["Docs", "Cy"], TABLE[1]!, TABLE[2]!];
    expect(findRow(TABLE, added, 2)).toBe(3);
    expect(findCell(TABLE, added, 1, 1)).toEqual({ row: 2, column: 1 });
    const wider = TABLE.map((row, index) => [index === 0 ? "No" : String(index), ...row]);
    expect(findColumn(TABLE, wider, 1)).toBe(2);
  });

  test("is not taken for a row that only says the same as another", () => {
    const twice = [TABLE[0]!, ["Docs", "Cy"], ["MC", "Ada"], ["MC", "Ada"]];
    expect(findRow(TABLE, twice, 1)).toBeNull();
    // The one still in its own place is itself.
    expect(findRow(twice, twice, 2)).toBe(2);
  });

  test("is gone once its words are others", () => {
    const changed = [TABLE[0]!, ["MC", "Cy"], TABLE[2]!];
    expect(findRow(TABLE, changed, 1)).toBeNull();
    expect(findCell(TABLE, changed, 1, 1)).toBeNull();
    // Another cell of the same row is where it was.
    expect(findCell(TABLE, changed, 1, 0)).toEqual({ row: 1, column: 0 });
    expect(findRow(TABLE, [["Phase", "Owner"], TABLE[1]!, TABLE[2]!], 0)).toBeNull();
  });

  test("is not guessed once the columns changed", () => {
    const swapped = TABLE.map((row) => [...row].reverse());
    expect(findCell(TABLE, swapped, 1, 0)).toBeNull();
    expect(findColumn(TABLE, swapped, 0)).toBe(1);
    expect(findRow(TABLE, [], 1)).toBeNull();
  });
});
