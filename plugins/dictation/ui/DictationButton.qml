pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell
import HalC2.Bricks

// The composer's microphone (the dictation plugin's `composer.actions`
// contribution): starts the recording helper this plugin names for devices
// (`LocalTranscriber`), which records from this device's microphone and
// transcribes what it heard. The transcript goes into the draft through the
// composer's slot data (`insertText`), at the cursor, for the user to
// review; dictation never sends. With no helper configured the button
// shows nothing, and with the plugin off there is no button at all.
//
// Recording is this device's, started only by pressing the microphone: the
// plugin being on never records. Cancelling (beside the microphone while
// recording) discards the recording and keeps the draft.
Row {
    id: root

    property var plugin
    property var slotData: ({})

    property string program: ""
    property var helperArguments: []
    property string problem: ""

    readonly property bool running: transcriber.running
    readonly property string status: transcriber.status

    spacing: Theme.space.xs
    visible: root.program.length > 0

    function load() {
        if (!root.plugin)
            return;
        root.plugin.call("localConfig", {}, (result, error) => {
            if (error) {
                root.problem = error;
                return;
            }
            root.program = result?.program ?? "";
            root.helperArguments = result?.arguments ?? [];
        });
    }

    Component.onCompleted: root.load()

    LocalTranscriber {
        id: transcriber

        program: root.program
        arguments: root.helperArguments
        onTranscriptReady: function (text) {
            root.problem = "";
            const insert = root.slotData?.insertText;
            if (typeof insert === "function")
                insert(text);
            else
                root.problem = qsTr("This composer cannot take dictated text.");
        }
        onStateChanged: {
            if (transcriber.error.length > 0)
                root.problem = transcriber.error;
        }
    }

    Button {
        id: mic

        objectName: "dictationMicrophone"
        text: root.status === "transcribing" ? "…" : "🎙"
        Accessible.name: root.running ? qsTr("Finish dictating") : qsTr("Dictate")
        Accessible.description: root.status === "transcribing" ? qsTr("Transcribing") : ""
        onClicked: {
            root.problem = "";
            if (!root.running)
                transcriber.start();
            else if (root.status === "recording")
                transcriber.finishRecording();
        }

        background: Rectangle {
            radius: Theme.radiusSm
            color: root.running ? Theme.palette.color("error", "#ef4444") : "transparent"
            border.color: Theme.palette.color("border", "#27272a")
            border.width: root.running ? 0 : 1
        }
        contentItem: Text {
            text: mic.text
            color: Theme.palette.color("text", "#e4e4e7")
            font.pixelSize: Theme.icon.sm
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
    }

    Button {
        objectName: "dictationCancel"
        visible: root.running
        text: qsTr("Cancel")
        Accessible.name: qsTr("Cancel dictation")
        onClicked: transcriber.cancel()

        background: Rectangle {
            color: "transparent"
        }
        contentItem: Text {
            text: qsTr("Cancel")
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.font.sm
            verticalAlignment: Text.AlignVCenter
        }
    }

    Text {
        objectName: "dictationProblem"
        visible: root.problem.length > 0 && !root.running
        text: root.problem
        color: Theme.palette.color("error", "#ef4444")
        font.pixelSize: Theme.font.sm
        elide: Text.ElideRight
        width: Math.min(implicitWidth, 260)
    }
}
