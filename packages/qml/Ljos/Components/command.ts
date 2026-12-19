// What a command palette shows for what was typed: the commands that
// match, best first within their group, under each group's heading.
// Pure functions; the QML holds the state.

export interface Command {
    // What `triggered` hands back.
    readonly id: string
    readonly title: string
    // The heading it shows under; commands without one come first.
    readonly group?: string
    // Shown at the end of its line, as the keys that run it elsewhere.
    readonly shortcut?: string
    // Other words that find it.
    readonly keywords?: readonly string[]
}

// One line of the list: a group's heading (`command` -1) or a command
// (its index into the commands).
export interface Entry {
    readonly heading: string
    readonly command: number
}

// How well `query` matches `text`: 0 is no match, higher is better. The
// whole text, then its start, then the start of a word, then anywhere,
// then its letters in order with others between.
export function score(text: string, query: string): number {
    const t = text.toLowerCase()
    const q = query.toLowerCase().trim()
    if (q.length === 0)
        return 1
    if (t === q)
        return 100
    if (t.startsWith(q))
        return 80
    const at = t.indexOf(q)
    if (at > 0 && t.charAt(at - 1) === " ")
        return 60
    if (at >= 0)
        return 40
    let from = 0
    for (const c of q) {
        const next = t.indexOf(c, from)
        if (next < 0)
            return 0
        from = next + 1
    }
    return 10
}

// The best a command does against `query`, by its title or a keyword.
export function best(command: Command, query: string): number {
    let top = score(command.title, query)
    const keywords: readonly string[] = command.keywords ?? []
    for (const k of keywords)
        top = Math.max(top, score(k, query) - 5)
    return top
}

// The lines to show: groups in the order they first appear, each with its
// matching commands best first (ties keep their order), a heading over
// each group that has a name and any matches.
export function entries(commands: readonly Command[], query: string): readonly Entry[] {
    const groups: string[] = []
    for (const c of commands) {
        const g = c.group ?? ""
        if (groups.indexOf(g) < 0)
            groups.push(g)
    }
    // Commands without a group come first.
    const order = groups.filter((g) => g.length === 0).concat(groups.filter((g) => g.length > 0))
    const out: Entry[] = []
    for (const g of order) {
        const found: { readonly at: number; readonly score: number }[] = []
        for (let i = 0; i < commands.length; i++) {
            const c = commands[i]
            const s = c === undefined || (c.group ?? "") !== g ? 0 : best(c, query)
            if (s > 0)
                found.push({ at: i, score: s })
        }
        found.sort((a, b) => b.score - a.score || a.at - b.at)
        if (found.length === 0)
            continue
        if (g.length > 0)
            out.push({ heading: g, command: -1 })
        for (const f of found)
            out.push({ heading: g, command: f.at })
    }
    return out
}

// The first line that is a command, or -1.
export function first(lines: readonly Entry[]): number {
    for (let i = 0; i < lines.length; i++) {
        if ((lines[i]?.command ?? -1) >= 0)
            return i
    }
    return -1
}

// The next command line from `at` by `by` (1 down, -1 up), headings
// skipped, wrapping round; -1 when there is none.
export function step(lines: readonly Entry[], at: number, by: number): number {
    const n = lines.length
    if (n === 0)
        return -1
    let i = at
    for (let k = 0; k < n; k++) {
        i = ((i + by) % n + n) % n
        if ((lines[i]?.command ?? -1) >= 0)
            return i
    }
    return -1
}
