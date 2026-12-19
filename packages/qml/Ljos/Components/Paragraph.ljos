// A paragraph of text, as shadcn/ui's typography, in one of five kinds:
// "body", "lead" (larger and quieter, to open a page), "large" (larger and
// heavier), "small" (smaller and a little heavier) and "muted" (quieter).
// It wraps at its width and a screen reader reads it as a paragraph.
//
//     Paragraph { width: parent.width; variant: "lead"; text: t`A modal dialog that interrupts the user.` }
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import "typography.ts" as T

Text {
    id: paragraph

    property T.Prose variant: "body"

    readonly property bool quiet: variant === "lead" || variant === "muted"
    readonly property bool big: variant === "lead" || variant === "large"

    color: quiet ? Look.muted : Look.baseContent
    wrap: Text.WordWrap
    font.size: big ? Typography.subtitleSize : variant === "small" ? Typography.captionSize : Typography.bodySize
    font.weight: variant === "large" ? Typography.titleWeight : variant === "small" ? Font.Medium : Typography.bodyWeight
    lineHeight: big ? Typography.subtitleLineHeight + 4 : variant === "small" ? Typography.captionLineHeight : Typography.bodyLineHeight + 4
    lineHeightMode: Text.FixedHeight

    Accessible.role: Accessible.Paragraph
    Accessible.name: text
}
