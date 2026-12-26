import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Find in thread (`thread.find`): what to look for, which match of how many is
// shown, and the ways to the next and the previous one. Its matches are the
// MC's (Shell.state.threadFind, ThreadFind), marked by the Timeline above
// which it stands. Escape or its cross closes it and gives focus back to what
// had it. ThreadView has one; a layout with a view of its own sets one over
// its timeline and hands the Timeline the same `find`.
Rectangle {
    id: bar

    property var find: Shell.state.threadFind ?? null
    // For fingers: taller buttons, on the whole width.
    property bool roomy: false

    readonly property bool open: find !== null
    readonly property string query: find?.query ?? ""
    readonly property int focusAsked: find?.focus ?? 0
    readonly property string problem: !open ? "" : find.outdated ? qsTr("This environment cannot find text in a thread yet. Update HAL-C2 on it to search here.") : find.error.length > 0 ? qsTr("Could not search this thread: %1").arg(find.error) : ""
    readonly property int buttonSize: roomy ? 44 : Theme.control.md
    // What had focus before the bar took it.
    property Item before: null

    function close() {
        const back = bar.before;
        bar.before = null;
        if (back && back.visible)
            back.forceActiveFocus();
        Shell.dispatch("threadFind.close", {});
    }
    function take() {
        if (!bar.open)
            return;
        field.forceActiveFocus();
        field.selectAll();
    }

    objectName: "findBar"
    implicitHeight: rows.implicitHeight + 2 * Theme.space.xs + 1
    color: Theme.palette.color("surface", "#141417")
    Accessible.role: Accessible.Grouping
    Accessible.name: qsTr("Find in thread")

    onFocusAskedChanged: {
        if (!bar.open)
            return;
        if (!field.activeFocus)
            bar.before = bar.Window.activeFocusItem;
        // Once the bar shows: nothing hidden takes focus.
        Qt.callLater(bar.take);
    }
    // Another environment's thread starts with an empty field.
    onQueryChanged: if (field.text !== bar.query)
        field.text = bar.query

    Keys.onEscapePressed: bar.close()

    ColumnLayout {
        id: rows

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.leftMargin: bar.roomy ? Theme.space.sm : Theme.space.lg
        anchors.rightMargin: Theme.space.sm
        anchors.topMargin: Theme.space.xs
        spacing: Theme.space.xs

        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.space.xs

            ShellTextField {
                id: field

                objectName: "findField"
                Layout.fillWidth: true
                Layout.maximumWidth: bar.roomy ? Number.POSITIVE_INFINITY : 420
                Layout.minimumWidth: 80
                implicitHeight: bar.buttonSize
                placeholderText: qsTr("Find in thread")
                maximumLength: 200
                Accessible.name: qsTr("Find in thread")
                Accessible.description: bar.problem.length > 0 ? bar.problem : count.text
                onTextEdited: Shell.dispatch("threadFind.type", {
                    text: text
                })
                Keys.onPressed: event => {
                    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        Shell.dispatch(event.modifiers & Qt.ShiftModifier ? "threadFind.previous" : "threadFind.next", {});
                        event.accepted = true;
                    } else if (event.matches(StandardKey.Find)) {
                        field.selectAll();
                        event.accepted = true;
                    }
                }
            }

            Label {
                id: count

                objectName: "findCount"
                Layout.leftMargin: Theme.space.xs
                visible: text.length > 0
                text: !bar.open || typeof bar.find.total !== "number" ? "" : bar.find.total === 0 ? qsTr("No results") : qsTr("%1/%2").arg(bar.find.index ?? 0).arg(bar.find.total)
                color: Theme.palette.color("textMuted", "#8b8b93")
                font.pixelSize: Theme.type.meta.size
            }

            ShellButton {
                objectName: "findPrevious"
                implicitWidth: bar.buttonSize
                implicitHeight: bar.buttonSize
                iconName: "chevron-up"
                subtle: true
                enabled: bar.query.trim().length > 0 && !bar.find?.outdated
                Accessible.name: qsTr("Previous match")
                onClicked: Shell.dispatch("threadFind.previous", {})
            }
            ShellButton {
                objectName: "findNext"
                implicitWidth: bar.buttonSize
                implicitHeight: bar.buttonSize
                iconName: "chevron-down"
                subtle: true
                enabled: bar.query.trim().length > 0 && !bar.find?.outdated
                Accessible.name: qsTr("Next match")
                onClicked: Shell.dispatch("threadFind.next", {})
            }
            Item {
                Layout.fillWidth: true
                visible: !bar.roomy
            }
            ShellButton {
                objectName: "findClose"
                implicitWidth: bar.buttonSize
                implicitHeight: bar.buttonSize
                iconName: "x"
                subtle: true
                Accessible.name: qsTr("Close find in thread")
                onClicked: bar.close()
            }
        }

        Label {
            objectName: "findProblem"
            Layout.fillWidth: true
            Layout.bottomMargin: Theme.space.xs
            visible: text.length > 0
            text: bar.problem
            wrapMode: Text.Wrap
            color: Theme.palette.color("text", "#e4e4e7")
            font.pixelSize: Theme.type.meta.size
        }
    }

    Rectangle {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 1
        color: Theme.palette.color("border", "#27272a")
    }
}
