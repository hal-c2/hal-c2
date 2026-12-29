import OpenTUI

// The client's chords: one Keymap per input mode, bound from
// `Shell.state.keybindings.layers` (chord → host action). Only the layer of
// the current `Shell.state.mode` is live; the global layer (quit, back to the
// prompt) sits under it everywhere but the terminal drawer, which passes ^C to
// the shell. An action the host declines (`Shell.dispatch` is not true: no
// approval to walk, the terminal hidden) lets the key through to the next
// binding and then the focused field.
//
// The mode keymaps are unnamed, so a keymap.json top-level entry reaches every
// mode; the thread list's is named "list" and takes the file's "list" section.
Item {
    id: keys
    readonly property var layers: Shell.state.keybindings.layers
    readonly property string mode: Shell.state.mode
    // Keys moved or reset since the start that the engine still binds as keymap.json had
    // them, each as "mode chord action".
    readonly property var retired: Shell.state.keybindings.retired
    height: 0

    function chord(event) {
        const parts = []
        if (event.ctrl) parts.push("ctrl")
        if (event.alt || event.meta) parts.push("alt")
        if (event.shift) parts.push("shift")
        parts.push(event.key)
        return parts.join("+")
    }

    // `bound` is the action as the layer names it, where that is not the host's name.
    function run(action, event, bound) {
        // A held Esc repeats: the press closes the picker or page, and a repeat
        // landing on the prompt must not go on to clear the draft or stop the turn.
        if (event.isAutoRepeat && event.key === "escape") return
        // A held step key steps once: holding it must not spin the effort round.
        if (event.isAutoRepeat && (action === "composer.increaseEffort" || action === "composer.decreaseEffort")) return
        if (keys.retired.indexOf(keys.mode + " " + keys.chord(event) + " " + (bound ?? action)) !== -1 || Shell.dispatch(action) !== true) event.accepted = false
    }

    Keymap { priority: 1; enabled: keys.mode === "compose"; bindings: keys.layers.compose; onActivated: (action, event) => keys.run(action, event) }
    // Tab and Shift+Tab in a list the prompt holds; anywhere else they go on to the layers of priority 1.
    Keymap { priority: 2; enabled: ["compose", "newThread", "pagePrompt"].indexOf(keys.mode) !== -1; bindings: keys.layers.promptList; onActivated: (action, event) => keys.run(action, event) }
    // The shortcuts the user gave the open thread's project actions.
    Keymap { enabled: keys.mode === "compose"; bindings: Shell.state.projectActionKeys; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "newThread"; bindings: keys.layers.newThread; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "userInput"; bindings: keys.layers.userInput; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "revert"; bindings: keys.layers.revert; onActivated: (action, event) => keys.run(action, event) }
    Keymap { objectName: "terminalKeymap"; priority: 1; enabled: keys.mode === "terminal"; bindings: keys.layers.terminal; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "command"; bindings: keys.layers.command; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "select"; bindings: keys.layers.select; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "contextMenu"; bindings: keys.layers.contextMenu; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "rename"; bindings: keys.layers.rename; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "join"; bindings: keys.layers.join; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "ask"; bindings: keys.layers.ask; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "leader"; bindings: keys.layers.leader; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "confirmDelete"; bindings: keys.layers.confirmDelete; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "imagePreview"; bindings: keys.layers.imagePreview; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "diff"; bindings: keys.layers.diff; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "files"; bindings: keys.layers.files; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "pluginPage"; bindings: keys.layers.pluginPage; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "space"; bindings: keys.layers.space; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "pagePrompt"; bindings: keys.layers.pagePrompt; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "fileEdit"; bindings: keys.layers.fileEdit; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "settings"; bindings: keys.layers.settings; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "section"; bindings: keys.layers.section; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "sectionInput"; bindings: keys.layers.sectionInput; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "sectionConfirm"; bindings: keys.layers.sectionConfirm; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "panel"; bindings: keys.layers.panel; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "agents"; bindings: keys.layers.agents; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "commit"; bindings: keys.layers.commit; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "project"; bindings: keys.layers.project; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "find"; bindings: keys.layers.find; onActivated: (action, event) => keys.run(action, event) }
    Keymap { priority: 1; enabled: keys.mode === "filter"; bindings: keys.layers.filter; onActivated: (action, event) => keys.run(action, event) }
    Keymap {
        objectName: "listKeymap"
        name: "list"
        priority: 1
        enabled: keys.mode === "list"
        bindings: keys.layers.list
        readonly property var hostActions: ({ next: "sidebar.list.next", previous: "sidebar.list.previous", out: "sidebar.list.out", "in": "sidebar.list.in", menu: "sidebar.list.menu", leave: "sidebar.list.blur" })
        onActivated: (action, event) => keys.run(hostActions[action] ?? action, event, action)
    }
    Keymap { objectName: "globalKeymap"; enabled: keys.mode !== "terminal"; bindings: keys.layers.global; onActivated: (action, event) => keys.run(action, event) }
}
