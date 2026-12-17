// Which page numbers a pager shows. Every page while they fit; otherwise
// the first and last, the current page with `siblings` either side, and a
// gap for each run left out. The count of slots stays the same as the
// current page moves, so the buttons do not shift under the pointer.

// A run of pages left out.
export const gap = 0

// Pages are counted from 1; `gap` marks a run left out.
export function pages(current: number, total: number, siblings: number): readonly number[] {
    const out: number[] = []
    // First, last, current, its siblings and two gaps.
    const slots = 2 * siblings + 5
    if (total <= slots) {
        for (let p = 1; p <= total; p++)
            out.push(p)
        return out
    }
    const page = Math.min(Math.max(current, 1), total)
    const left = Math.max(page - siblings, 2)
    const right = Math.min(page + siblings, total - 1)
    const gapLeft = left > 3
    const gapRight = right < total - 2
    if (!gapLeft) {
        // The start: no gap before, so fill up to the slot count.
        for (let p = 1; p <= slots - 2; p++)
            out.push(p)
        out.push(gap, total)
        return out
    }
    if (!gapRight) {
        out.push(1, gap)
        for (let p = total - (slots - 3); p <= total; p++)
            out.push(p)
        return out
    }
    out.push(1, gap)
    for (let p = left; p <= right; p++)
        out.push(p)
    out.push(gap, total)
    return out
}

// The page a step lands on, kept between 1 and `total`.
export function clamp(page: number, total: number): number {
    return Math.min(Math.max(page, 1), Math.max(total, 1))
}
