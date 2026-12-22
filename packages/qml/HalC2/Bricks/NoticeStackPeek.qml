import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// What the composer says while notices wait behind the one in front
// (Shell.state.noticeStack, NoticeStackController): asking for them draws
// them all, Escape or asking again leaves only the front one.
Item {
    id: peek

    readonly property var stack: Shell.state.noticeStack ?? null
    readonly property int behind: stack ? stack.behind ?? 0 : 0
    readonly property bool expanded: stack?.expanded === true

    objectName: "noticeStackPeek"
    visible: behind > 0
    implicitWidth: toggle.implicitWidth
    implicitHeight: toggle.implicitHeight

    ShellButton {
        id: toggle

        objectName: "noticeStackToggle"
        width: Math.min(implicitWidth, peek.width)
        subtle: true
        iconName: "layers"
        text: peek.expanded ? qsTr("Hide other notices") : peek.behind === 1 ? qsTr("1 other notice") : qsTr("%1 other notices").arg(peek.behind)
        Accessible.name: peek.expanded ? qsTr("Hide other notices") : qsTr("Show other notices")
        onClicked: {
            Shell.dispatch(peek.expanded ? "noticeStack.collapse" : "noticeStack.expand", {});
            forceActiveFocus();
        }

        Keys.onEscapePressed: event => {
            if (!peek.expanded)
                return;
            event.accepted = true;
            Shell.dispatch("noticeStack.collapse", {});
        }
    }
}
