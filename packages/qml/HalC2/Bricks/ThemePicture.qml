import QtQuick
import HalC2.Shell

// The app in small, in a theme's own colours: the sidebar with a thread at
// work, one waiting and one at rest, then a message, its answer and the
// composer. `colors` maps the roles it draws to colours (`pictures` of
// Themes). It is plain rectangles that never move, so a page can hold many.
Rectangle {
    id: picture

    property var colors: ({})
    // The drawing is laid out 160 wide and scaled to the width it is given.
    readonly property real unit: width / 160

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
        height: 3 * picture.unit
        radius: height / 2
    }

    // A thread's row: what is drawn in it says its state.
    component ThreadRow: Rectangle {
        id: row

        property bool selected: false
        property real title: 26

        x: 4 * picture.unit
        width: 48 * picture.unit
        height: 16 * picture.unit
        radius: 3 * picture.unit
        color: selected ? picture.role("selectedContentBackground") : "transparent"

        Line {
            x: 15 * picture.unit
            y: 4 * picture.unit
            width: row.title * picture.unit
            color: picture.role(row.selected ? "selectedText" : "ink")
        }
        Line {
            x: 15 * picture.unit
            y: 10 * picture.unit
            width: 16 * picture.unit
            height: 2 * picture.unit
            color: picture.role(row.selected ? "selectedText" : "inkTertiary")
            opacity: row.selected ? 0.7 : 1
        }
    }

    Rectangle {
        width: 56 * picture.unit
        height: parent.height
        topLeftRadius: picture.radius
        bottomLeftRadius: picture.radius
        color: picture.role("sidebar")
    }
    Rectangle {
        x: 56 * picture.unit
        width: 1
        height: parent.height
        color: picture.role("sidebarBorder")
    }

    Line {
        x: 8 * picture.unit
        y: 9 * picture.unit
        width: 20 * picture.unit
        color: picture.role("inkTertiary")
    }

    // At work: the open thread.
    ThreadRow {
        y: 18 * picture.unit
        selected: true

        Rectangle {
            objectName: "working"
            x: 4 * picture.unit
            y: 4.5 * picture.unit
            width: 7 * picture.unit
            height: width
            radius: width / 2
            color: "transparent"
            border.width: 1.5 * picture.unit
            border.color: picture.role("info")
        }
    }

    // Waiting.
    ThreadRow {
        y: 36 * picture.unit
        title: 30

        Repeater {
            model: 2

            delegate: Rectangle {
                required property int index

                x: (5 + 3.5 * index) * picture.unit
                y: 5 * picture.unit
                width: 1.5 * picture.unit
                height: 6 * picture.unit
                color: picture.role("inkTertiary")
            }
        }
    }

    // At rest.
    ThreadRow {
        y: 54 * picture.unit
        title: 22
    }

    // What was asked, and the answer.
    Rectangle {
        x: 100 * picture.unit
        y: 9 * picture.unit
        width: 52 * picture.unit
        height: 14 * picture.unit
        radius: 4 * picture.unit
        color: picture.role("messageSurface")

        Line {
            x: 6 * picture.unit
            y: 5.5 * picture.unit
            width: 40 * picture.unit
            color: picture.role("messageForeground")
        }
    }
    Repeater {
        model: [78, 70, 44]

        delegate: Line {
            required property int modelData
            required property int index

            x: 65 * picture.unit
            y: (32 + 8 * index) * picture.unit
            width: modelData * picture.unit
            color: picture.role("ink")
        }
    }

    Rectangle {
        x: 64 * picture.unit
        y: 72 * picture.unit
        width: 88 * picture.unit
        height: 20 * picture.unit
        radius: 5 * picture.unit
        color: picture.role("surface")
        border.color: picture.role("borderStrong")

        Line {
            x: 7 * picture.unit
            y: 8.5 * picture.unit
            width: 34 * picture.unit
            color: picture.role("inkTertiary")
        }
        Rectangle {
            x: 71 * picture.unit
            y: 4 * picture.unit
            width: 12 * picture.unit
            height: width
            radius: width / 2
            color: picture.role("accent")

            Rectangle {
                anchors.centerIn: parent
                width: 4 * picture.unit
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
