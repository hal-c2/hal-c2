// Which of an accordion's sections are open. Pure functions; the QML holds
// the state.

// One section: the header a click opens, and what it says when open.
export interface Section {
    readonly title: string
    readonly text: string
}

// After a click on the section at `index`: open it, or close it if it is
// open. With `multiple` the others stay as they are; without, opening one
// closes the rest.
export function toggle(open: readonly number[], index: number, multiple: boolean): readonly number[] {
    const has = open.indexOf(index) >= 0
    if (has)
        return open.filter((i) => i !== index)
    return multiple ? open.concat([index]) : [index]
}

// The section to move to from `index` with an arrow key, wrapping round.
export function step(index: number, by: number, count: number): number {
    if (count <= 0)
        return -1
    return ((index + by) % count + count) % count
}
