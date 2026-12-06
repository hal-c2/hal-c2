// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop-ljos/shell/tests/imports --import packages/qml \
//     plugins/devices/test/tst_DeviceSidePanel.qml
// and with Qt 6, with QT_QPA_PLATFORM=offscreen:
//   "$(qmake6 -query QT_INSTALL_BINS)/qmltestrunner" -import apps/desktop-ljos/shell/tests/imports -import packages/qml \
//     -input plugins/devices/test/tst_DeviceSidePanel.qml
import QtQuick
import QtTest

import "../ui"

// A TestCase is never visible, so what it clicks lives beside it.
Item {
    id: test

    width: 400
    height: 600

    property var calls: []

    readonly property var fakeState: ({
            "hosts": [],
            "hostStatus": "ready",
            "hostStatuses": {},
            "devices": [{
                    "hostId": "local",
                    "id": "emulator-5554",
                    "platform": "android",
                    "name": "Pixel 8",
                    "version": "Android 15.0",
                    "booted": true,
                    "physical": false
                }],
            "sessions": [],
            "onboardingCompleted": true,
            "agentAccessEnabled": false,
            "hubBasePath": "/api/device-hub/mcs/x",
            "revision": 1
        })

    readonly property var fakePlugin: ({
            "call": (method, input, done) => {
                test.calls.push({
                    "method": method,
                    "input": input
                });
                if (method === "open") {
                    const next = JSON.parse(JSON.stringify(test.fakeState));
                    next.sessions = [{
                            "threadId": input.threadId,
                            "hostId": input.hostId,
                            "deviceId": input.deviceId,
                            "platform": input.platform,
                            "openedAt": "2026-01-01T00:00:00Z"
                        }];
                    done(next, null);
                } else {
                    done(test.fakeState, null);
                }
            }
        })

    DeviceSidePanel {
        id: part

        width: 360
        plugin: test.fakePlugin
        slotData: ({
                "threadId": "thread-1"
            })
    }

    TestCase {
        name: "DeviceSidePanel"
        when: windowShown

        function test_listsAndOpens() {
            compare(part.devices.length, 1);
            compare(part.devices[0].name, "Pixel 8");
            part.ask("open", {
                "threadId": "thread-1",
                "hostId": "local",
                "deviceId": "emulator-5554",
                "platform": "android"
            });
            verify(part.openInThread(part.devices[0]));
            compare(test.calls[test.calls.length - 1].method, "open");
        }
    }
}
