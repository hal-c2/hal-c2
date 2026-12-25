import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Terminal: one status line on top that reads as a prompt, in the thread's
// checkout: project, branch and what it carries, then how many agents work,
// need you and failed, and the model. The prompt's mark takes the colour of
// the worst of them, as a shell's does after a command that failed. Sharp
// corners, mono type and nothing that slides.
// Built for a tiling desktop such as Omarchy, where the bar has the clock
// and windows have no buttons; the flags below add them back for a
// floating one. `vp run theme:qt` writes a theme.json in the colours of
// whatever terminal you run it from; the one next to this file is Tokyo
// Night through that generator.
ShellWindow {
    id: root

    property bool showClock: false
    property bool showWindowControls: false
    // The sixteen ANSI slots as a chip, to check what the theme carries.
    property bool showSwatches: false

    readonly property var composerState: Shell.state.composer ?? null
    readonly property var workspace: Shell.state.workspace ?? null
    readonly property var git: workspace?.git ?? null
    readonly property color canvas: Theme.palette.color("canvas", "#1a1b26")
    readonly property color chrome: Theme.palette.color("chrome", "#14151e")
    readonly property color ink: Theme.palette.color("text", "#c0caf5")
    readonly property color dim: Theme.palette.color("secondaryLabel", "#a9b1d6")
    readonly property color line: Theme.palette.color("border", "#3d4461")
    // Under Increase Contrast the rules between the bands are drawn in full.
    readonly property bool moreContrast: Qt.styleHints.accessibility.contrastPreference === Qt.HighContrast
    readonly property color rule: moreContrast ? Qt.alpha(dim, 1) : line
    // The ANSI slots land in the theme when it came from a terminal; a hand-
    // written theme falls back to its semantic colours.
    readonly property color blue: Theme.palette.color("ansiBlue", Theme.palette.color("accent", "#7aa2f7"))
    readonly property color cyan: Theme.palette.color("ansiCyan", Theme.palette.color("info", "#7dcfff"))
    readonly property color green: Theme.palette.color("ansiGreen", Theme.palette.color("update", "#9ece6a"))
    readonly property color yellow: Theme.palette.color("ansiYellow", Theme.palette.color("warning", "#e0af68"))
    readonly property color red: Theme.palette.color("ansiRed", Theme.palette.color("error", "#f7768e"))
    readonly property color magenta: Theme.palette.color("ansiMagenta", Theme.palette.color("accent", "#bb9af7"))
    readonly property var swatches: [Theme.palette.color("ansiBlack", Theme.palette.color("surfaceRaised", "#2e3247")), Theme.palette.color("ansiRed", Theme.palette.color("error", "#f7768e")), Theme.palette.color("ansiGreen", Theme.palette.color("update", "#9ece6a")), Theme.palette.color("ansiYellow", Theme.palette.color("warning", "#e0af68")), Theme.palette.color("ansiBlue", Theme.palette.color("accent", "#7aa2f7")), Theme.palette.color("ansiMagenta", Theme.palette.color("accentSurface", "#374465")), Theme.palette.color("ansiCyan", Theme.palette.color("info", "#7dcfff")), Theme.palette.color("ansiWhite", Theme.palette.color("textMuted", "#757b98")), Theme.palette.color("ansiBrightBlack", Theme.palette.color("border", "#31364e")), Theme.palette.color("ansiBrightRed", Theme.palette.color("errorForeground", "#f7768e")), Theme.palette.color("ansiBrightGreen", Theme.palette.color("updateForeground", "#9ece6a")), Theme.palette.color("ansiBrightYellow", Theme.palette.color("warningForeground", "#e0af68")), Theme.palette.color("ansiBrightBlue", Theme.palette.color("focus", "#7aa2f7")), Theme.palette.color("ansiBrightMagenta", Theme.palette.color("accent", "#bb9af7")), Theme.palette.color("ansiBrightCyan", Theme.palette.color("info", "#7dcfff")), Theme.palette.color("ansiBrightWhite", Theme.palette.color("text", "#c0caf5"))]

    property date now: new Date()
    // On macOS the content reaches under the title bar and AppKit keeps the
    // traffic lights, centred in its strip at the window's top left: the
    // status line is that strip, as tall as it, so the lights and its text
    // share a centre, and starts clear of them.
    readonly property bool underTitleBar: frame.SafeArea.margins.top > 0
    readonly property real lightsInset: underTitleBar ? 80 : Theme.space.md
    // A line with less room than this many characters gives the counts as
    // their icon and number, so the project and branch keep theirs.
    readonly property bool tight: width < 75 * Theme.type.meta.size
    // A page an MC plugin added is showing: it takes the place of the thread.
    readonly property bool pluginTab: (root.route?.tab ?? "threads") !== "threads" && !root.settingsActive

    width: 1360
    height: 860
    flags: Qt.platform.os === "osx" ? Qt.Window | Qt.ExpandedClientAreaHint | Qt.NoTitleBarBackgroundHint : Theme.frameless ? Qt.Window | Qt.FramelessWindowHint : Qt.Window

    // The clock ticks only while it is shown and the window can be seen,
    // and catches up as it starts.
    Timer {
        objectName: "statusClock"
        interval: 1000
        running: root.showClock && root.visible && root.visibility !== Window.Minimized
        repeat: true
        triggeredOnStart: true
        onTriggered: root.now = new Date()
    }

    // A piece of the status line. It is read as its text unless it says
    // otherwise; the pieces that only decorate are left out.
    component Segment: Text {
        // A branch's name can read as markup.
        textFormat: Text.PlainText
        color: root.dim
        font.family: Theme.fontMono
        font.pixelSize: Theme.type.meta.size
        verticalAlignment: Text.AlignVCenter
        Layout.fillHeight: true
        Accessible.role: Accessible.StaticText
        Accessible.name: text
    }

    // A solid powerline block: palette colour behind bold chrome-coloured text.
    component Block: Rectangle {
        property alias text: label.text

        Layout.fillHeight: true
        implicitWidth: label.implicitWidth + 2 * Theme.space.md
        color: root.yellow
        // Read as the block, once: its label is not read again.
        Accessible.role: Accessible.StaticText
        Accessible.name: text

        Segment {
            id: label

            anchors.top: parent.top
            anchors.bottom: parent.bottom
            // The block's own width, before its row rounds it up.
            width: parent.implicitWidth
            horizontalAlignment: Text.AlignHCenter
            color: root.chrome
            font.bold: true
            Accessible.ignored: true
        }
    }

    ColumnLayout {
        id: frame

        anchors.fill: parent
        spacing: 0

        // Status line: the wordmark as the app draws it, then a prompt.
        Rectangle {
            id: statusLine

            objectName: "statusLine"
            Layout.fillWidth: true
            Layout.preferredHeight: root.underTitleBar ? frame.SafeArea.margins.top : 34
            color: root.chrome
            // The window's title bar: it moves and maximizes the window, and
            // holds the segments a screen reader reads.
            Accessible.role: Accessible.TitleBar
            Accessible.name: qsTr("Status line")

            DragHandler {
                target: null
                onActiveChanged: if (active)
                    root.startSystemMove()
            }

            TapHandler {
                // TODO(hal-c2/ljos-ui#1288): on macOS, what the user set for a
                // title bar's double-click.
                // ljos-allow(focus-pointer-only): a double click on the status line is the pointer's shortcut for maximizing, which the desktop's own window shortcuts do from the keyboard
                onDoubleTapped: root.visibility === Window.Maximized ? root.showNormal() : root.showMaximized()
            }

            RowLayout {
                anchors.fill: parent
                spacing: 0

                HalC2Wordmark {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.leftMargin: root.lightsInset
                    // Sized as the sidebar's brand is: an outline has no
                    // weight, and its size is its capitals' height.
                    size: Theme.type.caption.size
                    // "DEV" after C2 in a development shell (StageController).
                    dev: Shell.state.stage?.artwork === "dev"
                }

                // Any other stage the build is marked with, as a pill.
                StagePill {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.leftMargin: Theme.space.sm
                    visible: !!Shell.state.stage?.pill || Shell.state.stage?.artwork === "nightly"
                }

                // Red while an agent has failed, yellow while one needs you,
                // green otherwise. The counts at the end say the same in words.
                Segment {
                    objectName: "promptMark"
                    Layout.leftMargin: Theme.space.md
                    text: "❯"
                    color: tally.failed > 0 ? root.red : tally.needsYou > 0 ? root.yellow : root.green
                    font.bold: true
                    Accessible.ignored: true
                }

                // The prompt, as a shell's would read in the thread's
                // checkout: project, branch, and what the branch carries. In
                // a narrow window the names elide; the marks never do.
                Segment {
                    Layout.leftMargin: Theme.space.sm
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.min(Math.ceil(implicitWidth), 220)
                    visible: text.length > 0
                    color: root.blue
                    font.bold: true
                    elide: Text.ElideRight
                    text: root.workspace?.projectTitle ?? ""
                    Accessible.name: qsTr("Project %1").arg(text)
                }

                Segment {
                    Layout.leftMargin: Theme.space.sm
                    visible: branchName.visible
                    text: qsTr("on")
                    Accessible.ignored: true
                }

                ShellIcon {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.leftMargin: Theme.space.sm
                    visible: branchName.visible
                    name: "git-branch"
                    size: Theme.icon.sm
                    color: root.magenta
                }

                // The branch is read with what it carries, as one: "Branch
                // main, 3 changes, 2 ahead, against origin/main".
                Segment {
                    id: branchName

                    objectName: "branchName"

                    readonly property int changes: root.git?.hasWorkingTreeChanges === true ? Math.max(1, root.git.changedFiles ?? 0) : 0
                    readonly property int ahead: root.git?.hasUpstream === true ? root.git.aheadCount : 0
                    readonly property int behind: root.git?.hasUpstream === true ? root.git.behindCount : 0
                    // What they are counted against, when the MC names it.
                    readonly property string upstream: ahead > 0 || behind > 0 ? root.git?.upstreamRef ?? "" : ""

                    Layout.leftMargin: Theme.space.xs
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.min(Math.ceil(implicitWidth), 260)
                    visible: text.length > 0
                    color: root.magenta
                    elide: Text.ElideMiddle
                    text: root.workspace?.branch ?? ""
                    Accessible.name: [qsTr("Branch %1").arg(text), changes === 1 ? qsTr("1 change") : changes > 1 ? qsTr("%1 changes").arg(changes) : "", ahead > 0 ? qsTr("%1 ahead").arg(ahead) : "", behind > 0 ? qsTr("%1 behind").arg(behind) : "", upstream.length > 0 ? qsTr("against %1").arg(upstream) : ""].filter(part => part.length > 0).join(", ")
                }

                // Uncommitted changes, then how far the branch is from its
                // upstream, starship's way, each with its count.
                Segment {
                    Layout.leftMargin: Theme.space.sm
                    visible: branchName.changes > 0
                    color: root.yellow
                    text: "*" + branchName.changes
                    Accessible.ignored: true
                }

                Segment {
                    Layout.leftMargin: Theme.space.sm
                    visible: branchName.ahead > 0 || branchName.behind > 0
                    color: root.cyan
                    text: [branchName.ahead > 0 ? "↑" + branchName.ahead : "", branchName.behind > 0 ? "↓" + branchName.behind : ""].filter(part => part.length > 0).join(" ")
                    Accessible.ignored: true
                }

                Segment {
                    objectName: "upstreamName"
                    Layout.leftMargin: 6
                    Layout.maximumWidth: 180
                    visible: text.length > 0
                    elide: Text.ElideMiddle
                    text: branchName.upstream
                    Accessible.ignored: true
                }

                Item {
                    Layout.fillWidth: true
                }

                // The connection while it is not live: its icon and word in
                // its state's colour; click it for what can be done.
                ConnectionNotice {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.rightMargin: Theme.space.sm
                    flat: true
                    font.family: Theme.fontMono
                    font.pixelSize: Theme.type.meta.size
                    font.bold: true
                }

                // How many agents work, need you and failed, across every
                // project. Click one that needs you or failed to go to it.
                AgentTally {
                    id: tally

                    Layout.rightMargin: Theme.space.sm
                    compact: root.tight
                    font.family: Theme.fontMono
                    font.pixelSize: Theme.type.meta.size
                }

                Segment {
                    Layout.rightMargin: Theme.space.md
                    Layout.fillWidth: true
                    Layout.maximumWidth: Math.min(Math.ceil(implicitWidth), 220)
                    elide: Text.ElideRight
                    visible: text.length > 0
                    color: root.magenta
                    font.bold: true
                    text: root.composerState && root.composerState.selectedModel ? root.composerState.selectedModel : ""
                    Accessible.name: qsTr("Model %1").arg(text)
                }

                // The sixteen slots as a chip: normal row over bright row.
                Grid {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.rightMargin: Theme.space.md
                    visible: root.showSwatches
                    Accessible.ignored: true
                    columns: 8
                    spacing: Theme.space.xxs

                    Repeater {
                        model: root.swatches

                        Rectangle {
                            required property color modelData

                            width: 8
                            height: 8
                            color: modelData
                        }
                    }
                }

                Segment {
                    Layout.rightMargin: Theme.space.md
                    visible: root.showClock
                    text: Qt.formatDateTime(root.now, "ddd dd MMM")
                    Accessible.name: Qt.formatDate(root.now, "dddd d MMMM")
                }

                Block {
                    visible: root.showClock
                    text: Qt.formatDateTime(root.now, "HH:mm:ss")
                    Accessible.name: Qt.formatTime(root.now, "HH:mm")
                }

                WindowControls {
                    Layout.alignment: Qt.AlignVCenter
                    Layout.leftMargin: Theme.space.sm
                    visible: root.showWindowControls
                    window: root
                    buttonWidth: 32
                    buttonHeight: 26
                }
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: 1
            color: root.rule
        }

        // Threads, then a tab per page an MC plugin adds; hidden while there are
        // none. The status line above stays the window's drag handle.
        ShellTabs {
            Layout.fillWidth: true
            visible: pages.length > 0 && !root.settingsActive
            windowControls: false
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true
            color: root.canvas

            RowLayout {
                id: columns

                anchors.fill: parent
                spacing: 0

                Sidebar {
                    id: sidebar

                    showStage: false

                    Layout.preferredWidth: root.sidebarCollapsed ? 0 : implicitWidth
                    Layout.minimumWidth: 0
                    Layout.fillHeight: true
                    // There or not, as a pane of a tiling desktop is.
                    visible: !root.settingsActive && !root.sidebarCollapsed
                }

                SettingsNav {
                    Layout.preferredWidth: sidebar.implicitWidth
                    Layout.fillHeight: true
                    visible: root.settingsActive
                }

                Rectangle {
                    Layout.preferredWidth: 1
                    Layout.fillHeight: true
                    color: root.rule
                }

                ColumnLayout {
                    id: thread

                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    // The thread keeps room of its own (DefaultLayout's
                    // threadMinimumWidth); the right panel gives way instead.
                    Layout.minimumWidth: 360
                    visible: !root.pluginTab
                    spacing: 0

                    Workspace {
                        id: header

                        Layout.fillWidth: true
                        visible: ready
                        sidebarToggle: root.sidebarCollapsed
                        panelToggle: rightPanel.available ? rightPanel.open : null
                    }

                    SettingsHost {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        section: root.settingsSection
                        visible: root.settingsActive
                    }

                    // The route's centre: a thread, draft, home, pull requests or usage.
                    CentreHost {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        kind: root.route?.kind ?? ""
                        visible: !root.settingsActive
                    }

                    Composer {
                        Layout.fillWidth: true
                        visible: ready && !root.settingsActive
                    }

                    TerminalDrawer {
                        Layout.fillWidth: true
                    }
                }

                PluginPages {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    visible: root.pluginTab
                }

                RightPanel {
                    id: rightPanel

                    Layout.fillHeight: true
                    Layout.preferredWidth: implicitWidth
                    // What the thread leaves it, so a narrower window or a
                    // wider drag takes no room from the thread.
                    maximumWidth: Math.max(minimumWidth, columns.width - thread.x - thread.Layout.minimumWidth)
                    ownToggle: false
                    visible: available && !root.pluginTab
                }
            }
        }
    }

    // At the top right, where a tiling desktop's own notices come, under the
    // thread's header so none covers a control.
    Notifications {
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.topMargin: statusLine.height + header.implicitHeight + Theme.space.md
        anchors.rightMargin: Theme.space.md
        maximumHeight: parent.height - anchors.topMargin - Theme.space.md
    }
}
