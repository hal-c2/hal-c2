/** A table's rows of cells, its header first. */
export type Grid = ReadonlyArray<ReadonlyArray<string>>;

const same = (a: ReadonlyArray<string> | undefined, b: ReadonlyArray<string> | undefined) =>
  a !== undefined && a.length === b?.length && a.every((cell, index) => cell === b[index]);

const turned = (grid: Grid): Grid =>
  (grid[0] ?? []).map((_, column) => grid.map((row) => row[column] ?? ""));

/**
 * Where a row picked in `before` is in the table as it is `now`: where it was, else the only
 * row that says the same; null when neither, as it changed or went meanwhile. The header,
 * row 0, is only ever itself.
 */
export function findRow(before: Grid, now: Grid, row: number): number | null {
  if (same(before[row], now[row])) return row;
  if (row === 0) return null;
  const like = now.flatMap((other, index) =>
    index > 0 && same(other, before[row]) ? [index] : [],
  );
  return like.length === 1 ? like[0]! : null;
}

/** `findRow` for a column, by all its cells. */
export function findColumn(before: Grid, now: Grid, column: number): number | null {
  const [was, is] = [turned(before), turned(now)];
  if (same(was[column], is[column])) return column;
  const like = is.flatMap((other, index) => (same(other, was[column]) ? [index] : []));
  return like.length === 1 ? like[0]! : null;
}

/**
 * Where a cell picked in `before` is `now`, holding what it held; null when its row moved out
 * of reach or its own text changed. Another cell of its row may have changed.
 */
export function findCell(
  before: Grid,
  now: Grid,
  row: number,
  column: number,
): { readonly row: number; readonly column: number } | null {
  if (row > 0 && !same(before[0], now[0])) return null;
  const found = findRow(before, now, row);
  if (found !== null) return { row: found, column };
  const others =
    before.length === now.length &&
    before.every((cells, index) => index === row || same(cells, now[index]));
  return others &&
    before[row]?.length === now[row]?.length &&
    before[row]?.[column] === now[row]?.[column]
    ? { row, column }
    : null;
}
