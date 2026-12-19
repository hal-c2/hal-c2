// A row of Toggles joined into one, as shadcn's toggle group: one of them
// on at a time (a choice, read as radio buttons), or any of them
// (`multiple`, read as toggled buttons). The toggles share a ButtonGroup;
// `currentIndex` says which is on in a group of one choice (-1 for none),
// `selection` which are on, and `activated` says the user flipped one.
//
//     ToggleGroup { label: t`View`; model: [t`Day`, t`Week`, t`Month`]; currentIndex: 0 }
//     ToggleGroup { label: t`Style`; model: [t`Star`, t`Pin`]; icons: ["star", "pin"]; multiple: true; square: true }
import Ljos.Ui
import Ljos.Core
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Row {
    id: group

    // What a screen reader calls the group.
    property string label: ""
    // The text of each toggle, and the name of a glyph for each (or none).
    property list<string> model: []
    property list<string> icons: []
    // Any number on at once, rather than one.
    property bool multiple: false
    property int currentIndex: -1
    // The toggles that are on, in order.
    readonly property list<int> selection: picked
    property L.Color color: "base"
    property string variant: "outline"
    property L.Size size: "md"
    // Glyphs only, the text read by a screen reader.
    property bool square: false
    // The corners of the row's outer toggles.
    property real radius: Look.radiusField
    signal activated(index: int)

    property list<int> picked: currentIndex >= 0 && !multiple ? [currentIndex] : []

    spacing: variant === "outline" ? -Math.max(Look.border, 1) : 0
    Accessible.role: Accessible.Grouping
    Accessible.name: label

    ButtonGroup { id: toggles; exclusive: !group.multiple }

    Repeater {
        model: group.model
        Toggle {
            required property string modelData
            required property int index
            objectName: group.objectName.length > 0 ? `${group.objectName}-${index}` : ""
            text: modelData
            iconName: group.icons[index] ?? ""
            square: group.square
            color: group.color
            variant: group.variant
            size: group.size
            radius: group.radius
            choice: !group.multiple
            joint: L.jointAt(index, group.model.length)
            checked: group.multiple ? group.picked.includes(index) : index === group.currentIndex
            ButtonGroup.group: toggles
            onToggled: {
                if (group.multiple) {
                    group.picked = checked ? group.picked.concat([index]).sort((a: int, b: int) => a - b)
                        : group.picked.filter((i: int) => i !== index)
                } else if (checked) {
                    group.currentIndex = index
                }
                group.activated(index)
            }
        }
    }
}
