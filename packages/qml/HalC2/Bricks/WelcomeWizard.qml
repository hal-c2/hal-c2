pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The first-run gate and the welcome wizard, drawn from `onboarding` (OnboardingController): nothing once
// the app opens, a blank window until the MC confirms the workspace, the
// recovery page when it cannot, and otherwise the three steps (Connect,
// Agents, Projects) over the whole window.
Item {
    id: wizard

    readonly property var onboarding: Shell.state.onboarding ?? null
    readonly property string recovery: onboarding && onboarding.recovery ? onboarding.recovery : ""
    readonly property bool active: !!onboarding && (onboarding.gate !== "app" || recovery.length > 0)
    readonly property bool showWizard: active && recovery.length === 0 && onboarding.gate === "wizard"
    readonly property var importState: onboarding && onboarding.import ? onboarding.import : ({})
    readonly property bool importing: !!(onboarding && onboarding.importing)
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color field: Theme.palette.color("canvas", "#09090b")
    // Whether it draws a frameless window's buttons (ShellWindow.framesWindow).
    property bool framesWindow: true
    property bool pairingOpen: false
    property bool pairingHelpOpen: false

    function dispatch(action, payload) {
        Shell.dispatch(action, payload ?? {});
    }

    objectName: "welcomeWizard"
    visible: active


    Rectangle {
        anchors.fill: parent
        color: Theme.palette.color("canvas", "#09090b")

        // The app underneath is not there yet.
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            hoverEnabled: true
            onWheel: wheel => wheel.accepted = true
        }
    }

    // FirstRunRecovery.
    ColumnLayout {
        objectName: "onboardingRecovery"
        anchors.centerIn: parent
        width: Math.min(parent.width - 48, 384)
        visible: wizard.recovery.length > 0
        spacing: 8

        Label {
            objectName: "onboardingRecoveryTitle"
            Layout.fillWidth: true
            horizontalAlignment: Text.AlignHCenter
            text: wizard.recovery === "settings" ? qsTr("Could not read settings") : qsTr("Still connecting")
            wrapMode: Text.Wrap
            font.pixelSize: Theme.type.title.size
            font.weight: Font.DemiBold
            color: wizard.foreground
        }
        Label {
            objectName: "onboardingRecoveryDetail"
            Layout.fillWidth: true
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            text: wizard.recovery === "settings" ? qsTr("Your saved settings could not be loaded.") : qsTr("HAL-C2 could not confirm this workspace.")
            font.pixelSize: Theme.type.body.size
            color: wizard.muted
        }
        ShellButton {
            objectName: "onboardingRecoveryAction"
            Layout.alignment: Qt.AlignHCenter
            Layout.topMargin: 12
            iconName: "refresh-cw"
            text: wizard.recovery === "settings" ? qsTr("Retry") : qsTr("Reload")
            onClicked: wizard.dispatch(wizard.recovery === "settings" ? "onboarding.retry" : "onboarding.reload")
        }
    }

    ShellCard {
        id: card

        objectName: "onboardingWizard"
        anchors.centerIn: parent
        width: Math.min(parent.width - 32, 576)
        height: Math.min(parent.height - 32, body.implicitHeight + 48)
        visible: wizard.showWizard
        color: Theme.palette.color("surfaceOverlay", "#18181b")

        Flickable {
            anchors.fill: parent
            anchors.margins: 24
            contentHeight: body.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            ColumnLayout {
                id: body

                width: parent.width
                spacing: 0

                // WizardHeader.
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 12

                    Label {
                        objectName: "onboardingTitle"
                        text: qsTr("Set up HAL-C2")
                        font.pixelSize: Theme.type.body.size
                        color: wizard.muted
                    }
                    Item {
                        Layout.fillWidth: true
                    }
                    HalC2Wordmark {
                        size: 14
                        dev: Shell.state.stage?.artwork === "dev"
                        Accessible.name: "HAL-C2"
                    }
                }

                // WizardSteps: back only, and not while an import runs.
                RowLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: 12
                    spacing: Theme.space.sm

                    Repeater {
                        model: [qsTr("Connect"), qsTr("Agents"), qsTr("Projects")]

                        delegate: AbstractButton {
                            id: stageButton

                            required property int index
                            required property string modelData

                            objectName: "onboardingStage" + index
                            Layout.fillWidth: true
                            implicitHeight: 28
                            enabled: !wizard.importing && index < (wizard.onboarding ? wizard.onboarding.stage : 0)
                            text: modelData
                            Accessible.name: modelData
                            onClicked: wizard.dispatch("onboarding.stage", { index: index })

                            contentItem: Item {
                                implicitWidth: stageCol.implicitWidth
                                implicitHeight: stageCol.implicitHeight

                                ColumnLayout {
                                    id: stageCol

                                    width: parent.width
                                    spacing: 4
                                    Rectangle {
                                        Layout.fillWidth: true
                                        implicitHeight: 3
                                        radius: 2
                                        color: stageButton.index <= (wizard.onboarding ? wizard.onboarding.stage : 0)
                                            ? Theme.palette.color("accent", "#2563eb") : wizard.border
                                    }
                                    Label {
                                        text: stageButton.modelData
                                        font.pixelSize: Theme.type.caption.size
                                        color: stageButton.index === (wizard.onboarding ? wizard.onboarding.stage : 0) ? wizard.foreground : wizard.muted
                                    }
                                }
                            }
                        }
                    }
                }

                Loader {
                    Layout.fillWidth: true
                    Layout.topMargin: 20
                    sourceComponent: !wizard.onboarding ? null
                        : wizard.onboarding.step === "agents" ? agentsStep
                        : wizard.onboarding.step === "import" ? importStep
                        : connectStep
                }
            }
        }
    }

    component Title: Label {
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.display.size
        font.weight: Font.DemiBold
        color: wizard.foreground
    }

    component Detail: Label {
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.body.size
        color: wizard.muted
    }

    component CardRow: Rectangle {
        Layout.fillWidth: true
        radius: Theme.radiusMd
        color: wizard.field
        border.color: wizard.border
    }

    // ── Connect ──────────────────────────────────────────────
    Component {
        id: connectStep

        Item {
            id: connect

            readonly property bool pairing: !!(wizard.onboarding && wizard.onboarding.pairing)

            implicitWidth: connectCol.implicitWidth
            implicitHeight: connectCol.implicitHeight
            // A pairing that worked closes the form.
            onPairingChanged: {
                if (!pairing && !wizard.onboarding.pairingError) {
                    wizard.pairingOpen = false;
                    pairingUrl.text = "";
                }
            }

            ColumnLayout {
                id: connectCol

                width: parent.width
                spacing: 0

                Title {
                    text: qsTr("Connect your computers")
                }
                Detail {
                    Layout.topMargin: Theme.space.sm
                    text: qsTr("Choose one or more computers. We’ll set up agents and projects on each.")
                }

                Repeater {
                    model: wizard.onboarding ? wizard.onboarding.computers : []

                    delegate: CardRow {
                        id: computer

                        required property var modelData
                        required property int index

                        objectName: "onboardingComputer_" + modelData.label
                        Layout.topMargin: index === 0 ? 20 : 8
                        implicitHeight: computerRow.implicitHeight + 24

                        RowLayout {
                            id: computerRow

                            anchors.fill: parent
                            anchors.margins: 12
                            spacing: 12

                            ShellCheckBox {
                                objectName: "onboardingComputerCheck"
                                checked: computer.modelData.selected
                                Accessible.name: computer.modelData.label
                                onToggled: wizard.dispatch("onboarding.select", {
                                    environmentId: computer.modelData.environmentId,
                                    selected: checked
                                })
                            }
                            ShellIcon {
                                name: "monitor"
                                size: 16
                                color: wizard.muted
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 2

                                RowLayout {
                                    Layout.fillWidth: true
                                    Label {
                                        Layout.fillWidth: true
                                        text: computer.modelData.label
                                        wrapMode: Text.Wrap
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                        color: wizard.foreground
                                    }
                                    Label {
                                        text: computer.modelData.connected ? qsTr("Connected") : qsTr("Connecting…")
                                        font.pixelSize: Theme.type.caption.size
                                        color: wizard.muted
                                    }
                                }
                            }
                        }
                    }
                }

                // Add a computer.
                CardRow {
                    Layout.topMargin: 16
                    implicitHeight: pairing.implicitHeight

                    ColumnLayout {
                        id: pairing

                        anchors.left: parent.left
                        anchors.right: parent.right
                        spacing: 0

                        ShellButton {
                            objectName: "onboardingAddComputer"
                            Layout.fillWidth: true
                            implicitHeight: 52
                            subtle: true
                            iconName: "link"
                            text: qsTr("Add a computer")
                            enabled: !(wizard.onboarding && wizard.onboarding.pairing)
                            onClicked: wizard.pairingOpen = !wizard.pairingOpen
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            Layout.margins: 12
                            Layout.topMargin: 0
                            visible: wizard.pairingOpen
                            spacing: 8

                            Label {
                                text: qsTr("Invite link")
                                font.pixelSize: Theme.type.body.size
                                font.weight: Font.Medium
                                color: wizard.foreground
                            }
                            ShellTextField {
                                id: pairingUrl

                                objectName: "onboardingPairingUrl"
                                Layout.fillWidth: true
                                placeholderText: "https://your-server:5230/pair#token=…"
                                Accessible.name: qsTr("Invite link")
                                readOnly: !!(wizard.onboarding && wizard.onboarding.pairing)
                                inputMethodHints: Qt.ImhNoAutoUppercase | Qt.ImhNoPredictiveText | Qt.ImhUrlCharactersOnly
                                onAccepted: pairButton.clicked()
                            }
                            Label {
                                objectName: "onboardingPairingError"
                                Layout.fillWidth: true
                                visible: text.length > 0
                                wrapMode: Text.Wrap
                                text: wizard.onboarding ? (wizard.onboarding.pairingDetail || wizard.onboarding.pairingError || "") : ""
                                font.pixelSize: Theme.type.body.size
                                color: Theme.palette.color("errorForeground", "#ef4444")
                            }
                            RowLayout {
                                Layout.fillWidth: true

                                ShellButton {
                                    subtle: true
                                    iconName: wizard.pairingHelpOpen ? "chevron-down" : "chevron-right"
                                    text: qsTr("Need an invite link?")
                                    tint: wizard.muted
                                    onClicked: wizard.pairingHelpOpen = !wizard.pairingHelpOpen
                                }
                                Item {
                                    Layout.fillWidth: true
                                }
                                ShellButton {
                                    id: pairButton

                                    objectName: "onboardingPair"
                                    primary: true
                                    enabled: !(wizard.onboarding && wizard.onboarding.pairing) && pairingUrl.text.trim().length > 0
                                    text: wizard.onboarding && wizard.onboarding.pairing ? qsTr("Pairing...") : qsTr("Pair")
                                    onClicked: wizard.dispatch("onboarding.pair", { pairingUrl: pairingUrl.text.trim() })
                                }
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                visible: wizard.pairingHelpOpen
                                spacing: Theme.space.sm

                                Detail {
                                    text: qsTr("On the computer with your code, make an invite in Settings → Cluster, or run:")
                                }
                                TextEdit {
                                    Layout.fillWidth: true
                                    readOnly: true
                                    selectByMouse: true
                                    text: "hal-c2-service cluster invite"
                                    font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                                    font.pixelSize: Theme.type.meta.size
                                    color: wizard.foreground
                                }
                                Detail {
                                    font.pixelSize: Theme.type.caption.size
                                    textFormat: Text.StyledText
                                    text: qsTr("The link is good once, for five minutes. Add <tt>--tailscale</tt> to use your tailnet.")
                                }
                            }
                        }
                    }
                }

                ShellButton {
                    objectName: "onboardingContinue"
                    Layout.alignment: Qt.AlignRight
                    Layout.topMargin: 24
                    primary: true
                    text: qsTr("Continue")
                    enabled: !!(wizard.onboarding && wizard.onboarding.canContinue)
                    onClicked: wizard.dispatch("onboarding.continue")
                }
            }
        }
    }

    // ── Agents ───────────────────────────────────────────────
    Component {
        id: agentsStep

        Item {
            implicitWidth: agentsCol.implicitWidth
            implicitHeight: agentsCol.implicitHeight

            ColumnLayout {
                id: agentsCol

                width: parent.width
                spacing: 0

                Title {
                    text: qsTr("Your agents")
                }
                Detail {
                    Layout.topMargin: Theme.space.sm
                    text: qsTr("Agents available on your selected computers.")
                }
                // Installing and signing in run in a terminal (Terminals.supported).
                Detail {
                    objectName: "onboardingNoTerminal"
                    Layout.topMargin: Theme.space.sm
                    visible: !Terminals.supported
                    text: qsTr("This build of HAL-C2 has no terminal to install or sign in to an agent with. Do it from HAL-C2 on a computer, or in a terminal on that machine.")
                }

                Repeater {
                    model: wizard.onboarding ? wizard.onboarding.agents : []

                    delegate: Item {
                        id: section

                        required property var modelData

                        Layout.fillWidth: true
                        Layout.topMargin: 20
                        implicitWidth: sectionCol.implicitWidth
                        implicitHeight: sectionCol.implicitHeight

                        ColumnLayout {
                            id: sectionCol

                            width: parent.width
                            spacing: Theme.space.sm

                            Label {
                                text: section.modelData.label
                                font.pixelSize: Theme.type.body.size
                                font.weight: Font.Medium
                                color: wizard.foreground
                            }

                            Repeater {
                                model: section.modelData.cards

                                delegate: CardRow {
                                    id: agent

                                    required property var modelData

                                    objectName: "onboardingAgent_" + section.modelData.label + "_" + modelData.name
                                    implicitHeight: agentRow.implicitHeight + 20

                                    RowLayout {
                                        id: agentRow

                                        anchors.fill: parent
                                        anchors.margins: Theme.space.sm
                                        spacing: 12

                                        ProviderIcon {
                                            driverKind: agent.modelData.driver
                                            size: 20
                                        }
                                        ColumnLayout {
                                            Layout.fillWidth: true
                                            spacing: 2
                                            Label {
                                                text: agent.modelData.name
                                                font.pixelSize: Theme.type.body.size
                                                font.weight: Font.Medium
                                                color: wizard.foreground
                                            }
                                            Label {
                                                Layout.fillWidth: true
                                                wrapMode: Text.Wrap
                                                text: agent.modelData.headline + (agent.modelData.detail ? " · " + agent.modelData.detail : "")
                                                font.pixelSize: Theme.type.caption.size
                                                color: wizard.muted
                                            }
                                        }
                                        Label {
                                            objectName: "onboardingAgentStatus"
                                            visible: agent.modelData.state !== "install" && agent.modelData.state !== "signIn"
                                            text: agent.modelData.state === "ready" ? qsTr("Ready")
                                                : agent.modelData.state === "checking" ? qsTr("Checking...")
                                                : agent.modelData.state === "disabled" ? qsTr("Disabled")
                                                : agent.modelData.headline
                                            font.pixelSize: Theme.type.caption.size
                                            font.weight: agent.modelData.state === "ready" ? Font.Medium : Font.Normal
                                            color: agent.modelData.state === "ready" ? Theme.palette.color("success", "#22c55e") : wizard.muted
                                        }
                                        ShellButton {
                                            objectName: "onboardingAgentAction"
                                            visible: agent.modelData.state === "install" || agent.modelData.state === "signIn"
                                            subtle: true
                                            iconName: "terminal"
                                            text: agent.modelData.state === "signIn" ? qsTr("Sign in") : qsTr("Install")
                                            enabled: !agent.modelData.terminalOpen && agent.modelData.terminalAvailable
                                            onClicked: wizard.dispatch("onboarding.agent", {
                                                environmentId: section.modelData.environmentId,
                                                driver: agent.modelData.driver
                                            })
                                        }
                                    }
                                }
                            }

                            // AgentInstallTerminal.
                            CardRow {
                                id: setupRow

                                readonly property var terminal: wizard.onboarding ? wizard.onboarding.terminal : null
                                readonly property string status: terminal ? terminal.status : ""

                                objectName: "onboardingSetup"
                                Layout.topMargin: Theme.space.sm
                                visible: !!terminal && terminal.environmentId === section.modelData.environmentId
                                implicitHeight: setup.implicitHeight
                                clip: true

                                ColumnLayout {
                                    id: setup

                                    anchors.left: parent.left
                                    anchors.right: parent.right
                                    spacing: 0

                                    RowLayout {
                                        Layout.fillWidth: true
                                        Layout.leftMargin: 12
                                        Layout.rightMargin: Theme.space.sm
                                        Layout.topMargin: 4
                                        Layout.bottomMargin: 4

                                        Label {
                                            objectName: "onboardingSetupStatus"
                                            readonly property string status: setupRow.status

                                            Layout.fillWidth: true
                                            wrapMode: Text.Wrap
                                            text: status === "ready" ? qsTr("Review the command, then press Enter to run it.")
                                                : status === "openFailed" ? qsTr("Could not open the setup terminal.")
                                                : qsTr("Preparing command...")
                                            font.pixelSize: Theme.type.caption.size
                                            font.weight: Font.Medium
                                            color: wizard.muted
                                        }
                                        ShellButton {
                                            objectName: "onboardingSetupRetry"
                                            visible: setupRow.status === "openFailed"
                                            subtle: true
                                            implicitHeight: 22
                                            text: qsTr("Retry")
                                            onClicked: wizard.dispatch("onboarding.terminal.retry")
                                        }
                                        ShellButton {
                                            objectName: "onboardingSetupClose"
                                            subtle: true
                                            implicitHeight: 22
                                            text: qsTr("Close")
                                            onClicked: wizard.dispatch("onboarding.terminal.close")
                                        }
                                    }
                                    Loader {
                                        Layout.fillWidth: true
                                        Layout.preferredHeight: 256
                                        active: setupRow.visible && setupRow.status === "ready"
                                        source: "OnboardingTerminal.qml"
                                    }
                                }
                            }
                        }
                    }
                }

                ShellButton {
                    objectName: "onboardingContinue"
                    Layout.alignment: Qt.AlignRight
                    Layout.topMargin: 24
                    primary: true
                    text: qsTr("Continue")
                    onClicked: wizard.dispatch("onboarding.continue")
                }
            }
        }
    }

    // ── Projects ─────────────────────────────────────────────
    component Meta: Item {
        id: metaRoot

        property var item: ({})
        property bool icons: true

        implicitWidth: metaRow.implicitWidth
        implicitHeight: metaRow.implicitHeight

        RowLayout {
            id: metaRow

            anchors.verticalCenter: parent.verticalCenter
            spacing: 8
            ProviderIcon {
                visible: metaRoot.icons
                opacity: metaRoot.item.claude ? 1 : 0
                driverKind: "claudeAgent"
                size: 12
            }
            ProviderIcon {
                visible: metaRoot.icons
                opacity: metaRoot.item.codex ? 1 : 0
                driverKind: "codex"
                size: 12
            }
            Label {
                Layout.preferredWidth: 28
                horizontalAlignment: Text.AlignRight
                text: metaRoot.item.threadCount ?? 0
                elide: Text.ElideRight
                font.pixelSize: Theme.type.caption.size
                color: wizard.muted
            }
            Label {
                Layout.preferredWidth: 28
                horizontalAlignment: Text.AlignRight
                text: metaRoot.item.age ?? ""
                elide: Text.ElideRight
                font.pixelSize: Theme.type.caption.size
                color: wizard.muted
            }
        }
    }

    component CandidateRow: Item {
        id: candidateRow

        property var item: ({})
        property string label: ""
        property string secondary: ""
        property bool nested: false

        Layout.fillWidth: true
        Layout.leftMargin: nested ? 24 : 0
        implicitWidth: candRow.implicitWidth
        implicitHeight: candRow.implicitHeight

        RowLayout {
            id: candRow

            width: parent.width
            spacing: Theme.space.sm

            ShellCheckBox {
                objectName: "onboardingProjectCheck"
                checked: !!candidateRow.item.checked
                enabled: !wizard.importing
                Accessible.name: candidateRow.item.path ?? ""
                onToggled: wizard.dispatch("onboarding.project", { keys: [candidateRow.item.key], selected: checked })
            }
            Label {
                Layout.fillWidth: true
                elide: Text.ElideMiddle
                text: candidateRow.label
                font.family: candidateRow.nested ? (Theme.fontMono.length > 0 ? Theme.fontMono : "monospace") : font.family
                font.pixelSize: candidateRow.nested ? Theme.type.caption.size : Theme.type.body.size
                font.weight: candidateRow.nested ? Font.Normal : Font.Medium
                color: wizard.foreground
                ToolTip.visible: hover.hovered
                ToolTip.text: candidateRow.item.path ?? ""

                HoverHandler {
                    id: hover
                }
            }
            Label {
                visible: candidateRow.secondary.length > 0
                Layout.maximumWidth: 160
                elide: Text.ElideMiddle
                text: candidateRow.secondary
                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                font.pixelSize: Theme.type.caption.size
                color: wizard.muted
            }
            Meta {
                item: candidateRow.item
                icons: !candidateRow.nested
            }
        }
    }

    Component {
        id: importStep

        Item {
            implicitWidth: importCol.implicitWidth
            implicitHeight: importCol.implicitHeight

            ColumnLayout {
                id: importCol

                width: parent.width
                spacing: 0

                // Nothing found yet.
                Item {
                    Layout.fillWidth: true
                    visible: !!wizard.importState.loading
                    implicitWidth: importLoadingCol.implicitWidth
                    implicitHeight: importLoadingCol.implicitHeight

                    ColumnLayout {
                        id: importLoadingCol

                        width: parent.width
                        spacing: 12

                        Title {
                            text: qsTr("Your projects")
                        }
                        BusyIndicator {
                            Layout.alignment: Qt.AlignHCenter
                            Layout.topMargin: 24
                            running: parent.visible
                        }
                        Detail {
                            Layout.bottomMargin: 24
                            horizontalAlignment: Text.AlignHCenter
                            text: qsTr("Looking for projects from Claude Code and Codex…")
                        }
                        ShellButton {
                            Layout.alignment: Qt.AlignRight
                            subtle: true
                            text: qsTr("Do not import projects")
                            onClicked: wizard.dispatch("onboarding.skip")
                        }
                    }
                }

                Item {
                    Layout.fillWidth: true
                    visible: !wizard.importState.loading
                    implicitWidth: importBodyCol.implicitWidth
                    implicitHeight: importBodyCol.implicitHeight

                    ColumnLayout {
                        id: importBodyCol

                        width: parent.width
                        spacing: 0

                        Title {
                            text: qsTr("Choose your projects")
                        }
                        Detail {
                            Layout.topMargin: Theme.space.sm
                            text: qsTr("Import projects and conversations from your selected computers.")
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.topMargin: 20
                            visible: (wizard.importState.total ?? 0) > 0

                            Label {
                                objectName: "onboardingSelectedCount"
                                Layout.fillWidth: true
                                text: qsTr("%1 of %2 selected").arg(wizard.importState.selectedCount ?? 0).arg(wizard.importState.total ?? 0)
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.caption.size
                                color: wizard.muted
                            }
                            ShellButton {
                                objectName: "onboardingSelectAll"
                                subtle: true
                                implicitHeight: 22
                                text: qsTr("Select all")
                                enabled: !wizard.importing && wizard.importState.selectedCount !== wizard.importState.total
                                onClicked: wizard.dispatch("onboarding.selectAll")
                            }
                            ShellButton {
                                objectName: "onboardingSelectNone"
                                subtle: true
                                implicitHeight: 22
                                text: qsTr("Select none")
                                enabled: !wizard.importing && (wizard.importState.selectedCount ?? 0) > 0
                                onClicked: wizard.dispatch("onboarding.selectNone")
                            }
                        }

                        Repeater {
                            model: wizard.importState.scans ?? []

                            delegate: Item {
                                id: scan

                                required property var modelData

                                Layout.fillWidth: true
                                Layout.topMargin: 12
                                implicitWidth: scanCol.implicitWidth
                                implicitHeight: scanCol.implicitHeight

                                ColumnLayout {
                                    id: scanCol

                                    width: parent.width
                                    spacing: 4

                                    Label {
                                        visible: !!wizard.importState.multiple
                                        text: scan.modelData.label
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                        color: wizard.foreground
                                    }
                                    RowLayout {
                                        visible: scan.modelData.pending
                                        spacing: 8
                                        BusyIndicator {
                                            implicitWidth: 16
                                            implicitHeight: 16
                                            running: parent.visible
                                        }
                                        Detail {
                                            text: qsTr("Looking for projects…")
                                        }
                                    }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        visible: !scan.modelData.pending && scan.modelData.error.length > 0
                                        Detail {
                                            objectName: "onboardingScanError"
                                            text: qsTr("Could not check projects. %1").arg(scan.modelData.error)
                                        }
                                        ShellButton {
                                            subtle: true
                                            text: qsTr("Retry")
                                            onClicked: wizard.dispatch("onboarding.scan.retry", { environmentId: scan.modelData.environmentId })
                                        }
                                    }
                                    Detail {
                                        visible: scan.modelData.empty
                                        text: qsTr("No existing Claude Code or Codex projects found.")
                                    }
                                    Detail {
                                        objectName: "onboardingScanLimit"
                                        visible: scan.modelData.truncated
                                        font.pixelSize: Theme.type.caption.size
                                        text: qsTr("Scan limit reached. Some projects or conversations may be missing.")
                                    }

                                    Repeater {
                                        model: scan.modelData.repositories

                                        delegate: Item {
                                            id: group

                                            required property var modelData
                                            property bool open: true

                                            Layout.fillWidth: true
                                            implicitWidth: groupCol.implicitWidth
                                            implicitHeight: groupCol.implicitHeight

                                            ColumnLayout {
                                                id: groupCol

                                                width: parent.width
                                                spacing: 2

                                                CandidateRow {
                                                    visible: group.modelData.single
                                                    item: group.modelData.candidates[0]
                                                    label: group.modelData.label
                                                    secondary: group.modelData.secondary
                                                }
                                                RowLayout {
                                                    Layout.fillWidth: true
                                                    visible: !group.modelData.single
                                                    spacing: Theme.space.sm

                                                    ShellCheckBox {
                                                        objectName: "onboardingGroupCheck"
                                                        tristate: group.modelData.partial
                                                        checkState: group.modelData.checked ? Qt.Checked : group.modelData.partial ? Qt.PartiallyChecked : Qt.Unchecked
                                                        enabled: !wizard.importing
                                                        Accessible.name: group.modelData.label
                                                        nextCheckState: () => group.modelData.checked ? Qt.Unchecked : Qt.Checked
                                                        onToggled: wizard.dispatch("onboarding.project", {
                                                            keys: group.modelData.candidates.map(candidate => candidate.key),
                                                            selected: !group.modelData.checked
                                                        })
                                                    }
                                                    ShellButton {
                                                        Layout.fillWidth: true
                                                        subtle: true
                                                        iconName: group.open ? "chevron-down" : "chevron-right"
                                                        text: group.modelData.label
                                                        onClicked: group.open = !group.open
                                                    }
                                                    Meta {
                                                        item: group.modelData
                                                    }
                                                }
                                                Repeater {
                                                    model: !group.modelData.single && group.open ? group.modelData.candidates : []

                                                    delegate: CandidateRow {
                                                        required property var modelData

                                                        item: modelData
                                                        label: modelData.path
                                                        nested: true
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    // Other folders, collapsed.
                                    Item {
                                        id: other

                                        property bool open: false

                                        Layout.fillWidth: true
                                        visible: scan.modelData.other.count > 0
                                        implicitWidth: otherCol.implicitWidth
                                        implicitHeight: otherCol.implicitHeight

                                        ColumnLayout {
                                            id: otherCol

                                            width: parent.width
                                            spacing: 2

                                            RowLayout {
                                                Layout.fillWidth: true
                                                spacing: Theme.space.sm

                                                ShellCheckBox {
                                                    objectName: "onboardingOtherCheck"
                                                    tristate: scan.modelData.other.partial
                                                    checkState: scan.modelData.other.checked ? Qt.Checked : scan.modelData.other.partial ? Qt.PartiallyChecked : Qt.Unchecked
                                                    enabled: !wizard.importing
                                                    Accessible.name: qsTr("Other folders")
                                                    nextCheckState: () => scan.modelData.other.checked ? Qt.Unchecked : Qt.Checked
                                                    onToggled: wizard.dispatch("onboarding.project", {
                                                        keys: scan.modelData.other.candidates.map(candidate => candidate.key),
                                                        selected: !scan.modelData.other.checked
                                                    })
                                                }
                                                ShellButton {
                                                    Layout.fillWidth: true
                                                    subtle: true
                                                    iconName: other.open ? "chevron-down" : "chevron-right"
                                                    text: qsTr("Other folders")
                                                    tint: wizard.muted
                                                    onClicked: other.open = !other.open
                                                }
                                                Label {
                                                    text: scan.modelData.other.count === 1 ? qsTr("1 folder") : qsTr("%1 folders").arg(scan.modelData.other.count)
                                                    font.pixelSize: Theme.type.caption.size
                                                    color: wizard.muted
                                                }
                                            }
                                            Repeater {
                                                model: other.open ? scan.modelData.other.candidates : []

                                                delegate: CandidateRow {
                                                    required property var modelData

                                                    item: modelData
                                                    label: modelData.path
                                                    nested: true
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        Label {
                            objectName: "onboardingImportError"
                            Layout.fillWidth: true
                            Layout.topMargin: 12
                            visible: text.length > 0
                            wrapMode: Text.Wrap
                            text: wizard.importState.error ?? ""
                            font.pixelSize: Theme.type.body.size
                            color: Theme.palette.color("errorForeground", "#ef4444")
                        }

                        RowLayout {
                            Layout.alignment: Qt.AlignRight
                            Layout.topMargin: 24
                            spacing: 12

                            ShellButton {
                                objectName: "onboardingSkip"
                                subtle: true
                                enabled: !wizard.importing
                                text: (wizard.importState.error ?? "").length > 0 ? qsTr("Continue without the rest") : qsTr("Do not import projects")
                                onClicked: wizard.dispatch("onboarding.skip")
                            }
                            ShellButton {
                                objectName: "onboardingImport"
                                primary: true
                                enabled: !wizard.importing && (wizard.importState.selectedCount ?? 0) > 0
                                text: wizard.importing ? qsTr("Importing…")
                                    : (wizard.importState.selectedCount === 1 ? qsTr("Import 1 project") : qsTr("Import %1 projects").arg(wizard.importState.selectedCount ?? 0))
                                onClicked: wizard.dispatch("onboarding.import")
                            }
                        }
                    }
                }
            }
        }
    }

    // A frameless window's buttons. The wizard covers the layout that draws
    // them (ShellWindow hides its body under the wizard), so it draws its own
    // in the same corner, over its cover; macOS draws its own, and so does a
    // system that frames the window (`framesWindow`, Android).
    WindowControls {
        objectName: "windowButtons"
        visible: wizard.framesWindow && Theme.frameless && Qt.platform.os !== "osx"
        window: wizard.Window.window
        buttonWidth: 32
        buttonHeight: 28
        anchors.right: parent.right
        anchors.rightMargin: 4
        y: 4
    }
}
