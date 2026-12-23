import QtQuick
import HalC2.Shell

// A window layout in small, in the colours the app has now: where its bars,
// lists and panels stand. `layout` is an id of `shellLayouts`; one's own shell
// can be anything, so it is drawn as its file. Plain rectangles that never
// move, as ThemePicture's.
Rectangle {
    id: picture

    property string layout: ""
    // The drawing is laid out 160 wide and scaled to the width it is given, on
    // whole pixels (`px`): a mark this small is ragged between them.
    readonly property real unit: width / 160
    readonly property color ink: Theme.palette.color("ink", "#e4e4e7")
    readonly property color quiet: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color line: Theme.palette.color("border", "#27272a")
    readonly property color canvas: Theme.palette.color("canvas", "#0b0b0d")
    readonly property color sidebar: Theme.palette.color("sidebar", "#09090b")
    readonly property color surface: Theme.palette.color("surface", "#18181b")
    readonly property color accent: Theme.palette.color("accent", "#2563eb")

    implicitWidth: 160
    implicitHeight: Math.round(width * 0.625)
    radius: Theme.radiusSm
    color: layout === "dashboard" ? sidebar : canvas
    clip: true
    Accessible.ignored: true

    function px(length) {
        return length === 0 ? 0 : Math.max(1, Math.round(length * unit));
    }

    // A bar, a pane or a line of text, placed in the drawing's units.
    component Block: Rectangle {
        property real atX: 0
        property real atY: 0
        property real wide: 0
        property real tall: 3
        property real round: 1.5

        x: picture.px(atX)
        y: picture.px(atY)
        width: picture.px(wide)
        height: picture.px(tall)
        radius: picture.px(round)
        color: picture.quiet
    }

    // Threads, one of them open.
    component ThreadList: Item {
        id: list

        property real atX: 0
        property real atY: 0
        property real wide: 40
        property real corner: 3

        x: picture.px(atX)
        y: picture.px(atY)

        Block {
            wide: list.wide
            tall: 13
            round: list.corner
            color: Theme.palette.color("selectedContentBackground", "#27272a")
        }
        Repeater {
            model: [0.7, 0.8, 0.55, 0.65]

            delegate: Block {
                required property int index
                required property real modelData

                atX: 5
                atY: 5 + 15 * index
                wide: (list.wide - 10) * modelData
                color: index === 0 ? Theme.palette.color("selectedText", "#e4e4e7") : picture.quiet
            }
        }
    }

    // The conversation over its composer.
    component Conversation: Item {
        id: talk

        property real atX: 0
        property real atY: 0
        property real wide: 80
        property real tall: 80
        property real corner: 4

        x: picture.px(atX)
        y: picture.px(atY)

        Repeater {
            model: [0.9, 0.75, 0.5]

            delegate: Block {
                required property int index
                required property real modelData

                atY: 9 * index
                wide: talk.wide * modelData
                color: picture.ink
            }
        }
        Block {
            atY: talk.tall - 17
            wide: talk.wide
            tall: 17
            round: talk.corner
            color: picture.surface
            border.color: Theme.palette.color("borderStrong", "#52525b")
        }
        Block {
            atX: talk.wide - 13
            atY: talk.tall - 13
            wide: 9
            tall: 9
            round: Math.min(talk.corner, 4.5)
            color: picture.accent
        }
    }

    Component {
        id: builtInPicture

        // Threads, the conversation, and its tools at the side.
        Item {
            Block {
                wide: 44
                tall: 100
                round: 0
                topLeftRadius: picture.radius
                bottomLeftRadius: picture.radius
                color: picture.sidebar
            }
            Block {
                atX: 44
                wide: 0.8
                tall: 100
                round: 0
                color: picture.line
            }
            ThreadList {
                atX: 4
                atY: 18
                wide: 36
            }
            Block {
                atX: 5
                atY: 7
                wide: 18
            }
            Block {
                atX: 52
                atY: 7
                wide: 28
            }
            Conversation {
                atX: 52
                atY: 22
                wide: 58
                tall: 71
            }
            Block {
                atX: 118
                wide: 0.8
                tall: 100
                round: 0
                color: picture.line
            }
            Block {
                atX: 118
                atY: 16
                wide: 42
                tall: 0.8
                round: 0
                color: picture.line
            }
            Repeater {
                model: 3

                delegate: Block {
                    required property int index

                    atX: 124 + 10 * index
                    atY: 7
                    wide: 7
                    color: index === 0 ? picture.ink : picture.quiet
                }
            }
            Repeater {
                model: [26, 30, 18, 24, 12]

                delegate: Block {
                    required property int index
                    required property int modelData

                    atX: 124
                    atY: 23 + 8 * index
                    wide: modelData
                    tall: 2
                }
            }
        }
    }

    Component {
        id: minimalPicture

        // One bar over everything, and nothing but threads and the talk.
        Item {
            Block {
                wide: 160
                tall: 13
                round: 0
                topLeftRadius: picture.radius
                topRightRadius: picture.radius
                color: Theme.palette.color("chrome", "#18181b")
            }
            Block {
                atX: 68
                atY: 5
                wide: 24
                color: picture.ink
            }
            Block {
                atY: 13
                wide: 44
                tall: 87
                round: 0
                bottomLeftRadius: picture.radius
                color: picture.sidebar
            }
            Block {
                atY: 13
                wide: 160
                tall: 0.8
                round: 0
                color: picture.line
            }
            ThreadList {
                atX: 4
                atY: 19
                wide: 36
            }
            Conversation {
                atX: 58
                atY: 26
                wide: 88
                tall: 67
            }
        }
    }

    Component {
        id: terminalPicture

        // A status line of segments, and no round corner anywhere.
        Item {
            Block {
                wide: 160
                tall: 12
                round: 0
                topLeftRadius: picture.radius
                topRightRadius: picture.radius
                color: Theme.palette.color("chrome", "#18181b")
            }
            Block {
                wide: 20
                tall: 12
                round: 0
                topLeftRadius: picture.radius
                color: picture.accent
            }
            Repeater {
                model: [[25, 22], [51, 14], [118, 12], [134, 21]]

                delegate: Block {
                    required property int index
                    required property var modelData

                    atX: modelData[0]
                    atY: 4.5
                    wide: modelData[1]
                    round: 0
                    color: index === 0 ? picture.ink : picture.quiet
                }
            }
            Block {
                atX: 48
                atY: 12
                wide: 0.8
                tall: 88
                round: 0
                color: picture.line
            }
            Block {
                atY: 12
                wide: 160
                tall: 0.8
                round: 0
                color: picture.line
            }
            ThreadList {
                atY: 13
                wide: 48
                corner: 0
            }
            Conversation {
                atX: 56
                atY: 22
                wide: 97
                tall: 71
                corner: 0
            }
        }
    }

    Component {
        id: dashboardPicture

        // Cards with air between them: a bar, a rail, and widgets in a
        // drawer over the conversation.
        Item {
            Repeater {
                model: [[5, 5, 150, 13], [5, 22, 13, 73], [22, 22, 36, 73], [62, 22, 93, 73]]

                delegate: Block {
                    required property var modelData

                    atX: modelData[0]
                    atY: modelData[1]
                    wide: modelData[2]
                    tall: modelData[3]
                    round: 4
                    color: picture.canvas
                    border.color: picture.line
                }
            }
            Block {
                atX: 11
                atY: 10
                wide: 22
                color: picture.ink
            }
            Repeater {
                model: 4

                delegate: Block {
                    required property int index

                    atX: 8.5
                    atY: 27 + 11 * index
                    wide: 6
                    tall: 6
                    round: 2
                    color: index === 0 ? picture.accent : picture.quiet
                }
            }
            ThreadList {
                atX: 25
                atY: 26
                wide: 30
            }
            Repeater {
                model: [[68, 28, 24, 24], [96, 28, 53, 24], [68, 56, 38, 32], [110, 56, 39, 32]]

                delegate: Block {
                    required property var modelData

                    atX: modelData[0]
                    atY: modelData[1]
                    wide: modelData[2]
                    tall: modelData[3]
                    round: 4
                    color: picture.surface
                    border.color: Theme.palette.color("borderStrong", "#52525b")
                }
            }
            Block {
                atX: 73
                atY: 34
                wide: 14
                tall: 12
                round: 2
                color: picture.accent
            }
            Repeater {
                model: [[102, 35, 30, 3], [102, 42, 20, 3]]

                delegate: Block {
                    required property var modelData

                    atX: modelData[0]
                    atY: modelData[1]
                    wide: modelData[2]
                    tall: modelData[3]
                }
            }
            Repeater {
                model: [8, 15, 11, 19]

                delegate: Block {
                    required property int index
                    required property int modelData

                    atX: 74 + 7 * index
                    atY: 83 - modelData
                    wide: 4
                    tall: modelData
                    round: 1
                    color: picture.ink
                }
            }
            // The cat's place.
            Block {
                atX: 121
                atY: 68
                wide: 17
                tall: 13
                round: 6.5
            }
        }
    }

    Component {
        id: foldersPicture

        // Threads, then the folder's tree, then the conversation.
        Item {
            Block {
                wide: 78
                tall: 100
                round: 0
                topLeftRadius: picture.radius
                bottomLeftRadius: picture.radius
                color: picture.sidebar
            }
            Repeater {
                model: [38, 78]

                delegate: Block {
                    required property int modelData

                    atX: modelData
                    wide: 0.8
                    tall: 100
                    round: 0
                    color: picture.line
                }
            }
            Block {
                atX: 5
                atY: 7
                wide: 16
            }
            ThreadList {
                atX: 3
                atY: 18
                wide: 32
            }
            Block {
                atX: 43
                atY: 7
                wide: 22
                color: picture.ink
            }
            Repeater {
                model: [[0, 18], [5, 20], [10, 14], [10, 12], [5, 17], [0, 22], [0, 15]]

                delegate: Item {
                    id: entry

                    required property int index
                    required property var modelData

                    Block {
                        atX: 43 + entry.modelData[0]
                        atY: 19.5 + 10 * entry.index
                        wide: 4
                        tall: 4
                        round: 1
                        color: entry.index === 2 ? picture.accent : picture.quiet
                    }
                    Block {
                        atX: 49 + entry.modelData[0]
                        atY: 20 + 10 * entry.index
                        wide: Math.min(entry.modelData[1], 27 - entry.modelData[0])
                        color: entry.index === 2 ? picture.ink : picture.quiet
                    }
                }
            }
            Conversation {
                atX: 86
                atY: 22
                wide: 67
                tall: 71
            }
        }
    }

    Component {
        id: glassPicture

        // Panes that float in the window, under a toolbar with no bar.
        Item {
            Block {
                atX: 5
                atY: 5
                wide: 44
                tall: 90
                round: 8
                color: picture.surface
                border.color: Theme.palette.color("borderStrong", "#52525b")
            }
            Repeater {
                model: 3

                delegate: Block {
                    required property int index

                    atX: 11 + 6 * index
                    atY: 11
                    wide: 4
                    tall: 4
                    round: 2
                }
            }
            ThreadList {
                atX: 9
                atY: 23
                wide: 36
                corner: 5
            }
            Repeater {
                model: [[56, 14], [128, 12], [143, 12]]

                delegate: Block {
                    required property var modelData

                    atX: modelData[0]
                    atY: 6
                    wide: modelData[1]
                    tall: 12
                    round: 6
                    color: picture.surface
                    border.color: Theme.palette.color("borderStrong", "#52525b")
                }
            }
            Block {
                atX: 76
                atY: 10.5
                wide: 30
                color: picture.ink
            }
            Conversation {
                atX: 62
                atY: 29
                wide: 86
                tall: 64
                corner: 8
            }
        }
    }

    Component {
        id: ownPicture

        Item {
            ShellIcon {
                anchors.centerIn: parent
                name: "file-text"
                size: picture.px(34)
                color: picture.quiet
            }
        }
    }

    Loader {
        anchors.fill: parent
        sourceComponent: picture.layout === "yours" ? ownPicture
            : picture.layout === "minimal" ? minimalPicture
            : picture.layout === "terminal" ? terminalPicture
            : picture.layout === "dashboard" ? dashboardPicture
            : picture.layout === "folders" ? foldersPicture
            : picture.layout === "glass" ? glassPicture
            : builtInPicture
    }

    // Over everything, so the edge is whole.
    Rectangle {
        anchors.fill: parent
        radius: picture.radius
        color: "transparent"
        border.color: picture.line
    }
}
