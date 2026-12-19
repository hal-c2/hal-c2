// A calendar's date math on plain dates: the days of a month in weeks, a
// day moved by days, weeks, months or years, and a date written out in a
// locale's own pattern. Pure functions on the proleptic Gregorian calendar;
// a date is a year, a month (1 to 12) and a day, as an ISO date reads.

export interface PlainDate {
    readonly year: number
    // 1 to 12.
    readonly month: number
    readonly day: number
}

// No date: nothing chosen, or no today given.
export const none: PlainDate = { year: 0, month: 0, day: 0 }

export function isNone(d: PlainDate): boolean {
    return d.month === 0
}

export function isLeap(year: number): boolean {
    return (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0
}

export function daysIn(year: number, month: number): number {
    if (month === 2)
        return isLeap(year) ? 29 : 28
    return month === 4 || month === 6 || month === 9 || month === 11 ? 30 : 31
}

// Days since 1970-01-01, and back (H. Hinnant's civil-day algorithms).
export function toDays(d: PlainDate): number {
    const y = d.month <= 2 ? d.year - 1 : d.year
    const era = Math.floor(y / 400)
    const yoe = y - era * 400
    const mp = (d.month + 9) % 12
    const doy = Math.floor((153 * mp + 2) / 5) + d.day - 1
    const doe = yoe * 365 + Math.floor(yoe / 4) - Math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
}

export function fromDays(days: number): PlainDate {
    const z = days + 719468
    const era = Math.floor(z / 146097)
    const doe = z - era * 146097
    const yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365)
    const doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100))
    const mp = Math.floor((5 * doy + 2) / 153)
    const day = doy - Math.floor((153 * mp + 2) / 5) + 1
    const month = mp < 10 ? mp + 3 : mp - 9
    return { year: yoe + era * 400 + (month <= 2 ? 1 : 0), month, day }
}

// 0 for Sunday to 6 for Saturday, as a locale counts the days of the week.
export function weekday(d: PlainDate): number {
    return (((toDays(d) + 4) % 7) + 7) % 7
}

export function same(a: PlainDate, b: PlainDate): boolean {
    return a.year === b.year && a.month === b.month && a.day === b.day
}

export function compare(a: PlainDate, b: PlainDate): number {
    return toDays(a) - toDays(b)
}

export function addDays(d: PlainDate, n: number): PlainDate {
    return fromDays(toDays(d) + n)
}

// The same day `n` months on, or the month's last day when it is shorter
// (31 January and a month is 28 or 29 February).
export function addMonths(d: PlainDate, n: number): PlainDate {
    const at = d.year * 12 + (d.month - 1) + n
    const year = Math.floor(at / 12)
    const month = at - year * 12 + 1
    return { year, month, day: Math.min(d.day, daysIn(year, month)) }
}

// The 42 days of six weeks that show a month: its own and, to fill the
// first and last weeks, those of the months beside it. The first column
// is the locale's first day of the week (0 for Sunday).
export function grid(year: number, month: number, firstDay: number): readonly PlainDate[] {
    const first: PlainDate = { year, month, day: 1 }
    const lead = (weekday(first) - firstDay + 7) % 7
    const start = toDays(first) - lead
    const out: PlainDate[] = []
    for (let i = 0; i < 42; i++)
        out.push(fromDays(start + i))
    return out
}

// The days of the week in the order the grid shows them, 0 for Sunday.
export function weekdays(firstDay: number): readonly number[] {
    const out: number[] = []
    for (let i = 0; i < 7; i++)
        out.push((firstDay + i) % 7)
    return out
}

// What a key does to the day the keyboard is on: arrows by a day or a
// week, Page Up and Down by a month (with Shift a year), Home and End to
// the ends of its week. Right goes back a day where the text runs right to
// left. Anything else leaves it.
export type Move = "left" | "right" | "up" | "down" | "pageUp" | "pageDown" | "yearUp" | "yearDown" | "home" | "end"

export function move(d: PlainDate, how: Move, firstDay: number, rtl: boolean): PlainDate {
    const back = rtl ? 1 : -1
    if (how === "left")
        return addDays(d, back)
    if (how === "right")
        return addDays(d, -back)
    if (how === "up")
        return addDays(d, -7)
    if (how === "down")
        return addDays(d, 7)
    if (how === "pageUp")
        return addMonths(d, -1)
    if (how === "pageDown")
        return addMonths(d, 1)
    if (how === "yearUp")
        return addMonths(d, -12)
    if (how === "yearDown")
        return addMonths(d, 12)
    const into = (weekday(d) - firstDay + 7) % 7
    return how === "home" ? addDays(d, -into) : addDays(d, 6 - into)
}

// "2026-03-15", and back; text that is no date reads as `none`.
export function iso(d: PlainDate): string {
    if (isNone(d))
        return ""
    const pad = (n: number, w: number): string => `${n}`.padStart(w, "0")
    return `${pad(d.year, 4)}-${pad(d.month, 2)}-${pad(d.day, 2)}`
}

export function parse(text: string): PlainDate {
    const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(text.trim())
    if (m === null)
        return none
    const year = Number(m[1])
    const month = Number(m[2])
    const day = Number(m[3])
    if (month < 1 || month > 12 || day < 1 || day > daysIn(year, month))
        return none
    return { year, month, day }
}

// The names a locale gives months (January first) and days (Sunday
// first), long and short.
export interface Names {
    readonly months: readonly string[]
    readonly shortMonths: readonly string[]
    readonly days: readonly string[]
    readonly shortDays: readonly string[]
}

// `d` written in a locale's date pattern: d, dd, ddd, dddd for the day,
// M, MM, MMM, MMMM for the month, yy and yyyy for the year, and 'quoted'
// text as it stands ('' for a quote).
export function format(d: PlainDate, pattern: string, names: Names): string {
    if (isNone(d))
        return ""
    let out = ""
    let i = 0
    while (i < pattern.length) {
        const c = pattern.charAt(i)
        if (c === "'") {
            const end = pattern.indexOf("'", i + 1)
            if (end === i + 1) {
                out += "'"
                i += 2
                continue
            }
            const stop = end < 0 ? pattern.length : end
            out += pattern.slice(i + 1, stop)
            i = stop + 1
            continue
        }
        let n = 1
        while (pattern.charAt(i + n) === c)
            n++
        if (c === "d")
            out += n === 1 ? `${d.day}` : n === 2 ? `${d.day}`.padStart(2, "0")
                : n === 3 ? names.shortDays[weekday(d)] ?? "" : names.days[weekday(d)] ?? ""
        else if (c === "M")
            out += n === 1 ? `${d.month}` : n === 2 ? `${d.month}`.padStart(2, "0")
                : n === 3 ? names.shortMonths[d.month - 1] ?? "" : names.months[d.month - 1] ?? ""
        else if (c === "y")
            out += n === 2 ? `${d.year % 100}`.padStart(2, "0") : `${d.year}`
        else
            out += pattern.slice(i, i + n)
        i += n
    }
    return out
}
