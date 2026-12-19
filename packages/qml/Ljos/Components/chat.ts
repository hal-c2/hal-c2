// Which side of a conversation a message is on: `start` (the others, on
// the reading direction's start) or `end` (one's own).
export type Side = "start" | "end"

// What a screen reader says for a message: who said it, then what.
export function spoken(author: string, text: string): string {
    return author.length > 0 ? `${author}: ${text}` : text
}

// When it was said and what became of it, as one line.
export function about(time: string, footer: string): string {
    return [time, footer].filter(part => part.length > 0).join(", ")
}
