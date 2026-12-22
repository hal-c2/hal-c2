// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Mobile/test/tst_MobileBar.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Mobile
import HalC2.Shell

ShellWindow {
    id: window

    width: 360
    height: 300
    minimumWidth: 360
    firstRunGate: false
    framesWindow: false

    MobileBar {
        id: bar

        width: parent.width
        title: "Keep the terminal's scrollback when it reopens"
        canGoBack: true

        Repeater {
            id: buttons

            MobileIconButton {
                iconName: "refresh-cw"
                label: "Refresh"
            }
        }
    }

    TestCase {
        name: "MobileBar"
        when: windowShown

        function cleanup() {
            Theme.fontScale = 1;
            Shell.state = { connection: null };
        }

        function test_a_lost_connection_moves_nothing_data() {
            const rows = [];
            for (const scale of [1, 1.5, 2])
                for (const count of [0, 2, 5])
                    rows.push({ tag: `${count} buttons at ${scale}x text`, scale: scale, count: count });
            return rows;
        }

        // The line that says so has its room in the bar already, however
        // large the text, and is there however many buttons the bar has.
        function test_a_lost_connection_moves_nothing(data) {
            Theme.fontScale = data.scale;
            buttons.model = data.count;
            Shell.state = { connection: null };
            wait(0);
            const notice = findChild(bar, "connectionNotice");
            const height = bar.height;
            verify(!notice.visible);

            Shell.state = {
                connection: {
                    phase: "connecting",
                    state: "retrying",
                    status: "Reconnecting",
                    title: "Reconnecting to desk",
                    detail: "",
                    settling: false,
                    versionWarning: null
                }
            };
            wait(0);
            verify(notice.visible);
            compare(bar.height, height);
            verify(notice.mapToItem(bar, 0, notice.height).y <= bar.height);
            verify(notice.mapToItem(bar, notice.width, 0).x <= bar.width);
        }
    }
}
