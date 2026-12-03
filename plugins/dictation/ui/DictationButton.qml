pragma ComponentBehavior: Bound
import QtQuick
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

    ShellButton {
        id: mic

        objectName: "dictationMicrophone"
        // A recording microphone is the solid error fill, so it reads as live.
        destructive: root.running
        text: root.status === "transcribing" ? "…" : "🎙"
        toolTip: mic.Accessible.name
        Accessible.name: root.running ? qsTr("Finish dictating") : qsTr("Dictate")
        Accessible.description: root.status === "transcribing" ? qsTr("Transcribing") : ""
        onClicked: {
            root.problem = "";
            if (!root.running)
                transcriber.start();
            else if (root.status === "recording")
                transcriber.finishRecording();
        }
    }

    ShellButton {
        objectName: "dictationCancel"
        visible: root.running
        subtle: true
        text: qsTr("Cancel")
        Accessible.name: qsTr("Cancel dictation")
        onClicked: transcriber.cancel()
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
