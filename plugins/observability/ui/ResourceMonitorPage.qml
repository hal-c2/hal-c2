pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Resource monitor page, for one MC at a time: live CPU and memory for
// everything it runs, over the chosen period and by process, grouped by what it
// is for (server, providers, terminals), and where this plugin exports traces.
// While the page is open it asks for a fresh sample every two seconds (`live`);
// nothing is sampled on its account while it is closed.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var live: null
    property var history: null
    property string window: "15m"
    property string refusal: ""
    property var collapsed: ({})
    // Without room for a process's name beside its figures, they go below it.
    readonly property bool narrow: width < 560 * Math.max(1, Theme.fontScale)

    readonly property var groups: live?.groups ?? []
    readonly property var buckets: history?.buckets ?? []
    readonly property var exportStatus: live?.export ?? ({})
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color accent: Theme.palette.color("accent", "#0d9488")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")
    // The window as equal slots, oldest first, each with the bucket sampled in it
    // or null: time in which nothing was sampled stays on the axis as a gap.
    readonly property var slots: {
        const size = history?.bucketMs ?? 0;
        if (buckets.length === 0 || size <= 0)
            return [];
        const byStart = new Map(buckets.map(bucket => [Date.parse(bucket.startedAt), bucket]));
        const newest = Date.parse(buckets[buckets.length - 1].startedAt);
        const last = Math.max(newest, Math.floor(Date.parse(history.readAt) / size) * size);
        const out = [];
        for (let at = last - history.windowMs + size; at <= last; at += size)
            out.push({
                at: at,
                bucket: byStart.get(at) ?? null
            });
        return out;
    }
    readonly property var slotLabels: slots.map(slot => Format.time(slot.at))
    // Memory is drawn in the unit its peak reads in, so the axis has round steps.
    readonly property real peakMemory: Math.max(0, ...buckets.map(bucket => bucket.maxRssBytes ?? 0))
    readonly property var memoryUnit: peakMemory >= 1024 * 1024 * 1024 ? ({
        size: 1024 * 1024 * 1024,
        name: "GB"
    }) : ({
        size: 1024 * 1024,
        name: "MB"
    })
    readonly property real cpuNow: groups.reduce((sum, group) => sum + (group.cpuPercent ?? 0), 0)
    readonly property real memoryNow: groups.reduce((sum, group) => sum + (group.residentBytes ?? 0), 0)
    readonly property int cpuWidth: Math.round(56 * Theme.fontScale)
    readonly property int memoryWidth: Math.round(76 * Theme.fontScale)
    readonly property int writeWidth: Math.round(84 * Theme.fontScale)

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

    // What a slot's readout says; one with no sample says so instead of reading zero.
    function readSlot(index, rows) {
        const slot = page.slots[index];
        return {
            heading: page.slotLabels[index],
            rows: slot?.bucket ? rows(slot.bucket) : [
                {
                    hue: "",
                    name: qsTr("Not sampled"),
                    value: "–"
                }
            ]
        };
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

    component Figure: Label {
        font.pixelSize: Theme.type.meta.size
        horizontalAlignment: Text.AlignRight
        elide: Text.ElideRight
        wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
        color: page.muted
        font.features: ({
            "tnum": 1
        })
    }

    // One measure over the window: its name, what it is now and its peak, and a
    // bar for each slot.
    component Timeline: Column {
        id: timeline

        required property string title
        required property string summary
        required property string plotName
        required property var values
        required property var format
        required property var read

        spacing: Theme.space.xs

        GridLayout {
            width: parent.width
            columns: page.narrow ? 1 : 2
            columnSpacing: Theme.space.sm
            rowSpacing: 0

            Label {
                Layout.fillWidth: page.narrow
                font.pixelSize: Theme.type.meta.size
                wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
                text: timeline.title
                color: page.foreground
            }

            Figure {
                Layout.fillWidth: true
                text: timeline.summary
                horizontalAlignment: page.narrow ? Text.AlignLeft : Text.AlignRight
                wrapMode: Text.Wrap
            }
        }

        ChartPlot {
            objectName: timeline.plotName
            width: parent.width
            height: Math.round(132 * Theme.fontScale)
            axisWidth: Math.round(56 * Theme.fontScale)
            labelEvery: Math.max(1, Math.round(60000 / (page.history?.bucketMs ?? 60000)))
            labels: page.slotLabels
            series: [
                {
                    name: timeline.title,
                    values: timeline.values
                }
            ]
            hues: [page.accent]
            format: timeline.format
            read: timeline.read
            description: qsTr("%1 over the last %2. %3").arg(timeline.title).arg(page.window).arg(timeline.summary)
        }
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

        GridLayout {
            id: head

            // The controls go below the title once it has too little room beside them.
            readonly property bool stacked: width < controls.wanted + title.implicitWidth + columnSpacing

            Layout.fillWidth: true
            columns: stacked ? 1 : 2
            rowSpacing: Theme.space.xs

            Label {
                id: title

                Layout.fillWidth: true
                text: qsTr("Resource monitor")
                color: page.foreground
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
            }

            Flow {
                id: controls

                readonly property real wanted: Math.ceil(Array.from(children).filter(child => child.visible).reduce((sum, child) => sum + child.width + spacing, -spacing))

                Layout.fillWidth: head.stacked
                Layout.preferredWidth: wanted
                spacing: head.columnSpacing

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
        }

        Label {
            font.pixelSize: Theme.type.meta.size
            Layout.fillWidth: true
            visible: page.refusal.length > 0
            text: page.refusal
            color: page.errorColor
            wrapMode: Text.Wrap
        }

        Label {
            font.pixelSize: Theme.type.meta.size
            Layout.fillWidth: true
            text: page.live === null ? qsTr("Waiting for sample") : qsTr("Sampling every 2 seconds · last sample %1").arg(Format.time(page.live.readAt))
            color: page.muted
            wrapMode: Text.Wrap
        }

        Label {
            font.pixelSize: Theme.type.meta.size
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
            contentWidth: availableWidth

            ColumnLayout {
                width: parent.width
                spacing: Theme.space.md

                Column {
                    Layout.fillWidth: true
                    spacing: Theme.space.md

                    GridLayout {
                        width: parent.width
                        columns: width < windows.implicitWidth + timelineTitle.implicitWidth + columnSpacing ? 1 : 2
                        columnSpacing: Theme.space.xs
                        rowSpacing: Theme.space.xs

                        Label {
                            id: timelineTitle

                            font.pixelSize: Theme.type.meta.size
                            Layout.fillWidth: true
                            text: qsTr("Resource timeline")
                            color: page.foreground
                            font.weight: Font.DemiBold
                            elide: Text.ElideRight
                        }

                        RowLayout {
                            id: windows

                            spacing: Theme.space.xs

                            Repeater {
                                model: ["5m", "15m", "30m", "1h"]

                                ShellButton {
                                    required property string modelData
                                    readonly property bool selected: page.window === modelData

                                    objectName: "resourceWindow:" + modelData
                                    text: modelData
                                    subtle: true
                                    checked: selected
                                    hoverFill: selected ? Theme.palette.color("surfaceRaised", "#1f1f24") : accentSurface
                                    tint: selected ? Theme.palette.color("accentText", "#60a5fa") : page.foreground
                                    onClicked: {
                                        page.window = modelData;
                                        page.refresh();
                                    }
                                }
                            }
                        }
                    }

                    Label {
                        font.pixelSize: Theme.type.meta.size
                        objectName: "resourceNoHistory"
                        width: parent.width
                        visible: page.slots.length === 0
                        text: qsTr("CPU and memory show here from the first sample. One is taken every 2 seconds while this page is open.")
                        color: page.muted
                        wrapMode: Text.Wrap
                    }

                    Timeline {
                        width: parent.width
                        visible: page.slots.length > 0
                        title: qsTr("Average CPU (100% is one core)")
                        summary: qsTr("%1 now · highest sample %2").arg(page.percent(page.cpuNow)).arg(page.percent(Math.max(0, ...page.buckets.map(bucket => bucket.maxCpuPercent ?? 0))))
                        plotName: "resourceCpu"
                        values: page.slots.map(slot => slot.bucket?.avgCpuPercent ?? 0)
                        format: value => qsTr("%1%").arg(Math.round(value * 10) / 10)
                        read: index => page.readSlot(index, bucket => [
                                {
                                    hue: page.accent,
                                    name: qsTr("average"),
                                    value: page.percent(bucket.avgCpuPercent)
                                },
                                {
                                    hue: "",
                                    name: qsTr("peak"),
                                    value: page.percent(bucket.maxCpuPercent)
                                }
                            ])
                    }

                    Timeline {
                        width: parent.width
                        visible: page.slots.length > 0
                        title: qsTr("Memory")
                        summary: qsTr("%1 now · peak %2").arg(page.bytes(page.memoryNow)).arg(page.bytes(page.peakMemory))
                        plotName: "resourceMemory"
                        values: page.slots.map(slot => (slot.bucket?.maxRssBytes ?? 0) / page.memoryUnit.size)
                        format: value => "%1 %2".arg(Math.round(value * 100) / 100).arg(page.memoryUnit.name)
                        read: index => page.readSlot(index, bucket => [
                                {
                                    hue: page.accent,
                                    name: qsTr("in memory"),
                                    value: page.bytes(bucket.maxRssBytes)
                                },
                                {
                                    hue: "",
                                    name: qsTr("read from disk"),
                                    value: page.bytes(bucket.ioReadBytes)
                                },
                                {
                                    hue: "",
                                    name: qsTr("written to disk"),
                                    value: page.bytes(bucket.ioWriteBytes)
                                }
                            ])
                    }
                }

                Repeater {
                    model: page.groups

                    Column {
                        id: group

                        required property var modelData
                        readonly property bool folded: page.collapsed[modelData.id] === true

                        Layout.fillWidth: true
                        spacing: Theme.space.xs

                        RowLayout {
                            width: parent.width

                            ShellButton {
                                objectName: "resourceFold:" + group.modelData.id
                                iconName: group.folded ? "chevron-right" : "chevron-down"
                                text: group.modelData.title
                                subtle: true
                                onClicked: {
                                    const next = Object.assign({}, page.collapsed);
                                    next[group.modelData.id] = !group.folded;
                                    page.collapsed = next;
                                }
                            }

                            Label {
                                font.pixelSize: Theme.type.meta.size
                                objectName: "resourceGroup:" + group.modelData.id
                                Layout.fillWidth: true
                                horizontalAlignment: Text.AlignRight
                                text: "%1 · CPU %2 · memory %3".arg(page.count(group.modelData.count, qsTr("1 process"), qsTr("%1 processes"))).arg(page.percent(group.modelData.cpuPercent)).arg(page.bytes(group.modelData.residentBytes))
                                color: page.muted
                                wrapMode: Text.Wrap
                            }
                        }

                        Repeater {
                            model: group.folded ? [] : group.modelData.processes

                            GridLayout {
                                id: row

                                required property var modelData

                                width: parent.width
                                columns: page.narrow ? 4 : 5
                                rowSpacing: 0

                                Label {
                                    font.pixelSize: Theme.type.meta.size
                                    Layout.leftMargin: Theme.space.md
                                    text: String(row.modelData.identity?.pid ?? "")
                                    color: page.muted
                                }

                                Label {
                                    font.pixelSize: Theme.type.meta.size
                                    objectName: "resourceProcess:" + (row.modelData.identity?.pid ?? "")
                                    Layout.fillWidth: true
                                    Layout.columnSpan: page.narrow ? 3 : 1
                                    text: row.modelData.command || row.modelData.name || ""
                                    color: page.foreground
                                    elide: Text.ElideMiddle
                                }

                                Figure {
                                    Layout.fillWidth: page.narrow
                                    Layout.columnSpan: page.narrow ? 2 : 1
                                    Layout.preferredWidth: page.cpuWidth
                                    text: page.percent(row.modelData.cpuPercent)
                                }

                                Figure {
                                    Layout.preferredWidth: page.narrow ? row.width * 0.38 : page.memoryWidth
                                    text: page.bytes(row.modelData.residentBytes)
                                }

                                Figure {
                                    Layout.preferredWidth: page.narrow ? row.width * 0.38 : page.writeWidth
                                    text: "%1/s".arg(page.bytes(row.modelData.ioWriteBytesPerSecond))
                                    color: page.ioTone(row.modelData)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
