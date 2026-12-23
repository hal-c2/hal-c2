import QtQuick
import HalC2.Shell

// The app in small, in a theme's own colours: the sidebar with a thread at
// work, one waiting and one at rest, then a message, its answer and the
// composer. `colors` maps the roles it draws to colours (`pictures` of
// Themes). It is plain rectangles that never move, so a page can hold many.
Rectangle {
    id: picture

    property var colors: ({})
    // The drawing is laid out 160 wide and scaled to the width it is given, on
    // whole pixels (`px`): a mark this small is ragged between them.
    readonly property real unit: width / 160

    function px(length) {
        return length === 0 ? 0 : Math.max(1, Math.round(length * unit));
    }

    function role(name) {
        return colors[name] ?? "transparent";
    }

    implicitWidth: 160
    implicitHeight: Math.round(width * 0.625)
    radius: Theme.radiusSm
    color: role("canvas")
    clip: true
    Accessible.ignored: true

    // A line of text.
    component Line: Rectangle {
        height: picture.px(3)
        radius: height / 2
    }

    // A thread's row: what is drawn in it says its state.
    component ThreadRow: Rectangle {
        id: row

        property bool selected: false
        property real title: 26

        x: picture.px(4)
        width: picture.px(48)
        height: picture.px(16)
        radius: picture.px(3)
        color: selected ? picture.role("selectedContentBackground") : "transparent"

        Line {
            x: picture.px(15)
            y: picture.px(4)
            width: picture.px(row.title)
            color: picture.role(row.selected ? "selectedText" : "ink")
        }
        Line {
            x: picture.px(15)
            y: picture.px(10)
            width: picture.px(16)
            height: picture.px(2)
            color: picture.role(row.selected ? "selectedText" : "inkTertiary")
            opacity: row.selected ? 0.7 : 1
        }
    }

    Rectangle {
        width: picture.px(56)
        height: parent.height
        topLeftRadius: picture.radius
        bottomLeftRadius: picture.radius
        color: picture.role("sidebar")
    }
    Rectangle {
        x: picture.px(56)
        width: 1
        height: parent.height
        color: picture.role("sidebarBorder")
    }

    Line {
        x: picture.px(8)
        y: picture.px(9)
        width: picture.px(20)
        color: picture.role("inkTertiary")
    }

    // At work: the open thread.
    ThreadRow {
        y: picture.px(18)
        selected: true

        Rectangle {
            objectName: "working"
            x: picture.px(4)
            y: picture.px(4.5)
            width: picture.px(7)
            height: width
            radius: width / 2
            color: "transparent"
            border.width: 1.5 * picture.unit
            border.color: picture.role("selectedText")
        }
    }

    // Waiting.
    ThreadRow {
        y: picture.px(36)
        title: 30

        Repeater {
            model: 2

            delegate: Rectangle {
                required property int index

                x: picture.px(5 + 3.5 * index)
                y: picture.px(5)
                width: picture.px(1.5)
                height: picture.px(6)
                color: picture.role("inkTertiary")
            }
        }
    }

    // At rest.
    ThreadRow {
        y: picture.px(54)
        title: 22
    }

    // What was asked, and the answer.
    Rectangle {
        x: picture.px(100)
        y: picture.px(9)
        width: picture.px(52)
        height: picture.px(14)
        radius: picture.px(4)
        color: picture.role("messageSurface")

        Line {
            x: picture.px(6)
            y: picture.px(5.5)
            width: picture.px(40)
            color: picture.role("messageForeground")
        }
    }
    Repeater {
        model: [78, 70, 44]

        delegate: Line {
            required property int modelData
            required property int index

            x: picture.px(65)
            y: picture.px(32 + 8 * index)
            width: picture.px(modelData)
            color: picture.role("ink")
        }
    }

    Rectangle {
        x: picture.px(64)
        y: picture.px(72)
        width: picture.px(88)
        height: picture.px(20)
        radius: picture.px(5)
        color: picture.role("surface")
        border.color: picture.role("borderStrong")

        Line {
            x: picture.px(7)
            y: picture.px(8.5)
            width: picture.px(34)
            color: picture.role("inkTertiary")
        }
        Rectangle {
            x: picture.px(71)
            y: picture.px(4)
            width: picture.px(12)
            height: width
            radius: width / 2
            color: picture.role("accent")

            Rectangle {
                anchors.centerIn: parent
                width: picture.px(4)
                height: width
                radius: picture.unit
                color: picture.role("accentForeground")
            }
        }
    }

    // Over everything, so the edge is whole.
    Rectangle {
        anchors.fill: parent
        radius: picture.radius
        color: "transparent"
        border.color: picture.role("border")
    }
}
