pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Resource monitor page, for one MC at a time: live CPU and memory for
// everything it runs, grouped by what it is for (server, providers, terminals),
// its resource history for the chosen period, and where this plugin exports
// traces. While the page is open it asks for a fresh sample every two seconds
// (`live`); nothing is sampled on its account while it is closed.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var live: null
    property var history: null
    property string window: "15m"
    property string refusal: ""
    property var collapsed: ({})

    readonly property var groups: live?.groups ?? []
    readonly property var buckets: history?.buckets ?? []
    readonly property var exportStatus: live?.export ?? ({})
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color accent: Theme.palette.color("accent", "#0d9488")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")
    // The busiest bucket's average CPU: bars are scaled to the averages, not to brief peaks.
    readonly property real peakAverage: Math.max(1, ...buckets.map(bucket => bucket.avgCpuPercent ?? 0))

    function follow() {
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    function load() {
        page.live = null;
        page.history = null;
        page.refusal = "";
        page.collapsed = {};
        refresh();
    }

    // A reply from an environment the page has since left is dropped.
    function start(method, input, done) {
        if (page.environment.length === 0)
            return;
        const environment = page.environment;
        page.plugin.call(method, input, (result, error) => {
            if (page.environment !== environment)
                return;
            if (error)
                page.refusal = error;
            else if (done)
                done(result);
        }, environment);
    }

    function refresh() {
        start("live", {}, result => page.live = result);
        start("history", {
            "window": page.window
        }, result => page.history = result);
    }

    function bytes(n) {
        const units = ["B", "KB", "MB", "GB", "TB"];
        let value = n ?? 0;
        let unit = 0;
        while (value >= 1023.5 && unit < units.length - 1) {
            value /= 1024;
            unit++;
        }
        return unit === 0 ? "%1 B".arg(Math.round(value)) : "%1 %2".arg(value.toFixed(2)).arg(units[unit]);
    }

    function percent(n) {
        return "%1%".arg((n ?? 0).toFixed(1));
    }

    function count(n, one, many) {
        return n === 1 ? one : many.arg(n);
    }

    // Write throughput flag: a warning from 1 MB a second, an alarm from 10.
    function ioTone(process) {
        const rate = process.ioWriteBytesPerSecond ?? 0;
        if (rate >= 10 * 1024 * 1024)
            return page.errorColor;
        if (rate >= 1024 * 1024)
            return page.warningColor;
        return page.muted;
    }

    function exportLine() {
        const status = page.exportStatus;
        if (status.tracesEnabled)
            return qsTr("Traces export to %1").arg(status.tracesUrl ?? "");
        return qsTr("Traces are only recorded in this MC's local trace file. Set the plugin's OTLP traces endpoint to export them to your own collector.");
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    onEnvironmentChanged: load()
    Component.onCompleted: {
        follow();
        load();
    }

    Timer {
        interval: 2000
        running: page.visible && page.environment.length > 0
        repeat: true
        onTriggered: page.refresh()
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: Theme.space.md
        spacing: Theme.space.sm

        RowLayout {
            Layout.fillWidth: true

            Label {
                Layout.fillWidth: true
                text: qsTr("Resource monitor")
                color: page.foreground
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
            }

            ShellComboBox {
                visible: page.plugin.environments.length > 1
                model: page.plugin.environments.map(environment => page.environmentLabel(environment))
                currentIndex: page.plugin.environments.indexOf(page.environment)
                onActivated: index => page.environment = page.plugin.environments[index]
            }

            ShellButton {
                objectName: "resourceSampleNow"
                text: qsTr("Sample now")
                onClicked: page.refresh()
            }
        }

        Label {
            Layout.fillWidth: true
            visible: page.refusal.length > 0
            text: page.refusal
            color: page.errorColor
            wrapMode: Text.Wrap
        }

        Label {
            Layout.fillWidth: true
            text: page.live === null ? qsTr("Waiting for sample") : qsTr("Sampling every 2 seconds · last sample %1").arg((page.live.readAt ?? "").slice(11, 19))
            color: page.muted
        }

        Label {
            objectName: "resourceExport"
            Layout.fillWidth: true
            text: page.exportLine()
            color: page.muted
            wrapMode: Text.Wrap
        }

        ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            ColumnLayout {
                width: parent.width
                spacing: Theme.space.md

                Repeater {
                    model: page.groups

                    ColumnLayout {
                        id: group

                        required property var modelData
                        readonly property bool folded: page.collapsed[modelData.id] === true

                        Layout.fillWidth: true
                        spacing: Theme.space.xs

                        RowLayout {
                            Layout.fillWidth: true

                            ShellButton {
                                text: (group.folded ? "▸ " : "▾ ") + group.modelData.title
                                subtle: true
                                onClicked: {
                                    const next = Object.assign({}, page.collapsed);
                                    next[group.modelData.id] = !group.folded;
                                    page.collapsed = next;
                                }
                            }

                            Label {
                                objectName: "resourceGroup:" + group.modelData.id
                                Layout.fillWidth: true
                                horizontalAlignment: Text.AlignRight
                                text: "%1 · CPU %2 · memory %3".arg(page.count(group.modelData.count, qsTr("1 process"), qsTr("%1 processes"))).arg(page.percent(group.modelData.cpuPercent)).arg(page.bytes(group.modelData.residentBytes))
                                color: page.muted
                            }
                        }

                        Repeater {
                            model: group.folded ? [] : group.modelData.processes

                            RowLayout {
                                id: row

                                required property var modelData

                                Layout.fillWidth: true
                                Layout.leftMargin: Theme.space.md

                                Label {
                                    text: String(row.modelData.identity?.pid ?? "")
                                    color: page.muted
                                }

                                Label {
                                    objectName: "resourceProcess:" + (row.modelData.identity?.pid ?? "")
                                    Layout.fillWidth: true
                                    text: row.modelData.command || row.modelData.name || ""
                                    color: page.foreground
                                    elide: Text.ElideMiddle
                                }

                                Label {
                                    text: page.percent(row.modelData.cpuPercent)
                                    color: page.muted
                                }

                                Label {
                                    text: page.bytes(row.modelData.residentBytes)
                                    color: page.muted
                                }

                                Label {
                                    text: "%1/s".arg(page.bytes(row.modelData.ioWriteBytesPerSecond))
                                    color: page.ioTone(row.modelData)
                                }
                            }
                        }
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Theme.space.xs

                    RowLayout {
                        Layout.fillWidth: true

                        Label {
                            Layout.fillWidth: true
                            text: qsTr("Resource timeline")
                            color: page.foreground
                            font.weight: Font.DemiBold
                        }

                        Repeater {
                            model: ["5m", "15m", "30m", "1h"]

                            ShellButton {
                                required property string modelData

                                text: modelData
                                primary: page.window === modelData
                                onClicked: {
                                    page.window = modelData;
                                    page.refresh();
                                }
                            }
                        }
                    }

                    Label {
                        visible: page.buckets.length === 0
                        text: qsTr("No retained process samples in this window.")
                        color: page.muted
                    }

                    Row {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 64
                        spacing: 1
                        visible: page.buckets.length > 0

                        Repeater {
                            model: page.buckets

                            Rectangle {
                                id: bar

                                required property var modelData
                                // No activity shows no bar; a small one stays visible.
                                readonly property real share: (modelData.avgCpuPercent ?? 0) / page.peakAverage

                                width: Math.max(2, (parent.width - (page.buckets.length - 1)) / Math.max(1, page.buckets.length))
                                height: share <= 0 ? 0 : Math.max(2, share * parent.height)
                                y: parent.height - height
                                color: page.accent

                                ToolTip.visible: hover.hovered
                                ToolTip.text: qsTr("Average CPU %1 · peak %2 · read %3 · wrote %4").arg(page.percent(modelData.avgCpuPercent)).arg(page.percent(modelData.maxCpuPercent)).arg(page.bytes(modelData.ioReadBytes)).arg(page.bytes(modelData.ioWriteBytes))

                                HoverHandler {
                                    id: hover
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
