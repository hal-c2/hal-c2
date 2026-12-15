pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Settings → MCP connectors: the MCP servers configured once on the selected
// environments and given to every agent session (`mcpConnectors` in the MC's
// settings, through the Settings singleton like every other MC row). A value
// marked secret is sent once and kept by the MC; the page reads it back only
// as "set". While a project is being edited, the page instead turns each
// connector on or off for that project (`disabledMcpConnectors`).
// Below them, read-only, the servers projects bring in their own .mcp.json
// (`projectMcpConfigs`): what each trusted project's agents also get, and why
// an untrusted or malformed one gives them nothing.
SettingsPage {
    id: page

    readonly property bool projectScope: (scope?.kind ?? "") === "project"
    // What the page edits (`scope`, SettingsPage's): another environment,
    // selection of them or project discards the draft, which belongs to the
    // list it was read from.
    readonly property string scopeKey: JSON.stringify([scope?.kind ?? "", scope?.projectKey ?? "",
        scope?.environmentId ?? "", scope?.targets ?? []])
    readonly property bool ready: Settings.ready
    readonly property string blocked: Settings.disabledReason("mcpConnectors")
    readonly property bool editable: ready && blocked === ""
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color danger: Theme.palette.color("errorForeground", "#ef4444")
    readonly property var projectConfigs: Shell.state.projectMcpConfigs ?? null

    // The stored list, following the MC document.
    readonly property var stored: {
        Settings.document;
        return Settings.setting("mcpConnectors") ?? [];
    }
    readonly property var disabledHere: {
        Settings.document;
        return Settings.setting("disabledMcpConnectors") ?? [];
    }

    // The editable copy. It follows the stored list until the user changes
    // something, and again once a save lands.
    property var connectors: []
    property bool dirty: false
    // The save in flight: what it wrote, and that with its secrets redacted.
    // The draft stays until the save lands, so one the MC refused (the
    // failure is toasted) is still there to retry.
    property var pending: null

    function reload() {
        connectors = JSON.parse(JSON.stringify(stored));
        dirty = false;
        pending = null;
    }

    onStoredChanged: {
        if (!dirty || (pending !== null && landed(pending)))
            reload();
    }
    onScopeKeyChanged: reload()
    Component.onCompleted: reload()

    // Whether the stored list is now what `save` wrote: as written, or as the
    // MC reads it back with its secrets redacted, unrefused. A save that only
    // gives a secret a new value reads back as before, so the refusal (which
    // sets `Settings.error`; a landed save clears it) is what tells them apart.
    function landed(save) {
        return JSON.stringify(cleanedOf(stored)) === save.wrote
            || (Settings.error === "" && JSON.stringify(redactedOf(stored)) === save.shape);
    }

    function edited(next) {
        connectors = next;
        dirty = true;
        // An edit after a save started is not in it.
        pending = null;
    }

    function patch(index, changes) {
        const next = connectors.slice();
        next[index] = Object.assign({}, next[index], changes);
        edited(next);
    }

    function patchEntries(index, kind, entries) {
        const changes = {};
        changes[kind] = entries;
        patch(index, changes);
    }

    // A connector is ready to save with a usable name (`hal-c2` is HAL-C2's
    // own server) and what its transport runs.
    function valid(connector) {
        const name = (connector.name ?? "").trim();
        if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name) || name === "hal-c2") return false;
        if ((connector.transport ?? "stdio") === "http")
            return /^https?:\/\//.test((connector.url ?? "").trim());
        return (connector.command ?? "").trim().length > 0;
    }

    readonly property bool saveable: connectors.every(c => valid(c))

    // What is written: no entry without a name, and a secret left blank
    // stays the redacted entry the MC keeps, never an empty new secret.
    function cleaned() {
        return cleanedOf(connectors);
    }

    function cleanedOf(list) {
        return (list ?? []).map(c => {
            const out = {
                id: c.id, name: (c.name ?? "").trim(), transport: c.transport ?? "stdio",
                enabled: c.enabled !== false
            };
            const keep = list => (list ?? []).filter(e => (e.name ?? "").trim().length > 0)
                .map(e => {
                    const entry = { name: e.name.trim(), value: e.value ?? "" };
                    if (e.sensitive) entry.sensitive = true;
                    if (e.valueRedacted && entry.value === "") entry.valueRedacted = true;
                    return entry;
                });
            if (out.transport === "http") {
                out.url = (c.url ?? "").trim();
                out.headers = keep(c.headers);
            } else {
                out.command = (c.command ?? "").trim();
                out.args = c.args ?? [];
                out.env = keep(c.env);
            }
            return out;
        });
    }

    // `list` as written, with no secret's value: what the MC reads back.
    function redactedOf(list) {
        return cleanedOf(list).map(c => {
            const out = Object.assign({}, c);
            for (const kind of ["env", "headers"]) {
                if (out[kind])
                    out[kind] = out[kind].map(e => e.sensitive ? { name: e.name, sensitive: true } : e);
            }
            return out;
        });
    }

    function save() {
        const wrote = cleaned();
        if (JSON.stringify(wrote) === JSON.stringify(cleanedOf(stored))) {
            reload();
            return;
        }
        pending = { wrote: JSON.stringify(wrote), shape: JSON.stringify(redactedOf(wrote)) };
        Settings.set("mcpConnectors", wrote);
    }

    // Turning a connector on or off and removing it take effect at once, on
    // the stored list: the rest of an unsaved draft (one another connector
    // makes unsaveable, say) is neither written with it nor in its way.
    function commitNow(id, change) {
        if (!dirty) {
            connectors = change(connectors);
            dirty = true;
            save();
            return;
        }
        edited(change(connectors));
        if (stored.some(c => c.id === id))
            Settings.set("mcpConnectors", cleanedOf(change(stored)));
    }

    function setEnabled(id, on) {
        commitNow(id, list => list.map(c => c.id === id ? Object.assign({}, c, { enabled: on }) : c));
    }

    function removeConnector(id) {
        commitNow(id, list => list.filter(c => c.id !== id));
    }

    function addConnector() {
        edited(connectors.concat([{
            id: "mcp-" + Date.now().toString(36) + "-" + connectors.length,
            name: "", transport: "stdio", command: "", args: [], env: [], url: "", headers: []
        }]));
    }

    // Arguments on one line, each kept whole across an edit: one that is
    // empty or holds a space, a quote or a backslash is written in double
    // quotes with `"` and `\` escaped, and read back the way a shell would.
    function joinArgs(args) {
        return (args ?? []).map(a => /^[^\s"'\\]+$/.test(a) ? a
            : '"' + a.replace(/[\\"]/g, m => "\\" + m) + '"').join(" ");
    }

    function splitArgs(text) {
        const args = [];
        let current = null;
        let quote = "";
        for (let i = 0; i < text.length; i++) {
            const ch = text[i];
            if (quote !== "") {
                if (ch === quote)
                    quote = "";
                else if (ch === "\\" && quote === '"' && i + 1 < text.length)
                    current += text[++i];
                else
                    current += ch;
            } else if (/\s/.test(ch)) {
                if (current !== null)
                    args.push(current);
                current = null;
            } else if (ch === '"' || ch === "'") {
                quote = ch;
                current = current ?? "";
            } else if (ch === "\\" && i + 1 < text.length) {
                current = (current ?? "") + text[++i];
            } else {
                current = (current ?? "") + ch;
            }
        }
        if (current !== null)
            args.push(current);
        return args;
    }

    function setProjectEnabled(connector, on) {
        const disabled = disabledHere.filter(id => id !== connector.id);
        if (!on) disabled.push(connector.id);
        Settings.set("disabledMcpConnectors", disabled);
    }

    objectName: "mcpConnectorsSettings"
    title: qsTr("MCP connectors")

    component Caption: Label {
        Layout.fillWidth: true
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    SettingsScopeSentence {}

    Caption {
        text: page.projectScope
            ? qsTr("Connectors are configured for the whole environment. Here you can turn each one off for this project's agents.")
            : qsTr("MCP servers configured once here are given to every new agent session, beside HAL-C2's own tools. Values marked Secret are kept by this machine and never shown again.")
    }

    Caption {
        objectName: "blocked"
        visible: !page.projectScope && page.blocked !== ""
        text: page.blocked
    }

    Caption {
        objectName: "empty"
        visible: page.connectors.length === 0
        text: qsTr("No connectors yet. Add one to give its tools to every agent.")
    }

    // One connector's name/value entries (env for stdio, headers for HTTP).
    component Entries: Item {
        id: entries

        required property int connectorIndex
        required property string kind
        required property var values
        required property bool editable

        Layout.fillWidth: true
        implicitWidth: entriesCol.implicitWidth
        implicitHeight: entriesCol.implicitHeight

        ColumnLayout {
            id: entriesCol

            width: parent.width
            spacing: Theme.space.xs

            Repeater {
                model: entries.values

                delegate: RowLayout {
                    id: entry

                    required property int index
                    required property var modelData

                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    ShellTextField {
                        objectName: "entryName"
                        implicitWidth: 150
                        enabled: entries.editable
                        text: entry.modelData.name ?? ""
                        placeholderText: entries.kind === "env" ? qsTr("VARIABLE") : qsTr("Header")
                        Accessible.name: qsTr("Name")
                        onEditingFinished: page.patchEntries(entries.connectorIndex, entries.kind,
                            entries.values.map((e, i) => i === entry.index ? Object.assign({}, e, { name: text }) : e))
                    }

                    ShellTextField {
                        objectName: "entryValue"
                        Layout.fillWidth: true
                        enabled: entries.editable
                        echoMode: entry.modelData.sensitive ? TextInput.Password : TextInput.Normal
                        text: entry.modelData.valueRedacted ? "" : (entry.modelData.value ?? "")
                        placeholderText: entry.modelData.valueRedacted ? qsTr("Secret set — type to replace") : qsTr("Value")
                        Accessible.name: qsTr("Value")
                        onEditingFinished: page.patchEntries(entries.connectorIndex, entries.kind,
                            entries.values.map((e, i) => i === entry.index ? Object.assign({}, e, { value: text }) : e))
                    }

                    ShellCheckBox {
                        objectName: "entrySecret"
                        enabled: entries.editable
                        checked: entry.modelData.sensitive ?? false
                        text: qsTr("Secret")
                        onToggled: page.patchEntries(entries.connectorIndex, entries.kind,
                            entries.values.map((e, i) => i === entry.index ? Object.assign({}, e, { sensitive: checked }) : e))
                    }

                    ShellButton {
                        objectName: "entryRemove"
                        subtle: true
                        enabled: entries.editable
                        text: qsTr("Remove")
                        onClicked: page.patchEntries(entries.connectorIndex, entries.kind,
                            entries.values.filter((e, i) => i !== entry.index))
                    }
                }
            }

            ShellButton {
                objectName: "entryAdd"
                subtle: true
                enabled: entries.editable
                text: entries.kind === "env" ? qsTr("Add variable") : qsTr("Add header")
                onClicked: page.patchEntries(entries.connectorIndex, entries.kind,
                    entries.values.concat([{ name: "", value: "" }]))
            }
        }
    }

    Repeater {
        model: page.connectors

        delegate: Item {
            id: connector

            required property int index
            required property var modelData
            readonly property bool http: (modelData.transport ?? "stdio") === "http"

            objectName: "connector:" + (modelData.name || index)
            Layout.fillWidth: true
            implicitWidth: connectorCol.implicitWidth
            implicitHeight: connectorCol.implicitHeight

            ColumnLayout {
                id: connectorCol

                width: parent.width
                spacing: Theme.space.sm

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.space.md

                    Item {
                        Layout.fillWidth: true
                        implicitWidth: page.projectScope ? projectNameLabel.implicitWidth : connectorNameField.implicitWidth
                        implicitHeight: page.projectScope ? projectNameLabel.implicitHeight : connectorNameField.implicitHeight

                        ShellTextField {
                            id: connectorNameField

                            objectName: "name"
                            width: parent.width
                            visible: !page.projectScope
                            enabled: page.editable
                            text: connector.modelData.name ?? ""
                            placeholderText: qsTr("Server name, e.g. github")
                            Accessible.name: qsTr("Connector name")
                            onEditingFinished: page.patch(connector.index, { name: text })
                        }

                        Label {
                            id: projectNameLabel

                            objectName: "projectName"
                            width: parent.width
                            anchors.verticalCenter: parent.verticalCenter
                            visible: page.projectScope
                            text: connector.modelData.name ?? ""
                            color: page.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            elide: Text.ElideRight
                        }
                    }

                    ShellSwitch {
                        objectName: "projectEnabled"
                        visible: page.projectScope
                        enabled: page.ready
                        checked: page.disabledHere.indexOf(connector.modelData.id) < 0
                        Accessible.name: qsTr("On for this project")
                        onToggled: page.setProjectEnabled(connector.modelData, checked)
                    }

                    ShellSwitch {
                        objectName: "enabled"
                        visible: !page.projectScope
                        enabled: page.editable
                        checked: connector.modelData.enabled !== false
                        Accessible.name: qsTr("Enabled")
                        onToggled: page.setEnabled(connector.modelData.id, checked)
                    }

                    ShellButton {
                        objectName: "remove"
                        visible: !page.projectScope
                        subtle: true
                        enabled: page.editable
                        text: qsTr("Remove")
                        onClicked: page.removeConnector(connector.modelData.id)
                    }
                }

                RowLayout {
                    visible: !page.projectScope
                    Layout.fillWidth: true
                    spacing: Theme.space.md

                    ShellComboBox {
                        objectName: "transport"
                        outline: true
                        implicitWidth: 150
                        enabled: page.editable
                        model: [qsTr("Command"), qsTr("HTTP")]
                        currentIndex: connector.http ? 1 : 0
                        Accessible.name: qsTr("Transport")
                        onActivated: index => page.patch(connector.index,
                            { transport: index === 1 ? "http" : "stdio" })
                    }

                    Item {
                        Layout.fillWidth: true
                        implicitWidth: connector.http ? urlField.implicitWidth : stdioRow.implicitWidth
                        implicitHeight: connector.http ? urlField.implicitHeight : stdioRow.implicitHeight

                        RowLayout {
                            id: stdioRow

                            width: parent.width
                            visible: !connector.http
                            spacing: Theme.space.md

                            ShellTextField {
                                objectName: "command"
                                Layout.fillWidth: true
                                enabled: page.editable
                                text: connector.modelData.command ?? ""
                                placeholderText: qsTr("Command, e.g. github-mcp-server")
                                Accessible.name: qsTr("Command")
                                onEditingFinished: page.patch(connector.index, { command: text })
                            }

                            ShellTextField {
                                objectName: "args"
                                Layout.fillWidth: true
                                enabled: page.editable
                                text: page.joinArgs(connector.modelData.args)
                                placeholderText: qsTr("Arguments, space separated; quote one with spaces")
                                Accessible.name: qsTr("Arguments")
                                onEditingFinished: page.patch(connector.index, { args: page.splitArgs(text) })
                            }
                        }

                        ShellTextField {
                            id: urlField

                            objectName: "url"
                            width: parent.width
                            visible: connector.http
                            enabled: page.editable
                            text: connector.modelData.url ?? ""
                            placeholderText: qsTr("https://…")
                            Accessible.name: qsTr("URL")
                            onEditingFinished: page.patch(connector.index, { url: text })
                        }
                    }
                }

                Entries {
                    visible: !page.projectScope && !connector.http
                    connectorIndex: connector.index
                    kind: "env"
                    values: connector.modelData.env ?? []
                    editable: page.editable
                }

                Entries {
                    visible: !page.projectScope && connector.http
                    connectorIndex: connector.index
                    kind: "headers"
                    values: connector.modelData.headers ?? []
                    editable: page.editable
                }

                Caption {
                    objectName: "invalid"
                    visible: !page.projectScope && !page.valid(connector.modelData)
                    color: page.danger
                    text: qsTr("Give it a name (not “hal-c2”) and a command or an http(s) address.")
                }
            }
        }
    }

    RowLayout {
        visible: !page.projectScope
        spacing: Theme.space.sm

        ShellButton {
            objectName: "addConnector"
            enabled: page.editable
            text: qsTr("Add connector")
            onClicked: page.addConnector()
        }

        ShellButton {
            objectName: "save"
            enabled: page.editable && page.dirty && page.saveable
            text: qsTr("Save")
            onClicked: page.save()
        }

        ShellButton {
            objectName: "discard"
            subtle: true
            visible: page.dirty
            text: qsTr("Discard changes")
            onClicked: page.reload()
        }
    }

    // --- From projects: each trusted project's .mcp.json, read-only ---------

    Label {
        objectName: "projectConfigsHeading"
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.lg
        text: qsTr("From projects")
        color: page.foreground
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
    }

    Caption {
        text: qsTr("A trusted project's .mcp.json adds its servers to that project's agents. They are edited in the file, not here. Your own connector wins when the names match.")
    }

    Caption {
        objectName: "projectConfigsEmpty"
        visible: (page.projectConfigs?.projects ?? []).length === 0
            && !(page.projectConfigs?.loading ?? true)
        text: qsTr("No project has a .mcp.json.")
    }

    Repeater {
        model: page.projectConfigs?.errors ?? []

        delegate: Caption {
            required property string modelData
            color: page.danger
            text: qsTr("Could not read project servers: %1").arg(modelData)
        }
    }

    Repeater {
        model: page.projectConfigs?.projects ?? []

        delegate: Item {
            id: projectConfig

            required property var modelData
            readonly property string state: modelData.state ?? ""

            objectName: "projectConfig:" + (modelData.projectId ?? "")
            Layout.fillWidth: true
            implicitWidth: projectConfigColumn.implicitWidth
            implicitHeight: projectConfigColumn.implicitHeight

            ColumnLayout {
                id: projectConfigColumn
                width: parent.width
                spacing: Theme.space.xs

                Label {
                    objectName: "projectTitle"
                    Layout.fillWidth: true
                    text: qsTr("%1 · %2").arg(projectConfig.modelData.projectTitle).arg(projectConfig.modelData.source)
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    elide: Text.ElideRight
                }

                Caption {
                    objectName: "untrusted"
                    visible: projectConfig.state === "untrusted"
                    text: qsTr("Not loaded: this project is not trusted, so its agents get none of these servers. Trust the project in its settings to load them.")
                }

                Repeater {
                    model: projectConfig.modelData.errors ?? []

                    delegate: Caption {
                        required property string modelData
                        color: page.danger
                        text: modelData
                    }
                }

                Repeater {
                    model: projectConfig.modelData.servers ?? []

                    delegate: Caption {
                        required property var modelData
                        readonly property string target: modelData.transport === "http"
                            ? (modelData.url ?? "")
                            : [modelData.command ?? ""].concat(modelData.args ?? []).join(" ")

                        objectName: "projectServer:" + (modelData.name ?? "")
                        color: page.foreground
                        text: modelData.overriddenBy === "connector"
                            ? qsTr("%1 — %2 (your connector %1 is used instead)").arg(modelData.name).arg(target)
                            : qsTr("%1 — %2").arg(modelData.name).arg(target)
                    }
                }
            }
        }
    }

    ShellButton {
        objectName: "refreshProjectConfigs"
        subtle: true
        enabled: !(page.projectConfigs?.loading ?? false)
        text: qsTr("Read project files again")
        onClicked: Shell.dispatch("projectMcpConfigs.refresh")
    }
}
