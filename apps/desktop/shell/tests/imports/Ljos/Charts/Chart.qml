import QtQuick

// Stub for native Ljos.Charts.Chart used by standalone `ljos test` runs.
Item {
    property string theme: ""
    property bool dark: false
    property var palette: []
    property string backgroundColor: ""
    property string textColor: ""
    property string fontFamily: ""
    property real reveal: 1
    property real morph: 1
    property bool reducedMotion: false
    property string cursor: "default"

    signal clicked(int seriesIndex, int dataIndex, string seriesName, string name, real value)
    signal hovered(int seriesIndex, int dataIndex, string seriesName, string name, real value)
    signal unhovered(int seriesIndex, int dataIndex, string seriesName, string name, real value)
    signal legendToggled(string name, bool shown)
    signal legendScrolled(int index)
    signal zoomed(int index, real start, real end)
    signal navigated(int seriesIndex, string action, var path)
    signal rangeSelected(int index, var selected)
    signal animate()

    function hover(x, y) {
    }
    function leave() {
    }
    function zoomTo(index, start, end) {
    }
    function toggleLegend(name) {
    }
    function scrollLegend(index) {
    }
    function zoomWindow(index) {
        return [0, 100];
    }
    function tooltipText() {
        return "";
    }
    function pointOf(part) {
        return [];
    }
    function hiddenSeries() {
        return [];
    }
    function describe() {
        return "{}";
    }
}
