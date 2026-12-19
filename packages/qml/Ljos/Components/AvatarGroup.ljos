// Avatars that overlap in a row, as daisyUI's avatar-group: the people of
// `names` (and their `sources`, where there are pictures), at most `max`
// of them and a last avatar that counts the rest. A screen reader reads a
// group named by `label`.
//
//     AvatarGroup { label: t`Team`; names: ["Ada Lovelace", "Grace Hopper", "Alan Turing"] }
//     AvatarGroup { names: people; sources: pictures; max: 4; size: "sm" }
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L
import "avatar.ts" as A

Row {
    id: group

    property string label: ""
    property list<string> names: []
    // A picture for each name, in the same order; "" or none for initials.
    property list<string> sources: []
    // How many are shown before the rest are counted; 0 shows them all.
    property int max: 0
    property L.Size size: "md"
    property A.Shape shape: "circle"
    property L.Color color: "neutral"

    readonly property int shown: max > 0 && names.length > max ? max : names.length
    readonly property int more: names.length - shown

    // Each overlaps the one before by a quarter of its side, so initials
    // still read.
    spacing: -Math.round(A.side(size) / 4)

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    Repeater {
        model: group.shown
        Avatar {
            required property int index
            name: group.names[index] ?? ""
            source: group.sources[index] ?? ""
            size: group.size
            shape: group.shape
            color: group.color
            objectName: group.objectName.length > 0 ? `${group.objectName}-${index}` : ""
            stacked: true
        }
    }
    Avatar {
        id: rest
        objectName: group.objectName.length > 0 ? `${group.objectName}-more` : ""
        visible: group.more > 0
        name: ""
        size: group.size
        shape: group.shape
        color: "neutral"
        stacked: true
        Accessible.name: t`${group.more} more`
        Text {
            anchors.centerIn: parent
            text: `+${group.more}`
            color: Look.content("neutral")
            font.size: Math.round(rest.side * 0.36)
            font.weight: Font.Medium
            Accessible.ignored: true
        }
    }
}
