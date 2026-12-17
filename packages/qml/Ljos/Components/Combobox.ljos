// A field to type in that lists the options holding what was typed in a
// popover under it (combobox.ts filters them). Typing or Down opens the
// list; Up and Down move along it, Return or a click picks one and puts
// its label in the field, and Escape closes the list and puts back the
// label of the one picked before. A screen reader hears an editable combo
// box named by the label, whether its list is open, and a list box whose
// current option is selected.
//
//     Combobox {
//         label: t`Framework`
//         options: [{ value: "solid", label: "SolidJS" }, { value: "svelte", label: "Svelte" }]
//         onPicked: (value: string) => settings.framework = value
//     }
//
// Its and its list's `ground`, `ink`, `line`, `radius` and `boxRadius`,
// `font`, and
// `leftPadding`/`rightPadding` a using file sets; an option is drawn by
// `delegate`, given its index into `options` as `modelData`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import "look.ts" as L
import "combobox.ts" as C

TextField {
    id: combo

    property list<C.Option> options: []
    // The picked option's value, "" while none is.
    property string value: ""
    property string label: ""
    property string empty: t`No results.`
    property L.Size size: "md"
    // The field's and the list's ground and edge, the field's corners, and
    // the words' ink. The current option's ground follows
    // the ground.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.base300
    property real radius: Look.radiusField
    // The list's corners.
    property real boxRadius: Look.radiusBox
    // Draws an option: given its index into `options` as `modelData` and
    // its place in the list as `index`. `choose(index)` picks it and
    // `current` is the place the keyboard is on.
    property Component delegate: optionDefault
    // Return or a click on an option: `value` is already its value.
    signal picked(value: string)

    // What the list is filtered by: what was typed since the last pick,
    // so a field showing the picked label lists every option.
    property string query: ""
    readonly property list<int> shown: C.filter(options, query)
    // The place in `shown` the keyboard is on, -1 for none.
    property int current: -1
    readonly property string chosenLabel: C.labelOf(options, value)
    // The list is wanted open. The popover's own `opened` waits for its
    // enter to finish, and a Return typed before then must still pick.
    property bool expanded: false
    readonly property bool open: expanded
    onExpandedChanged: expanded ? pop.open() : pop.close()

    onShownChanged: current = shown.length > 0 ? 0 : -1
    onChosenLabelChanged: if (!activeFocus) text = chosenLabel
    Component.onCompleted: text = chosenLabel
    onTextEdited: {
        combo.query = combo.text
        combo.show()
    }
    onActiveFocusChanged: if (!activeFocus) combo.settle()

    function show(): void {
        combo.expanded = true
    }

    function choose(at: int): void {
        const o = combo.options[combo.shown[at] ?? -1]
        if (o === undefined)
            return
        combo.value = o.value
        combo.text = o.label
        combo.query = ""
        combo.expanded = false
        combo.picked(o.value)
    }

    // The list away, and the field back to the picked option's label.
    function settle(): void {
        combo.expanded = false
        combo.text = combo.chosenLabel
        combo.query = ""
    }

    implicitWidth: 260
    implicitHeight: L.fieldHeight(size)
    leftPadding: L.padding(size)
    rightPadding: L.padding(size) + L.iconSize(size) + 4
    font.pixelSize: L.fontSize(size)
    color: ink
    placeholderText: t`Search…`
    placeholderTextColor: Look.muted

    Keys.onPressed: (event: KeyEvent) => {
        if (event.key === Key.Down || event.key === Key.Up) {
            const by = event.key === Key.Down ? 1 : -1
            if (!combo.expanded) {
                combo.show()
                combo.current = combo.current >= 0 ? combo.current : C.step(combo.shown.length, -1, by)
            } else {
                combo.current = C.step(combo.shown.length, combo.current, by)
            }
        } else if ((event.key === Key.Return || event.key === Key.Enter) && combo.expanded) {
            combo.choose(combo.current)
        } else if (event.key === Key.Escape && (combo.expanded || combo.text !== combo.chosenLabel)) {
            combo.settle()
        } else {
            return
        }
        event.accepted = true
    }

    Accessible.role: Accessible.ComboBox
    Accessible.name: label
    Accessible.editable: true
    Accessible.expandable: true
    Accessible.expanded: combo.expanded

    background: Rectangle {
        radius: combo.radius
        fill: combo.ground
        border.width: combo.activeFocus ? 2 : Look.border
        border.color: combo.activeFocus ? Look.focusRing : combo.line
        Glyph {
            x: parent.width - width - L.padding(combo.size) + 2
            anchors.verticalCenter: parent.verticalCenter
            name: "chevrons-up-down"
            size: L.iconSize(combo.size)
            color: Look.muted
        }
    }

    Popover {
        id: pop
        objectName: "options"
        width: combo.width
        height: Math.min(264, Math.max(list.contentHeight, combo.implicitHeight) + 2 * padding)
        padding: 4
        // The keyboard stays in the field; a press on the field is the
        // field's, and Escape is handled there.
        focus: false
        closePolicy: Popup.CloseOnPressOutsideParent
        onClosed: combo.expanded = false
        // It grows in a little as it fades; with reduced motion the engine
        // keeps only the fade.
        enter: Transition {
            NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterPanelFrequent; easing.type: Easing.OutCubic }
            NumberAnimation { property: "scale"; from: 0.96; to: 1; duration: Motion.enterPanelFrequent; easing.type: Easing.OutCubic }
        }
        exit: Transition {
            NumberAnimation { property: "opacity"; from: 1; to: 0; duration: Motion.exitPanelFrequent; easing.type: Easing.OutCubic }
        }

        background: Rectangle {
            radius: combo.boxRadius
            fill: combo.ground
            border.width: Look.border
            border.color: combo.line
        }
        contentItem: Item {
            Text {
                visible: list.count === 0
                anchors.centerIn: parent
                text: combo.empty
                color: Look.muted
                font: combo.font
                Accessible.role: Accessible.StaticText
                Accessible.name: text
            }

            ListView {
                id: list
                anchors.fill: parent
                clip: true
                model: combo.shown
                currentIndex: combo.current
                keyNavigationEnabled: false
                boundsBehavior: Flickable.StopAtBounds
                onCurrentIndexChanged: if (currentIndex >= 0) positionViewAtIndex(currentIndex, ListView.Contain)
                Accessible.role: Accessible.List
                Accessible.name: combo.label
                Accessible.selectable: true

                delegate: combo.delegate
            }
        }
    }

    // An option as the list draws it: its label, and a tick on the
    // picked one.
    Component {
        id: optionDefault

        AbstractButton {
            id: row
            objectName: combo.objectName.length > 0 ? `${combo.objectName}-${index}` : ""
            required property int modelData
            required property int index
            readonly property C.Option option: combo.options[modelData] ?? { value: "", label: "" }
            readonly property bool current: index === combo.current
            readonly property bool chosen: option.value === combo.value && combo.value.length > 0

            width: ListView.view.width
            height: L.fieldHeight(combo.size) - 4
            hoverEnabled: true
            focusPolicy: FocusPolicy.None
            onClicked: combo.choose(index)
            onHoveredChanged: if (hovered) combo.current = index

            Accessible.role: Accessible.ListItem
            Accessible.name: option.label
            Accessible.selectable: true
            Accessible.selected: current
            Accessible.checkable: true
            Accessible.checked: chosen

            background: Rectangle {
                radius: Look.radiusSelector
                fill: row.current ? Look.mix(combo.ground, combo.ink, 0.07) : combo.ground
            }
            contentItem: Item {
                Text {
                    x: 8
                    width: parent.width - 16 - tick.width - 8
                    anchors.verticalCenter: parent.verticalCenter
                    text: row.option.label
                    color: combo.ink
                    font: combo.font
                    elide: Text.ElideRight
                    Accessible.ignored: true
                }
                Glyph {
                    id: tick
                    x: parent.width - width - 8
                    anchors.verticalCenter: parent.verticalCenter
                    visible: row.chosen
                    name: "check"
                    size: L.iconSize(combo.size)
                    color: combo.ink
                }
            }
        }
    }
}
