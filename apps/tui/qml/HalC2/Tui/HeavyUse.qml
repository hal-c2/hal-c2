import OpenTUI

// Says that the open thread's agent uses a lot, and of what, and offers its stop
// (`Shell.state.heavyUse`), under the thread's title. The stop asks first.
Item {
    id: heavy
    objectName: "heavyUse"
    readonly property var use: Shell.state.heavyUse

    flexDirection: "row"
    flexShrink: 0

    Text {
        objectName: "heavyUseText"
        flexGrow: 1
        flexShrink: 1
        text: heavy.use ? heavy.use.text : ""
        color: Theme.colors.warning
        wrapMode: "word"
    }
    Text {
        objectName: "heavyUseStop"
        visible: heavy.use !== null && heavy.use.stop !== ""
        flexShrink: 0
        text: heavy.use ? "  [" + heavy.use.stop + "]" : ""
        color: Theme.colors.accent
        onMouseDown: (mouse) => {
            mouse.accepted = true
            Shell.dispatch("thread.heavy.stop")
        }
    }
}
