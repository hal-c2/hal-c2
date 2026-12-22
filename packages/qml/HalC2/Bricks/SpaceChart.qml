pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import "js/spaceChart.js" as SpaceChartMath

// A chart block drawn from its description (SpaceChart in packages/contracts):
// bars or lines (ChartPlot), where its numbers came from, and the numbers
// themselves on request. The description is untrusted data: every string in it is shown as
// plain text. One whose numbers do not match its labels is not drawn at all, so
// no number is shown against the wrong label. It draws once and again only when
// the data or its size changes.
Item {
    id: view

    objectName: "spaceChart"

    property var chart: ({})
    property bool numbersShown: false

    readonly property bool matched: SpaceChartMath.matched(chart)
    // What the marks and the table read: nothing when the numbers do not match.
    readonly property var drawn: matched ? chart : ({})
    readonly property var seriesList: drawn.series ?? []
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property real fontSize: Theme.type.meta.size
    // The first four categorical hues in order, one step for each appearance,
    // checked against both surfaces; a chart holds at most four series.
    readonly property var hues: Theme.appearance === "dark" ? ["#3987e5", "#d95926", "#199e70", "#c98500"] : ["#2a78d6", "#eb6834", "#1baf7a", "#eda100"]

    implicitWidth: chartCol.implicitWidth
    implicitHeight: chartCol.implicitHeight
    Accessible.role: Accessible.Graphic
    Accessible.name: qsTr("%1 chart: %2. %3").arg(chart.type ?? "").arg(chart.title ?? "").arg(chart.source ?? "")

    ColumnLayout {
        id: chartCol

        width: parent.width
        spacing: Theme.space.sm
        Text {
            objectName: "spaceChartTitle"
            Layout.fillWidth: true
            text: view.chart.title ?? ""
            textFormat: Text.PlainText
            color: view.foreground
            font.pixelSize: Theme.type.title.size
            font.weight: Font.DemiBold
            wrapMode: Text.Wrap
        }

        Text {
            objectName: "spaceChartUnmatched"
            Layout.fillWidth: true
            visible: !view.matched
            text: qsTr("This chart is not drawn: its numbers do not match its labels. Ask for it again.")
            textFormat: Text.PlainText
            color: view.muted
            font.pixelSize: view.fontSize
            wrapMode: Text.Wrap
        }

        ChartPlot {
            objectName: "spaceChartPlot"
            Layout.fillWidth: true
            visible: view.matched
            type: view.drawn.type ?? "bar"
            labels: view.drawn.labels ?? []
            series: view.seriesList
            hues: view.hues
            description: view.chart.title ?? ""
        }

        Flow {
            objectName: "spaceChartLegend"
            Layout.fillWidth: true
            visible: view.seriesList.length > 1
            spacing: 12

            Repeater {
                model: view.seriesList.length > 1 ? view.seriesList : []

                delegate: Item {
                    id: entry

                    required property var modelData
                    required property int index

                    implicitWidth: 10 + Theme.space.sm + entryLabel.implicitWidth
                    implicitHeight: Math.max(10, entryLabel.implicitHeight)

                    Rectangle {
                        x: 0
                        anchors.verticalCenter: parent.verticalCenter
                        width: 10
                        height: 10
                        radius: 2
                        color: view.hues[entry.index]
                    }

                    Text {
                        id: entryLabel

                        x: 10 + Theme.space.sm
                        anchors.verticalCenter: parent.verticalCenter
                        text: entry.modelData.name
                        textFormat: Text.PlainText
                        color: view.foreground
                        font.pixelSize: view.fontSize
                    }
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Text {
                objectName: "spaceChartSource"
                Layout.fillWidth: true
                text: view.chart.source ?? ""
                textFormat: Text.PlainText
                color: view.muted
                font.pixelSize: view.fontSize
                wrapMode: Text.Wrap
            }

            ShellButton {
                objectName: "spaceChartNumbers"
                subtle: true
                implicitHeight: 26
                visible: view.matched
                text: view.numbersShown ? qsTr("Hide numbers") : qsTr("Numbers")
                Accessible.name: (view.numbersShown ? qsTr("Hide the numbers of %1") : qsTr("Numbers of %1")).arg(view.chart.title ?? "")
                onClicked: view.numbersShown = !view.numbersShown
            }
        }

        // Built only while it is shown.
        Item {
            id: table

            readonly property int cols: Math.max(1, view.seriesList.length + 1)
            readonly property var cellList: view.matched && view.numbersShown ? SpaceChartMath.cells(view.drawn) : []
            readonly property int rowCount: Math.ceil(cellList.length / cols)
            readonly property real columnSpacing: 16
            readonly property real rowSpacing: 2

            function colWidth(col) {
                let w = 1;
                for (let r = 0; r < rowCount; r++) {
                    const item = tableRepeater.itemAt(r * cols + col);
                    if (item) w = Math.max(w, Math.max(1, item.implicitWidth));
                }
                return w;
            }

            function colX(col) {
                let x = 0;
                for (let c = 0; c < col; c++)
                    x += colWidth(c) + columnSpacing;
                return x;
            }

            function rowHeight(row) {
                let h = 0;
                for (let c = 0; c < cols; c++) {
                    const item = tableRepeater.itemAt(row * cols + c);
                    if (item) h = Math.max(h, item.implicitHeight);
                }
                return h;
            }

            function rowY(row) {
                let y = 0;
                for (let r = 0; r < row; r++)
                    y += rowHeight(r) + rowSpacing;
                return y;
            }

            objectName: "spaceChartTable"
            Layout.fillWidth: true
            visible: view.matched && view.numbersShown
            implicitWidth: {
                void tableRepeater.count;
                let w = 0;
                for (let c = 0; c < cols; c++)
                    w += colWidth(c) + (c > 0 ? columnSpacing : 0);
                return w;
            }
            implicitHeight: {
                void tableRepeater.count;
                let h = 0;
                for (let r = 0; r < rowCount; r++)
                    h += rowHeight(r) + (r > 0 ? rowSpacing : 0);
                return h;
            }

            Repeater {
                id: tableRepeater

                model: table.cellList

                delegate: Text {
                    required property var modelData
                    required property int index

                    objectName: "spaceChartCell:" + modelData
                    x: {
                        void tableRepeater.count;
                        return table.colX(index % table.cols);
                    }
                    y: {
                        void tableRepeater.count;
                        return table.rowY(Math.floor(index / table.cols));
                    }
                    width: Math.max(1, implicitWidth)
                    text: modelData
                    textFormat: Text.PlainText
                    color: view.foreground
                    font.pixelSize: view.fontSize
                    font.features: ({
                        "tnum": 1
                    })
                }
            }
        }
    }
}
