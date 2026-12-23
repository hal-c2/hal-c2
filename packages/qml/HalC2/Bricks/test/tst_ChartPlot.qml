import QtQuick
import QtTest
import HalC2.Bricks

Item {
    id: test

    width: 480
    height: 240

    ChartPlot {
        id: plot

        anchors.fill: parent
        labels: ["May", "June", "July"]
        series: [
            {
                name: "Cost",
                values: [3, 0, 1200]
            }
        ]
    }

    Component {
        id: timelinePlot

        ChartPlot {
            height: 200
            labelEvery: 4
        }
    }

    TestCase {
        name: "ChartPlot"
        when: windowShown

        function init() {
            plot.type = "bar";
            plot.chosen = -1;
            mouseMove(test, 0, 0);
            waitForRendering(plot);
        }

        function value() {
            return findChild(plot, "chartPlotValue_0").text;
        }

        function test_pointing_at_a_column_reads_it_out_data() {
            return [
                {
                    tag: "bar",
                    type: "bar"
                },
                {
                    tag: "line",
                    type: "line"
                }
            ];
        }

        function test_pointing_at_a_column_reads_it_out(data) {
            plot.type = data.type;
            verify(!findChild(plot, "chartPlotReadout").visible);
            mouseMove(plot, plot.axisWidth + 10, 80);
            tryVerify(() => findChild(plot, "chartPlotReadout").visible);
            compare(findChild(plot, "chartPlotHeading").text, "May");
            compare(value(), "3");
            mouseMove(plot, plot.width - 10, 80);
            tryCompare(findChild(plot, "chartPlotHeading"), "text", "July");
            compare(value(), "1.2K");
        }

        function test_the_arrow_keys_read_columns_and_escape_puts_them_away() {
            plot.forceActiveFocus();
            keyClick(Qt.Key_Right);
            compare(findChild(plot, "chartPlotHeading").text, "May");
            keyClick(Qt.Key_Right);
            compare(findChild(plot, "chartPlotHeading").text, "June");
            compare(plot.Accessible.description, "June, Cost 0");
            keyClick(Qt.Key_Escape);
            verify(!findChild(plot, "chartPlotReadout").visible);
            keyClick(Qt.Key_Left);
            compare(findChild(plot, "chartPlotHeading").text, "July");
        }

        function test_the_readout_stays_inside_the_plot() {
            for (let at = 0; at < 3; ++at) {
                plot.chosen = at;
                const readout = findChild(plot, "chartPlotReadout");
                verify(readout.x >= 0 && readout.x + readout.width <= readout.parent.width);
            }
        }

        function test_labels_never_overlap_and_keep_their_step_data() {
            return [120, 200, 310, 480, 900].map(width => ({ tag: String(width), width: width }));
        }

        // Four columns a minute: a label on any other column would read as an odd time.
        function test_labels_never_overlap_and_keep_their_step(data) {
            const texts = Array.from({ length: 60 }, (_, i) => "m" + Math.floor(i / 4) + (i % 4 ? "+" + i % 4 : ""));
            const timeline = createTemporaryObject(timelinePlot, test, {
                width: data.width,
                labels: texts,
                series: [{ name: "CPU", values: texts.map(() => 1) }]
            });
            const labels = texts.map(text => findChild(timeline, "chartPlotLabel:" + text)).filter(label => label);
            verify(labels.length > 0);
            compare(labels[0].text, "m0");
            for (let i = 0; i < labels.length; ++i) {
                verify(!labels[i].text.includes("+"), labels[i].text);
                verify(labels[i].x + labels[i].width <= timeline.width, labels[i].text + " leaves the plot");
                if (i > 0)
                    verify(labels[i].x >= labels[i - 1].x + labels[i - 1].width, labels[i].text + " overlaps");
            }
        }

        // The least value above zero still draws; nothing draws nothing.
        function test_a_small_bar_is_drawn_and_a_zero_is_not() {
            compare(plot.drawn(0), 0);
            verify(plot.drawn(3) > 3);
            compare(plot.drawn(1200), 1200);
        }
    }
}
