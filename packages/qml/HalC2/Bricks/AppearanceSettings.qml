pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsRows.js" as Rows

// Settings → Appearance, natively: the appearance mode and theme this device
// draws with (Themes), its own themes, the window's layout (LayoutPicker) where
// there is one to choose, and the interface, font and motion rows. Picking a theme is HAL-C2's own; making one is the Theme editor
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
    readonly property var modes: [
        { mode: "system", label: qsTr("System") },
        { mode: "light", label: qsTr("Light") },
        { mode: "dark", label: qsTr("Dark") }
    ]

    // The themes to choose from, the standard look first: it can be copied to
    // start a theme of one's own, but not edited, exported or removed.
    readonly property var offered: [{
            id: "hal-c2",
            label: qsTr("HAL-C2"),
            source: "standard",
            collection: "",
            appearances: ["light", "dark"],
            pictures: Themes.standardPictures
        }].concat(Themes.available)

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

            // The actions go under the title when both do not fit on a line,
            // and wrap when they do not fit on one themselves.
            GridLayout {
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.md
                columns: label.implicitWidth + columnSpacing + actions.wanted <= headingCol.width ? 2 : 1
                columnSpacing: Theme.space.sm
                rowSpacing: Theme.space.sm

                Label {
                    id: label

                    Layout.fillWidth: true
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                }

                Flow {
                    id: actions

                    // As wide as its shown actions are on one line.
                    readonly property real wanted: {
                        let sum = 0;
                        for (const action of children) {
                            if (action.visible) {
                                sum += action.implicitWidth + (sum > 0 ? spacing : 0);
                            }
                        }
                        return sum;
                    }

                    Layout.preferredWidth: Math.min(wanted, headingCol.width)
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

    // The one in use, among pictures or in a segmented row: a raised fill and the
    // accent's ink, never an outline (that is keyboard focus's).
    readonly property color selectedFill: Theme.palette.color("surfaceRaised", "#1f1f24")
    readonly property color selectedInk: Theme.palette.color("accentText", "#60a5fa")

    // The background of what chooses a theme or one of its appearances.
    component ChoiceBackground: Rectangle {
        required property AbstractButton choice
        readonly property color accentSurface: Theme.palette.color("accentSurface", "#27272a")

        radius: Theme.radiusMd
        color: choice.hovered || choice.down ? accentSurface : choice.checked ? page.selectedFill : Qt.alpha(accentSurface, 0)
        border.width: choice.visualFocus ? 2 : 0
        border.color: Theme.palette.color("focus", "#3b82f6")
    }

    // One appearance of a theme, as a picture of the app in it: checked while
    // it is what the app draws in that appearance.
    component PictureChoice: AbstractButton {
        id: pictureChoice

        required property var theme
        required property string appearance
        readonly property bool offered: theme.appearances.indexOf(appearance) >= 0

        implicitHeight: topPadding + picture.height + Theme.space.xs + captionRow.implicitHeight + bottomPadding
        objectName: appearance + ":" + theme.id
        // An appearance the theme lacks keeps its room.
        opacity: offered ? 1 : 0
        enabled: offered
        padding: Theme.space.xs
        hoverEnabled: true
        checked: offered && Themes.chosen[appearance] === theme.id
        text: appearance === "dark" ? qsTr("Dark") : qsTr("Light")
        Accessible.ignored: !offered
        Accessible.name: appearance === "dark" ? qsTr("Use %1 when dark").arg(theme.label) : qsTr("Use %1 when light").arg(theme.label)
        onClicked: Themes.chooseHalf(appearance, theme.id)

        background: ChoiceBackground {
            choice: pictureChoice
        }

        contentItem: Item {
            ThemePicture {
                id: picture

                objectName: "picture"
                width: pictureChoice.availableWidth
                height: implicitHeight
                colors: pictureChoice.theme.pictures[pictureChoice.appearance] ?? ({})
            }

            RowLayout {
                id: captionRow

                x: Theme.space.xxs
                anchors.bottom: parent.bottom
                spacing: Theme.space.xs

                ShellIcon {
                    name: pictureChoice.checked ? "check" : pictureChoice.appearance === "dark" ? "moon" : "sun"
                    size: Theme.icon.sm
                    color: caption.color
                }

                Label {
                    id: caption

                    text: pictureChoice.text
                    color: pictureChoice.checked ? page.selectedInk : page.muted
                    font.pixelSize: Theme.type.meta.size
                    font.weight: pictureChoice.checked ? Font.DemiBold : Font.Normal
                }
            }
        }
    }

    // A theme: its name, which chooses it for every appearance it has, what
    // can be done with it, and a picture to choose for each appearance.
    component ThemeTile: Item {
        id: tile

        required property var modelData
        readonly property bool standard: modelData.source === "standard"
        readonly property bool custom: modelData.source === "custom"
        readonly property bool inUse: Themes.resolvedId === modelData.id
        // What the name alone does not say.
        readonly property string note: {
            const notes = [];
            if (inUse)
                notes.push(qsTr("In use"));
            if (modelData.source === "environment")
                notes.push(qsTr("From this environment"));
            if (modelData.appearances.length === 1)
                notes.push(modelData.appearances[0] === "dark" ? qsTr("Dark only") : qsTr("Light only"));
            if ((modelData.collection ?? "").length > 0)
                notes.push(modelData.collection);
            return notes.join(" · ");
        }

        width: tiles.tileWidth
        height: tileCol.implicitHeight

        ColumnLayout {
            id: tileCol

            width: parent.width
            spacing: Theme.space.xxs

            RowLayout {
                Layout.fillWidth: true
                spacing: 0

                // A collection's variants are picked to remove several at once.
                ShellCheckBox {
                    objectName: "select:" + tile.modelData.id
                    Layout.leftMargin: Theme.space.xs
                    visible: page.themeEditorReady && tile.custom && (tile.modelData.collection ?? "").length > 0
                    checked: page.selected.indexOf(tile.modelData.id) >= 0
                    Accessible.name: qsTr("Select %1").arg(tile.modelData.label)
                    onToggled: page.selected = checked ? page.selected.concat([tile.modelData.id]) : page.selected.filter(id => id !== tile.modelData.id)
                }

                AbstractButton {
                    id: nameChoice

                    objectName: (tile.standard ? "theme:" : "use:") + tile.modelData.id
                    Layout.fillWidth: true
                    implicitHeight: Math.max(24, topPadding + contentItem.implicitHeight + bottomPadding)
                    leftPadding: Theme.space.xs + Theme.space.xxs
                    rightPadding: Theme.space.xs
                    topPadding: Theme.space.xs
                    bottomPadding: Theme.space.xs
                    hoverEnabled: true
                    checked: tile.inUse
                    text: tile.modelData.label
                    Accessible.name: qsTr("Use %1").arg(text)
                    Accessible.description: tile.note
                    ToolTip.visible: hovered
                    ToolTip.text: tile.modelData.appearances.length > 1 ? qsTr("Use for light and dark") : tile.modelData.appearances[0] === "dark" ? qsTr("Use when dark") : qsTr("Use when light")
                    onClicked: Themes.choose(tile.standard ? "" : tile.modelData.id)

                    background: ChoiceBackground {
                        choice: nameChoice
                        // The pictures carry the choice's fill; the name, its ink.
                        color: nameChoice.hovered || nameChoice.down ? accentSurface : Qt.alpha(accentSurface, 0)
                    }

                    contentItem: Item {
                        implicitWidth: name.implicitWidth
                        implicitHeight: name.implicitHeight

                        Label {
                            id: name

                            anchors.verticalCenter: parent.verticalCenter
                            width: Math.min(implicitWidth, parent.width)
                            text: nameChoice.text
                            color: page.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.DemiBold
                            elide: Text.ElideRight
                        }

                        Label {
                            id: note

                            objectName: "note"
                            x: name.width + Theme.space.sm
                            width: Math.max(0, parent.width - x)
                            anchors.baseline: name.baseline
                            visible: text.length > 0
                            text: tile.note
                            color: tile.inUse ? page.selectedInk : page.muted
                            font.pixelSize: Theme.type.meta.size
                            elide: Text.ElideRight
                        }
                    }
                }

                ShellButton {
                    objectName: "duplicate:" + tile.modelData.id
                    visible: page.themeEditorReady
                    subtle: true
                    iconName: "copy"
                    Accessible.name: qsTr("Duplicate %1").arg(tile.modelData.label)
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Duplicate")
                    onClicked: {
                        if (tile.standard)
                            Themes.duplicateStandard();
                        else
                            Themes.duplicate(tile.modelData.id);
                    }
                }

                // Only a theme of one's own is edited, exported or removed.
                ShellButton {
                    objectName: "edit:" + tile.modelData.id
                    visible: page.themeEditorReady && tile.custom
                    subtle: true
                    iconName: "pencil-ruler"
                    Accessible.name: qsTr("Edit %1").arg(tile.modelData.label)
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Edit")
                    onClicked: Themes.edit(Themes.draft(tile.modelData.id))
                }

                ShellButton {
                    objectName: "export:" + tile.modelData.id
                    visible: page.themeEditorReady && tile.custom
                    subtle: true
                    iconName: "download"
                    Accessible.name: qsTr("Export %1").arg(tile.modelData.label)
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Export")
                    onClicked: Themes.exportId = tile.modelData.id
                }

                ShellButton {
                    objectName: "remove:" + tile.modelData.id
                    visible: page.themeEditorReady && tile.custom
                    subtle: true
                    iconName: "x"
                    Accessible.name: qsTr("Remove %1").arg(tile.modelData.label)
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Remove")
                    onClicked: Themes.requestRemove(tile.modelData.id)
                }
            }

            Row {
                Layout.fillWidth: true
                spacing: Theme.space.xs

                Repeater {
                    model: ["light", "dark"]

                    delegate: PictureChoice {
                        required property string modelData

                        width: Math.floor((tile.width - Theme.space.xs) / 2)
                        theme: tile.modelData
                        appearance: modelData
                    }
                }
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

                iconName: chosen ? "check" : ""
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

    // Two themes abreast where each still has room for its name and buttons.
    Flow {
        id: tiles

        readonly property int abreast: page.contentWidth >= 600 * Theme.fontScale ? 2 : 1
        readonly property real tileWidth: Math.floor((width - (abreast - 1) * spacing) / abreast)

        Layout.fillWidth: true
        spacing: Theme.space.lg

        Repeater {
            model: page.offered

            delegate: ThemeTile {}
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
        objectName: "layouts"
        visible: layoutPicker.visible
        text: qsTr("Layout")
    }

    LayoutPicker {
        id: layoutPicker

        Layout.fillWidth: true
        visible: model !== null
    }
}
