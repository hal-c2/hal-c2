pragma ComponentBehavior: Bound

import QtQuick
import QtQml.Models
import HalC2.Shell
import Ljos.Charts as Charts
import "js/spaceChart.js" as SpaceChartMath
import "js/usageChart.js" as UsageChartMath

// A plot of one to four series over shared labels, as bars or lines from zero:
// Ljos.Charts draws the marks; the axis, the labels and the readout are Text,
// so they follow the theme, the text size and `format`. Pointing at a column,
// tapping it, or the arrow keys with the plot focused read it out; Escape puts
// the readout away. Every string is shown as plain text.
Item {
    id: view

    // "bar" or "line".
    property string type: "bar"
    // One for each column, written under the plot as far as they fit.
    property var labels: []
    // [{name, values [one per label, from zero up]}].
    property var series: []
    // A series' colour, by its place.
    property var hues: [Theme.palette.color("accent", "#2563eb")]
    // {max, ticks}: what the axis runs to and where its lines are.
    property var scale: UsageChartMath.niceScale(SpaceChartMath.peak({
        series: view.series
    }), 4)
    // How a value is written on the axis and in the readout.
    property var format: value => SpaceChartMath.compact(value)
    // What pointing at column `index` reads: {heading, rows [{hue, name, value}]},
    // `hue` "" for a figure no mark shows.
    property var read: index => ({
        heading: view.labels[index],
        rows: view.series.map((entry, at) => ({
            hue: view.hues[at],
            name: entry.name,
            value: view.format(entry.values[index])
        }))
    })
    property real axisWidth: Math.round(36 * Theme.fontScale)
    // The room one label under the plot takes.
    property real labelWidth: Math.round(64 * Theme.fontScale)
    // Labels stand a whole number of this many columns apart.
    property int labelEvery: 1

    // What the plot shows, for a screen reader.
    property string description

    // The column chosen by a tap or a key, or -1; the pointer goes before it.
    property int chosen: -1
    // The column read out, or -1.
    readonly property int shownIndex: hover.hovered ? view.columnAt(hover.point.position.x) : view.chosen < view.labels.length ? view.chosen : -1
    readonly property var shown: view.shownIndex < 0 ? null : view.read(view.shownIndex)
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color line: Theme.palette.color("border", "#27272a")
    readonly property real fontSize: Theme.type.meta.size
    readonly property real under: Math.round(20 * Theme.fontScale)
    readonly property real band: view.labels.length > 0 ? marks.width / view.labels.length : 0
    // Bars of one group stand 2px apart in seven tenths of its band.
    readonly property real barWidth: Math.max(1, Math.min(32, (view.band * 0.7 - 2 * (view.series.length - 1)) / Math.max(1, view.series.length)))

    // The middle of the column read out, and how far its marks reach from there.
    readonly property real pointerX: view.type === "line" ? SpaceChartMath.pointX(Math.max(0, view.shownIndex), view.labels.length, marks.width) : (view.shownIndex + 0.5) * view.band
    readonly property real reach: view.type === "line" ? 4 : view.band / 2

    function columnAt(x) {
        const count = view.labels.length;
        if (count === 0 || marks.width <= 0)
            return -1;
        const index = view.type === "line" ? Math.round((x - 6) / Math.max(1, marks.width - 12) * (count - 1)) : Math.floor(x / marks.width * count);
        return Math.max(0, Math.min(count - 1, index));
    }

    function step(by) {
        const from = view.chosen < 0 ? (by > 0 ? -1 : view.labels.length) : view.chosen;
        view.chosen = Math.max(0, Math.min(view.labels.length - 1, from + by));
    }

    // A bar's value as drawn: one above zero is never thinner than 2px.
    function drawn(value) {
        return value > 0 && marks.height > 0 ? Math.max(value, view.scale.max * 2 / marks.height) : 0;
    }

    implicitWidth: 320
    implicitHeight: Math.round(170 * Theme.fontScale)
    activeFocusOnTab: view.labels.length > 0
    Accessible.role: Accessible.Graphic
    Accessible.name: view.description
    Accessible.description: view.shown ? [view.shown.heading].concat(view.shown.rows.map(row => row.name + " " + row.value)).join(", ") : ""
    Accessible.focusable: true
    Keys.onLeftPressed: view.step(-1)
    Keys.onRightPressed: view.step(1)
    Keys.onEscapePressed: event => {
        event.accepted = view.chosen >= 0;
        view.chosen = -1;
    }
    onActiveFocusChanged: if (!activeFocus)
        view.chosen = -1

    component PlotText: Text {
        textFormat: Text.PlainText
        color: view.muted
        font.pixelSize: view.fontSize
        font.features: ({
            "tnum": 1
        })
    }

    Repeater {
        model: view.scale.ticks

        delegate: Item {
            id: tick

            required property var modelData

            y: marks.y + marks.height - (view.scale.max > 0 ? tick.modelData / view.scale.max : 0) * marks.height

            Rectangle {
                x: marks.x
                width: marks.width
                height: 1
                color: view.line
            }

            PlotText {
                y: -height / 2
                width: view.axisWidth - 6
                horizontalAlignment: Text.AlignRight
                text: view.format(tick.modelData)
            }
        }
    }

    Item {
        id: marks

        x: view.axisWidth
        y: 6
        width: Math.max(0, view.width - x)
        height: Math.max(0, view.height - view.under - y)

        // Where the readout is about: behind a group of bars, or a line at the point.
        Rectangle {
            objectName: "chartPlotPointer"
            visible: view.shownIndex >= 0
            x: view.type === "line" ? Math.round(view.pointerX) : view.shownIndex * view.band
            width: view.type === "line" ? 1 : view.band
            height: marks.height
            color: view.type === "line" ? view.muted : Qt.alpha(view.muted, 0.16)
        }

        Charts.Chart {
            objectName: "chartPlotMarks"
            anchors.fill: parent
            visible: view.labels.length > 0 && view.scale.max > 0
            dark: Theme.appearance === "dark"
            backgroundColor: "transparent"
            palette: view.hues.map(hue => String(hue))

            Charts.PlotArea {
                left: view.type === "line" ? "6" : "0"
                right: view.type === "line" ? "6" : "0"
                top: "0"
                bottom: "0"
            }

            Charts.CategoryAxis {
                dimension: "x"
                categories: view.labels
                boundaryGap: view.type !== "line" || view.labels.length < 2
                labelsVisible: false
                ticksVisible: false
                lineVisible: false
            }

            Charts.ValueAxis {
                dimension: "y"
                min: 0
                max: view.scale.max
                labelsVisible: false
                ticksVisible: false
                lineVisible: false
                splitLines: false
            }

            Instantiator {
                model: view.type === "line" ? 0 : view.series.length

                delegate: Charts.BarSeries {
                    required property int index

                    name: view.series[index]?.name ?? ""
                    values: (view.series[index]?.values ?? []).map(value => view.drawn(value))
                    barWidth: view.barWidth.toFixed(2)
                    // A share of the bar's own width.
                    barGap: (200 / view.barWidth).toFixed(2) + "%"
                    cornerRadii: [Math.min(4, view.barWidth / 2), Math.min(4, view.barWidth / 2), 0, 0]
                    animation: false
                }
            }

            Instantiator {
                model: view.type === "line" ? view.series.length : 0

                delegate: Charts.LineSeries {
                    required property int index

                    name: view.series[index]?.name ?? ""
                    values: view.series[index]?.values ?? []
                    lineWidth: 2
                    symbol: "circle"
                    symbolSize: 8
                    showSymbol: true
                    animation: false
                }
            }
        }

        HoverHandler {
            id: hover
        }

        Rectangle {
            id: readout

            readonly property real gap: view.reach + Theme.space.sm

            objectName: "chartPlotReadout"
            visible: view.shown !== null
            // Beside the column, on the side with room.
            x: Math.max(0, view.pointerX + gap + width <= marks.width ? view.pointerX + gap : view.pointerX - gap - width)
            width: Math.min(marks.width, readoutRows.implicitWidth + 2 * Theme.space.sm)
            height: readoutRows.implicitHeight + 2 * Theme.space.sm
            radius: Theme.radiusLg
            color: Theme.palette.color("surfaceOverlay", "#18181b")
            border.color: view.line
            border.width: 1

            Column {
                id: readoutRows

                x: Theme.space.sm
                y: Theme.space.sm
                spacing: 2

                PlotText {
                    objectName: "chartPlotHeading"
                    text: view.shown?.heading ?? ""
                }

                Repeater {
                    model: view.shown?.rows ?? []

                    delegate: Row {
                        id: figure

                        required property var modelData
                        required property int index

                        spacing: Theme.space.sm

                        Item {
                            width: 8
                            height: view.fontSize * 1.2

                            Rectangle {
                                anchors.centerIn: parent
                                width: 8
                                height: 8
                                radius: 2
                                color: figure.modelData.hue || "transparent"
                            }
                        }

                        PlotText {
                            objectName: "chartPlotValue_" + figure.index
                            text: figure.modelData.value
                            color: view.foreground
                            font.weight: Font.DemiBold
                        }

                        PlotText {
                            text: figure.modelData.name
                        }
                    }
                }
            }
        }
    }

    // Touch has no pointer to rest: a tap reads a column, and once more puts it away.
    TapHandler {
        onTapped: point => {
            const at = view.columnAt(point.position.x - marks.x);
            view.chosen = view.chosen === at ? -1 : at;
        }
    }

    Rectangle {
        anchors.fill: parent
        anchors.margins: -2
        visible: view.activeFocus
        radius: Theme.radiusMd
        color: "transparent"
        border.color: Theme.palette.color("focus", "#3b82f6")
        border.width: 1
    }

    Repeater {
        model: SpaceChartMath.ticks({
            type: view.type,
            labels: view.labels
        }, marks.width, view.labelWidth, view.labelEvery)

        delegate: PlotText {
            required property var modelData

            objectName: "chartPlotLabel:" + modelData.text
            x: marks.x + modelData.x
            y: view.height - view.under + 4
            width: modelData.width
            horizontalAlignment: modelData.align === "left" ? Text.AlignLeft : modelData.align === "right" ? Text.AlignRight : Text.AlignHCenter
            elide: Text.ElideRight
            text: modelData.text
        }
    }
}
