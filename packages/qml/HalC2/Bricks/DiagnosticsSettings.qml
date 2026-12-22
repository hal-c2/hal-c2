pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → Diagnostics: the
// processes this MC started, its resource history and recent trace
// failures, as DiagnosticsController publishes them
// (features/settings/diagnostics.feature).
SettingsPage {
    id: diagnostics

    readonly property var settings: Shell.state.diagnostics ?? null
    readonly property var processes: settings?.processes ?? ({})
    readonly property var history: settings?.history ?? ({})
    readonly property var traces: settings?.traces ?? ({})
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color danger: Theme.palette.color("errorForeground", "#ef4444")

    objectName: "diagnosticsSettings"
    title: qsTr("Diagnostics")

    // A figure's column, as wide as its heading at any text size.
    readonly property real figureWidth: Math.round(80 * Theme.type.meta.size / 12)
    // No room for a name beside four figures: each row says them under its
    // name, and the headings over the columns go.
    readonly property bool narrow: Pages.stacks(contentWidth, 4 * (figureWidth + Theme.space.md), Theme.type.body.size)
    readonly property var processFigures: [qsTr("CPU"), qsTr("Memory"), qsTr("PID"), qsTr("Type")]
    readonly property var historyFigures: [qsTr("Avg CPU"), qsTr("Peak CPU"), qsTr("Peak Memory"), qsTr("CPU Time")]

    component Heading: Item {
        property alias text: label.text
        default property alias trailing: extra.data

        Layout.fillWidth: true
        Layout.topMargin: Theme.space.md
        implicitWidth: headingCol.implicitWidth
        implicitHeight: headingCol.implicitHeight

        ColumnLayout {
            id: headingCol

            width: parent.width
            spacing: Theme.space.sm

            GridLayout {
                id: headingLine

                Layout.fillWidth: true
                columns: Pages.stacks(headingCol.width, extra.lineWidth, Theme.type.title.size) ? 1 : 2
                columnSpacing: Theme.space.sm
                rowSpacing: Theme.space.xs

                Label {
                    id: label
                    Layout.fillWidth: true
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                    wrapMode: Text.Wrap
                }

                SettingsControls {
                    id: extra
                    visible: lineWidth > 0
                    Layout.fillWidth: headingLine.columns === 1
                    Layout.preferredWidth: lineWidth
                }
            }

            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 1
                color: Theme.palette.color("border", "#27272a")
            }
        }
    }

    // A row of labelled figures.
    component Stats: Item {
        id: stats

        property var figures: []

        Layout.fillWidth: true
        implicitWidth: statsFlow.implicitWidth
        implicitHeight: statsFlow.implicitHeight

        Flow {
            id: statsFlow

            width: parent.width
            spacing: Theme.space.xl

            Repeater {
                model: stats.figures

                ColumnLayout {
                    id: figure

                    required property var modelData
                    spacing: Theme.space.xxs

                    Label {
                        text: figure.modelData[0]
                        color: Theme.palette.color("inkTertiary", "#a1a1aa")
                        font.pixelSize: Theme.type.caption.size
                    }

                    Label {
                        objectName: "stat:" + figure.modelData[0]
                        text: figure.modelData[1]
                        color: Theme.palette.color("ink", "#e4e4e7")
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.Medium
                    }
                }
            }
        }
    }

    component Failure: Label {
        property string message: ""

        Layout.fillWidth: true
        visible: message.length > 0
        text: message
        color: Theme.palette.color("errorForeground", "#ef4444")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    // Figures in columns, `figureWidth` each.
    component Figures: RowLayout {
        id: figures

        property var values: []
        property real figureWidth
        property color tint

        spacing: Theme.space.md

        Repeater {
            model: figures.values

            Label {
                required property var modelData

                Layout.preferredWidth: figures.figureWidth
                text: modelData
                elide: Text.ElideRight
                color: figures.tint
                font.pixelSize: Theme.type.meta.size
            }
        }
    }

    // The same figures in words, each after its heading.
    component FiguresInWords: Label {
        property var names: []
        property var values: []

        Layout.fillWidth: true
        text: values.map((value, index) => names[index] ? qsTr("%1 %2").arg(names[index]).arg(value) : value).join(" · ")
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    // A name, taking what is left beside its figures, or over them where the
    // page is `narrow`. An inline component cannot see the page: it is handed it.
    component Cells: GridLayout {
        id: row

        required property DiagnosticsSettings diagnostics
        property string name
        property var figures: []
        // The figures' headings, for a narrow page.
        property var names: []
        property bool header: false
        readonly property color tint: header ? Theme.palette.color("inkTertiary", "#a1a1aa") : Theme.palette.color("ink", "#e4e4e7")

        Layout.fillWidth: true
        columns: diagnostics.narrow ? 1 : 2
        columnSpacing: Theme.space.md
        rowSpacing: Theme.space.xxs

        Label {
            Layout.fillWidth: true
            text: row.name
            elide: row.diagnostics.narrow ? Text.ElideNone : Text.ElideRight
            wrapMode: row.diagnostics.narrow ? Text.Wrap : Text.NoWrap
            color: row.tint
            font.pixelSize: Theme.type.meta.size
        }

        Figures {
            visible: !row.diagnostics.narrow
            values: row.figures
            figureWidth: row.diagnostics.figureWidth
            tint: row.tint
        }

        FiguresInWords {
            visible: row.diagnostics.narrow
            names: row.names
            values: row.figures
        }
    }

    ShellButton {
        objectName: "diagnosticsRefresh"
        Layout.alignment: Qt.AlignRight
        text: qsTr("Refresh")
        iconName: "refresh-cw"
        enabled: !(diagnostics.processes.loading || diagnostics.history.loading || diagnostics.traces.loading)
        onClicked: Shell.dispatch("diagnostics.refresh")
    }

    Heading {
        text: qsTr("Live Processes")
    }

    Stats {
        figures: [[qsTr("Child Processes"), diagnostics.processes.count ?? "..."], [qsTr("CPU"), diagnostics.processes.cpu ?? "..."],
                  [qsTr("Memory"), diagnostics.processes.memory ?? "..."], [qsTr("Server PID"), diagnostics.processes.serverPid ?? "..."]]
    }

    Failure {
        message: diagnostics.processes.error ?? ""
    }

    Cells {
        diagnostics: diagnostics
        header: true
        visible: !diagnostics.narrow
        name: qsTr("Name")
        figures: diagnostics.processFigures.concat([""])
    }

    // The processes, grouped by what they are for; a group folds away.
    Repeater {
        model: diagnostics.processes.groups ?? [{ id: "", label: "", count: 0, collapsed: false, rows: diagnostics.processes.rows ?? [] }]

        ColumnLayout {
            id: group

            required property var modelData

            objectName: "processGroup:" + modelData.id
            Layout.fillWidth: true
            spacing: Theme.space.xs

            RowLayout {
                Layout.fillWidth: true
                visible: group.modelData.label.length > 0
                spacing: Theme.space.sm

                ShellButton {
                    objectName: "fold"
                    subtle: true
                    text: group.modelData.collapsed ? qsTr("Show") : qsTr("Hide")
                    Accessible.name: group.modelData.collapsed ? qsTr("Show %1 processes").arg(group.modelData.label) : qsTr("Hide %1 processes").arg(group.modelData.label)
                    onClicked: Shell.dispatch("diagnostics.group", { id: group.modelData.id })
                }

                Label {
                    objectName: "label"
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    text: qsTr("%1 (%2)").arg(group.modelData.label).arg(group.modelData.count)
                    color: diagnostics.foreground
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.DemiBold
                }
            }

            Repeater {
                model: group.modelData.collapsed ? [] : group.modelData.rows

                GridLayout {
                    id: process

                    required property var modelData

                    readonly property var figures: [modelData.cpu, modelData.memory, String(modelData.pid), modelData.type]

                    objectName: "process:" + modelData.pid
                    Layout.fillWidth: true
                    columns: diagnostics.narrow ? 1 : 3
                    columnSpacing: Theme.space.md
                    rowSpacing: Theme.space.xxs

                    Label {
                        Layout.fillWidth: true
                        Layout.leftMargin: 12 * process.modelData.depth
                        text: process.modelData.name
                        elide: diagnostics.narrow ? Text.ElideNone : Text.ElideRight
                        wrapMode: diagnostics.narrow ? Text.Wrap : Text.NoWrap
                        color: diagnostics.foreground
                        font.pixelSize: Theme.type.meta.size
                        ToolTip.visible: hover.hovered
                        ToolTip.text: process.modelData.command

                        HoverHandler {
                            id: hover
                        }
                    }

                    Figures {
                        visible: !diagnostics.narrow
                        values: process.figures
                        figureWidth: diagnostics.figureWidth
                        tint: diagnostics.foreground
                    }

                    FiguresInWords {
                        visible: diagnostics.narrow
                        names: diagnostics.processFigures
                        values: process.figures
                    }

                    RowLayout {
                        spacing: Theme.space.md

                        ShellButton {
                            objectName: "sigint"
                            subtle: true
                            text: "INT"
                            enabled: !process.modelData.signaling
                            Accessible.name: qsTr("Send SIGINT")
                            ToolTip.visible: hovered
                            ToolTip.text: qsTr("Send SIGINT")
                            onClicked: Shell.dispatch("diagnostics.signal", { pid: process.modelData.pid, signal: "SIGINT" })
                        }

                        ShellButton {
                            objectName: "sigkill"
                            subtle: true
                            text: "KILL"
                            tint: diagnostics.danger
                            enabled: !process.modelData.signaling
                            Accessible.name: qsTr("Send SIGKILL")
                            ToolTip.visible: hovered
                            ToolTip.text: qsTr("Send SIGKILL")
                            onClicked: Shell.dispatch("diagnostics.signal", { pid: process.modelData.pid, signal: "SIGKILL" })
                        }
                    }
                }
            }
        }
    }

    Heading {
        text: qsTr("Resource History")

        Repeater {
            model: diagnostics.history.windows ?? []

            ShellButton {
                required property var modelData
                objectName: "window:" + modelData.label
                subtle: diagnostics.history.windowMs !== modelData.windowMs
                text: modelData.label
                onClicked: Shell.dispatch("diagnostics.window", { windowMs: modelData.windowMs })
            }
        }
    }

    Stats {
        figures: [[qsTr("CPU Time"), diagnostics.history.cpuTime ?? "..."], [qsTr("Samples"), diagnostics.history.samples ?? "..."],
                  [qsTr("Interval"), diagnostics.history.interval ?? "..."], [qsTr("Processes"), diagnostics.history.count ?? "..."]]
    }

    Failure {
        message: diagnostics.history.error ?? ""
    }

    Cells {
        diagnostics: diagnostics
        header: true
        visible: !diagnostics.narrow
        name: qsTr("Name")
        figures: diagnostics.historyFigures
    }

    Repeater {
        model: diagnostics.history.rows ?? []

        Cells {
            required property var modelData
            diagnostics: diagnostics
            objectName: "historyRow:" + modelData.pid
            name: modelData.name
            names: diagnostics.historyFigures
            figures: [modelData.avgCpu, modelData.maxCpu, modelData.maxMemory, modelData.cpuTime]
        }
    }

    Heading {
        text: qsTr("Trace Diagnostics")

        ShellButton {
            objectName: "openLogs"
            visible: diagnostics.settings?.logs?.available ?? false
            text: qsTr("Open logs folder")
            iconName: "folder-open"
            onClicked: Shell.dispatch("diagnostics.openLogs")
        }
    }

    Failure {
        objectName: "logsError"
        message: diagnostics.settings?.logs?.error ?? ""
    }

    Stats {
        figures: [[qsTr("Spans"), diagnostics.traces.spans ?? "..."], [qsTr("Failures"), diagnostics.traces.failures ?? "..."],
                  [qsTr("Slow Spans"), diagnostics.traces.slowSpans ?? "..."], [qsTr("Parse Errors"), diagnostics.traces.parseErrors ?? "..."]]
    }

    Failure {
        objectName: "tracesError"
        message: diagnostics.traces.error ?? ""
    }

    Heading {
        visible: (diagnostics.traces.latestFailures ?? []).length > 0
        text: qsTr("Latest Failures")
    }

    Repeater {
        model: diagnostics.traces.latestFailures ?? []

        Cells {
            required property var modelData
            diagnostics: diagnostics
            name: modelData.name + " · " + modelData.cause
            figures: [modelData.duration]
        }
    }

    Heading {
        visible: (diagnostics.traces.commonFailures ?? []).length > 0
        text: qsTr("Most Common Failures")
    }

    Repeater {
        model: diagnostics.traces.commonFailures ?? []

        Cells {
            required property var modelData
            diagnostics: diagnostics
            name: modelData.name + " · " + modelData.cause
            figures: [modelData.count]
        }
    }

    Heading {
        visible: (diagnostics.traces.slowestSpans ?? []).length > 0
        text: qsTr("Slowest Spans")
    }

    Repeater {
        model: diagnostics.traces.slowestSpans ?? []

        Cells {
            required property var modelData
            diagnostics: diagnostics
            name: modelData.name
            figures: [modelData.duration]
        }
    }
}
