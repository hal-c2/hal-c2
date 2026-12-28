pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Dialogs
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Theme editor plugin's part in the shell's `window.overlays` slot: the
// theme editor over the window, its colour picker laid over the app, the
// import dialog and the export file dialog. One self-contained file, as a
// plugin part must be.
//
// The themes themselves are this device's (Themes): the draft is the
// controller's (`Themes.editing`), so unsaved changes outlive the page that
// opened the editor. A canvas and an accent grow the whole palette
// (Themes.derive); the advanced view edits every role, grouped by family
// (Themes.families) and filtered by name. Saving adds or replaces the theme
// and applies it. Without this plugin the themes are still there to pick;
// only this editing goes.
Item {
    id: overlay

    property var plugin
    // The editor and the import dialog, for a host (or a test) that drives them.
    readonly property var editorPopup: editor
    readonly property var importDialog: dialog

    // Picks a colour off the app for the editor (Themes.inspecting): laid
    // over the window, it takes the next click, finds what is drawn under it
    // and hands its colour to Themes.pick. Escape stops without picking.
    Item {
        id: inspector

        // The colour of the topmost thing drawn at a point of the window:
        // searched from the window's root item, so it holds however deep a
        // slot nests this part, which (with this picker) is skipped.
        function colorAt(x, y) {
            let root = inspector;
            while (root.parent)
                root = root.parent;
            return inspector.colorIn(root, x, y);
        }

        // Under `item`, front to back: the deepest visible thing at the point
        // that paints a colour, else `item`'s own colour: a Ljós rectangle's
        // is its `fill`, everything else's its `color`.
        function colorIn(item, x, y) {
            const children = item.children;
            for (let index = children.length - 1; index >= 0; index -= 1) {
                const child = children[index];
                if (child === overlay || !child.visible || child.childAt === undefined) continue;
                if (!child.contains(inspector.mapToItem(child, x, y))) continue;
                const found = inspector.colorIn(child, x, y);
                if (found.length > 0) return found;
            }
            const { fill, color } = item;
            const paint = fill ?? color;
            return paint !== undefined && paint.a > 0 ? paint.toString() : "";
        }

        anchors.fill: parent
        visible: Themes.inspecting
        focus: visible
        Accessible.role: Accessible.Pane
        Accessible.name: qsTr("Pick a colour")
        onVisibleChanged: if (visible) forceActiveFocus()
        Keys.onEscapePressed: Themes.inspecting = false

        MouseArea {
            objectName: "themeInspector"
            anchors.fill: parent
            cursorShape: Qt.CrossCursor
            onClicked: mouse => Themes.pick(inspector.colorAt(mouse.x, mouse.y))
        }
    }

    // The editor itself, over the window.
    ShellPopover {
        id: editor

        readonly property var draft: Themes.editing ?? ({})
        // The colours being edited, by role.
        readonly property var colors: draft.colors ?? ({})
        property string filter: ""
        property bool advanced: false
        readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
        readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
        // The advanced view's rows: a heading per family, then its roles.
        readonly property var rows: {
            const list = [];
            for (const family of Themes.families) {
                const roles = family.roles.filter(role => role.toLowerCase().includes(editor.filter));
                if (roles.length === 0) continue;
                list.push({ heading: family.title, role: "" });
                for (const role of roles) list.push({ heading: "", role: role });
            }
            return list;
        }

        function change(fields) {
            Themes.setEditing(Object.assign({}, draft, fields));
        }

        function setColor(role, value) {
            const next = Object.assign({}, colors);
            next[role] = value.trim();
            // The two a theme is made from grow the rest again.
            const grown = role === "canvas" || role === "accent" ? Themes.derive(next.canvas ?? "", next.accent ?? "") : ({});
            change({ colors: Object.keys(grown).length > 0 && !advanced ? grown : next });
        }

        function save() {
            const saved = Themes.saveCustom({
                id: draft.id,
                label: draft.label,
                appearance: draft.appearance,
                colors: colors
            });
            if (saved.length > 0) Themes.editorOpen = false;
        }

        objectName: "themeEditor"
        anchors.centerIn: parent
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: Item.TopLeft
        width: Math.min(560, parent ? parent.width / scale - 48 : 560)
        // As tall as its content; the advanced list takes what the window allows, up to a cap.
        height: Math.min(advanced ? 640 : implicitHeight, parent ? parent.height / scale - 48 : 640)
        // Not modal, so the window stays usable under it, but the keyboard is the
        // editor's while it is open. Escape is handled by the content rather than
        // the close policy: a popup that closes on Escape turns the window's
        // shortcuts off while it is open, the editor's own toggle among them.
        // A press outside closes it, except the one that picks a colour off the app,
        // and keeps the unsaved changes for the toggle to reopen. Escape, Cancel and
        // Save are the ways that let the draft go: they close through Themes.editorOpen.
        modal: false
        focus: true
        closePolicy: Themes.inspecting ? Popup.NoAutoClose : Popup.CloseOnPressOutside
        padding: 16
        onOpened: name.forceActiveFocus()
        onClosed: if (Themes.editorOpen) Themes.hideEditor()
        Component.onCompleted: if (Themes.editorOpen) open()

        Connections {
            target: Themes

            function onEditorOpenChanged() {
                if (Themes.editorOpen) {
                    editor.open();
                } else {
                    editor.close();
                }
            }

            // The pick, or Escape, hands the keyboard back from the app to the editor.
            function onInspectingChanged() {
                if (!Themes.inspecting && Themes.editorOpen && editor.opened) pickButton.forceActiveFocus();
            }
        }

        component ColorField: Item {
            id: colorField

            required property string role
            property string label: role
            // The editor's colours by role; edited carries the colour typed for this role.
            property var colors: ({})
            signal edited(string value)

            implicitWidth: swatchRow.implicitWidth
            implicitHeight: swatchRow.implicitHeight

            RowLayout {
                id: swatchRow

                anchors.fill: parent
                spacing: 8

                Rectangle {
                    implicitWidth: 18
                    implicitHeight: 18
                    radius: Theme.radiusXs
                    color: colorField.colors[colorField.role] ?? "transparent"
                    border.color: Theme.palette.color("border", "#27272a")
                }

                Label {
                    Layout.fillWidth: true
                    text: colorField.label
                    color: Theme.palette.color("text", "#e4e4e7")
                    font.pixelSize: Theme.type.meta.size
                    elide: Text.ElideRight
                }

                ShellTextField {
                    objectName: "color:" + colorField.role
                    implicitWidth: 140
                    text: colorField.colors[colorField.role] ?? ""
                    Accessible.name: colorField.label
                    onEditingFinished: colorField.edited(text)
                }
            }
        }

        contentItem: ColumnLayout {
            spacing: Theme.space.sm
            Keys.onEscapePressed: Themes.editorOpen = false

            Label {
                text: editor.draft.id ? qsTr("Edit theme") : qsTr("New theme")
                color: editor.foreground
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                ShellTextField {
                    id: name

                    objectName: "name"
                    Layout.fillWidth: true
                    placeholderText: qsTr("Theme name")
                    text: editor.draft.label ?? ""
                    Accessible.name: qsTr("Theme name")
                    onTextEdited: editor.change({ label: text })
                }

                ShellComboBox {
                    objectName: "appearance"
                    outline: true
                    model: [qsTr("Light"), qsTr("Dark")]
                    currentIndex: editor.draft.appearance === "dark" ? 1 : 0
                    Accessible.name: qsTr("Appearance")
                    onActivated: index => editor.change({ appearance: index === 1 ? "dark" : "light" })
                }
            }

            ColorField {
                Layout.fillWidth: true
                role: "canvas"
                colors: editor.colors
                onEdited: value => editor.setColor(role, value)
                label: qsTr("Background")
                visible: !editor.advanced
            }

            ColorField {
                Layout.fillWidth: true
                role: "accent"
                colors: editor.colors
                onEdited: value => editor.setColor(role, value)
                label: qsTr("Accent")
                visible: !editor.advanced
            }


            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                ShellButton {
                    id: pickButton

                    objectName: "pick"
                    subtle: true
                    text: Themes.inspecting ? qsTr("Click the app…") : qsTr("Pick from the app")
                    onClicked: Themes.inspecting = !Themes.inspecting
                }

                Label {
                    objectName: "picked"
                    Layout.fillWidth: true
                    Accessible.ignored: text.length === 0
                    text: {
                        const { color, role, count } = Themes.picked ?? ({});
                        if (!color) return "";
                        return count > 0 ? qsTr("%1 · %2 · used in %3 places").arg(role).arg(color).arg(count) : qsTr("%1 is not one of the theme's colors").arg(color);
                    }
                    color: editor.muted
                    font.pixelSize: Theme.type.meta.size
                    elide: Text.ElideRight
                }
            }

            // The switch to every colour and, once on, their list, which takes the room left.
            Item {
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.preferredHeight: advancedButton.implicitHeight + (editor.advanced ? filterField.implicitHeight + 2 * Theme.space.sm : 0)

                ShellButton {
                    id: advancedButton

                    objectName: "advanced"
                    subtle: true
                    text: editor.advanced ? qsTr("Hide advanced colors") : qsTr("Show advanced colors")
                    onClicked: editor.advanced = !editor.advanced
                }

                ShellTextField {
                    id: filterField

                    objectName: "filter"
                    anchors.top: advancedButton.bottom
                    anchors.topMargin: Theme.space.sm
                    width: parent.width
                    visible: editor.advanced
                    placeholderText: qsTr("Filter colors")
                    Accessible.name: qsTr("Filter colors")
                    onTextEdited: editor.filter = text.trim().toLowerCase()
                }

                Label {
                    anchors.top: filterField.bottom
                    anchors.topMargin: Theme.space.sm
                    visible: editor.advanced && editor.rows.length === 0
                    text: qsTr("No matches.")
                    color: editor.muted
                    font.pixelSize: Theme.type.meta.size
                }

                ListView {
                    objectName: "roles"
                    anchors.top: filterField.bottom
                    anchors.topMargin: Theme.space.sm
                    anchors.bottom: parent.bottom
                    width: parent.width
                    visible: editor.advanced
                    clip: true
                    spacing: 4
                    model: editor.advanced ? editor.rows : []
                    ScrollBar.vertical: ScrollBar {
                        Accessible.name: qsTr("Scroll theme colours")
                    }

                    delegate: Item {
                        id: roleRow

                        required property var modelData

                        width: ListView.view.width
                        height: modelData.role === "" ? 26 : 28

                        Label {
                            anchors.bottom: parent.bottom
                            visible: roleRow.modelData.role === ""
                            text: roleRow.modelData.heading
                            color: editor.muted
                            font.pixelSize: Theme.type.caption.size
                            font.weight: Font.DemiBold
                        }

                        Loader {
                            anchors.fill: parent
                            active: roleRow.modelData.role !== ""
                            sourceComponent: ColorField {
                                role: roleRow.modelData.role
                                colors: editor.colors
                                onEdited: value => editor.setColor(role, value)
                            }
                        }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "cancel"
                    subtle: true
                    text: qsTr("Cancel")
                    onClicked: Themes.editorOpen = false
                }

                ShellButton {
                    objectName: "save"
                    primary: true
                    text: qsTr("Save")
                    enabled: (editor.draft.label ?? "").trim().length > 0
                    onClicked: editor.save()
                }
            }
        }
    }

    // Adds themes to this device (Themes.importFiles, importText): theme
    // files picked, or JSON pasted. A file too large or unreadable says so,
    // and a theme already installed asks whether to update it or keep both.
    // Appearance opens it through Themes.importOpen.
    ShellPopover {
        id: dialog

        readonly property bool conflicted: Themes.importConflicts.length > 0
        readonly property color foreground: Theme.palette.color("text", "#e4e4e7")

        function localPath(url) {
            return decodeURIComponent(url.toString().replace(/^file:\/\//, ""));
        }

        function finish(done) {
            if (done && !conflicted && Themes.importError.length === 0) close();
        }

        objectName: "themeImport"
        parent: Overlay.overlay
        anchors.centerIn: parent
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: Item.TopLeft
        width: Math.min(520, parent ? parent.width / scale - 48 : 520)
        height: Math.min(implicitHeight, parent ? parent.height / scale - 48 : implicitHeight)
        modal: true
        focus: true
        padding: 16
        onOpened: {
            json.clear();
            json.forceActiveFocus();
        }
        // Escape, a press outside and Cancel all leave the same way: whatever
        // still waits on a choice, or just an error, is dropped. A choice
        // already made settled it, so closing after it cancels nothing.
        onClosed: {
            if (conflicted || Themes.importError.length > 0) Themes.resolveImport("cancel");
            if (Themes.importOpen) Themes.importOpen = false;
        }
        Component.onCompleted: if (Themes.importOpen) open()

        Connections {
            target: Themes

            function onImportOpenChanged() {
                if (Themes.importOpen) {
                    dialog.open();
                } else {
                    dialog.close();
                }
            }
        }

        Overlay.modal: ShellScrim {}

        // Pasted JSON grows its field, and the form scrolls inside the window.
        contentItem: Flickable {
            implicitHeight: form.implicitHeight
            contentHeight: form.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar {
                Accessible.name: qsTr("Scroll the import form")
            }

            ColumnLayout {
                id: form

                width: parent.width
                spacing: Theme.space.sm

                Label {
                    text: qsTr("Import theme")
                    color: dialog.foreground
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                }

                ShellButton {
                    objectName: "chooseFiles"
                    iconName: "folder-open"
                    text: qsTr("Choose theme files")
                    onClicked: picker.open()
                }

                ShellTextArea {
                    id: json

                    objectName: "json"
                    Layout.fillWidth: true
                    Layout.preferredHeight: Math.max(160, implicitHeight)
                    placeholderText: qsTr("Or paste a theme's JSON")
                    Accessible.name: qsTr("Theme JSON")
                    // Tab and Shift+Tab leave the field for the buttons rather than indenting the JSON.
                    Keys.onTabPressed: nextItemInFocusChain().forceActiveFocus(Qt.TabFocusReason)
                    Keys.onBacktabPressed: nextItemInFocusChain(false).forceActiveFocus(Qt.BacktabFocusReason)
                    font: Qt.font({ family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace", pixelSize: Theme.type.meta.size })
                }

                Label {
                    objectName: "importError"
                    Layout.fillWidth: true
                    visible: text.length > 0
                    text: Themes.importError
                    color: Theme.palette.color("errorForeground", "#f87171")
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }

                Label {
                    objectName: "importConflict"
                    Layout.fillWidth: true
                    visible: dialog.conflicted
                    text: (Themes.importConflicts.length > 1 ? qsTr("%1 are already installed.") : qsTr("%1 is already installed.")).arg(Themes.importConflicts.join(", "))
                    color: dialog.foreground
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Item {
                        Layout.fillWidth: true
                    }

                    ShellButton {
                        objectName: "cancel"
                        subtle: true
                        text: qsTr("Cancel")
                        onClicked: dialog.close()
                    }

                    ShellButton {
                        objectName: "keepBoth"
                        visible: dialog.conflicted
                        text: qsTr("Keep both")
                        onClicked: {
                            Themes.resolveImport("copy");
                            dialog.finish(true);
                        }
                    }

                    ShellButton {
                        objectName: "updateExisting"
                        visible: dialog.conflicted
                        primary: true
                        text: qsTr("Update existing")
                        onClicked: {
                            Themes.resolveImport("update");
                            dialog.finish(true);
                        }
                    }

                    ShellButton {
                        objectName: "import"
                        visible: !dialog.conflicted
                        primary: true
                        enabled: json.text.trim().length > 0
                        text: qsTr("Add theme")
                        onClicked: dialog.finish(Themes.importText(json.text))
                    }
                }
            }
        }

        FileDialog {
            id: picker

            title: qsTr("Choose theme files")
            fileMode: FileDialog.OpenFiles
            nameFilters: [qsTr("Theme files (*.json)")]
            onAccepted: {
                Themes.importFiles(selectedFiles.map(dialog.localPath));
                dialog.finish(true);
            }
        }
    }

    // Writing a theme out as a file other clients import; Appearance asks
    // through Themes.exportId, which naming a theme here clears.
    FileDialog {
        id: exporter

        title: qsTr("Export theme")
        fileMode: FileDialog.SaveFile
        nameFilters: [qsTr("Theme files (*.json)")]
        defaultSuffix: "json"
        onAccepted: {
            Themes.exportTheme(Themes.exportId, selectedFile.toString().replace(/^file:\/\//, ""));
            Themes.exportId = "";
        }
        onRejected: Themes.exportId = ""

        Connections {
            target: Themes

            function onExportIdChanged() {
                if (Themes.exportId.length > 0) {
                    exporter.currentFile = exporter.currentFolder + "/" + Themes.exportId + ".json";
                    exporter.open();
                }
            }
        }
    }
}
