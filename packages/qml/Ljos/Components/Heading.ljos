// A heading at one of four levels, as shadcn/ui's typography: 1 the
// page's, 2 a section's, 3 and 4 below them, each from the design's type
// scale. It wraps, and a screen reader reads it as a heading.
//
//     Heading { level: 1; text: t`The Joke Tax Chronicles` }
//     Heading { level: 2; text: t`The People of the Kingdom` }
//
// DECISION: level 4 is the subtitle size at the title's weight, so it
// reads as a heading beside a "large" Paragraph of the same size.
//
// The level does not yet reach a screen reader, which reads every one as a
// heading without its level: Ljós has no `Accessible.level`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Text {
    id: heading

    // 1 to 4; out of range is taken as the nearest.
    property int level: 1

    readonly property int step: Math.max(1, Math.min(4, level))

    color: Look.baseContent
    wrap: Text.WordWrap
    font.size: [Typography.displaySize, Typography.headlineSize, Typography.titleSize, Typography.subtitleSize][step - 1] ?? Typography.titleSize
    font.weight: [Typography.displayWeight, Typography.headlineWeight, Typography.titleWeight, Typography.titleWeight][step - 1] ?? Font.DemiBold
    lineHeight: [Typography.displayLineHeight, Typography.headlineLineHeight, Typography.titleLineHeight, Typography.subtitleLineHeight][step - 1] ?? Typography.titleLineHeight
    lineHeightMode: Text.FixedHeight

    Accessible.role: Accessible.Heading
    Accessible.name: text
}
