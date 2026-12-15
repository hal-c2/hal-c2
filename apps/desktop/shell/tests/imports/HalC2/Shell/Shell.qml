pragma Singleton
import QtQuick

QtObject {
    id: shell

    property var state: ({
            composer: defaultComposer(),
            modelPicker: defaultModelPicker(),
            workspace: null,
            turn: null
        })
    property var dispatchedActions: []
    property int dispatchCount: 0
    property var openedExternally: []
    // What openWebLink was handed (ShellBridge refuses anything but a web address; tst_WebLinks).
    property var webLinks: []
    property bool echoTextEdits: true
    property bool localFolderImportEnabled: false
    // The clipboard: its text and the files clipboardFiles reads.
    property string clipboard: ""
    property var clipboardAttachments: []
    // Whether a paste is large enough to become a text file.
    property bool pasteBecomesFile: false

    signal actionRequested(string action, var payload)
    signal windowCommandRequested(string command)

    function windowCommand(command) {
        windowCommandRequested(command);
    }

    function defaultComposer() {
        return {
            target: "thread-a",
            edit: null,
            text: "",
            cursor: 0,
            suggestions: [],
            triggerKind: null,
            suggestionsEmptyText: null,
            options: [],
            attachments: [],
            terminalContexts: [],
            citations: [],
            placeholder: qsTr("Send a message"),
            editorDisabled: false,
            canSend: true,
            selectedInstanceId: null,
            selectedModel: null,
            runtimeMode: "approval-required",
            runtimeModes: [],
            showInteractionModeToggle: false,
            interactionMode: "default",
            pendingApprovalCount: 0,
            showPlanFollowUpPrompt: false,
            isRunning: false,
            followUpBehavior: "steer",
            enterIntents: {
                singleLine: { "": "foreground", "ctrl+alt": "background" },
                multiline: { "": "foreground", "ctrl+alt": "background" }
            }
        };
    }

    function defaultModelPicker() {
        return {
            instances: [],
            locked: false,
            shortcut: null,
            previousProvider: null,
            nextProvider: null,
            jump: []
        };
    }

    function reset() {
        echoTextEdits = true;
        localFolderImportEnabled = false;
        clipboard = "";
        clipboardAttachments = [];
        pasteBecomesFile = false;
        dispatchedActions = [];
        dispatchCount = 0;
        openedExternally = [];
        webLinks = [];
        state = {
            composer: defaultComposer(),
            modelPicker: defaultModelPicker(),
            workspace: null,
            turn: null
        };
    }

    function publishComposerText(text, cursor, edit = state.composer.edit) {
        state = Object.assign({}, state, {
            composer: Object.assign({}, state.composer, {
                text: text,
                edit: edit,
                cursor: cursor
            })
        });
    }

    // The shell's own turn for the composer's target (ComposerController).
    function publishTurn(fields) {
        state = Object.assign({}, state, {
            turn: Object.assign({
                threadKey: state.composer.target,
                running: false,
                approvals: [],
                questions: [],
                plan: null,
                queue: [],
                waiting: []
            }, fields)
        });
    }

    function publishComposerTarget(target, text, cursor) {
        state = Object.assign({}, state, {
            composer: Object.assign({}, state.composer, {
                target: target,
                edit: null,
                text: text,
                cursor: cursor
            })
        });
    }

    function dispatch(action, payload) {
        dispatchedActions = dispatchedActions.concat([
            {
                action: action,
                payload: payload
            }
        ]);
        dispatchCount += 1;
        if (echoTextEdits && action === "composer.text.set" && payload.target === state.composer.target) {
            publishComposerText(payload.text, payload.cursor, payload.edit);
        } else if (action === "composer.submit") {
            publishComposerText(payload.text, state.composer.cursor, payload.edit);
        }
        actionRequested(action, payload);
    }

    function openExternal(url) {
        openedExternally = openedExternally.concat([String(url)]);
    }

    function openWebLink(url) {
        webLinks = webLinks.concat([String(url)]);
        return true;
    }

    // A stand-in for ShellBridge's, which the url crate parses (bridge.rs's
    // tests): an http or https address's host after any `user@`, or "".
    function webLinkHost(url) {
        const authority = (/^https?:\/\/([^\/\\?#]+)/i.exec(String(url).replace(/[\t\n\r]/g, "")) ?? ["", ""])[1];
        const host = authority.replace(/^.*@/, "");
        return /^[^\s:]\S*$/.test(host) ? host : "";
    }

    function localDirectoryPath(url) {
        return String(url).replace(/^file:\/\//, "");
    }

    function readImageFiles(urls) {
        return [];
    }

    function readAttachmentFiles(urls) {
        return [];
    }

    function directoryPaths(urls) {
        return [];
    }

    function clipboardFiles() {
        return clipboardAttachments;
    }

    function clipboardText() {
        return clipboard;
    }

    function setClipboardText(text) {
        clipboard = text;
    }

    function pasteAttaches(text, promptLength) {
        return pasteBecomesFile;
    }
}
