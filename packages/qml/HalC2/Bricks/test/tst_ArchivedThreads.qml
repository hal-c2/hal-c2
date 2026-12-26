// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_ArchivedThreads.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// The archive page's buttons follow the text size, and under a finger are
// never less than a finger high.
Item {
    id: test

    width: 412
    height: 800

    // The tests' theme, whose scale can be set; the shells compile this file
    // too, and theirs has no such member.
    readonly property var theme: Theme

    ArchivedThreads {
        id: page

        anchors.fill: parent
    }

    TestCase {
        name: "ArchivedThreads"
        when: windowShown

        function init() {
            Shell.state = {
                archivedThreads: {
                    status: "ready",
                    title: "",
                    description: "",
                    groups: [
                        {
                            key: "env-1:shop",
                            title: "shop",
                            threads: [
                                {
                                    key: "env-1:t1",
                                    environmentId: "env-1",
                                    threadId: "t1",
                                    title: "Old spike",
                                    description: "Archived yesterday",
                                    busy: false
                                }
                            ]
                        }
                    ]
                }
            };
        }

        function cleanup() {
            test.theme.fontScale = 1;
            page.touch = false;
            Shell.state = {};
        }

        function test_button_height_data() {
            return [
                { tag: "pointer", touch: false, scale: 1, height: Theme.control.md },
                { tag: "finger", touch: true, scale: 1, height: 44 },
                { tag: "pointer, large text", touch: false, scale: 2, height: 46 },
                { tag: "finger, large text", touch: true, scale: 2, height: 46 }
            ];
        }

        function test_button_height(data) {
            test.theme.fontScale = data.scale;
            page.touch = data.touch;
            for (const name of ["unarchive", "delete"]) {
                const button = findChild(page, name);
                verify(button !== null, "no " + name);
                tryCompare(button, "height", data.height);
            }
        }
    }
}
