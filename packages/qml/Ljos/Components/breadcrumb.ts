// Which of a breadcrumb's items show. A long trail keeps its first item
// and its last few, and an ellipsis stands for the ones between until it
// is opened.

// The ellipsis, in place of the items it hides.
export const gap = -1

// The items' indices in the order they show, `gap` where the middle is
// folded away. `max` 0 (or a trail that fits) shows every item.
export function shown(count: number, max: number, open: boolean): readonly number[] {
    const all: number[] = []
    if (open || max <= 0 || count <= max) {
        for (let i = 0; i < count; i++)
            all.push(i)
        return all
    }
    // The first item, the ellipsis, then as many of the last as fit.
    const tail = Math.max(1, max - 2)
    all.push(0)
    all.push(gap)
    for (let i = count - tail; i < count; i++)
        all.push(i)
    return all
}

// How many items the ellipsis stands for.
export function hidden(count: number, max: number, open: boolean): number {
    return count - shown(count, max, open).filter((i) => i !== gap).length
}
