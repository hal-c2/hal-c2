// A table's rules: its columns, the order a sort puts its rows in, how wide
// each column is and which rows a click selects. Pure functions; the QML
// holds the state.

// What a cell holds: text, or a number that sorts as one.
export type Cell = string | number

// One row: a cell under each column's key.
export type Row = { readonly [key: string]: Cell }

export interface Column {
    // The row's field this column shows.
    readonly key: string
    readonly title: string
    // A click on its header sorts by it.
    readonly sortable?: boolean
    // Numbers read best lined up at the end.
    readonly align?: "start" | "end"
    // A fixed width in pixels; a column without one shares what is left.
    readonly width?: number
}

// What a cell's delegate is given as its `modelData`: the column, the row
// and its index into `rows`, the text the cell reads, and the column's
// width.
export interface CellData {
    readonly column: Column
    readonly row: Row
    readonly rowIndex: number
    readonly text: string
    readonly width: number
}

export function cells(row: Row, rowIndex: number, columns: readonly Column[], widths: readonly number[]): readonly CellData[] {
    const out: CellData[] = []
    let i = 0
    for (const column of columns) {
        out.push({ column, row, rowIndex, text: text(row, column.key), width: widths[i] ?? 0 })
        i++
    }
    return out
}

export type Direction = "ascending" | "descending"

export interface Sort {
    // Empty: the rows in the order they came.
    readonly key: string
    readonly direction: Direction
}

export const unsorted: Sort = { key: "", direction: "ascending" }

// None, one row or any number of rows can be selected.
export type Selection = "none" | "single" | "multiple"

// The text a cell shows.
export function text(row: Row, key: string): string {
    const v = row[key]
    return v === undefined ? "" : typeof v === "number" ? `${v}` : v
}

// Numbers before text, numbers by value, text as a person reads it
// (case set aside).
export function compare(a: Cell | undefined, b: Cell | undefined): number {
    if (a === b)
        return 0
    if (a === undefined)
        return 1
    if (b === undefined)
        return -1
    if (typeof a === "number" && typeof b === "number")
        return a - b
    if (typeof a === "number")
        return -1
    if (typeof b === "number")
        return 1
    return a.toLowerCase().localeCompare(b.toLowerCase())
}

// The rows' indices in the order the sort shows them. Rows that compare
// equal keep the order they came in.
export function order(rows: readonly Row[], sort: Sort): readonly number[] {
    const at: number[] = []
    for (let i = 0; i < rows.length; i++)
        at.push(i)
    if (sort.key.length === 0)
        return at
    const sign = sort.direction === "descending" ? -1 : 1
    return at.sort((i, j) => sign * compare(rows[i]?.[sort.key], rows[j]?.[sort.key]) || i - j)
}

// A click on a header: a new column sorts ascending, the same column turns
// to descending, and a third click puts the rows back as they came.
export function next(sort: Sort, key: string): Sort {
    if (sort.key !== key)
        return { key, direction: "ascending" }
    if (sort.direction === "ascending")
        return { key, direction: "descending" }
    return unsorted
}

// The direction a column is sorted in, or "" when it is not.
export function sortedBy(sort: Sort, key: string): Direction | "" {
    return sort.key === key ? sort.direction : ""
}

// Each column's width out of `total`: its own, or an even share of what
// the fixed ones leave, at least `least` each.
export function widths(columns: readonly Column[], total: number, least: number): readonly number[] {
    let fixed = 0
    let free = 0
    for (const c of columns) {
        if (c.width === undefined)
            free++
        else
            fixed += c.width
    }
    const share = free === 0 ? 0 : Math.max(least, (total - fixed) / free)
    return columns.map((c) => c.width ?? share)
}

// The selection after a click on the row at `index`: single selects it
// alone (a second click clears it), multiple adds or removes it.
export function toggle(selected: readonly number[], index: number, mode: Selection): readonly number[] {
    if (mode === "none")
        return []
    const has = selected.indexOf(index) >= 0
    if (mode === "single")
        return has ? [] : [index]
    return has ? selected.filter((i) => i !== index) : selected.concat([index])
}
