pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages
import "js/settingsRows.js" as Rows

// One row of a native settings page (js/settingsRows.js): its title and
// description, the control for its kind, and a reset while it is off its
// default. Values come from and go to Settings, which knows each key's store.
Item {
    id: row

    required property var spec
    // Settings.setting is not a property: reading the stores it covers makes
    // the value follow them.
    readonly property var value: {
        Settings.device;
        Settings.document;
        return Settings.setting(spec.key);
    }
    readonly property bool atDefault: {
        Settings.device;
        Settings.document;
        return Settings.isDefault(spec.key);
    }
    // Rows the MC keeps wait for its document.
    readonly property bool ready: Settings.onDevice(spec.key) || Settings.ready
    // The selected environments disagree on it.
    readonly property bool mixed: {
        Settings.document;
        return Settings.mixed(spec.key);
    }
    // Why it cannot be changed here: the scope, or a capability an environment lacks.
    readonly property string blocked: {
        Settings.document;
        Shell.state.settingsScope;
        const reason = Settings.disabledReason(spec.key);
        if (reason.length > 0) return reason;
        return spec.needs && !Settings.supports(spec.needs) ? spec.unsupported : "";
    }
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    // Project grouping remembers the mode it was on for turning it back on.
    property string lastGrouping: ""

    objectName: "settingsRow:" + spec.key
    Layout.fillWidth: true
    implicitWidth: rowContent.implicitWidth
    implicitHeight: rowContent.implicitHeight

    function set(next) {
        Settings.set(spec.key, next);
    }

    ColumnLayout {
        id: rowContent

        width: parent.width
        spacing: Theme.space.sm

        GridLayout {
            Layout.fillWidth: true
            columns: Pages.stacks(row.width, control.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.xs

            Item {
                Layout.fillWidth: true
                implicitWidth: mainTextCol.implicitWidth
                implicitHeight: mainTextCol.implicitHeight

                ColumnLayout {
                    id: mainTextCol

                    width: parent.width
                    spacing: Theme.space.xxs

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.space.xs

                        Label {
                            Layout.fillWidth: true
                            Layout.maximumWidth: Math.ceil(implicitWidth)
                            text: row.spec.title
                            color: row.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            wrapMode: Text.Wrap
                        }

                        Label {
                            objectName: "mixed"
                            visible: row.mixed
                            text: qsTr("Mixed")
                            color: row.muted
                            font.pixelSize: Theme.type.meta.size
                        }

                        ShellButton {
                            objectName: "reset"
                            visible: !row.atDefault
                            subtle: true
                            iconName: "undo-2"
                            iconSize: Theme.icon.sm
                            implicitWidth: Theme.control.sm
                            implicitHeight: Theme.control.sm
                            Accessible.name: qsTr("Reset %1 to default").arg(row.spec.title.toLowerCase())
                            ToolTip.visible: hovered
                            ToolTip.text: qsTr("Reset to default")
                            onClicked: Settings.reset(row.spec.key)
                        }

                        Item { Layout.fillWidth: true }
                    }

                    Label {
                        Layout.fillWidth: true
                        text: row.mixed && row.spec.mixedDescription ? row.spec.mixedDescription : Rows.describe(row.spec, row.value)
                        visible: text.length > 0
                        color: row.muted
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.Wrap
                    }

                    Label {
                        objectName: "status"
                        Layout.fillWidth: true
                        text: row.blocked
                        visible: text.length > 0
                        color: Theme.palette.color("warningForeground", "#fbbf24")
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.Wrap
                    }
                }
            }

            Loader {
                id: control
                Layout.alignment: Qt.AlignVCenter
                enabled: row.ready && row.blocked.length === 0
                sourceComponent: {
                    switch (row.spec.kind) {
                    case "switch":
                        return switchControl;
                    case "grouping":
                        return groupingControl;
                    case "settleDays":
                        return settleControl;
                    case "select":
                        return selectControl;
                    case "number":
                        return numberControl;
                    case "text":
                        return textControl;
                    }
                    return null;
                }
            }
        }

        // Inactive settling's days, shown while it is on.
        GridLayout {
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.md
            visible: row.spec.kind === "settleDays" && Rows.settleOn(row.value)
            columns: Pages.stacks(row.width - Theme.space.md, days.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.xs

            Item {
                Layout.fillWidth: true
                implicitWidth: daysTextCol.implicitWidth
                implicitHeight: daysTextCol.implicitHeight

                ColumnLayout {
                    id: daysTextCol

                    width: parent.width
                    spacing: Theme.space.xxs

                    Label {
                        Layout.fillWidth: true
                        text: row.spec.daysTitle ?? ""
                        color: row.foreground
                        font.pixelSize: Theme.type.body.size
                        wrapMode: Text.Wrap
                    }

                    Label {
                        Layout.fillWidth: true
                        text: row.spec.daysDescription ?? ""
                        color: row.muted
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.Wrap
                    }
                }
            }

            ShellSpinBox {
                id: days
                objectName: "days"
                enabled: row.ready
                from: row.spec.min ?? 1
                to: row.spec.max ?? 90
                editable: true
                // Every row has this box, hidden unless it settles: only a
                // settleDays row's value is a number of days.
                value: row.spec.kind !== "settleDays" ? from
                    : Rows.settleOn(row.value) ? row.value : (Settings.defaultOf(row.spec.key) ?? from)
                Accessible.name: row.spec.daysTitle ?? ""
                onValueModified: row.set(value)
            }
        }
    }

    Component {
        id: switchControl

        ShellSwitch {
            objectName: "control"
            // Mixed reads as off: a click turns it on everywhere.
            checked: !row.mixed && row.value === true
            Accessible.name: row.spec.title
            onToggled: row.set(checked)
        }
    }

    Component {
        id: groupingControl

        ShellSwitch {
            objectName: "control"
            checked: Rows.groupingOn(row.value)
            Accessible.name: row.spec.title
            onToggled: {
                if (!checked) row.lastGrouping = row.value;
                row.set(Rows.groupingFromToggle(checked, row.lastGrouping));
            }
        }
    }

    Component {
        id: settleControl

        ShellSwitch {
            objectName: "control"
            checked: Rows.settleOn(row.value)
            Accessible.name: row.spec.title
            onToggled: row.set(Rows.settleFromToggle(checked, Settings.defaultOf(row.spec.key)))
        }
    }

    Component {
        id: selectControl

        ShellComboBox {
            objectName: "control"
            outline: true
            implicitWidth: 220
            model: row.spec.options
            textRole: "label"
            currentIndex: row.mixed ? -1 : Rows.optionIndex(row.spec, row.value)
            displayText: row.mixed ? qsTr("Mixed") : currentText
            Accessible.name: row.spec.title
            onActivated: index => row.set(row.spec.options[index].value)
        }
    }

    Component {
        id: numberControl

        ShellSpinBox {
            objectName: "control"
            from: row.spec.min ?? 0
            to: row.spec.max ?? 100
            stepSize: row.spec.step ?? 1
            editable: true
            value: row.value ?? from
            textFromValue: (number, locale) => number + (row.spec.unit ?? "")
            valueFromText: (text, locale) => Rows.clamp(row.spec, parseInt(text), value)
            Accessible.name: row.spec.title
            onValueModified: row.set(value)
        }
    }

    Component {
        id: textControl

        ShellTextField {
            objectName: "control"
            implicitWidth: 220
            text: row.value ?? ""
            placeholderText: row.spec.placeholder ?? ""
            Accessible.name: row.spec.title
            // Saved when the user is done, not on every key.
            onEditingFinished: if (text !== (row.value ?? "")) row.set(text)
        }
    }
}
