pragma Singleton
import QtQuick

// The one clock every moving StatusIcon steps by, so they all move together
// and ten of them cost one redraw a step. It ticks ten times a second, not at
// the display's rate, and only while an icon that shows is moving and the app
// is in front: `moving` counts those icons, and StatusIcon keeps it.
QtObject {
    id: beat

    property int moving: 0
    // 0 to 23: one turn, or one breath, every 2.4 s.
    property int step: 0
    readonly property bool running: moving > 0 && Qt.application.state === Qt.ApplicationActive

    property Timer timer: Timer {
        interval: 100
        repeat: true
        running: beat.running
        onTriggered: beat.step = (beat.step + 1) % 24
    }
}
