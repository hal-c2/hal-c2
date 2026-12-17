// A field that holds a file the user chose, as daisyUI's file input and
// shadcn's input of type file: a "Choose file" button at its start, the
// file's name after it. The button opens the system's file dialog (a
// FileDialog), so the choosing is the system's own. A screen reader reads
// the button named by `label` and described by the file chosen. The name
// fades in when a file is chosen, with reduced motion too: a fade does not
// move.
//
//     FileInput { label: t`Resume`; nameFilters: [t`Documents (*.pdf *.odt)`]; onChosen: upload(file) }
//     FileInput { label: t`Photos`; multiple: true; color: "primary" }
//     FileInput { label: t`Avatar`; ground: "#f6f6f0"; radius: 0; font.italic: true }
//
// What the look gives (`ground`, `ink`, `line`, `muted`, `radius`,
// `padding`, `font`) a using file sets; the button is `button`, the
// look's colour `color` paints it.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

Column {
    id: input

    property string label: ""
    property string hint: ""
    property string error: ""
    // The dialog's title; the label if empty.
    property string title: ""
    property list<string> nameFilters: []
    // More than one file.
    property bool multiple: false
    // What the button says.
    property string action: t`Choose file`
    property L.Size size: "md"
    property L.Color color: "base"
    // The files chosen (as file URLs), the first of them, and its name.
    readonly property list<string> files: picked
    readonly property string file: picked[0] ?? ""
    readonly property string fileName: picked.length === 0 ? ""
        : picked.length === 1 ? baseName(file)
        : t`${picked.length} files`
    // How far the file's name shows, 0 to 1.
    readonly property real shownName: name.opacity
    signal chosen()

    // The frame's fill, the file's name, its edge, and "No file chosen":
    // the look's until set; an error still takes the edge.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    property color muted: Look.muted
    property real radius: Look.radiusField
    // The space either side of the file's name.
    property real padding: L.padding(size) * 0.75
    // The type of the file's name.
    property font font
    font.pixelSize: L.fontSize(size)
    // The "Choose file" button, to set a knob of it (`button.radius`).
    readonly property alias button: choose

    property list<string> picked: []
    readonly property bool invalid: error.length > 0

    function baseName(u: string): string {
        const parts = u.split("/")
        return decodeURIComponent(parts[parts.length - 1] ?? "")
    }
    // Opens the system's dialog, as a click on the button does.
    function open(): void { dialog.open() }
    // Forgets the files chosen.
    function clear(): void { picked = [] }

    implicitWidth: 320
    spacing: 6
    opacity: enabled ? 1 : 0.5

    C.FileDialog {
        id: dialog
        title: input.title.length > 0 ? input.title : input.label
        fileMode: input.multiple ? C.FileDialog.OpenFiles : C.FileDialog.OpenFile
        nameFilters: input.nameFilters
        onAccepted: {
            input.picked = input.multiple ? selectedFiles.map((f: string) => f) : [String(selectedFile)]
            fadeIn.restart()
            input.chosen()
        }
    }

    Text {
        visible: input.label.length > 0
        text: input.label
        color: Look.baseContent
        font.size: L.fontSize(input.size)
        font.weight: Font.Medium
        Accessible.ignored: true
    }

    Rectangle {
        id: frame
        width: input.width
        height: L.fieldHeight(input.size)
        radius: input.radius
        fill: input.ground
        border.width: Math.max(Look.border, 1)
        border.color: input.invalid ? Look.ink("error", 3) : input.line

        Button {
            id: choose
            objectName: input.objectName.length > 0 ? `${input.objectName}-button` : ""
            // Inside the frame's edge, which goes all the way round.
            x: frame.border.width
            y: frame.border.width
            height: parent.height - 2 * frame.border.width
            text: input.action
            color: input.color
            variant: "solid"
            size: input.size
            joint: "first"
            enabled: input.enabled
            onClicked: dialog.open()
            Accessible.name: input.label.length > 0 ? input.label : input.action
            Accessible.description: [input.fileName.length > 0 ? input.fileName : t`No file chosen`,
                input.invalid ? input.error : input.hint].filter((s: string) => s.length > 0).join(". ")
        }
        Text {
            id: name
            anchors.left: choose.right
            anchors.right: parent.right
            anchors.leftMargin: input.padding
            anchors.rightMargin: input.padding
            anchors.verticalCenter: parent.verticalCenter
            text: input.fileName.length > 0 ? input.fileName : t`No file chosen`
            color: input.fileName.length > 0 ? input.ink : input.muted
            font.family: input.font.family
            font.pixelSize: input.font.pixelSize
            font.weight: input.font.weight
            font.italic: input.font.italic
            elide: Text.ElideMiddle
            Accessible.ignored: true
            NumberAnimation on opacity {
                id: fadeIn
                running: false
                from: 0
                to: 1
                duration: Motion.enterSmall
                easing.type: Easing.OutCubic
            }
        }
    }

    Text {
        visible: input.invalid || input.hint.length > 0
        width: input.width
        text: input.invalid ? input.error : input.hint
        color: input.invalid ? Look.ink("error", 4.5) : Look.muted
        font.size: L.fontSize(input.size) - 1
        wrap: Text.WordWrap
        Accessible.ignored: true
    }
}
