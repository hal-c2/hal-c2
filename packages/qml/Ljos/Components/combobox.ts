// What a combobox lists for what was typed: the options whose label holds
// it, those that start with it first, then those with a word that starts
// with it, then the rest, each kind in the order given. Pure functions;
// the QML holds the state.

export interface Option {
    // What `picked` hands back and `value` holds.
    readonly value: string
    readonly label: string
}

// How `label` holds `query`: 3 at its start, 2 at a word's, 1 anywhere,
// 0 not at all. Case does not count; an empty query is held by any label.
export function rank(label: string, query: string): number {
    const q = query.trim().toLowerCase()
    if (q.length === 0)
        return 1
    const t = label.toLowerCase()
    if (t.startsWith(q))
        return 3
    let at = t.indexOf(q)
    while (at > 0) {
        if (t.charAt(at - 1) === " ")
            return 2
        at = t.indexOf(q, at + 1)
    }
    return t.indexOf(q) >= 0 ? 1 : 0
}

// The indices into `options` of those that match `query`, best first.
export function filter(options: readonly Option[], query: string): readonly number[] {
    const found: { readonly at: number; readonly rank: number }[] = []
    for (let i = 0; i < options.length; i++) {
        const o = options[i]
        const r = o === undefined ? 0 : rank(o.label, query)
        if (r > 0)
            found.push({ at: i, rank: r })
    }
    found.sort((a, b) => b.rank - a.rank || a.at - b.at)
    return found.map((f) => f.at)
}

// The label of the option holding `value`, or "" where none does.
export function labelOf(options: readonly Option[], value: string): string {
    for (const o of options) {
        if (o.value === value)
            return o.label
    }
    return ""
}

// The place `by` rows on from `current` among `count`, wrapping round;
// from none (-1) Down goes to the first and Up to the last.
export function step(count: number, current: number, by: number): number {
    if (count === 0)
        return -1
    if (current < 0)
        return by > 0 ? 0 : count - 1
    return (((current + by) % count) + count) % count
}
