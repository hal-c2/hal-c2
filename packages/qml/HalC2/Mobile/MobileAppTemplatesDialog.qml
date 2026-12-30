import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Mobile touch-friendly App Templates picker & creator driven by `Shell.state.appTemplates`.
Dialog {
    id: dialog

    readonly property var model: Shell.state.appTemplates ?? null
    readonly property bool shouldBeOpen: model?.open === true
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

    objectName: "mobileAppTemplatesDialog"
    modal: true
    anchors.centerIn: parent
    width: Math.min(460, (parent?.width ?? 420) - 24)
    height: Math.min(680, (parent?.height ?? 720) - 48)
    padding: 16
    closePolicy: Popup.CloseOnEscape
    title: qsTr("New app from template")

    Overlay.modal: Rectangle {
        color: Qt.rgba(0, 0, 0, 0.5)
    }

    background: MobileSurface {}

    SystemBack {
        active: dialog.opened
        onInvoked: dialog.reject()
    }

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

    function setOptionValue(key, value) {
        const next = Object.assign({}, optionValues);
        next[key] = value;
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

    function submitCreate() {
        if (!selectedTemplate || !selectedReady || model?.creating === true)
            return;
        Shell.dispatch("templates.create", {
            templateId: selectedTemplate.id,
            name: nameField.text,
            prompt: promptArea.text,
            options: optionValues
        });
    }

    function syncOpenState() {
        if (shouldBeOpen) {
            if (!syncedOpen) {
                syncedOpen = true;
                nameField.text = "";
                promptArea.text = "";
                lastTemplateId = selectedTemplate?.id ?? "";
                resetOptionDefaults(selectedTemplate, false);
                open();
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

    contentItem: ColumnLayout {
        spacing: 10

        Label {
            visible: (dialog.model?.error ?? "").length > 0
            Layout.fillWidth: true
            text: dialog.model?.error ?? ""
            color: "#f87171"
            wrapMode: Text.Wrap
        }

        ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true

            ColumnLayout {
                width: parent.width - 8
                spacing: 10

                Label {
                    text: qsTr("1. Choose a template")
                    font.weight: Font.DemiBold
                    color: Theme.palette.color("text", "#e4e4e7")
                }

                Repeater {
                    model: dialog.templates

                    delegate: Rectangle {
                        required property var modelData
                        readonly property bool selected: modelData.id === dialog.selectedId
                        Layout.fillWidth: true
                        implicitHeight: itemCol.implicitHeight + 16
                        radius: 8
                        color: selected
                            ? Qt.alpha(Theme.palette.color("accent", "#60a5fa"), 0.14)
                            : Theme.palette.color("surfaceRaised", "#141418")
                        border.color: selected
                            ? Theme.palette.color("accent", "#60a5fa")
                            : Theme.palette.color("border", "#27272a")

                        MouseArea {
                            anchors.fill: parent
                            onClicked: Shell.dispatch("templates.select", { id: modelData.id })
                        }

                        ColumnLayout {
                            id: itemCol
                            anchors.fill: parent
                            anchors.margins: 8
                            spacing: 2

                            Label {
                                text: modelData.name ?? modelData.id
                                font.weight: Font.DemiBold
                                color: Theme.palette.color("text", "#e4e4e7")
                            }

                            Label {
                                Layout.fillWidth: true
                                text: modelData.stack?.summary ?? modelData.description ?? ""
                                font.pixelSize: 12
                                color: Theme.palette.color("textMuted", "#a1a1aa")
                                wrapMode: Text.Wrap
                            }
                        }
                    }
                }

                Label {
                    visible: (dialog.selectedTemplate?.options ?? []).length > 0
                    text: qsTr("2. Options & cloud provider")
                    font.weight: Font.DemiBold
                    color: Theme.palette.color("text", "#e4e4e7")
                }

                Repeater {
                    model: dialog.selectedTemplate?.options ?? []

                    delegate: ColumnLayout {
                        id: mobileOptBlock
                        required property var modelData
                        readonly property string optKey: modelData.key ?? modelData.id ?? ""
                        readonly property var activeChoice: dialog.selectedChoiceFor(modelData)
                        Layout.fillWidth: true
                        spacing: 4

                        Label {
                            Layout.fillWidth: true
                            text: mobileOptBlock.modelData.label ?? mobileOptBlock.optKey
                            font.pixelSize: 13
                            font.weight: Font.Medium
                            color: Theme.palette.color("text", "#e4e4e7")
                            wrapMode: Text.Wrap
                        }

                        Label {
                            visible: (mobileOptBlock.modelData.description ?? "").length > 0
                            Layout.fillWidth: true
                            text: mobileOptBlock.modelData.description ?? ""
                            font.pixelSize: 12
                            color: Theme.palette.color("textMuted", "#a1a1aa")
                            wrapMode: Text.Wrap
                        }

                        Flow {
                            visible: mobileOptBlock.modelData.type === "choice"
                            Layout.fillWidth: true
                            spacing: 6

                            Repeater {
                                model: mobileOptBlock.modelData.choices ?? []
                                delegate: MobileButton {
                                    required property var modelData
                                    readonly property bool chosen: dialog.optionValues[mobileOptBlock.optKey] === modelData.value
                                    text: modelData.label ?? modelData.value
                                    primary: chosen
                                    subtle: !chosen
                                    onClicked: dialog.setOptionValue(mobileOptBlock.optKey, modelData.value)
                                }
                            }
                        }

                        Label {
                            visible: mobileOptBlock.modelData.type === "choice"
                                && ((mobileOptBlock.activeChoice?.description ?? "").length > 0
                                    || (mobileOptBlock.activeChoice?.instructions ?? "").length > 0)
                            Layout.fillWidth: true
                            text: {
                                const c = mobileOptBlock.activeChoice;
                                if (!c) return "";
                                const desc = c.description ?? "";
                                const badge = (c.instructions ?? "").length > 0
                                    ? qsTr("Tailored instructions included.")
                                    : "";
                                return desc.length > 0 && badge.length > 0 ? (desc + " · " + badge) : (desc || badge);
                            }
                            font.pixelSize: 11
                            color: Theme.palette.color("accent", "#93c5fd")
                            wrapMode: Text.Wrap
                        }

                        Switch {
                            visible: mobileOptBlock.modelData.type === "boolean"
                            checked: dialog.optionValues[mobileOptBlock.optKey] === true
                            text: checked ? qsTr("Enabled") : qsTr("Disabled")
                            onToggled: dialog.setOptionValue(mobileOptBlock.optKey, checked)
                        }

                        MobileTextField {
                            visible: mobileOptBlock.modelData.type === "text"
                            Layout.fillWidth: true
                            placeholderText: mobileOptBlock.modelData.placeholder ?? ""
                            text: String(dialog.optionValues[mobileOptBlock.optKey] ?? "")
                            onTextEdited: dialog.setOptionValue(mobileOptBlock.optKey, text)
                        }
                    }
                }

                Label {
                    visible: dialog.selectedTemplate !== null && !dialog.selectedReady
                    Layout.fillWidth: true
                    text: dialog.selectedTemplate?.error
                        ?? qsTr("This template package has errors and cannot be used.")
                    color: "#f87171"
                    wrapMode: Text.Wrap
                }

                Label {
                    text: (dialog.selectedTemplate?.options ?? []).length > 0
                        ? qsTr("3. Name your app")
                        : qsTr("2. Name your app")
                    font.weight: Font.DemiBold
                    color: Theme.palette.color("text", "#e4e4e7")
                }

                MobileTextField {
                    id: nameField
                    objectName: "mobileTemplateAppName"
                    Layout.fillWidth: true
                    placeholderText: qsTr("e.g. Family Budget")
                }

                Label {
                    text: (dialog.selectedTemplate?.options ?? []).length > 0
                        ? qsTr("4. What should we build?")
                        : qsTr("3. What should we build?")
                    font.weight: Font.DemiBold
                    color: Theme.palette.color("text", "#e4e4e7")
                }

                TextArea {
                    id: promptArea
                    objectName: "mobileTemplatePrompt"
                    Layout.fillWidth: true
                    Layout.preferredHeight: 110
                    wrapMode: TextArea.Wrap
                    placeholderText: dialog.selectedTemplate?.instructions?.promptPlaceholder
                        ?? qsTr("Describe the app you want in plain language…")
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            MobileButton {
                text: qsTr("Cancel")
                subtle: true
                onClicked: dialog.reject()
            }

            Item { Layout.fillWidth: true }

            MobileButton {
                objectName: "mobileTemplateCreate"
                primary: true
                text: dialog.model?.creating === true ? qsTr("Creating…") : qsTr("Create app")
                enabled: dialog.selectedTemplate !== null
                    && dialog.selectedReady
                    && dialog.model?.creating !== true
                    && nameField.text.trim().length > 0
                onClicked: dialog.submitCreate()
            }
        }
    }
}
