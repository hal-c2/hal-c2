pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsRows.js" as Rows

// Settings → Appearance, natively: the appearance mode and theme this device
// draws with (Themes), its own themes, and the interface, font and motion
// rows. Picking a theme is HAL-C2's own; making one is the Theme editor
// plugin's, so creating, editing, duplicating, importing, exporting and
// removing show only while it runs on an environment — and lead to turning
// it on while it is installed but off.
SettingsPage {
    id: page

    objectName: "appearanceSettings"
    title: qsTr("Appearance")
    rows: Rows.appearance

    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    // The Theme editor plugin where an environment has it (one that runs
    // first), and whether its part over the window has loaded: the editor
    // is that part, so a plugin running without it edits nothing.
    readonly property var themeEditorPlugin: {
        let found = null;
        for (const environment of Shell.state.mcPlugins?.environments ?? []) {
            const plugin = (environment.plugins ?? []).find(each => each.id === "theme-editor");
            if (plugin && plugin.status === "running")
                return plugin;
            found = found ?? plugin ?? null;
        }
        return found;
    }
    readonly property bool themeEditorReady: (Shell.state.mcPlugins?.slots ?? []).some(part => part.pluginId === "theme-editor" && part.slot === "window.overlays")
    readonly property bool themeEditorFailed: !themeEditorReady && themeEditorPlugin !== null && themeEditorPlugin.status === "running" && (themeEditorPlugin.filesError ?? "").length > 0
    // The collection variants picked to remove together.
    property var selected: []
    // Whether any theme row has Edit and Remove: every row then keeps their
    // room, so the icons of all rows share columns.
    readonly property bool anyCustom: Themes.available.some(theme => theme.source === "custom")
    readonly property var modes: [
        { mode: "system", label: qsTr("System") },
        { mode: "light", label: qsTr("Light") },
        { mode: "dark", label: qsTr("Dark") }
    ]

    // Options for one appearance's half: the whole theme's choice, then every
    // theme that has that appearance.
    function halfOptions(appearance) {
        const options = [{ id: "", label: qsTr("Same as theme") }];
        for (const theme of Themes.available) {
            if (theme.appearances.indexOf(appearance) >= 0) options.push({ id: theme.id, label: theme.label });
        }
        return options;
    }

    function halfIndex(options, appearance) {
        const id = Themes.halves[appearance] ?? "";
        return Math.max(0, options.findIndex(option => option.id === id));
    }

    component Heading: Item {
        property alias text: label.text
        // What acts on the whole section, at the heading's right.
        default property alias actions: actions.data

        Layout.fillWidth: true
        implicitWidth: headingCol.implicitWidth
        implicitHeight: headingCol.implicitHeight

        ColumnLayout {
            id: headingCol

            width: parent.width
            spacing: Theme.space.sm

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.md
                spacing: Theme.space.sm

                Label {
                    id: label

                    Layout.fillWidth: true
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                }

                RowLayout {
                    id: actions

                    spacing: Theme.space.sm
                }
            }

            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 1
                color: Theme.palette.color("border", "#27272a")
            }
        }
    }

    // The one in use, in a list or a segmented row: a raised fill and the
    // accent's ink, never an outline (that is keyboard focus's).
    readonly property color selectedFill: Theme.palette.color("surfaceRaised", "#1f1f24")
    readonly property color selectedInk: Theme.palette.color("accentText", "#60a5fa")

    // A theme to draw with: a check on the one in use (`checked`), its colors and its name.
    component ThemeChoice: AbstractButton {
        id: choice

        // The theme's canvas, accent and text.
        property var swatch: []
        readonly property color accentSurface: Theme.palette.color("accentSurface", "#27272a")

        Layout.fillWidth: true
        implicitHeight: 32
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        hoverEnabled: true
        font.pixelSize: Theme.type.body.size
        font.weight: Font.Medium

        background: Rectangle {
            radius: Theme.radiusMd
            color: choice.hovered || choice.down ? choice.accentSurface : choice.checked ? page.selectedFill : Qt.alpha(choice.accentSurface, 0)
            border.width: choice.visualFocus ? 2 : 0
            border.color: Theme.palette.color("focus", "#3b82f6")
        }

        contentItem: RowLayout {
            spacing: Theme.space.sm

            // Its room is kept on every row, so the names line up.
            ShellIcon {
                objectName: "chosen"
                opacity: choice.checked ? 1 : 0
                name: "check"
                size: 14
                color: page.selectedInk
            }

            Row {
                spacing: Theme.space.xxs

                Repeater {
                    model: choice.swatch

                    delegate: Rectangle {
                        required property string modelData

                        objectName: "swatch"
                        width: 14
                        height: 14
                        radius: Theme.radiusPill
                        color: modelData
                        border.color: Theme.palette.color("border", "#27272a")
                    }
                }
            }

            Label {
                Layout.fillWidth: true
                text: choice.text
                font: choice.font
                color: choice.checked ? page.selectedInk : page.foreground
                elide: Text.ElideRight
            }
        }
    }

    // The shell's theme file (Theme.path) is drawn over whatever is chosen
    // below, so the page says so: the choices are still saved, and show again
    // once the file is gone.
    Rectangle {
        id: shellTheme

        readonly property string name: Theme.name.length > 0 ? Theme.name : qsTr("theme.json")

        objectName: "shellTheme"
        Layout.fillWidth: true
        visible: Theme.loaded || Theme.lastError.length > 0
        implicitHeight: shellThemeText.implicitHeight + 20
        radius: Theme.radiusMd
        color: Theme.palette.color("surfaceRaised", "#18181b")
        border.color: Theme.palette.color("info", "#3b82f6")

        ColumnLayout {
            id: shellThemeText

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Theme.space.md
            spacing: Theme.space.xs

            Label {
                objectName: "shellThemeTitle"
                Layout.fillWidth: true
                visible: Theme.loaded
                text: qsTr("The shell theme file “%1” is in use").arg(shellTheme.name)
                color: page.foreground
                font.pixelSize: Theme.type.body.size
                font.weight: Font.DemiBold
                wrapMode: Text.Wrap
            }

            Label {
                objectName: "shellThemeEffect"
                Layout.fillWidth: true
                visible: Theme.loaded
                text: (Theme.followsSystemAppearance ? qsTr("Its colors are drawn over the theme chosen below, and it follows the color scheme chosen here.") : qsTr("Its colors are drawn over the theme chosen below, and it keeps the app %1 whatever the color scheme.").arg(Theme.appearance === "dark" ? qsTr("dark") : qsTr("light"))) + " " + qsTr("Your choices are still saved, and show in full once the file is removed.")
                color: page.foreground
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Label {
                objectName: "shellThemeError"
                Layout.fillWidth: true
                visible: text.length > 0
                text: Theme.lastError
                color: Theme.palette.color("errorForeground", "#f87171")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Label {
                objectName: "shellThemePath"
                Layout.fillWidth: true
                text: Theme.path
                color: page.muted
                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                font.pixelSize: Theme.type.caption.size
                wrapMode: Text.WrapAnywhere
            }
        }
    }

    Heading {
        text: qsTr("Color scheme")
    }

    // Three equal segments, whatever their labels' lengths.
    Row {
        id: modesRow

        objectName: "modes"
        Layout.fillWidth: true
        spacing: Theme.space.sm

        Repeater {
            model: page.modes

            delegate: ShellButton {
                required property var modelData

                objectName: "mode:" + modelData.mode
                width: (modesRow.width - Math.max(0, page.modes.length - 1) * modesRow.spacing) / Math.max(1, page.modes.length)
                readonly property bool chosen: Themes.mode === modelData.mode

                text: modelData.label
                hoverFill: chosen ? page.selectedFill : Qt.alpha(accentSurface, accentSurface.a * 0.5)
                checked: chosen
                tint: chosen ? page.selectedInk : Theme.palette.color("text", "#e4e4e7")
                Accessible.name: qsTr("%1 appearance").arg(modelData.label)
                onClicked: Themes.setMode(modelData.mode)
            }
        }
    }

    Heading {
        objectName: "themes"
        text: qsTr("Themes")

        ShellButton {
            objectName: "newTheme"
            visible: page.themeEditorReady
            iconName: "plus"
            text: qsTr("New theme")
            onClicked: {
                // A new theme starts from the active one, saved as a theme of its own.
                const draft = Themes.draft("");
                draft.id = "";
                draft.label = qsTr("%1 copy").arg(draft.label);
                Themes.edit(draft);
            }
        }

        ShellButton {
            objectName: "importTheme"
            visible: page.themeEditorReady
            text: qsTr("Import theme")
            onClicked: {
                Themes.clearImport();
                Themes.importOpen = true;
            }
        }

        // Installed but off, or on without its part: say where editing went
        // instead of hiding it. The plugin's page says why and can restart it.
        ShellButton {
            objectName: "themeEditorOff"
            visible: !page.themeEditorReady && page.themeEditorPlugin !== null && (page.themeEditorPlugin.status !== "running" || page.themeEditorFailed)
            text: page.themeEditorFailed ? qsTr("Edit themes… (the Theme editor did not load)") : qsTr("Edit themes… (turn on the Theme editor plugin)")
            Accessible.name: qsTr("Edit themes")
            onClicked: Shell.dispatch("settings.navigate", { to: "/settings/plugin/" + page.themeEditorPlugin.environment + "/theme-editor" })
        }
    }

    // The standard look: no theme chosen, and the way back from one. It can
    // be copied to start a theme of one's own, but not edited or removed.
    RowLayout {
        Layout.fillWidth: true
        spacing: Theme.space.sm

        ThemeChoice {
            objectName: "theme:hal-c2"
            text: qsTr("HAL-C2")
            swatch: Themes.standardSwatch
            checked: Themes.resolvedId === "hal-c2"
            Accessible.name: qsTr("Use %1").arg(text)
            onClicked: Themes.choose("")
        }

        ShellButton {
            id: standardCopy

            objectName: "duplicate:hal-c2"
            visible: page.themeEditorReady
            subtle: true
            iconName: "copy"
            Accessible.name: qsTr("Duplicate %1").arg(qsTr("HAL-C2"))
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Duplicate")
            onClicked: Themes.duplicateStandard()
        }

        // The room of the buttons it lacks (Export, and Edit and Remove when
        // a row has them), so its Duplicate is in the other rows' column.
        Repeater {
            model: page.themeEditorReady ? (page.anyCustom ? 3 : 1) : 0

            delegate: Item {
                objectName: "slot"
                implicitWidth: standardCopy.implicitWidth
                implicitHeight: standardCopy.implicitHeight
            }
        }
    }

    Repeater {
        model: Themes.available

        delegate: RowLayout {
            id: themeRow

            required property var modelData
            readonly property bool custom: modelData.source === "custom"
            readonly property bool active: Themes.resolvedId === modelData.id

            objectName: "theme:" + modelData.id
            Layout.fillWidth: true
            spacing: Theme.space.sm

            // A collection's variants are picked to remove several at once.
            ShellCheckBox {
                objectName: "select:" + themeRow.modelData.id
                visible: page.themeEditorReady && themeRow.custom && themeRow.modelData.collection.length > 0
                checked: page.selected.indexOf(themeRow.modelData.id) >= 0
                Accessible.name: qsTr("Select %1").arg(themeRow.modelData.label)
                onToggled: page.selected = checked ? page.selected.concat([themeRow.modelData.id]) : page.selected.filter(id => id !== themeRow.modelData.id)
            }

            ThemeChoice {
                objectName: "use:" + themeRow.modelData.id
                text: themeRow.modelData.label
                swatch: themeRow.modelData.swatch ?? []
                checked: themeRow.active
                Accessible.name: qsTr("Use %1").arg(themeRow.modelData.label)
                onClicked: Themes.choose(themeRow.modelData.id)
            }

            Label {
                text: themeRow.modelData.source === "environment" ? qsTr("From this environment") : themeRow.modelData.appearances.length === 1 ? (themeRow.modelData.appearances[0] === "dark" ? qsTr("Dark only") : qsTr("Light only")) : ""
                visible: text.length > 0
                color: page.muted
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                text: themeRow.modelData.collection ?? ""
                visible: text.length > 0
                color: page.muted
                font.pixelSize: Theme.type.meta.size
            }

            ShellButton {
                objectName: "duplicate:" + themeRow.modelData.id
                visible: page.themeEditorReady
                subtle: true
                iconName: "copy"
                Accessible.name: qsTr("Duplicate %1").arg(themeRow.modelData.label)
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Duplicate")
                onClicked: Themes.duplicate(themeRow.modelData.id)
            }

            // Only a theme of one's own is edited or removed; the others
            // keep the room while one shows, so the columns hold.
            ShellButton {
                objectName: "edit:" + themeRow.modelData.id
                visible: page.themeEditorReady && (themeRow.custom || page.anyCustom)
                opacity: themeRow.custom ? 1 : 0
                enabled: themeRow.custom
                Accessible.ignored: !themeRow.custom
                subtle: true
                iconName: "pencil-ruler"
                Accessible.name: qsTr("Edit %1").arg(themeRow.modelData.label)
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Edit")
                onClicked: Themes.edit(Themes.draft(themeRow.modelData.id))
            }

            ShellButton {
                objectName: "export:" + themeRow.modelData.id
                visible: page.themeEditorReady
                subtle: true
                iconName: "download"
                Accessible.name: qsTr("Export %1").arg(themeRow.modelData.label)
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Export")
                onClicked: Themes.exportId = themeRow.modelData.id
            }

            ShellButton {
                objectName: "remove:" + themeRow.modelData.id
                visible: page.themeEditorReady && (themeRow.custom || page.anyCustom)
                opacity: themeRow.custom ? 1 : 0
                enabled: themeRow.custom
                Accessible.ignored: !themeRow.custom
                subtle: true
                iconName: "x"
                Accessible.name: qsTr("Remove %1").arg(themeRow.modelData.label)
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Remove")
                onClicked: Themes.requestRemove(themeRow.modelData.id)
            }
        }
    }

    ShellButton {
        objectName: "removeSelected"
        visible: page.themeEditorReady && page.selected.length > 0
        tint: Theme.palette.color("errorForeground", "#ef4444")
        text: qsTr("Remove selected (%1)").arg(page.selected.length)
        onClicked: {
            Themes.requestRemoveMany(page.selected);
            page.selected = [];
        }
    }

    Heading {
        text: qsTr("Light and dark")
    }

    Repeater {
        model: [
            { appearance: "light", label: qsTr("Light theme") },
            { appearance: "dark", label: qsTr("Dark theme") }
        ]

        delegate: RowLayout {
            id: halfRow

            required property var modelData
            readonly property var options: {
                Themes.available;
                return page.halfOptions(modelData.appearance);
            }

            Layout.fillWidth: true
            spacing: Theme.space.md

            Label {
                Layout.fillWidth: true
                text: halfRow.modelData.label
                wrapMode: Text.Wrap
                color: page.foreground
                font.pixelSize: Theme.type.body.size
            }

            ShellComboBox {
                objectName: "half:" + halfRow.modelData.appearance
                outline: true
                implicitWidth: 220
                model: halfRow.options
                textRole: "label"
                currentIndex: {
                    Themes.halves;
                    return page.halfIndex(halfRow.options, halfRow.modelData.appearance);
                }
                Accessible.name: halfRow.modelData.label
                onActivated: index => Themes.chooseHalf(halfRow.modelData.appearance, halfRow.options[index].id)
            }
        }
    }

}
