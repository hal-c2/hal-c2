import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// App Templates catalog and builder modal driven by `Shell.state.appTemplates`.
// Non-developers pick a starter template (Elixir + Ash + Ljós / ljos-web / etc.),
// optionally adjust template choices, describe what they want to build, and
// scaffold a ready-to-work project with mise, agent skills, and initial prompt.
Dialog {
    id: dialog

    property bool active: true
    readonly property var model: Shell.state.appTemplates ?? null
    readonly property bool shouldBeOpen: active && (model?.open === true)
    readonly property var templates: model?.filteredTemplates ?? []
    readonly property string selectedId: model?.selectedId ?? ""
    readonly property var selectedTemplate: {
        for (let i = 0; i < templates.length; i++) {
            if (templates[i].id === selectedId)
                return templates[i];
        }
        return templates.length > 0 ? templates[0] : null;
    }
    readonly property bool selectedReady: (selectedTemplate?.status ?? "ready") === "ready"

    property var optionValues: ({})
    property string lastTemplateId: ""
    property bool syncedOpen: false
    property bool showInstallBar: false

    objectName: "appTemplatesDialog"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(920, (parent?.width ?? 960) / scale - 40)
    height: Math.min(680, (parent?.height ?? 740) / scale - 40)
    padding: 20
    closePolicy: Popup.CloseOnEscape

    title: qsTr("New app from template")

    function defaultForOption(opt) {
        if (opt.default !== undefined && opt.default !== null)
            return opt.default;
        if (opt.type === "boolean")
            return false;
        if (opt.type === "choice" && (opt.choices ?? []).length > 0)
            return opt.choices[0].value;
        return "";
    }

    function optionValueIsValid(opt, value) {
        if (value === undefined || value === null)
            return false;
        if (opt.type === "boolean")
            return typeof value === "boolean";
        if (opt.type === "choice") {
            const choices = opt.choices ?? [];
            for (let i = 0; i < choices.length; i++) {
                if (choices[i].value === value)
                    return true;
            }
            return false;
        }
        return typeof value === "string";
    }

    function resetOptionDefaults(tpl, preserveExisting) {
        const next = {};
        const opts = tpl?.options ?? [];
        const current = preserveExisting === true ? (optionValues ?? {}) : {};
        for (let i = 0; i < opts.length; i++) {
            const opt = opts[i];
            const key = opt.key ?? opt.id;
            if (!key)
                continue;
            if (preserveExisting === true && Object.prototype.hasOwnProperty.call(current, key) && optionValueIsValid(opt, current[key]))
                next[key] = current[key];
            else
                next[key] = defaultForOption(opt);
        }
        const prev = optionValues ?? {};
        const nextKeys = Object.keys(next);
        const prevKeys = Object.keys(prev);
        let changed = nextKeys.length !== prevKeys.length;
        if (!changed) {
            for (let i = 0; i < nextKeys.length; i++) {
                const k = nextKeys[i];
                if (!Object.prototype.hasOwnProperty.call(prev, k) || prev[k] !== next[k]) {
                    changed = true;
                    break;
                }
            }
        }
        if (changed)
            optionValues = next;
    }

    function selectedChoiceFor(opt) {
        if (!opt || opt.type !== "choice")
            return null;
        const key = opt.key ?? opt.id;
        const val = optionValues[key];
        const choices = opt.choices ?? [];
        for (let i = 0; i < choices.length; i++) {
            if (choices[i].value === val)
                return choices[i];
        }
        return choices.length > 0 ? choices[0] : null;
    }

    function setOptionValue(id, value) {
        const next = Object.assign({}, optionValues);
        next[id] = value;
        optionValues = next;
    }

    function submitCreate() {
        if (!selectedTemplate || !selectedReady || model?.creating === true)
            return;
        Shell.dispatch("templates.create", {
            templateId: selectedTemplate.id,
            name: appNameField.text,
            prompt: promptField.text,
            options: optionValues
        });
    }

    function submitInstall(acceptUnsigned) {
        const url = acceptUnsigned === true
            ? (model?.pendingUnsignedUrl ?? "").trim()
            : installUrlField.text.trim();
        if (url.length === 0 || model?.installing === true)
            return;
        Shell.dispatch("templates.install", {
            url: url,
            acceptUnsigned: acceptUnsigned === true
        });
        if (acceptUnsigned === true) {
            installUrlField.text = "";
            showInstallBar = false;
        }
    }

    function syncOpenState() {
        if (shouldBeOpen) {
            if (!syncedOpen) {
                syncedOpen = true;
                appNameField.text = "";
                promptField.text = "";
                lastTemplateId = selectedTemplate?.id ?? "";
                resetOptionDefaults(selectedTemplate, false);
                open();
                appNameField.forceActiveFocus();
            }
        } else if (syncedOpen || visible || opened) {
            syncedOpen = false;
            lastTemplateId = "";
            close();
        }
    }

    Component.onCompleted: {
        if (shouldBeOpen)
            Qt.callLater(syncOpenState);
    }

    onShouldBeOpenChanged: syncOpenState()
    onClosed: syncedOpen = false

    onSelectedTemplateChanged: {
        const nextId = selectedTemplate?.id ?? "";
        if (nextId !== lastTemplateId) {
            lastTemplateId = nextId;
            resetOptionDefaults(selectedTemplate, false);
        } else {
            resetOptionDefaults(selectedTemplate, true);
        }
    }

    onRejected: Shell.dispatch("templates.close")

    Overlay.modal: ShellScrim {}
    background: ShellPopoverSurface {}

    header: Pane {
        topPadding: 20
        leftPadding: 20
        rightPadding: 20
        bottomPadding: 8
        background: Item {}

        contentItem: RowLayout {
            spacing: 10

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2

                Label {
                    text: dialog.title
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                    color: Theme.palette.color("text", "#e4e4e7")
                }

                Label {
                    text: qsTr("Pick a ready-made stack, tell HAL-C2 what to build, and start in one click.")
                    font.pixelSize: Theme.type.caption.size
                    color: Theme.palette.color("textMuted", "#a1a1aa")
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                }
            }

            ShellButton {
                objectName: "templatesInstallToggle"
                text: dialog.showInstallBar ? qsTr("Hide install") : qsTr("Install from URL")
                onClicked: dialog.showInstallBar = !dialog.showInstallBar
            }

            ShellButton {
                objectName: "templatesRescan"
                text: qsTr("Refresh")
                enabled: dialog.model?.loading !== true
                onClicked: Shell.dispatch("templates.rescan", {})
            }
        }
    }

    contentItem: ColumnLayout {
        spacing: 12

        // Optional URL installer bar
        Rectangle {
            visible: dialog.showInstallBar || (dialog.model?.pendingUnsignedUrl ?? "").length > 0
            Layout.fillWidth: true
            implicitHeight: installCol.implicitHeight + 16
            radius: 8
            color: Theme.palette.color("surfaceRaised", "#18181b")
            border.color: Theme.palette.color("border", "#27272a")

            ColumnLayout {
                id: installCol
                anchors.fill: parent
                anchors.margins: 8
                spacing: 8

                RowLayout {
                    visible: dialog.showInstallBar
                    Layout.fillWidth: true
                    spacing: 8

                    ShellTextField {
                        id: installUrlField
                        objectName: "templatesInstallUrlField"
                        Layout.fillWidth: true
                        placeholderText: qsTr("https://example.com/my-template.zip")
                        onAccepted: dialog.submitInstall(false)
                    }

                    ShellButton {
                        objectName: "templatesInstallSubmit"
                        text: dialog.model?.installing === true ? qsTr("Installing…") : qsTr("Install")
                        enabled: dialog.model?.installing !== true && installUrlField.text.trim().length > 0
                        onClicked: dialog.submitInstall(false)
                    }
                }

                // Explicit consent prompt when installing an unsigned remote template
                Rectangle {
                    visible: (dialog.model?.pendingUnsignedUrl ?? "").length > 0
                    Layout.fillWidth: true
                    implicitHeight: unsignedRow.implicitHeight + 14
                    radius: 6
                    color: "#3b2f13"
                    border.color: "#d97706"

                    RowLayout {
                        id: unsignedRow
                        anchors.fill: parent
                        anchors.margins: 7
                        spacing: 8

                        Label {
                            Layout.fillWidth: true
                            text: (dialog.model?.pendingUnsignedMessage ?? "").length > 0
                                ? dialog.model.pendingUnsignedMessage
                                : qsTr("This template package is unsigned. Only install templates from sources you trust.")
                            color: "#fde68a"
                            font.pixelSize: Theme.type.caption.size
                            wrapMode: Text.Wrap
                        }

                        ShellButton {
                            objectName: "templatesUnsignedCancel"
                            text: qsTr("Cancel")
                            subtle: true
                            onClicked: Shell.dispatch("templates.cancelUnsigned", {})
                        }

                        ShellButton {
                            objectName: "templatesUnsignedConfirm"
                            text: qsTr("Install unsigned anyway")
                            primary: true
                            enabled: dialog.model?.installing !== true
                            onClicked: dialog.submitInstall(true)
                        }
                    }
                }
            }
        }

        // Category pills + search
        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Repeater {
                model: [
                    { id: "all", label: qsTr("All") },
                    { id: "desktop", label: qsTr("Desktop") },
                    { id: "web", label: qsTr("Web") },
                    { id: "business", label: qsTr("Business") },
                    { id: "communications", label: qsTr("Comms") },
                    { id: "plugin", label: qsTr("Plugin") }
                ]

                delegate: ShellButton {
                    required property var modelData
                    readonly property bool active: (dialog.model?.category ?? "all") === modelData.id
                    text: modelData.label
                    checked: active
                    onClicked: Shell.dispatch("templates.filter", { category: modelData.id })
                }
            }

            Item { Layout.fillWidth: true }

            ShellTextField {
                id: searchField
                objectName: "templatesSearchField"
                Layout.preferredWidth: 210
                placeholderText: qsTr("Search templates…")
                text: dialog.model?.query ?? ""
                onTextEdited: Shell.dispatch("templates.filter", { query: text })
            }
        }

        // Error banner
        Rectangle {
            visible: (dialog.model?.error ?? "").length > 0
            Layout.fillWidth: true
            implicitHeight: errLabel.implicitHeight + 14
            radius: 6
            color: "#3f1d24"
            border.color: "#dc2626"

            Label {
                id: errLabel
                anchors.fill: parent
                anchors.margins: 7
                text: dialog.model?.error ?? ""
                color: "#fecaca"
                font.pixelSize: Theme.type.caption.size
                wrapMode: Text.Wrap
            }
        }

        // Two-column body: catalog list + selected template configurator
        RowLayout {
            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: 16

            // Left: template cards
            ScrollView {
                Layout.preferredWidth: 320
                Layout.fillHeight: true
                clip: true

                ListView {
                    id: templateList
                    objectName: "templatesList"
                    model: dialog.templates
                    spacing: 8

                    delegate: Rectangle {
                        required property var modelData
                        readonly property bool selected: modelData.id === dialog.selectedId

                        width: ListView.view.width - 8
                        implicitHeight: cardCol.implicitHeight + 20
                        radius: 8
                        color: selected
                            ? Qt.alpha(Theme.palette.color("accent", "#60a5fa"), 0.14)
                            : Theme.palette.color("surfaceRaised", "#141418")
                        border.color: selected
                            ? Theme.palette.color("accent", "#60a5fa")
                            : Theme.palette.color("border", "#27272a")
                        border.width: selected ? 1.5 : 1

                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: Shell.dispatch("templates.select", { id: modelData.id })
                        }

                        ColumnLayout {
                            id: cardCol
                            anchors.fill: parent
                            anchors.margins: 10
                            spacing: 4

                            RowLayout {
                                Layout.fillWidth: true
                                spacing: 6

                                Label {
                                    Layout.fillWidth: true
                                    text: modelData.name ?? modelData.id
                                    font.pixelSize: Theme.type.body.size
                                    font.weight: Font.DemiBold
                                    color: Theme.palette.color("text", "#e4e4e7")
                                    elide: Text.ElideRight
                                }

                                Label {
                                    text: modelData.bundled === true ? qsTr("Built-in") : ("v" + (modelData.version ?? ""))
                                    font.pixelSize: Theme.type.caption.size
                                    color: Theme.palette.color("textMuted", "#a1a1aa")
                                }
                            }

                            Label {
                                Layout.fillWidth: true
                                text: modelData.description ?? ""
                                font.pixelSize: Theme.type.caption.size
                                color: Theme.palette.color("textMuted", "#a1a1aa")
                                wrapMode: Text.Wrap
                                maximumLineCount: 2
                                elide: Text.ElideRight
                            }

                            Label {
                                Layout.fillWidth: true
                                visible: (modelData.stack?.summary ?? "").length > 0
                                text: modelData.stack?.summary ?? ""
                                font.pixelSize: Theme.type.caption.size
                                color: Theme.palette.color("accent", "#93c5fd")
                                elide: Text.ElideRight
                            }
                        }
                    }
                }
            }

            // Right: template details + user build instructions
            ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true

                ColumnLayout {
                    width: parent.width - 12
                    spacing: 12

                    Label {
                        visible: dialog.selectedTemplate === null
                        text: dialog.model?.loading === true
                            ? qsTr("Loading templates…")
                            : qsTr("No templates match your search.")
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                    }

                    ColumnLayout {
                        visible: dialog.selectedTemplate !== null
                        Layout.fillWidth: true
                        spacing: 10

                        Label {
                            Layout.fillWidth: true
                            text: dialog.selectedTemplate?.name ?? ""
                            font.pixelSize: Theme.type.title.size
                            font.weight: Font.DemiBold
                            color: Theme.palette.color("text", "#e4e4e7")
                        }

                        Label {
                            Layout.fillWidth: true
                            text: dialog.selectedTemplate?.description ?? ""
                            font.pixelSize: Theme.type.body.size
                            color: Theme.palette.color("textMuted", "#a1a1aa")
                            wrapMode: Text.Wrap
                        }

                        // Stack summary chip box
                        Rectangle {
                            Layout.fillWidth: true
                            implicitHeight: stackCol.implicitHeight + 16
                            radius: 8
                            color: Theme.palette.color("surfaceRaised", "#141418")
                            border.color: Theme.palette.color("border", "#27272a")

                            ColumnLayout {
                                id: stackCol
                                anchors.fill: parent
                                anchors.margins: 8
                                spacing: 4

                                Label {
                                    text: qsTr("Stack & tools (managed with mise)")
                                    font.pixelSize: Theme.type.caption.size
                                    font.weight: Font.DemiBold
                                    color: Theme.palette.color("textMuted", "#a1a1aa")
                                }

                                Label {
                                    Layout.fillWidth: true
                                    text: dialog.selectedTemplate?.stack?.summary ?? ""
                                    font.pixelSize: Theme.type.body.size
                                    color: Theme.palette.color("text", "#e4e4e7")
                                    wrapMode: Text.Wrap
                                }

                                Label {
                                    Layout.fillWidth: true
                                    visible: Object.keys(dialog.selectedTemplate?.mise?.skills ?? {}).length > 0
                                    text: {
                                        const skillsMap = dialog.selectedTemplate?.mise?.skills ?? {};
                                        const names = Object.keys(skillsMap).sort().join(", ");
                                        return qsTr("Included skills: %1").arg(names);
                                    }
                                    font.pixelSize: Theme.type.caption.size
                                    color: Theme.palette.color("textMuted", "#a1a1aa")
                                    wrapMode: Text.Wrap
                                }
                            }
                        }

                        // Warning if selected template has package errors
                        Rectangle {
                            visible: dialog.selectedTemplate !== null && !dialog.selectedReady
                            Layout.fillWidth: true
                            implicitHeight: tplErrLabel.implicitHeight + 14
                            radius: 6
                            color: "#3f1d24"
                            border.color: "#dc2626"

                            Label {
                                id: tplErrLabel
                                anchors.fill: parent
                                anchors.margins: 7
                                text: dialog.selectedTemplate?.error
                                    ?? qsTr("This template package has errors and cannot be used.")
                                color: "#fecaca"
                                font.pixelSize: Theme.type.caption.size
                                wrapMode: Text.Wrap
                            }
                        }

                        // App name field
                        Label {
                            text: qsTr("App name")
                            font.pixelSize: Theme.type.caption.size
                            font.weight: Font.DemiBold
                            color: Theme.palette.color("text", "#e4e4e7")
                        }

                        ShellTextField {
                            id: appNameField
                            objectName: "templateAppNameField"
                            Layout.fillWidth: true
                            placeholderText: qsTr("e.g. Acme Invoice Tracker")
                            onAccepted: promptField.forceActiveFocus()
                        }

                        // Dynamic template options (including cloud provider selection)
                        Repeater {
                            model: dialog.selectedTemplate?.options ?? []

                            delegate: ColumnLayout {
                                id: optionBlock
                                required property var modelData
                                readonly property string optKey: modelData.key ?? modelData.id ?? ""
                                readonly property var activeChoice: dialog.selectedChoiceFor(modelData)
                                Layout.fillWidth: true
                                spacing: 4

                                Label {
                                    text: optionBlock.modelData.label ?? optionBlock.optKey
                                    font.pixelSize: Theme.type.caption.size
                                    font.weight: Font.DemiBold
                                    color: Theme.palette.color("text", "#e4e4e7")
                                }

                                Label {
                                    visible: (optionBlock.modelData.description ?? "").length > 0
                                    text: optionBlock.modelData.description ?? ""
                                    font.pixelSize: Theme.type.caption.size
                                    color: Theme.palette.color("textMuted", "#a1a1aa")
                                    wrapMode: Text.Wrap
                                    Layout.fillWidth: true
                                }

                                Flow {
                                    visible: optionBlock.modelData.type === "choice"
                                    Layout.fillWidth: true
                                    spacing: 6

                                    Repeater {
                                        model: optionBlock.modelData.choices ?? []
                                        delegate: ShellButton {
                                            required property var modelData
                                            text: modelData.label ?? modelData.value
                                            checked: dialog.optionValues[optionBlock.optKey] === modelData.value
                                            onClicked: dialog.setOptionValue(optionBlock.optKey, modelData.value)
                                        }
                                    }
                                }

                                Label {
                                    visible: optionBlock.modelData.type === "choice"
                                        && ((optionBlock.activeChoice?.description ?? "").length > 0
                                            || (optionBlock.activeChoice?.instructions ?? "").length > 0)
                                    Layout.fillWidth: true
                                    text: {
                                        const c = optionBlock.activeChoice;
                                        if (!c) return "";
                                        const parts = [];
                                        if ((c.description ?? "").length > 0)
                                            parts.push(c.description);
                                        if ((c.instructions ?? "").length > 0)
                                            parts.push(qsTr("Adds tailored instructions to AGENTS.md & starter prompt."));
                                        const tools = Object.keys(c.miseTools ?? {});
                                        if (tools.length > 0)
                                            parts.push(qsTr("Adds mise tools: %1").arg(tools.join(", ")));
                                        return parts.join(" · ");
                                    }
                                    font.pixelSize: Theme.type.caption.size
                                    color: Theme.palette.color("accent", "#93c5fd")
                                    wrapMode: Text.Wrap
                                }

                                CheckBox {
                                    visible: optionBlock.modelData.type === "boolean"
                                    checked: dialog.optionValues[optionBlock.optKey] === true
                                    text: checked ? qsTr("Enabled") : qsTr("Disabled")
                                    onToggled: dialog.setOptionValue(optionBlock.optKey, checked)
                                }

                                ShellTextField {
                                    visible: optionBlock.modelData.type === "text"
                                    Layout.fillWidth: true
                                    placeholderText: optionBlock.modelData.placeholder ?? ""
                                    text: String(dialog.optionValues[optionBlock.optKey] ?? "")
                                    onTextEdited: dialog.setOptionValue(optionBlock.optKey, text)
                                }
                            }
                        }

                        // User build instructions prompt
                        Label {
                            text: qsTr("What do you want to build?")
                            font.pixelSize: Theme.type.caption.size
                            font.weight: Font.DemiBold
                            color: Theme.palette.color("text", "#e4e4e7")
                        }

                        ScrollView {
                            Layout.fillWidth: true
                            Layout.preferredHeight: 130
                            clip: true

                            TextArea {
                                id: promptField
                                objectName: "templatePromptField"
                                wrapMode: TextArea.Wrap
                                color: Theme.palette.color("text", "#e4e4e7")
                                placeholderTextColor: Theme.palette.color("textMuted", "#71717a")
                                placeholderText: dialog.selectedTemplate?.instructions?.promptPlaceholder
                                    ?? qsTr("Describe your app in plain language — what it should do, who uses it, and any screens or features you want.")
                                padding: 10
                                background: Rectangle {
                                    radius: 6
                                    color: Theme.palette.color("surface", "#0f0f12")
                                    border.color: promptField.activeFocus
                                        ? Theme.palette.color("accent", "#60a5fa")
                                        : Theme.palette.color("border", "#27272a")
                                }
                            }
                        }
                    }
                }
            }
        }

        // Footer actions
        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            ShellButton {
                objectName: "templateUninstallButton"
                visible: dialog.selectedTemplate !== null
                    && (dialog.selectedTemplate.source === "user"
                        || (dialog.selectedTemplate.passedOver !== null
                            && dialog.selectedTemplate.passedOver !== undefined))
                text: qsTr("Uninstall template")
                enabled: dialog.model?.installing !== true
                onClicked: Shell.dispatch("templates.uninstall", { id: dialog.selectedTemplate.id })
            }

            Item { Layout.fillWidth: true }

            ShellButton {
                objectName: "templateCancelButton"
                text: qsTr("Cancel")
                onClicked: dialog.reject()
            }

            ShellButton {
                objectName: "templateCreateButton"
                primary: true
                text: dialog.model?.creating === true ? qsTr("Creating app…") : qsTr("Create app")
                enabled: dialog.selectedTemplate !== null
                    && dialog.selectedReady
                    && dialog.model?.creating !== true
                    && appNameField.text.trim().length > 0
                onClicked: dialog.submitCreate()
            }
        }
    }
}
