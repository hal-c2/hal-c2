// The shared vocabulary of the components: their sizes and colour variants,
// as daisyUI names them, and the measures each size stands for. Pure data
// and pure functions, so a component's QML only reads them.

// Five sizes, as daisyUI has them; `md` is every component's default.
export type Size = "xs" | "sm" | "md" | "lg" | "xl"

// The semantic colours a component can be drawn in. `base` is the plain
// one: the surface and its text.
export type Color =
    | "base"
    | "neutral"
    | "primary"
    | "secondary"
    | "accent"
    | "info"
    | "success"
    | "warning"
    | "error"

// How a coloured component is drawn: daisyUI's styles, which also cover
// shadcn's button variants (`default` is solid, `outline`, `ghost`,
// `link`; `secondary` is the colour `secondary`; `destructive` is `error`).
// `dash` is `outline` with its line in dashes.
export type Variant = "solid" | "soft" | "outline" | "dash" | "ghost" | "link"

export const sizes: readonly Size[] = ["xs", "sm", "md", "lg", "xl"]
export const colors: readonly Color[] = [
    "base", "neutral", "primary", "secondary", "accent", "info", "success", "warning", "error",
]
export const variants: readonly Variant[] = ["solid", "soft", "outline", "dash", "ghost", "link"]

// A `dash` border's pattern, in border widths (Rectangle's `border.dash`),
// and the solid line's: no dashes.
export const dashes: number[] = [3, 3]
export const solidLine: number[] = []

function step(size: Size): number {
    return sizes.indexOf(size)
}

// A field's or a button's height. Every size from `sm` up is at least
// 32 px, and `md` and up meet a 40 px touch target on a phone; `xs` is for
// dense desktop tables only.
export function fieldHeight(size: Size): number {
    return [24, 32, 40, 48, 56][step(size)] ?? 40
}

// The text size that goes with a field of that size.
export function fontSize(size: Size): number {
    return [11, 12, 14, 18, 22][step(size)] ?? 14
}

// Space between a field's edge and its text.
export function padding(size: Size): number {
    return [8, 12, 16, 20, 24][step(size)] ?? 16
}

// The side of a selector (check box, radio, switch's knob).
export function selectorSize(size: Size): number {
    return [16, 20, 24, 28, 32][step(size)] ?? 24
}

// An icon beside text of that size.
export function iconSize(size: Size): number {
    return [12, 14, 16, 20, 24][step(size)] ?? 16
}

// A badge's height, smaller than a field's.
export function badgeHeight(size: Size): number {
    return [16, 20, 24, 28, 32][step(size)] ?? 24
}

// Where a part sits in a row (or column) of parts joined into one, as
// daisyUI's `join` and shadcn's button group: alone, first, between, last.
// Only the outer corners of the whole are round.
export type Joint = "" | "first" | "middle" | "last"
export type Corner = "topLeft" | "topRight" | "bottomLeft" | "bottomRight"

// The radius of one corner of a joined part: `r` where it is an outer
// corner of the whole, else 0.
export function jointRadius(joint: Joint, vertical: boolean, corner: Corner, r: number): number {
    if (joint === "") return r
    if (joint === "middle") return 0
    const leading = vertical ? corner === "topLeft" || corner === "topRight" : corner === "topLeft" || corner === "bottomLeft"
    return (joint === "first") === leading ? r : 0
}

// The joint of the part at `index` of `count` joined ones.
export function jointAt(index: number, count: number): Joint {
    return count <= 1 ? "" : index === 0 ? "first" : index === count - 1 ? "last" : "middle"
}
