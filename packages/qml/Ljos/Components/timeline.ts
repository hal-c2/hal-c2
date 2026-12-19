// One thing that happened, or will, on a timeline.
export type Event = {
    // When it was: a date, a time, a year.
    readonly when: string
    readonly title: string
    readonly text?: string
    // A Lucide icon's name for the marker, drawn when it is not done.
    readonly iconName?: string
    // Whether it has happened: its marker ticked and the line to it coloured.
    readonly done?: boolean
}
