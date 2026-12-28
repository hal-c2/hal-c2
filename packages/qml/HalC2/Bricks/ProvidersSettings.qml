pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// The Providers settings section (ProviderSettingsController publishes
// `providerSettings`): one environment's providers, how each stands, turning
// one on or off, signing in and out, its version and updates, and adding,
// configuring and deleting instances.
Rectangle {
    id: page

    objectName: "providersSettings"

    // How far the page is scrolled: an open advisory popover closes when it changes.
    readonly property real scrollY: pageScroll.contentY
    readonly property var model: Shell.state.providerSettings ?? null
    readonly property var environments: model ? model.environments : []
    readonly property var providers: model ? model.providers : []
    // The cards, by instance: a list that changes only when one comes, goes or
    // moves, so a republish updates a card in place and what the user has open,
    // focused or half typed on it stays.
    readonly property string cardKey: providers.map(provider => provider.instanceId).join("\n")
    readonly property var cards: cardKey.length > 0 ? cardKey.split("\n") : []
    // The instances whose settings are open, kept on the page for when the
    // cards are made again.
    property var configuring: ({})

    function setConfiguring(id, open) {
        configuring = Object.assign({}, configuring, { [id]: open });
    }

    // A link to one instance (route.target "provider:<environment>/<instance>",
    // the environment empty for the one shown) opens its settings, once its
    // environment has listed what it has; one that is gone is said to be, and
    // nothing else opens in its place. Another environment's is waited for only
    // while this client knows that environment and the user picks no other.
    readonly property var route: Shell.state.settingsRoute ?? null
    readonly property int targetSeq: route?.targetSeq ?? 0
    property string wanted: ""
    property string wantedOn: ""
    // The environment shown until the page has changed to the wanted one.
    property string wantedFrom: ""
    property bool wantedGone: false
    readonly property string shownEnvironment: model?.environmentId ?? ""

    function openTarget() {
        const target = route?.target ?? "";
        if (!target.startsWith("provider:"))
            return;
        const place = target.slice("provider:".length);
        const slash = place.lastIndexOf("/");
        wantedGone = false;
        wanted = place.slice(slash + 1);
        wantedOn = place.slice(0, Math.max(0, slash));
        wantedFrom = shownEnvironment;
        // One this client does not know is not asked for: the page would jump
        // to it whenever it came.
        if (wantedOn.length > 0 && wantedOn !== shownEnvironment && (environments.length === 0 || knows(wantedOn)))
            Shell.dispatch("providerSettings.environment", { id: wantedOn });
        showWanted();
    }

    function knows(environment) {
        return environments.some(row => row.id === environment);
    }

    function showWanted() {
        if (wanted.length === 0 || !model)
            return;
        if (wantedOn.length > 0 && wantedOn !== shownEnvironment) {
            if (wantedFrom.length === 0)
                wantedFrom = shownEnvironment;
            const known = knows(wantedOn);
            // Still on its way, or no environment is read yet.
            if (known ? shownEnvironment === wantedFrom : model.status === "loading")
                return;
            wantedGone = !known;
            wanted = "";
            return;
        }
        wantedFrom = wantedOn;
        if (model.status !== "ready")
            return;
        const index = cards.indexOf(wanted);
        wantedGone = index < 0;
        if (index >= 0) {
            setConfiguring(wanted, true);
            Qt.callLater(card => { if (card) page.bringIntoView(card); }, cardList.itemAt(index));
        }
        wanted = "";
    }

    // What was said is about the environment it was said on.
    onShownEnvironmentChanged: wantedGone = false
    onTargetSeqChanged: Qt.callLater(openTarget)
    onModelChanged: if (wanted.length > 0) Qt.callLater(showWanted)
    Component.onCompleted: Qt.callLater(openTarget)

    // Scrolls just far enough to show `item` whole.
    function bringIntoView(item) {
        const top = item.mapToItem(pageScroll.contentItem, 0, 0).y - Theme.space.md;
        const bottom = top + item.height + 2 * Theme.space.md;
        const y = top < pageScroll.contentY ? top : Math.max(pageScroll.contentY, bottom - pageScroll.height);
        pageScroll.contentY = Math.max(0, Math.min(y, pageScroll.contentHeight - pageScroll.height));
    }

    // The provider whose advisory popover is open, kept on the page: a card
    // made again (its provider gone from a list and back) must not lose it.
    property string openAdvisory: ""
    // A close is forgotten only once the event loop turns: a card
    // destroyed by a republish closes its popover first, and its replacement
    // reopening (a new generation) cancels the forget.
    property int advisoryGeneration: 0
    property string pendingForget: ""
    property int pendingForgetGen: -1

    function forgetAdvisory(inst, gen) {
        pendingForget = inst;
        pendingForgetGen = gen;
        forgetAdvisoryTimer.restart();
    }

    Timer {
        id: forgetAdvisoryTimer

        interval: 1
        onTriggered: {
            if (page.openAdvisory === page.pendingForget && page.advisoryGeneration === page.pendingForgetGen)
                page.openAdvisory = "";
        }
    }
    // The session may only view this environment: nothing on it can be changed.
    readonly property color foreground: Theme.palette.color("ink", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color warning: Theme.palette.color("warningForeground", "#f59e0b")
    readonly property color danger: Theme.palette.color("errorForeground", "#f87171")
    readonly property color line: Theme.palette.color("border", "#27272a")

    // "Checked 5m ago": when the environment last checked its providers,
    // re-read every half minute while the page shows it.
    property double checkedNow: Date.now()
    readonly property string checkedLabel: checkedAgo(model ? model.checkedAt : "", checkedNow)

    function checkedAgo(iso, now) {
        if (!iso) {
            return "";
        }
        const at = Date.parse(iso);
        if (isNaN(at)) {
            return qsTr("Checked unavailable");
        }
        const minutes = Math.floor(Math.max(0, now - at) / 60000);
        if (minutes < 1) {
            return qsTr("Checked just now");
        }
        if (minutes < 60) {
            return qsTr("Checked %1m ago").arg(minutes);
        }
        if (minutes < 60 * 24) {
            return qsTr("Checked %1h ago").arg(Math.floor(minutes / 60));
        }
        return qsTr("Checked %1d ago").arg(Math.floor(minutes / (60 * 24)));
    }

    Timer {
        interval: 30000
        repeat: true
        triggeredOnStart: true
        running: page.visible && !!(page.model && page.model.checkedAt)
        onTriggered: page.checkedNow = Date.now()
    }

    function act(action, provider, extra) {
        Shell.dispatch("providerSettings." + action, Object.assign({ instanceId: provider.instanceId }, extra || {}));
    }

    color: Theme.palette.color("canvas", "#0b0b0d")

    component Note: Label {
        Layout.fillWidth: true
        color: page.muted
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    // Where a sensitive value comes from: held here, or read from one of the
    // environment's secret providers. `secret` is the stored reference
    // ({provider, reference} | null); `commit(source)` runs with a complete
    // one, or null to hold a value again. The reference shows while a
    // provider is picked.
    component SecretSource: RowLayout {
        id: source

        required property var secret
        property string label: ""
        // The provider picked, before its reference is typed too.
        property string picked: secret ? secret.provider : ""
        readonly property bool sourcing: picked !== ""
        readonly property var providers: {
            const listed = page.model?.secretProviders ?? [];
            const stored = source.secret ? source.secret.provider : "";
            const known = stored === "" || listed.some(provider => provider.id === stored);
            return [{ id: "", label: qsTr("Value") }].concat(listed, known ? [] : [{ id: stored, label: stored }]);
        }
        signal commit(var secret)

        function send(reference) {
            if (source.picked === "")
                return;
            const trimmed = reference.trim();
            if (trimmed.length > 0 && (!source.secret || source.secret.provider !== source.picked || source.secret.reference !== trimmed))
                source.commit({ provider: source.picked, reference: trimmed });
        }

        objectName: "secretSource"
        visible: providers.length > 1 || secret !== null
        spacing: Theme.space.sm
        onSecretChanged: picked = secret ? secret.provider : ""

        ShellComboBox {
            objectName: "secretProvider"
            outline: true
            model: source.providers
            textRole: "label"
            valueRole: "id"
            currentIndex: Math.max(0, indexOfValue(source.picked))
            Accessible.name: qsTr("Where %1 comes from").arg(source.label)
            onActivated: {
                source.picked = currentValue;
                if (currentValue === "") {
                    if (source.secret !== null)
                        source.commit(null);
                } else {
                    source.send(reference.text);
                }
            }
        }

        ShellTextField {
            id: reference

            objectName: "secretReference"
            Layout.fillWidth: true
            visible: source.sourcing
            text: source.secret ? source.secret.reference : ""
            placeholderText: "op://vault/item/field"
            font.family: "monospace"
            Accessible.name: qsTr("Secret reference for %1").arg(source.label)
            onEditingFinished: source.send(text)
        }
    }

    // A driver setting: a text or secret input, or a choice. `commit(value)`
    // runs when the user settles on a value; a secret one that `sourced`
    // can come from a secret provider instead (`commitSecret`).
    component ConfigField: Item {
        id: configField

        required property var field
        // Apart, so a republish that leaves it as it was leaves what is typed.
        readonly property string value: field.value
        property bool sourced: false
        signal commit(string value)
        signal commitSecret(var secret)

        objectName: "field_" + field.key
        Layout.fillWidth: true
        implicitWidth: configFieldCol.implicitWidth
        implicitHeight: configFieldCol.implicitHeight

        ColumnLayout {
            id: configFieldCol

            width: parent.width
            spacing: Theme.space.xxs

            Label {
                text: configField.field.label
                color: page.foreground
                font.pixelSize: Theme.type.meta.size
                font.weight: Font.Medium
            }

            SecretSource {
                id: fieldSource

                Layout.fillWidth: true
                visible: configField.sourced && configField.field.control === "password" && (providers.length > 1 || secret !== null)
                secret: configField.field.secret ?? null
                label: configField.field.label
                onCommit: secret => configField.commitSecret(secret)
            }

            RowLayout {
                Layout.fillWidth: true
                visible: ["text", "password"].includes(configField.field.control) && !(fieldSource.visible && fieldSource.sourcing)
                spacing: Theme.space.sm

                ShellTextField {
                    objectName: "input"
                    Layout.fillWidth: true
                    text: configField.value
                    placeholderText: configField.field.placeholder
                    echoMode: configField.field.control === "password" ? TextInput.Password : TextInput.Normal
                    Accessible.name: configField.field.label
                    onEditingFinished: {
                        if (text === configField.value)
                            return;
                        configField.commit(text);
                        // A secret is stored, not shown: the field is empty again.
                        if (configField.field.control === "password")
                            text = Qt.binding(() => configField.value);
                    }
                }

                // An empty value forgets the stored secret.
                ShellButton {
                    objectName: "clearField"
                    visible: configField.field.stored
                    text: qsTr("Clear")
                    Accessible.name: qsTr("Clear %1").arg(configField.field.label)
                    onClicked: configField.commit("")
                }
            }

            ShellSwitch {
                objectName: "switch"
                visible: configField.field.control === "switch"
                checked: configField.field.value === "true"
                Accessible.name: configField.field.label
                onToggled: configField.commit(checked ? "true" : "false")
            }

            ShellComboBox {
                objectName: "choice"
                visible: configField.field.control === "select"
                outline: true
                model: configField.field.options
                textRole: "label"
                valueRole: "value"
                currentIndex: Math.max(0, indexOfValue(configField.field.value))
                Accessible.name: configField.field.label
                onActivated: configField.commit(currentValue)
            }

            Note {
                objectName: "fieldError"
                visible: text.length > 0
                text: configField.field.error
                color: page.danger
            }

            Note {
                visible: configField.field.description.length > 0
                text: configField.field.description
            }
        }
    }

    // An accent colour as `#rrggbb`, or none.
    component AccentField: Item {
        id: accentField

        required property string color
        property string name: ""
        signal commit(string hex)

        objectName: "accent"
        implicitWidth: accentRow.implicitWidth
        implicitHeight: accentRow.implicitHeight

        RowLayout {
            id: accentRow

            spacing: Theme.space.sm

            Rectangle {
                implicitWidth: 18
                implicitHeight: 18
                radius: Theme.radiusPill
                color: accentField.color.length > 0 ? accentField.color : "transparent"
                border.color: Theme.palette.color("border", "#27272a")
            }

            ShellTextField {
                objectName: "hex"
                implicitWidth: 110
                text: accentField.color
                placeholderText: "#2563eb"
                font.family: "monospace"
                Accessible.name: qsTr("Accent color for %1").arg(accentField.name)
                onEditingFinished: if (text !== accentField.color) accentField.commit(text)
            }

            ShellButton {
                visible: accentField.color.length > 0
                subtle: true
                text: qsTr("Clear color")
                onClicked: accentField.commit("")
            }
        }
    }

    // Adding an instance: pick a driver, name it, then set it up.
    component Wizard: ShellCard {
        id: wizardCard

        required property var wizard

        objectName: "wizard"
        Layout.fillWidth: true
        implicitHeight: wizardColumn.implicitHeight + 2 * Theme.space.md

        function send(action, payload) {
            Shell.dispatch("providerSettings.wizard" + action, payload || {});
        }

        // The registry's search waits under "Show more".
        property bool more: false

        // The label and id being typed stay on the page, not republished per
        // keystroke; leaving a field or the step hands them over.
        function typed(payload) {
            const result = Object.assign({}, payload);
            if (wizardLabel.text !== wizard.label) result.label = wizardLabel.text;
            if (wizardInstanceId.text !== wizard.instanceId) result.instanceId = wizardInstanceId.text;
            return result;
        }

        ColumnLayout {
            id: wizardColumn

            x: Theme.space.md
            y: Theme.space.md
            width: parent.width - 2 * Theme.space.md
            spacing: Theme.space.sm

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                Label {
                    Layout.fillWidth: true
                    text: qsTr("Add provider instance")
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.DemiBold
                }

                Repeater {
                    model: wizardCard.wizard.steps

                    // Pressing one goes there, as far as what is entered allows.
                    delegate: ShellButton {
                        required property string modelData
                        required property int index
                        objectName: "step_" + index
                        subtle: true
                        enabled: !wizardCard.wizard.saving
                        text: (index + 1) + ". " + modelData
                        tint: index === wizardCard.wizard.step ? page.foreground : page.muted
                        fontPixelSize: Theme.type.caption.size
                        font.weight: index === wizardCard.wizard.step ? Font.DemiBold : Font.Normal
                        onClicked: wizardCard.send("Step", wizardCard.typed({ step: index }))
                    }
                }
            }

            Flow {
                objectName: "drivers"
                Layout.fillWidth: true
                visible: wizardCard.wizard.step === 0
                enabled: !wizardCard.wizard.saving
                spacing: Theme.space.sm

                Repeater {
                    model: wizardCard.wizard.drivers

                    delegate: ShellButton {
                        required property var modelData
                        objectName: "driver_" + modelData.id
                        primary: wizardCard.wizard.driver === modelData.id
                        subtle: !primary
                        text: modelData.badge ? modelData.label + " (" + modelData.badge + ")" : modelData.label
                        onClicked: wizardCard.send("Driver", { driver: modelData.id })
                    }
                }
            }

            // Or an agent from the ACP Registry, installed as it is chosen.
            ColumnLayout {
                id: registryPane

                readonly property var registry: wizardCard.wizard.registry
                // An agent being chosen, or a reason to choose one, is never folded away.
                readonly property bool inUse: registry.manual || registry.busy || registry.selected !== null || registry.error.length > 0 || registry.selectionError.length > 0
                readonly property bool shown: wizardCard.more || inUse

                function send(action, payload) {
                    Shell.dispatch("providerSettings.registry" + action, payload || {});
                }

                objectName: "registry"
                Layout.fillWidth: true
                visible: wizardCard.wizard.step === 0
                enabled: !wizardCard.wizard.saving
                spacing: Theme.space.sm

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    Label {
                        Layout.fillWidth: true
                        objectName: "registryHeading"
                        text: wizardCard.wizard.registryBadge ? qsTr("Or choose from ACP Registry (%1)").arg(wizardCard.wizard.registryBadge) : qsTr("Or choose from ACP Registry")
                        color: page.foreground
                        font.pixelSize: Theme.type.meta.size
                        font.weight: Font.Medium
                    }

                    ShellButton {
                        objectName: "registryMore"
                        visible: !registryPane.inUse
                        subtle: true
                        text: wizardCard.more ? qsTr("Show less") : qsTr("Show more")
                        onClicked: wizardCard.more = !wizardCard.more
                    }

                    ShellButton {
                        objectName: "registryManual"
                        visible: registryPane.shown
                        primary: registryPane.registry.manual
                        subtle: !primary
                        enabled: !registryPane.registry.busy
                        text: qsTr("Enter manually")
                        onClicked: registryPane.send("Manual", { manual: !registryPane.registry.manual })
                    }
                }

                ShellTextField {
                    id: registryQuery

                    objectName: "registryQuery"
                    Layout.fillWidth: true
                    visible: registryPane.shown && !registryPane.registry.manual
                    enabled: !registryPane.registry.busy
                    placeholderText: qsTr("Search ACP agents")
                    Accessible.name: qsTr("Search the ACP Registry")
                    onTextEdited: registryDebounce.restart()
                    onAccepted: {
                        registryDebounce.stop();
                        registryPane.send("Search", { query: text });
                    }
                }

                Timer {
                    id: registryDebounce

                    interval: 300
                    onTriggered: registryPane.send("Search", { query: registryQuery.text })
                }

                Note {
                    readonly property int found: registryPane.registry.agents ? registryPane.registry.agents.length : 0

                    objectName: "registryStatus"
                    visible: registryPane.shown && !registryPane.registry.manual && (registryPane.registry.searching || found > 0)
                    text: registryPane.registry.searching ? qsTr("Searching…") : found === 1 ? qsTr("1 compatible agent found") : qsTr("%1 compatible agents found").arg(found)
                }

                ColumnLayout {
                    objectName: "registryEmpty"
                    visible: registryPane.shown && !registryPane.registry.manual && registryPane.registry.agents !== null && registryPane.registry.agents.length === 0
                    spacing: Theme.space.xxs

                    Label {
                        text: qsTr("No compatible agents found")
                        color: page.foreground
                        font.pixelSize: Theme.type.meta.size
                    }

                    Note {
                        text: qsTr("Try a broader search.")
                    }
                }

                Repeater {
                    model: !registryPane.shown || registryPane.registry.manual ? [] : (registryPane.registry.agents ?? [])

                    delegate: RowLayout {
                        id: agentRow

                        required property var modelData
                        objectName: "registryAgent_" + modelData.id
                        Layout.fillWidth: true
                        spacing: Theme.space.sm

                        // The agent's name is beside it.
                        ProviderIcon {
                            objectName: "registryAgentIcon"
                            driverKind: "acpRegistry"
                            iconUrl: agentRow.modelData.iconUrl
                            size: 20
                        }

                        Item {
                            Layout.fillWidth: true
                            implicitWidth: agentTextCol.implicitWidth
                            implicitHeight: agentTextCol.implicitHeight

                            ColumnLayout {
                                id: agentTextCol

                                width: parent.width
                                spacing: 0

                                Label {
                                    Layout.fillWidth: true
                                    text: agentRow.modelData.name
                                    color: page.foreground
                                    font.pixelSize: Theme.type.meta.size
                                    elide: Text.ElideRight
                                }

                                Note {
                                    visible: text.length > 0
                                    text: agentRow.modelData.description
                                    maximumLineCount: 2
                                    elide: Text.ElideRight
                                }
                            }
                        }

                        ShellButton {
                            objectName: "registryAbout"
                            visible: agentRow.modelData.website.length > 0
                            subtle: true
                            text: qsTr("About %1").arg(agentRow.modelData.name)
                            onClicked: registryPane.send("About", { agentId: agentRow.modelData.id })
                        }

                        ShellButton {
                            objectName: "registryAdd"
                            primary: !agentRow.modelData.added
                            subtle: agentRow.modelData.added
                            enabled: !agentRow.modelData.added && !registryPane.registry.busy
                            text: agentRow.modelData.added ? qsTr("Added") : agentRow.modelData.preparing ? agentRow.modelData.progress + "…" : qsTr("Add")
                            onClicked: registryPane.send("Add", { agentId: agentRow.modelData.id })
                        }
                    }
                }

                Note {
                    objectName: "registryError"
                    visible: text.length > 0
                    text: registryPane.registry.error.length > 0 ? registryPane.registry.error : registryPane.registry.selectionError
                    color: page.danger
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                visible: wizardCard.wizard.step === 1
                spacing: Theme.space.sm

                Label {
                    text: qsTr("Label")
                    color: page.foreground
                    font.pixelSize: Theme.type.meta.size
                }

                ShellTextField {
                    id: wizardLabel

                    objectName: "label"
                    Layout.fillWidth: true
                    // Set only when the MC's value changes, so a republish of
                    // anything else leaves what is being typed alone.
                    readonly property string committed: wizardCard.wizard.label
                    text: committed
                    onCommittedChanged: text = committed
                    placeholderText: wizardCard.wizard.driverLabel
                    onEditingFinished: if (text !== wizardCard.wizard.label) wizardCard.send("Label", { label: text })
                }

                AccentField {
                    color: wizardCard.wizard.accentColor
                    name: wizardLabel.text
                    onCommit: hex => wizardCard.send("Accent", { color: hex })
                }

                Label {
                    text: qsTr("Instance ID")
                    color: page.foreground
                    font.pixelSize: Theme.type.meta.size
                }

                ShellTextField {
                    id: wizardInstanceId

                    objectName: "instanceId"
                    Layout.fillWidth: true
                    // Set only when the MC's value changes, so a republish of
                    // anything else leaves what is being typed alone.
                    readonly property string committed: wizardCard.wizard.instanceId
                    text: committed
                    onCommittedChanged: text = committed
                    font.family: "monospace"
                    onEditingFinished: if (text !== wizardCard.wizard.instanceId) wizardCard.send("InstanceId", { instanceId: text })
                }

                Note {
                    objectName: "instanceIdError"
                    visible: wizardCard.wizard.instanceIdError.length > 0
                    text: wizardCard.wizard.instanceIdError
                    color: page.danger
                }
            }

            Item {
                Layout.fillWidth: true
                visible: wizardCard.wizard.step === 2
                implicitWidth: stepTwoCol.implicitWidth
                implicitHeight: stepTwoCol.implicitHeight

                ColumnLayout {
                    id: stepTwoCol

                    width: parent.width
                    spacing: Theme.space.sm

                    Note {
                        visible: wizardCard.wizard.fields.length === 0
                        text: qsTr("%1 needs no further setup.").arg(wizardCard.wizard.driverLabel)
                    }

                    Repeater {
                        model: wizardCard.wizard.fields

                        delegate: ConfigField {
                            required property var modelData
                            field: modelData
                            onCommit: value => wizardCard.send("Field", { key: modelData.key, value: value })
                        }
                    }
                }
            }

            Note {
                objectName: "accountNote"
                visible: text.length > 0
                text: wizardCard.wizard.accountNote
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                ShellButton {
                    subtle: true
                    enabled: !wizardCard.wizard.saving
                    text: qsTr("Cancel")
                    onClicked: wizardCard.send("Close")
                }

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "back"
                    visible: wizardCard.wizard.step > 0
                    enabled: !wizardCard.wizard.saving
                    text: qsTr("Back")
                    onClicked: wizardCard.send("Step", wizardCard.typed({ step: wizardCard.wizard.step - 1 }))
                }

                ShellButton {
                    objectName: "next"
                    visible: wizardCard.wizard.step < wizardCard.wizard.steps.length - 1
                    primary: true
                    enabled: !wizardCard.wizard.saving
                    text: qsTr("Next")
                    onClicked: wizardCard.send("Step", wizardCard.typed({ step: wizardCard.wizard.step + 1 }))
                }

                ShellButton {
                    objectName: "submit"
                    primary: true
                    enabled: !wizardCard.wizard.saving
                    text: wizardCard.wizard.saving ? qsTr("Adding…") : qsTr("Add instance")
                    onClicked: wizardCard.send("Submit", wizardCard.typed({}))
                }
            }
        }
    }

    // One provider on the page's list: a row under a hairline.
    component ProviderCard: Item {
        id: card

        required property string modelData
        // The card outlives its instance by a moment when that is deleted.
        property var last: null
        readonly property var found: page.providers.find(provider => provider.instanceId === modelData) ?? null
        readonly property var provider: found ?? last
        readonly property var account: provider.account
        readonly property var advisory: provider.advisory
        readonly property bool configuring: page.configuring[modelData] === true

        onFoundChanged: if (found !== null) last = found
        Component.onCompleted: last = found

        objectName: "provider_" + provider.instanceId
        Layout.fillWidth: true
        // The column's spacing finishes the gap under the row, so the space
        // either side of a hairline matches.
        implicitHeight: cardColumn.implicitHeight + Theme.space.md + Theme.space.xs

        Rectangle {
            width: parent.width
            height: 1
            color: page.line
        }

        ColumnLayout {
            id: cardColumn

            y: Theme.space.md
            width: parent.width
            spacing: Theme.space.sm

            RowLayout {
                objectName: "header"
                Layout.fillWidth: true
                spacing: Theme.space.sm

                // Anywhere on the row its own controls do not take.
                TapHandler {
                    enabled: card.provider.editable
                    onTapped: page.setConfiguring(card.modelData, !card.configuring)
                }

                ProviderIcon {
                    driverKind: card.provider.driver
                    size: Theme.icon.lg
                }

                Rectangle {
                    visible: card.provider.accentColor.length > 0
                    implicitWidth: 8
                    implicitHeight: 8
                    radius: Theme.radiusPill
                    color: card.provider.accentColor.length > 0 ? card.provider.accentColor : "transparent"
                }

                Label {
                    text: card.provider.name
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    elide: Text.ElideRight
                }

                Label {
                    objectName: "badge"
                    visible: text.length > 0
                    text: card.provider.badge
                    color: page.muted
                    font.pixelSize: Theme.type.caption.size
                }

                Label {
                    objectName: "version"
                    visible: card.provider.version.length > 0
                    text: card.provider.version
                    color: page.muted
                    font.pixelSize: Theme.type.caption.size
                    font.family: "monospace"
                }

                // The version outside the supported range, or an update: an icon
                // on the card, the details in a popover, as the web does.
                ShellButton {
                    id: advisoryButton

                    objectName: "advisoryButton"
                    visible: card.advisory !== null
                    subtle: true
                    iconName: card.advisory && card.advisory.strong ? "triangle-alert" : "circle-arrow-up"
                    tint: card.advisory && card.advisory.strong ? page.warning : page.foreground
                    Accessible.name: card.advisory ? qsTr("%1: %2").arg(card.provider.name).arg(card.advisory.title) : ""
                    // Checkable, with checked bound to the popover, so assistive
                    // tech can tell whether it is open; the popover is driven
                    // from onToggled so a click toggles it exactly once.
                    checkable: true
                    checked: advisoryPopover.opened
                    onToggled: {
                        if (checked) {
                            page.openAdvisory = card.provider.instanceId;
                            advisoryPopover.open();
                        } else {
                            if (page.openAdvisory === card.provider.instanceId)
                                page.openAdvisory = "";
                            advisoryPopover.close();
                        }
                    }

                    Popup {
                        id: advisoryPopover

                        objectName: "advisory"

                        // Placed through the zoomed body, as the combo's popup is: the
                        // overlay is outside it, so scaled about this corner the card
                        // draws as the page's own content does.
                        scale: Shell.state.layout?.zoom ?? 1
                        transformOrigin: Item.TopLeft
                        // Kept inside the window, set as it shows. It is not kept up as the
                        // icon moves: the page scrolling, the window resizing or the zoom
                        // changing while it is open closes it instead (a popover that
                        // followed the icon could be carried off an edge it was nudged
                        // away from). The window is measured in drawn pixels (the
                        // size times the zoom), but x and y are local to the icon, which the
                        // zoomed body scales, so the offsets given to them are in local
                        // units. It is no wider or taller than the window leaves room for
                        // (the text scrolls when it is taller), opens on the side of the icon
                        // with more room, and is then slid to keep eight pixels from every
                        // edge.
                        readonly property real windowWidth: advisoryButton.Window.width
                        readonly property real windowHeight: advisoryButton.Window.height
                        property bool upward: false
                        property real shift: 0
                        property real nudge: 0
                        // A close because the icon moved (scroll, resize, zoom)
                        // must not return focus to the icon (below); other closes do.
                        property bool movedClose: false
                        x: shift
                        y: (upward ? -implicitHeight - 4 : advisoryButton.height + 4) + nudge
                        function place() {
                            const iconBottom = advisoryButton.mapToItem(null, 0, advisoryButton.height);
                            const iconTop = iconBottom.y - advisoryButton.height * scale;
                            const drawnHeight = implicitHeight * scale;
                            const gap = 4 * scale;
                            const roomBelow = windowHeight - 8 - iconBottom.y;
                            upward = drawnHeight + gap > roomBelow && iconTop - 8 > roomBelow;
                            const top = upward ? iconTop - gap - drawnHeight : iconBottom.y + gap;
                            nudge = (Math.max(8, Math.min(top, windowHeight - 8 - drawnHeight)) - top) / scale;
                            const drawnWidth = width * scale;
                            shift = Math.max((8 - iconBottom.x) / scale, Math.min(0, (windowWidth - 8 - drawnWidth - iconBottom.x) / scale));
                        }
                        // A recreated delegate (a republish, e.g. Update flipping
                        // to Updating…) reopens the popover it replaces. The claim
                        // is synchronous — creation happens inside the republish
                        // that closed the old popover, before the forget timer
                        // can fire — only the open is deferred to layout.
                        Component.onCompleted: {
                            if (page.openAdvisory === card.provider.instanceId && card.advisory) {
                                page.advisoryGeneration++;
                                Qt.callLater(() => advisoryPopover.open());
                            }
                        }
                        onClosed: {
                            page.forgetAdvisory(card.provider.instanceId, page.advisoryGeneration);
                            // Qt hands focus back to the icon itself on close; a
                            // moved close clears that instead of parking it there.
                            if (movedClose && advisoryButton.activeFocus)
                                advisoryButton.focus = false;
                        }
                        onAboutToShow: {
                            page.advisoryGeneration++;
                            movedClose = false;
                            place();
                        }
                        // The content can change while it is open (a refresh swaps
                        // the advisory, Updating flips the button row): place it
                        // again so the inside-the-window promise holds throughout.
                        onImplicitHeightChanged: if (opened) place()
                        onWidthChanged: if (opened) place()
                        // The most the content may be tall, in local units; never nothing,
                        // for a window that is not laid out yet.
                        readonly property real contentRoom: Math.max(24, (windowHeight - 16) / scale - topPadding - bottomPadding)
                        width: windowWidth > 0 ? Math.max(24, Math.min(320, (windowWidth - 16) / scale)) : 320
                        padding: Theme.space.md
                        // Focus is what lets Escape close it here instead of leaving
                        // Settings. Pressing the icon again closes it through the
                        // checkable button's onToggled, not a click handler.
                        focus: true
                        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutsideParent
                        // Tabbing past its last control leaves it behind: without this it
                        // stayed open over the page, beyond Escape's reach.
                        onActiveFocusChanged: if (opened && !activeFocus && !advisoryButton.activeFocus) close()
                        onWindowWidthChanged: { movedClose = true; close(); }
                        onWindowHeightChanged: { movedClose = true; close(); }
                        onScaleChanged: { movedClose = true; close(); }
                        Connections {
                            target: page

                            function onScrollYChanged() {
                                advisoryPopover.movedClose = true;
                                advisoryPopover.close();
                            }
                        }

                        // The user who opened it gets their place back, unless it
                        // closed because the icon moved under it (a pointer user
                        // then does not inherit the icon as their tab stop) or the
                        // advisory is going away. A press on some other control
                        // has already moved the focus there.
                        onAboutToHide: if (activeFocus && !movedClose && advisoryButton.visible) advisoryButton.forceActiveFocus(Qt.PopupFocusReason)

                        background: ShellPopoverSurface {}

                        contentItem: Flickable {
                            id: advisoryScroll

                            // Tab can focus a control below the fold; scroll it
                            // into view so it is never activatable unseen.
                            function ensureVisible(item) {
                                const top = item.mapToItem(contentItem, 0, 0).y;
                                if (top + item.height > contentY + height)
                                    contentY = top + item.height - height;
                                else if (top < contentY)
                                    contentY = top;
                            }

                            clip: true
                            contentWidth: width
                            contentHeight: advisoryColumn.implicitHeight
                            implicitHeight: Math.min(advisoryColumn.implicitHeight, advisoryPopover.contentRoom)
                            boundsBehavior: Flickable.StopAtBounds
                            ScrollBar.vertical: ScrollBar {
                                policy: ScrollBar.AsNeeded
                                Accessible.name: qsTr("Scroll the details")
                            }

                            ColumnLayout {
                                id: advisoryColumn

                                width: advisoryScroll.width
                                spacing: Theme.space.sm

                                Label {
                                    objectName: "advisoryTitle"
                                    Layout.fillWidth: true
                                    text: card.advisory ? card.advisory.title : ""
                                    color: card.advisory && card.advisory.strong ? page.warning : page.foreground
                                    font.pixelSize: Theme.type.meta.size
                                    font.weight: Font.DemiBold
                                    wrapMode: Text.Wrap
                                }

                                Note {
                                    objectName: "advisoryDetail"
                                    text: card.advisory ? card.advisory.detail : ""
                                }

                                Note {
                                    objectName: "updateError"
                                    visible: text.length > 0
                                    text: card.provider.updateError
                                    color: page.danger
                                }

                                RowLayout {
                                    spacing: Theme.space.sm

                                    ShellButton {
                                        id: updateButton

                                        objectName: "update"
                                        readonly property bool install: (card.provider.installLabel ?? "").length > 0
                                        visible: card.provider.canUpdate || install || card.provider.updating
                                        enabled: !card.provider.updating
                                        text: card.provider.updating ? qsTr("Updating…") : install ? card.provider.installLabel : qsTr("Update now")
                                        onActiveFocusChanged: if (activeFocus) advisoryScroll.ensureVisible(updateButton)
                                        onClicked: page.act(install ? "install" : "update", card.provider)
                                    }

                                    // The command is a filesystem path on most installs: copy it, show it only on hover.
                                    ShellButton {
                                        id: copyButton

                                        objectName: "copyUpdateCommand"
                                        visible: !!(card.advisory && card.advisory.updateCommand)
                                        onActiveFocusChanged: if (activeFocus) advisoryScroll.ensureVisible(copyButton)
                                        subtle: true
                                        iconName: "copy"
                                        Accessible.name: qsTr("Copy the update command")
                                        ToolTip.visible: hovered
                                        ToolTip.text: card.advisory && card.advisory.updateCommand ? card.advisory.updateCommand : ""
                                        onClicked: page.act("copyUpdateCommand", card.provider)
                                    }
                                }
                            }
                        }
                    }
                }

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "configure"
                    visible: card.provider.editable
                    subtle: true
                    iconName: "settings"
                    Accessible.name: qsTr("Configure %1").arg(card.provider.name)
                    onClicked: page.setConfiguring(card.modelData, !card.configuring)
                }

                ShellSwitch {
                    objectName: "enabled"
                    checked: card.provider.enabled
                    Accessible.name: qsTr("Use %1 for new threads").arg(card.provider.name)
                    onToggled: page.act("enable", card.provider, { enabled: checked })
                }
            }

            Label {
                objectName: "headline"
                Layout.fillWidth: true
                text: card.provider.headline
                color: card.provider.status === "error" || card.provider.status === "warning" ? page.warning : page.muted
                font.pixelSize: Theme.type.meta.size
                elide: Text.ElideRight
            }

            Note {
                visible: card.provider.detail.length > 0
                text: card.provider.detail
            }

            Note {
                objectName: "binary"
                visible: text.length > 0
                text: card.provider.binary ?? ""
            }

            // The account email, scrambled until the user asks.
            RedactedText {
                objectName: "email"
                visible: card.provider.email.length > 0
                value: card.provider.email
                Accessible.name: qsTr("Toggle account email visibility")
                revealTip: qsTr("Show account email")
                hideTip: qsTr("Hide account email")
            }

            // The runtime the environment installs itself (Antigravity).
            ColumnLayout {
                id: runtimeSection
                objectName: "runtime"
                readonly property var runtime: card.provider.runtime ?? null
                readonly property bool busy: !!(runtime && runtime.busy)
                Layout.fillWidth: true
                visible: runtime !== null
                spacing: Theme.space.xs

                Note {
                    objectName: "runtimeStatus"
                    text: runtimeSection.runtime ? runtimeSection.runtime.status : ""
                }

                // Download progress: a static bar, redrawn only as the MC reports.
                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 4
                    visible: !!(runtimeSection.runtime && runtimeSection.runtime.progress >= 0)
                    radius: Theme.radiusPill
                    color: Theme.palette.color("border", "#27272a")

                    Rectangle {
                        width: parent.width * (runtimeSection.runtime ? Math.max(0, runtimeSection.runtime.progress) : 0)
                        height: parent.height
                        radius: Theme.radiusPill
                        color: page.foreground
                    }
                }

                Note {
                    visible: text.length > 0
                    text: runtimeSection.runtime ? runtimeSection.runtime.message : ""
                }

                Note {
                    visible: text.length > 0
                    color: page.danger
                    text: runtimeSection.runtime ? runtimeSection.runtime.error : ""
                }

                RowLayout {
                    spacing: Theme.space.sm

                    ShellButton {
                        objectName: "runtimeInstall"
                        visible: !!(runtimeSection.runtime && runtimeSection.runtime.installLabel)
                        enabled: !runtimeSection.busy
                        text: runtimeSection.runtime ? runtimeSection.runtime.installLabel : ""
                        onClicked: page.act("runtimeInstall", card.provider)
                    }

                    ShellButton {
                        objectName: "runtimeCancel"
                        visible: !!(runtimeSection.runtime && runtimeSection.runtime.canCancel)
                        enabled: !runtimeSection.busy
                        text: qsTr("Cancel installation")
                        onClicked: page.act("runtimeCancel", card.provider)
                    }

                    ShellButton {
                        objectName: "runtimeRemove"
                        visible: !!(runtimeSection.runtime && runtimeSection.runtime.canRemove)
                        enabled: !runtimeSection.busy
                        text: qsTr("Remove downloaded runtime")
                        onClicked: page.act("runtimeRemove", card.provider)
                    }
                }
            }

            // A sign-in page the agent is waiting on, outside a sign-in.
            ColumnLayout {
                objectName: "urlAuth"
                Layout.fillWidth: true
                visible: !!card.provider.urlAuth
                spacing: Theme.space.xs

                Note {
                    visible: text.length > 0
                    text: card.provider.urlAuth ? card.provider.urlAuth.message : ""
                }

                Note {
                    text: card.provider.urlAuth ? card.provider.urlAuth.url : ""
                    font.family: "monospace"
                    font.pixelSize: Theme.type.caption.size
                    wrapMode: Text.WrapAnywhere
                }

                ShellButton {
                    objectName: "continueUrlAuth"
                    text: qsTr("Continue authentication")
                    onClicked: page.act("continueUrlAuth", card.provider)
                }
            }

            // Signing in from HAL-C2, for providers that can.
            ColumnLayout {
                objectName: "account"
                Layout.fillWidth: true
                visible: card.account !== null
                spacing: Theme.space.xs

                Note {
                    objectName: "accountStatus"
                    text: card.account ? card.account.description : ""
                }

                Note {
                    objectName: "userCode"
                    visible: !!(card.account && card.account.userCode)
                    text: card.account ? qsTr("Enter code %1 in your browser.").arg(card.account.userCode) : ""
                    color: page.foreground
                }

                Note {
                    objectName: "accountError"
                    visible: !!(card.account && card.account.error)
                    text: card.account ? card.account.error : ""
                    color: page.danger
                }

                RowLayout {
                    spacing: Theme.space.sm

                    ShellComboBox {
                        id: method

                        objectName: "signInMethod"
                        readonly property var methods: card.account && card.account.methods ? card.account.methods : []
                        // Kept by id: a method the agent withdraws leaves its default.
                        property string chosen: ""
                        onActivated: chosen = currentValue
                        onMethodsChanged: Qt.callLater(() => {
                            currentIndex = Math.max(0, indexOfValue(chosen));
                            chosen = currentValue;
                        })
                        visible: methods.length > 1
                        outline: true
                        model: [{ id: "", name: qsTr("Provider default") }].concat(methods)
                        textRole: "name"
                        valueRole: "id"
                        Accessible.name: qsTr("Sign-in method")
                    }

                    ShellButton {
                        objectName: "signIn"
                        visible: card.account !== null && !card.account.canCancel
                        enabled: card.account !== null && card.account.canSignIn
                        text: card.account ? card.account.signInLabel : ""
                        onClicked: page.act("signIn", card.provider, method.currentValue ? { methodId: method.currentValue } : {})
                    }

                    ShellButton {
                        objectName: "openSignIn"
                        visible: !!(card.account && card.account.url)
                        primary: true
                        text: qsTr("Open sign-in page")
                        onClicked: page.act("openSignIn", card.provider)
                    }

                    ShellButton {
                        objectName: "copySignInLink"
                        visible: !!(card.account && card.account.url)
                        subtle: true
                        iconName: "copy"
                        Accessible.name: qsTr("Copy sign-in link")
                        ToolTip.visible: hovered
                        ToolTip.text: qsTr("Copy sign-in link")
                        onClicked: page.act("copySignInLink", card.provider)
                    }

                    ShellButton {
                        objectName: "openDocs"
                        visible: !!(card.account && card.account.docsUrl)
                        text: qsTr("Open docs")
                        onClicked: page.act("openDocs", card.provider)
                    }

                    ShellButton {
                        objectName: "cancelSignIn"
                        visible: card.account !== null && card.account.canCancel
                        subtle: true
                        text: qsTr("Cancel")
                        onClicked: page.act("cancelSignIn", card.provider)
                    }

                    ShellButton {
                        objectName: "signOut"
                        visible: card.account !== null && card.account.canSignOut
                        subtle: true
                        text: qsTr("Sign out")
                        onClicked: page.act("signOut", card.provider)
                    }
                }

                // The agent's login terminal, while a sign-in runs in one.
                Loader {
                    Layout.fillWidth: true
                    active: !!(card.account && card.account.terminal)
                    visible: active
                    source: "ProviderAuthTerminal.qml"
                    onLoaded: {
                        item.instanceId = Qt.binding(() => card.provider.instanceId);
                        item.terminal = Qt.binding(() => card.account ? card.account.terminal : null);
                    }
                }

                // The credentials the agent asks for.
                Item {
                    id: credentials

                    objectName: "credentials"
                    readonly property var fields: card.account && card.account.credentials ? card.account.credentials : []
                    property var values: ({})
                    Layout.fillWidth: true
                    visible: fields.length > 0
                    implicitWidth: credentialsCol.implicitWidth
                    implicitHeight: credentialsCol.implicitHeight

                    ColumnLayout {
                        id: credentialsCol

                        width: parent.width
                        spacing: Theme.space.xs

                        Repeater {
                            model: credentials.fields

                            delegate: Item {
                                id: credentialField

                                required property var modelData
                                Layout.fillWidth: true
                                implicitWidth: overrideCol.implicitWidth
                                implicitHeight: overrideCol.implicitHeight

                                ColumnLayout {
                                    id: overrideCol

                                    width: parent.width
                                    spacing: Theme.space.xxs

                                    Label {
                                        text: credentialField.modelData.label || credentialField.modelData.name
                                        color: page.foreground
                                        font.pixelSize: Theme.type.meta.size
                                    }

                                    ShellTextField {
                                        objectName: "credential_" + credentialField.modelData.name
                                        Layout.fillWidth: true
                                        echoMode: credentialField.modelData.secret ? TextInput.Password : TextInput.Normal
                                        maximumLength: 16384
                                        Accessible.name: credentialField.modelData.label || credentialField.modelData.name
                                        onTextEdited: credentials.values[credentialField.modelData.name] = text
                                        onAccepted: connect.clicked()
                                    }
                                }
                            }
                        }

                        ShellButton {
                            id: connect

                            objectName: "connect"
                            text: qsTr("Connect")
                            onClicked: {
                                page.act("signInCredentials", card.provider, { values: credentials.values });
                                credentials.values = {};
                            }
                        }
                    }
                }

                // The final localhost address, when its page does not load.
                ColumnLayout {
                    objectName: "callback"
                    Layout.fillWidth: true
                    visible: !!(card.account && card.account.acceptsCallback)
                    spacing: Theme.space.xs

                    Note {
                        text: qsTr("If the final localhost page does not load, paste its full URL here.")
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.space.sm

                        ShellTextField {
                            id: callbackUrl

                            // The sign-in the address was pasted for.
                            property string flowId: ""
                            objectName: "callbackUrl"
                            Layout.fillWidth: true
                            onTextEdited: flowId = card.account ? card.account.flowId : ""
                            maximumLength: 16384
                            Accessible.name: qsTr("Final sign-in address")
                            onAccepted: continueButton.clicked()
                        }

                        ShellButton {
                            id: continueButton

                            objectName: "callbackContinue"
                            enabled: callbackUrl.text.trim().length > 0
                            text: qsTr("Continue")
                            onClicked: {
                                page.act("signInCallback", card.provider, { url: callbackUrl.text, flowId: callbackUrl.flowId });
                                callbackUrl.text = "";
                            }
                        }
                    }
                }
            }

            // The instance's own settings, saved as each one settles.
            ColumnLayout {
                objectName: "editor"
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.sm
                visible: card.configuring && card.provider.editable
                spacing: Theme.space.sm

                Label {
                    text: qsTr("Name")
                    color: page.foreground
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.Medium
                }

                ShellTextField {
                    objectName: "name"
                    Layout.fillWidth: true
                    text: card.provider.label
                    placeholderText: card.provider.placeholder
                    Accessible.name: qsTr("Name for %1").arg(card.provider.name)
                    onEditingFinished: if (text !== card.provider.label) page.act("rename", card.provider, { name: text })
                }

                AccentField {
                    color: card.provider.accentColor
                    name: card.provider.name
                    onCommit: hex => page.act("accent", card.provider, { color: hex })
                }

                // By count, so a republish updates a field in place and what
                // is half typed in it stays; so are the secrets below.
                Repeater {
                    model: card.provider.fields.length

                    delegate: ConfigField {
                        required property int index
                        // The field outlives its setting by a moment.
                        readonly property var modelData: card.provider.fields[index] ?? { key: "", label: "", description: "", placeholder: "", control: "", options: [], value: "", stored: false, error: "", secret: null }
                        field: modelData
                        sourced: true
                        onCommit: value => page.act("field", card.provider, { key: modelData.key, value: value })
                        onCommitSecret: secret => page.act("field", card.provider, { key: modelData.key, secret: secret })
                    }
                }

                Repeater {
                    model: card.provider.secrets.length

                    delegate: Item {
                        id: secretRow

                        required property int index
                        readonly property var modelData: card.provider.secrets[index] ?? { name: "", label: "", description: "", placeholder: "", stored: false }
                        objectName: "secret_" + secretRow.modelData.name
                        Layout.fillWidth: true
                        implicitWidth: mcpCol.implicitWidth
                        implicitHeight: mcpCol.implicitHeight

                        ColumnLayout {
                            id: mcpCol

                            width: parent.width
                            spacing: Theme.space.xxs

                            Label {
                                text: secretRow.modelData.label
                                color: page.foreground
                                font.pixelSize: Theme.type.meta.size
                                font.weight: Font.Medium
                            }

                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.space.sm

                                ShellTextField {
                                    Layout.fillWidth: true
                                    echoMode: TextInput.Password
                                    placeholderText: secretRow.modelData.stored ? qsTr("Stored secret, enter a new value to replace") : secretRow.modelData.placeholder
                                    Accessible.name: secretRow.modelData.label
                                    onEditingFinished: if (text.length > 0) {
                                        page.act("secret", card.provider, { name: secretRow.modelData.name, value: text });
                                        text = "";
                                    }
                                }

                                // An empty value forgets the stored secret.
                                ShellButton {
                                    objectName: "clearSecret"
                                    visible: secretRow.modelData.stored
                                    text: qsTr("Clear")
                                    Accessible.name: qsTr("Clear %1").arg(secretRow.modelData.label)
                                    onClicked: page.act("secret", card.provider, { name: secretRow.modelData.name, value: "" })
                                }
                            }

                            Note {
                                visible: secretRow.modelData.description.length > 0
                                text: secretRow.modelData.description
                            }
                        }
                    }
                }

                ProviderModelList {
                    Layout.fillWidth: true
                    provider: card.provider
                    onAdded: row => Qt.callLater(page.bringIntoView, row)
                }

                ProviderCustomModels {
                    Layout.fillWidth: true
                    visible: card.provider.takesModels ?? false
                    provider: card.provider
                }

                ProviderAcpSessions {
                    Layout.fillWidth: true
                    provider: card.provider
                }

                Label {
                    text: qsTr("Environment variables")
                    color: page.foreground
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.Medium
                }

                // A row for each variable, by the id it keeps whatever it is
                // called: what is half typed in one stays with its variable
                // as others are saved, added, renamed and moved.
                ListModel {
                    id: variableRows

                    readonly property var variables: card.provider.variables

                    function sync() {
                        const ids = variables.map(variable => variable.id);
                        for (let at = count - 1; at >= 0; at--)
                            if (!ids.includes(get(at).rowId))
                                remove(at);
                        ids.forEach((id, at) => {
                            let from = at;
                            while (from < count && get(from).rowId !== id)
                                from++;
                            if (from === count)
                                insert(at, { rowId: id });
                            else if (from !== at)
                                move(from, at, 1);
                        });
                    }

                    onVariablesChanged: sync()
                    Component.onCompleted: sync()
                }

                Repeater {
                    model: variableRows

                    delegate: ColumnLayout {
                        id: variableEntry

                        required property int rowId
                        // The row outlives its variable by a moment when that is removed.
                        readonly property int index: card.provider.variables.findIndex(variable => variable.id === rowId)
                        readonly property var modelData: card.provider.variables[index] ?? { name: "", value: "", sensitive: true, redacted: false, invalid: false, placeholder: "", notice: "", secret: null }
                        objectName: "variable_" + index
                        Layout.fillWidth: true
                        spacing: Theme.space.xxs

                        RowLayout {
                            id: variableRow

                            readonly property var modelData: variableEntry.modelData
                            readonly property int index: variableEntry.index
                            // Apart, so a republish that leaves them as they were
                            // leaves what is typed over them.
                            readonly property string name: modelData.name
                            readonly property string value: modelData.value
                            Layout.fillWidth: true
                            spacing: Theme.space.sm

                            ShellTextField {
                                objectName: "variableName"
                                implicitWidth: 180
                                text: variableRow.name
                                placeholderText: "NAME"
                                font.family: "monospace"
                                color: variableRow.modelData.invalid ? page.danger : page.foreground
                                Accessible.name: qsTr("Environment variable name")
                                onEditingFinished: if (text !== variableRow.modelData.name) page.act("variable", card.provider, { index: variableRow.index, name: text })
                            }

                            SecretSource {
                                id: variableSource

                                Layout.fillWidth: sourcing
                                visible: variableRow.modelData.sensitive && (providers.length > 1 || secret !== null)
                                secret: variableRow.modelData.secret ?? null
                                label: variableRow.modelData.name
                                onCommit: secret => page.act("variable", card.provider, { index: variableRow.index, secret: secret })
                            }

                            ShellTextField {
                                objectName: "variableValue"
                                Layout.fillWidth: true
                                visible: !(variableSource.visible && variableSource.sourcing)
                                text: variableRow.value
                                placeholderText: variableRow.modelData.placeholder
                                echoMode: variableRow.modelData.sensitive ? TextInput.Password : TextInput.Normal
                                Accessible.name: qsTr("Environment variable value")
                                onEditingFinished: if (text !== variableRow.modelData.value) page.act("variable", card.provider, { index: variableRow.index, value: text })
                            }

                            ShellButton {
                                objectName: "sensitive"
                                // A value read from a secret provider is always sensitive.
                                enabled: variableRow.modelData.secret === null || variableRow.modelData.secret === undefined
                                disabledReason: qsTr("A value read from a secret provider is always sensitive")
                                subtle: true
                                iconName: variableRow.modelData.sensitive ? "lock" : "lock-open"
                                Accessible.name: variableRow.modelData.sensitive ? qsTr("Mark as not sensitive") : qsTr("Mark as sensitive")
                                onClicked: page.act("variable", card.provider, { index: variableRow.index, sensitive: !variableRow.modelData.sensitive })
                            }

                            ShellButton {
                                objectName: "removeVariable"
                                subtle: true
                                iconName: "x"
                                Accessible.name: qsTr("Remove environment variable")
                                onClicked: page.act("removeVariable", card.provider, { index: variableRow.index })
                            }
                        }

                        Note {
                            objectName: "variableNotice"
                            visible: text.length > 0
                            text: variableEntry.modelData.notice
                            color: page.warning
                        }
                    }
                }

                ShellButton {
                    objectName: "addVariable"
                    subtle: true
                    iconName: "plus"
                    text: qsTr("Add variable")
                    onClicked: page.act("addVariable", card.provider)
                }

                Note {
                    text: qsTr("Sensitive values are stored separately and never returned to the app.")
                }

                RowLayout {
                    spacing: Theme.space.sm

                    ShellButton {
                        objectName: "delete"
                        visible: card.provider.custom
                        subtle: true
                        tint: page.danger
                        text: qsTr("Delete instance")
                        onClicked: page.act("delete", card.provider)
                    }

                    ShellButton {
                        objectName: "resetInstance"
                        visible: card.provider.resettable
                        subtle: true
                        text: qsTr("Reset to defaults")
                        onClicked: page.act("reset", card.provider)
                    }
                }
            }
        }
    }

    Flickable {
        id: pageScroll

        objectName: "providersScroll"
        anchors.fill: parent
        contentHeight: column.implicitHeight + 2 * Theme.space.xl
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        ColumnLayout {
            id: column

            x: Pages.columnX(pageScroll.width, Theme.space.xl)
            y: Theme.space.xl
            width: Pages.columnWidth(pageScroll.width, Theme.space.xl)
            spacing: Theme.space.sm

            SettingsBreadcrumb {
                Layout.fillWidth: true
                section: qsTr("Providers")

                ShellButton {
                    objectName: "addInstance"
                    enabled: page.model !== null && page.model.status === "ready" && !page.model.wizard
                    iconName: "plus"
                    text: qsTr("Add provider")
                    onClicked: Shell.dispatch("providerSettings.wizardOpen")
                }

                Label {
                    objectName: "checked"
                    height: Theme.control.md
                    verticalAlignment: Text.AlignVCenter
                    visible: text.length > 0
                    text: page.checkedLabel
                    color: page.muted
                    font.pixelSize: Theme.type.meta.size
                }

                ShellButton {
                    objectName: "refresh"
                    enabled: page.model !== null && page.model.status === "ready" && !page.model.refreshing
                    text: page.model && page.model.refreshing ? qsTr("Refreshing…") : qsTr("Refresh")
                    onClicked: Shell.dispatch("providerSettings.refresh")
                }
            }

            // Which environment's providers: shown once there is a choice.
            Flow {
                objectName: "environments"
                Layout.fillWidth: true
                visible: page.environments.length > 1
                spacing: Theme.space.sm

                Repeater {
                    model: page.environments

                    delegate: ShellButton {
                        required property var modelData
                        subtle: page.model.environmentId !== modelData.id
                        primary: page.model.environmentId === modelData.id
                        text: modelData.online ? modelData.label : qsTr("%1 (offline)").arg(modelData.label)
                        onClicked: Shell.dispatch("providerSettings.environment", {
                            id: modelData.id
                        })
                    }
                }
            }

            // Why nothing is listed: no device, offline, loading or empty.
            ShellEmptyState {
                objectName: "placeholder"
                Layout.alignment: Qt.AlignHCenter
                Layout.topMargin: Theme.space.xxl
                visible: page.model !== null && page.model.title.length > 0
                status: !page.model ? "empty" : page.model.status === "loading" ? "loading" : page.model.status === "offline" ? "error" : "empty"
                iconName: "bot"
                title: page.model ? page.model.title : ""
                description: page.model ? page.model.description : ""
            }

            Loader {
                Layout.fillWidth: true
                active: !!(page.model && page.model.wizard)
                visible: active

                sourceComponent: Wizard {
                    wizard: page.model.wizard
                }
            }

            Note {
                objectName: "providerGone"
                visible: page.wantedGone
                text: qsTr("That provider instance is no longer available on this device.")
                color: page.warning
            }

            // Every provider on one list, each on its own hairline. Straight in the
            // page's column, so a card that grows lays the page out in one pass.
            Repeater {
                id: cardList

                model: page.cards

                delegate: ProviderCard {}
            }

            // How often the environment checks its providers in the background.
            RowLayout {
                id: healthRow

                objectName: "healthInterval"
                readonly property var health: page.model ? (page.model.health ?? null) : null
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.md
                visible: health !== null
                spacing: Theme.space.md

                Item {
                    Layout.fillWidth: true
                    implicitWidth: healthTextCol.implicitWidth
                    implicitHeight: healthTextCol.implicitHeight

                    ColumnLayout {
                        id: healthTextCol

                        width: parent.width
                        spacing: Theme.space.xxs

                        RowLayout {
                            spacing: Theme.space.xs

                            Label {
                                text: qsTr("Provider health check interval")
                                color: page.foreground
                                font.pixelSize: Theme.type.body.size
                                font.weight: Font.Medium
                            }

                            ShellButton {
                                objectName: "reset"
                                visible: healthRow.health !== null && healthRow.health.seconds !== healthRow.health.defaultSeconds
                                subtle: true
                                iconName: "undo-2"
                                iconSize: Theme.icon.sm
                                implicitWidth: Theme.control.sm
                                implicitHeight: Theme.control.sm
                                Accessible.name: qsTr("Reset provider health check interval to default")
                                onClicked: Shell.dispatch("providerSettings.resetHealthInterval")
                            }
                        }

                        Note {
                            text: qsTr("Refresh provider status, versions, and models in the background. Set to 0 to disable.")
                        }
                    }
                }

                ShellSpinBox {
                    objectName: "seconds"
                    from: 0
                    to: 86400
                    stepSize: healthRow.health ? healthRow.health.step : 30
                    editable: true
                    value: healthRow.health ? healthRow.health.seconds : 0
                    Accessible.name: qsTr("Provider health check interval in seconds")
                    onValueModified: Shell.dispatch("providerSettings.healthInterval", {
                        seconds: value
                    })
                }

                Label {
                    text: qsTr("seconds")
                    color: page.muted
                    font.pixelSize: Theme.type.meta.size
                }
            }

        }
    }

}
