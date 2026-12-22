// What Avatar works out from a name and a size: the initials it shows
// without a picture, and how large it is.

import type { Size } from "./look.ts"

export type Shape = "circle" | "rounded" | "square"
export type Status = "" | "online" | "offline"

// The letters of the first and the last word, as people write a name's
// initials: "Ada Lovelace" is "AL", "Ada" is "A", "" is "". A word's first
// letter is taken whole, so a letter written as two code units (an emoji,
// an astral script) is not cut in half.
export function initials(name: string): string {
    const words = name.trim().split(/\s+/u).filter((w) => w.length > 0)
    if (words.length === 0) {
        return ""
    }
    const first = [...(words[0] ?? "")][0] ?? ""
    const last = words.length > 1 ? [...(words[words.length - 1] ?? "")][0] ?? "" : ""
    return (first + last).toLocaleUpperCase()
}

// The side of an avatar of each size: daisyUI's w-6, w-8, w-10, w-14, w-20.
export function side(size: Size): number {
    switch (size) {
        case "xs": return 24
        case "sm": return 32
        case "md": return 40
        case "lg": return 56
        case "xl": return 80
    }
}
