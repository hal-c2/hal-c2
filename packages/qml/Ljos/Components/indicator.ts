// Where an indicator's mark sits on what it marks, as daisyUI's
// indicator-start/center/end and indicator-top/middle/bottom name it.

// Along the line of text: `start` and `end` follow the reading direction.
export type Horizontal = "start" | "center" | "end"
export type Vertical = "top" | "middle" | "bottom"

// The mark's centre on the target, from 0 (the left or top edge) to 1.
export function across(where: Horizontal, mirrored: boolean): number {
    const start = mirrored ? 1 : 0
    return where === "start" ? start : where === "center" ? 0.5 : 1 - start
}

export function down(where: Vertical): number {
    return where === "top" ? 0 : where === "middle" ? 0.5 : 1
}
