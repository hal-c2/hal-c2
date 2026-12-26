pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The first-run gate and the welcome wizard, drawn from `onboarding` (OnboardingController): nothing once
// the app opens, a blank window until the MC confirms the workspace, the
// recovery page when it cannot, and otherwise the steps (Connect, Agents,
// Projects, and Make it yours where there are layouts to choose from) over
// the whole window.
Item {
    id: wizard

    readonly property var onboarding: Shell.state.onboarding ?? null
    readonly property string recovery: onboarding && onboarding.recovery ? onboarding.recovery : ""
    readonly property bool active: !!onboarding && (onboarding.gate !== "app" || recovery.length > 0)
    readonly property bool showWizard: active && recovery.length === 0 && onboarding.gate === "wizard"
    readonly property var importState: onboarding && onboarding.import ? onboarding.import : ({})
    readonly property bool importing: !!(onboarding && onboarding.importing)
    readonly property bool pairing: !!(onboarding && onboarding.pairing)
    readonly property string step: onboarding ? onboarding.step : ""
    readonly property int stage: onboarding ? onboarding.stage : 0
    readonly property var layouts: Shell.state.shellLayouts ?? null
    readonly property bool canContinue: step === "agents" || step === "customise" || !!(onboarding && onboarding.canContinue)
    readonly property int importCount: importState.selectedCount ?? 0
    // Why the step's main button is off, said beside it; empty while it is on.
    readonly property string holdUp: {
        if (step === "import")
            return importing || importState.loading || importCount > 0 ? "" : qsTr("Choose at least one project to import.");
        if (canContinue || !onboarding)
            return "";
        if (pairing)
            return qsTr("Pairing with the new computer.");
        const chosen = onboarding.computers.filter(computer => computer.selected);
        if (chosen.length === 0)
            return onboarding.computers.length === 0 ? qsTr("Add a computer to go on.") : qsTr("Choose at least one computer.");
        const waiting = chosen.filter(computer => !computer.connected);
        return waiting.length === 1
            ? qsTr("Waiting for %1 to connect. Uncheck it to go on without it.").arg(waiting[0].label)
            : qsTr("Waiting for %1 computers to connect. Uncheck them to go on without them.").arg(waiting.length);
    }
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color field: Theme.palette.color("canvas", "#09090b")
    // Whether it draws a frameless window's buttons (ShellWindow.framesWindow).
    property bool framesWindow: true
    // Its window's top corner holds buttons: its own, or the ones macOS draws.
    readonly property bool ownsFrame: framesWindow && Theme.frameless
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
        width: Math.min(parent.width - 2 * Theme.space.xl, 384 * Theme.fontScale)
        visible: wizard.recovery.length > 0
        spacing: Theme.space.sm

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
            Layout.topMargin: Theme.space.md
            iconName: "refresh-cw"
            text: wizard.recovery === "settings" ? qsTr("Retry") : qsTr("Reload")
            onClicked: wizard.dispatch(wizard.recovery === "settings" ? "onboarding.retry" : "onboarding.reload")
        }
    }

    ShellCard {
        id: card

        // Clear of the window's buttons, whose corner a small window's card
        // would reach.
        readonly property real clearTop: wizard.ownsFrame ? windowButtons.y + windowButtons.height + Theme.space.xs : Theme.space.lg

        objectName: "onboardingWizard"
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.max(clearTop, Math.round((parent.height - height) / 2))
        width: Math.min(parent.width - 2 * Theme.space.lg, 576)
        height: Math.min(parent.height - clearTop - Theme.space.lg, frame.implicitHeight + 2 * (Theme.space.xl + border.width))
        visible: wizard.showWizard
        color: Theme.palette.color("surfaceOverlay", "#18181b")

        // The step scrolls between the header and its actions, which stay in
        // reach however short the window is.
        ColumnLayout {
            id: frame

            anchors.fill: parent
            anchors.margins: Theme.space.xl
            spacing: 0

            // WizardHeader.
            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.md

                Label {
                    objectName: "onboardingTitle"
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                    text: qsTr("Set up HAL-C2")
                    font.pixelSize: Theme.type.body.size
                    color: wizard.muted
                }
                HalC2Wordmark {
                    size: Theme.type.body.size
                    dev: Shell.state.stage?.artwork === "dev"
                    Accessible.name: "HAL-C2"
                }
            }

            // WizardSteps: back only, and not while an import runs.
            Row {
                id: stages

                Layout.fillWidth: true
                Layout.topMargin: Theme.space.md
                spacing: Theme.space.sm

                Repeater {
                    id: stageButtons

                    model: [qsTr("Connect"), qsTr("Agents"), qsTr("Projects")].concat(wizard.layouts !== null ? [qsTr("Look")] : [])

                    delegate: AbstractButton {
                        id: stageButton

                        required property int index
                        required property string modelData

                        objectName: "onboardingStage" + index
                        width: (stages.width - (stageButtons.count - 1) * stages.spacing) / stageButtons.count
                        implicitHeight: contentItem.implicitHeight
                        leftInset: -Theme.space.xs
                        rightInset: -Theme.space.xs
                        topInset: -Theme.space.xs
                        bottomInset: -Theme.space.xs
                        enabled: !wizard.importing && index < wizard.stage
                        hoverEnabled: true
                        text: modelData
                        Accessible.name: modelData
                        Accessible.description: index > wizard.stage ? qsTr("Comes after this step.")
                            : index === wizard.stage ? qsTr("The step you are on.")
                            : wizard.importing ? qsTr("Opens again once the import is done.")
                            : qsTr("Goes back to this step.")
                        onClicked: wizard.dispatch("onboarding.stage", { index: index })

                        background: Rectangle {
                            radius: Theme.radiusSm
                            color: "transparent"
                            border.color: Theme.palette.color("focus", "#3b82f6")
                            border.width: stageButton.visualFocus ? 2 : 0
                        }

                        contentItem: ColumnLayout {
                            spacing: Theme.space.xs

                            Rectangle {
                                Layout.fillWidth: true
                                implicitHeight: Theme.space.xs
                                radius: height / 2
                                color: stageButton.index <= wizard.stage ? Theme.palette.color("accent", "#2563eb") : Theme.palette.color("borderStrong", "#52525b")
                            }
                            Label {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                elide: Text.ElideRight
                                text: stageButton.modelData
                                font.pixelSize: Theme.type.caption.size
                                font.weight: stageButton.index === wizard.stage ? Font.DemiBold : Font.Normal
                                color: stageButton.index === wizard.stage || stageButton.hovered ? wizard.foreground : wizard.muted
                            }
                        }
                    }
                }
            }

            Flickable {
                id: scroller

                // Tab can focus a control below the fold; it is scrolled into
                // view so it is never used unseen.
                readonly property Item focusedItem: Window.activeFocusItem
                readonly property real barRoom: Theme.space.md

                function revealFocus() {
                    let inside = focusedItem;
                    while (inside && inside !== stepLoader)
                        inside = inside.parent;
                    if (!inside)
                        return;
                    const top = focusedItem.mapToItem(contentItem, 0, 0).y - Theme.space.sm;
                    const bottom = top + focusedItem.height + 2 * Theme.space.sm;
                    const y = top < contentY || bottom - top > height ? top : Math.max(contentY, bottom - height);
                    contentY = Math.max(0, Math.min(y, contentHeight - height));
                }

                objectName: "onboardingScroll"
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.topMargin: Theme.space.lg
                Layout.preferredHeight: contentHeight
                // The bar stands in the card's margin, clear of the rows.
                Layout.rightMargin: -barRoom
                contentWidth: width
                contentHeight: stepLoader.height
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                onFocusedItemChanged: Qt.callLater(revealFocus)
                ScrollBar.vertical: ScrollBar {
                    policy: scroller.contentHeight > scroller.height ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff
                    Accessible.name: qsTr("Scroll this step")
                }

                Loader {
                    id: stepLoader

                    width: scroller.width - scroller.barRoom
                    sourceComponent: !wizard.onboarding ? null
                        : wizard.step === "agents" ? agentsStep
                        : wizard.step === "import" ? importStep
                        : wizard.step === "customise" ? customiseStep
                        : connectStep
                    // Every step starts at its top.
                    onSourceComponentChanged: scroller.contentY = 0
                }
            }

            // The edge the step scrolls under.
            Rectangle {
                Layout.fillWidth: true
                implicitHeight: 1
                color: scroller.contentHeight > scroller.height ? wizard.border : "transparent"
            }

            // The step's actions, with why the main one is off.
            Item {
                id: footer

                // Whether the reason has room beside the buttons; above them otherwise.
                readonly property bool beside: actions.implicitWidth + 160 * Theme.fontScale <= width
                readonly property real reasonHeight: reason.text.length > 0 ? reason.implicitHeight : 0

                Layout.fillWidth: true
                Layout.topMargin: Theme.space.lg
                implicitHeight: beside ? Math.max(reasonHeight, actions.implicitHeight)
                    : actions.implicitHeight + (reasonHeight > 0 ? reasonHeight + Theme.space.sm : 0)

                Label {
                    id: reason

                    objectName: "onboardingHoldUp"
                    y: footer.beside ? Math.round((footer.height - height) / 2) : 0
                    width: footer.beside ? footer.width - actions.implicitWidth - Theme.space.md : footer.width
                    visible: text.length > 0
                    wrapMode: Text.Wrap
                    text: wizard.holdUp
                    font.pixelSize: Theme.type.caption.size
                    color: wizard.muted
                }

                GridLayout {
                    id: actions

                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    columns: skipButton.implicitWidth + importButton.implicitWidth + columnSpacing <= frame.width ? 2 : 1
                    columnSpacing: Theme.space.sm
                    rowSpacing: Theme.space.sm

                    ShellButton {
                        objectName: "onboardingContinue"
                        Layout.alignment: Qt.AlignRight
                        visible: wizard.step !== "import"
                        primary: true
                        text: wizard.step === "customise" ? qsTr("Start using HAL-C2") : qsTr("Continue")
                        enabled: wizard.canContinue
                        Accessible.description: wizard.holdUp
                        onClicked: wizard.dispatch("onboarding.continue")
                    }
                    ShellButton {
                        id: skipButton

                        objectName: "onboardingSkip"
                        Layout.alignment: Qt.AlignRight
                        visible: wizard.step === "import"
                        subtle: true
                        enabled: !wizard.importing
                        text: (wizard.importState.error ?? "").length > 0 ? qsTr("Continue without the rest") : qsTr("Do not import projects")
                        Accessible.description: wizard.importing ? qsTr("The import is running.") : ""
                        onClicked: wizard.dispatch("onboarding.skip")
                    }
                    ShellButton {
                        id: importButton

                        objectName: "onboardingImport"
                        Layout.alignment: Qt.AlignRight
                        visible: wizard.step === "import" && !wizard.importState.loading
                        primary: true
                        enabled: !wizard.importing && wizard.importCount > 0
                        text: wizard.importing ? qsTr("Importing…")
                            : wizard.importCount === 0 ? qsTr("Import projects")
                            : wizard.importCount === 1 ? qsTr("Import 1 project") : qsTr("Import %1 projects").arg(wizard.importCount)
                        Accessible.description: wizard.importing ? qsTr("The import is running.") : wizard.holdUp
                        onClicked: wizard.dispatch("onboarding.import")
                    }
                }
            }
        }
    }

    component Title: Label {
        objectName: "onboardingStepTitle"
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

            readonly property bool pairing: wizard.pairing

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
                        Layout.topMargin: index === 0 ? Theme.space.lg : Theme.space.sm
                        implicitHeight: computerRow.implicitHeight + 2 * Theme.space.md

                        RowLayout {
                            id: computerRow

                            anchors.fill: parent
                            anchors.margins: Theme.space.md
                            spacing: Theme.space.md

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
                                size: Theme.icon.md
                                color: wizard.muted
                            }
                            Label {
                                Layout.fillWidth: true
                                text: computer.modelData.label
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.body.size
                                font.weight: Font.Medium
                                color: wizard.foreground
                            }
                            Label {
                                objectName: "onboardingComputerStatus"
                                text: computer.modelData.connected ? qsTr("Connected") : qsTr("Connecting…")
                                font.pixelSize: Theme.type.caption.size
                                color: wizard.muted
                            }
                        }
                    }
                }

                // Add a computer.
                CardRow {
                    Layout.topMargin: Theme.space.lg
                    implicitHeight: pairing.implicitHeight

                    ColumnLayout {
                        id: pairing

                        anchors.left: parent.left
                        anchors.right: parent.right
                        spacing: 0

                        ShellButton {
                            objectName: "onboardingAddComputer"
                            Layout.fillWidth: true
                            implicitHeight: Theme.control.xl + Theme.space.md
                            subtle: true
                            iconName: "link"
                            text: qsTr("Add a computer")
                            enabled: !wizard.pairing
                            Accessible.description: wizard.pairing ? qsTr("Pairing with the new computer.") : ""
                            onClicked: {
                                wizard.pairingOpen = !wizard.pairingOpen;
                                if (wizard.pairingOpen)
                                    pairingUrl.forceActiveFocus();
                            }
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            Layout.margins: Theme.space.md
                            Layout.topMargin: 0
                            visible: wizard.pairingOpen
                            spacing: Theme.space.sm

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
                                readOnly: wizard.pairing
                                inputMethodHints: Qt.ImhNoAutoUppercase | Qt.ImhNoPredictiveText | Qt.ImhUrlCharactersOnly
                                onAccepted: if (pairButton.enabled) pairButton.clicked()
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
                                    enabled: !wizard.pairing && pairingUrl.text.trim().length > 0
                                    text: wizard.pairing ? qsTr("Pairing…") : qsTr("Pair")
                                    Accessible.description: wizard.pairing || enabled ? "" : qsTr("Paste an invite link first.")
                                    onClicked: wizard.dispatch("onboarding.pair", { pairingUrl: pairingUrl.text.trim() })
                                }
                            }
                            ColumnLayout {
                                Layout.fillWidth: true
                                visible: wizard.pairingHelpOpen
                                spacing: Theme.space.sm

                                Detail {
                                    text: qsTr("On the computer with your code, make an invite in Settings › Cluster, or run:")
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
            }
        }
    }

    // ── Agents ───────────────────────────────────────────────
    Component {
        id: agentsStep

        Item {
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
                        Layout.topMargin: Theme.space.lg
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
                                    implicitHeight: agentRow.implicitHeight + 2 * Theme.space.md

                                    RowLayout {
                                        id: agentRow

                                        anchors.fill: parent
                                        anchors.margins: Theme.space.md
                                        spacing: Theme.space.md

                                        ProviderIcon {
                                            driverKind: agent.modelData.driver
                                            size: Theme.icon.lg
                                        }
                                        ColumnLayout {
                                            Layout.fillWidth: true
                                            spacing: Theme.space.xxs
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
                                                : agent.modelData.state === "checking" ? qsTr("Checking…")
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
                                            Accessible.description: agent.modelData.terminalOpen ? qsTr("Its terminal is open below.")
                                                : !agent.modelData.terminalAvailable ? qsTr("Needs a terminal on that computer.") : ""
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
                                        Layout.leftMargin: Theme.space.md
                                        Layout.rightMargin: Theme.space.sm
                                        Layout.topMargin: Theme.space.xs
                                        Layout.bottomMargin: Theme.space.xs

                                        Label {
                                            objectName: "onboardingSetupStatus"
                                            readonly property string status: setupRow.status

                                            Layout.fillWidth: true
                                            wrapMode: Text.Wrap
                                            text: status === "ready" ? qsTr("Review the command, then press Enter to run it.")
                                                : status === "openFailed" ? qsTr("Could not open the setup terminal.")
                                                : qsTr("Preparing command…")
                                            font.pixelSize: Theme.type.caption.size
                                            font.weight: Font.Medium
                                            color: wizard.muted
                                        }
                                        ShellButton {
                                            objectName: "onboardingSetupRetry"
                                            visible: setupRow.status === "openFailed"
                                            subtle: true
                                            implicitHeight: Theme.control.sm
                                            text: qsTr("Retry")
                                            onClicked: wizard.dispatch("onboarding.terminal.retry")
                                        }
                                        ShellButton {
                                            objectName: "onboardingSetupClose"
                                            subtle: true
                                            implicitHeight: Theme.control.sm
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
            }
        }
    }

    // ── Projects ─────────────────────────────────────────────
    component Meta: Item {
        id: metaRoot

        property var item: ({})
        property bool icons: true

        // Columns that line up down the list.
        readonly property real columnWidth: Math.ceil(2.5 * Theme.type.caption.size)

        implicitWidth: metaRow.implicitWidth
        implicitHeight: metaRow.implicitHeight

        RowLayout {
            id: metaRow

            anchors.verticalCenter: parent.verticalCenter
            spacing: Theme.space.sm
            ProviderIcon {
                visible: metaRoot.icons
                opacity: metaRoot.item.claude ? 1 : 0
                driverKind: "claudeAgent"
                size: Theme.icon.sm
            }
            ProviderIcon {
                visible: metaRoot.icons
                opacity: metaRoot.item.codex ? 1 : 0
                driverKind: "codex"
                size: Theme.icon.sm
            }
            // Pi's column is there only for a user of Pi.
            ProviderIcon {
                objectName: metaRoot.item.pi ? "onboardingProjectPi" : ""
                visible: metaRoot.icons && !!wizard.importState.pi
                opacity: metaRoot.item.pi ? 1 : 0
                driverKind: "pi"
                size: Theme.icon.sm
            }
            Label {
                Layout.preferredWidth: metaRoot.columnWidth
                horizontalAlignment: Text.AlignRight
                text: metaRoot.item.threadCount ?? 0
                elide: Text.ElideRight
                font.pixelSize: Theme.type.caption.size
                color: wizard.muted
            }
            Label {
                Layout.preferredWidth: metaRoot.columnWidth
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
        Layout.leftMargin: nested ? Theme.space.xl : 0
        implicitHeight: candRow.implicitHeight

        RowLayout {
            id: candRow

            width: parent.width
            spacing: Theme.space.sm

            ShellCheckBox {
                objectName: "onboardingProjectCheck"
                checked: !!candidateRow.item.checked
                enabled: !wizard.importing
                Accessible.description: wizard.importing ? qsTr("The import is running.") : ""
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
                Layout.maximumWidth: candidateRow.width * 0.3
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

    // A scan under way: its sign turns while it works.
    component Looking: Item {
        id: looking

        property string text: ""

        Layout.fillWidth: true
        implicitHeight: lookingRow.implicitHeight

        RowLayout {
            id: lookingRow

            width: parent.width
            spacing: Theme.space.sm

            StatusIcon {
                agentState: "working"
            }
            Detail {
                text: looking.text
            }
        }
    }

    Component {
        id: importStep

        Item {
            implicitHeight: importCol.implicitHeight

            ColumnLayout {
                id: importCol

                width: parent.width
                spacing: 0

                // Nothing found yet.
                Item {
                    Layout.fillWidth: true
                    visible: !!wizard.importState.loading
                    implicitHeight: importLoadingCol.implicitHeight

                    ColumnLayout {
                        id: importLoadingCol

                        width: parent.width
                        spacing: Theme.space.lg

                        Title {
                            text: qsTr("Your projects")
                        }
                        Looking {
                            text: qsTr("Looking for projects from Claude Code and Codex…")
                        }
                    }
                }

                Item {
                    Layout.fillWidth: true
                    visible: !wizard.importState.loading
                    implicitHeight: importBodyCol.implicitHeight

                    ColumnLayout {
                        id: importBodyCol

                        width: parent.width
                        spacing: 0

                        Title {
                            text: qsTr("Import your projects")
                        }
                        Detail {
                            Layout.topMargin: Theme.space.sm
                            text: wizard.importState.pi
                                ? qsTr("Import projects and conversations from Claude Code, Codex and Pi on your selected computers.")
                                : qsTr("Import projects and conversations from Claude Code and Codex on your selected computers.")
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.topMargin: Theme.space.lg
                            visible: (wizard.importState.total ?? 0) > 0

                            Label {
                                objectName: "onboardingSelectedCount"
                                Layout.fillWidth: true
                                text: qsTr("%1 of %2 selected").arg(wizard.importCount).arg(wizard.importState.total ?? 0)
                                wrapMode: Text.Wrap
                                font.pixelSize: Theme.type.caption.size
                                color: wizard.muted
                            }
                            ShellButton {
                                objectName: "onboardingSelectAll"
                                subtle: true
                                implicitHeight: Theme.control.sm
                                text: qsTr("Select all")
                                enabled: !wizard.importing && wizard.importCount !== wizard.importState.total
                                Accessible.description: wizard.importing ? qsTr("The import is running.") : enabled ? "" : qsTr("Every project is selected.")
                                onClicked: wizard.dispatch("onboarding.selectAll")
                            }
                            ShellButton {
                                objectName: "onboardingSelectNone"
                                subtle: true
                                implicitHeight: Theme.control.sm
                                text: qsTr("Select none")
                                enabled: !wizard.importing && wizard.importCount > 0
                                Accessible.description: wizard.importing ? qsTr("The import is running.") : enabled ? "" : qsTr("No project is selected.")
                                onClicked: wizard.dispatch("onboarding.selectNone")
                            }
                        }

                        Repeater {
                            model: wizard.importState.scans ?? []

                            delegate: Item {
                                id: scan

                                required property var modelData

                                Layout.fillWidth: true
                                Layout.topMargin: Theme.space.md
                                implicitHeight: scanCol.implicitHeight

                                ColumnLayout {
                                    id: scanCol

                                    width: parent.width
                                    spacing: Theme.space.xs

                                    Label {
                                        visible: !!wizard.importState.multiple
                                        text: scan.modelData.label
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                        color: wizard.foreground
                                    }
                                    Looking {
                                        visible: scan.modelData.pending
                                        text: qsTr("Looking for projects…")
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
                                            implicitHeight: groupCol.implicitHeight

                                            ColumnLayout {
                                                id: groupCol

                                                width: parent.width
                                                spacing: Theme.space.xxs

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
                                                    Item {
                                                        Layout.fillWidth: true
                                                        implicitHeight: groupFold.implicitHeight

                                                        ShellButton {
                                                            id: groupFold

                                                            width: Math.min(implicitWidth, parent.width)
                                                            subtle: true
                                                            iconName: group.open ? "chevron-down" : "chevron-right"
                                                            text: group.modelData.label
                                                            onClicked: group.open = !group.open
                                                        }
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
                                        implicitHeight: otherCol.implicitHeight

                                        ColumnLayout {
                                            id: otherCol

                                            width: parent.width
                                            spacing: Theme.space.xxs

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
                                                Item {
                                                    Layout.fillWidth: true
                                                    implicitHeight: otherFold.implicitHeight

                                                    ShellButton {
                                                        id: otherFold

                                                        width: Math.min(implicitWidth, parent.width)
                                                        subtle: true
                                                        iconName: other.open ? "chevron-down" : "chevron-right"
                                                        text: qsTr("Other folders")
                                                        tint: wizard.muted
                                                        onClicked: other.open = !other.open
                                                    }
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
                            Layout.topMargin: Theme.space.md
                            visible: text.length > 0
                            wrapMode: Text.Wrap
                            text: wizard.importState.error ?? ""
                            font.pixelSize: Theme.type.body.size
                            color: Theme.palette.color("errorForeground", "#ef4444")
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
        id: windowButtons

        objectName: "windowButtons"
        visible: wizard.ownsFrame && Qt.platform.os !== "osx"
        window: wizard.Window.window
        buttonWidth: 32
        buttonHeight: 28
        anchors.right: parent.right
        anchors.rightMargin: Theme.space.xs
        y: Theme.space.xs
    }

    // ── Make it yours ────────────────────────────────────────
    // One of a sheet of pictures to choose from: its picture, and its name.
    component Pick: AbstractButton {
        id: pick

        // What `contentItem` draws over the name.
        required property Component picture

        implicitHeight: topPadding + drawn.height + Theme.space.xs + name.implicitHeight + bottomPadding
        padding: Theme.space.xs
        hoverEnabled: true
        ToolTip.visible: hovered && Accessible.description.length > 0
        ToolTip.text: Accessible.description

        background: Rectangle {
            readonly property color hover: Theme.palette.color("accentSurface", "#27272a")

            radius: Theme.radiusMd
            color: pick.hovered || pick.down ? hover : pick.checked ? Theme.palette.color("surfaceRaised", "#1f1f24") : Qt.alpha(hover, 0)
            border.width: pick.visualFocus ? 2 : 0
            border.color: Theme.palette.color("focus", "#3b82f6")
        }

        contentItem: Item {
            Loader {
                id: drawn

                width: pick.availableWidth
                height: Math.round(width * 0.625)
                sourceComponent: pick.picture
            }
            // Never by the fill and the ink alone.
            ShellIcon {
                id: mark

                anchors.verticalCenter: name.verticalCenter
                visible: pick.checked
                name: "check"
                size: Theme.icon.sm
                color: name.color
            }
            Label {
                id: name

                x: mark.visible ? mark.width + Theme.space.xxs : 0
                width: pick.availableWidth - x
                anchors.bottom: parent.bottom
                text: pick.text
                elide: Text.ElideRight
                font.pixelSize: Theme.type.caption.size
                font.weight: pick.checked ? Font.DemiBold : Font.Normal
                color: pick.checked ? Theme.palette.color("accentText", "#60a5fa") : wizard.foreground
            }
        }
    }

    component SheetTitle: Label {
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.md
        font.pixelSize: Theme.type.meta.size
        font.weight: Font.DemiBold
        color: wizard.foreground
    }

    Component {
        id: customiseStep

        Item {
            id: customise

            readonly property var shown: (wizard.layouts?.layouts ?? []).find(layout => layout.current) ?? null
            // As many to a row as keep their names readable, all of them as wide.
            readonly property int abreast: Math.max(2, Math.min(6, Math.floor((width + Theme.space.xs) / (80 * Theme.fontScale + Theme.space.xs))))
            readonly property real pickWidth: Math.floor((width - (abreast - 1) * Theme.space.xs) / abreast)

            implicitHeight: customiseCol.implicitHeight

            ColumnLayout {
                id: customiseCol

                width: parent.width
                spacing: Theme.space.xs

                Title {
                    text: qsTr("Make it yours")
                }

                SheetTitle {
                    text: qsTr("Color scheme")
                }
                Row {
                    id: schemes

                    readonly property var modes: [
                        { mode: "system", label: qsTr("System") },
                        { mode: "light", label: qsTr("Light") },
                        { mode: "dark", label: qsTr("Dark") }
                    ]

                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    Repeater {
                        model: schemes.modes

                        delegate: ShellButton {
                            required property var modelData

                            objectName: "onboardingScheme_" + modelData.mode
                            width: Math.floor((schemes.width - 2 * schemes.spacing) / 3)
                            checked: Themes.mode === modelData.mode
                            iconName: checked ? "check" : ""
                            tint: checked ? Theme.palette.color("accentText", "#60a5fa") : wizard.foreground
                            text: modelData.label
                            Accessible.name: qsTr("%1 appearance").arg(modelData.label)
                            onClicked: Themes.setMode(modelData.mode)
                        }
                    }
                }

                SheetTitle {
                    text: qsTr("Theme")
                }
                Flow {
                    Layout.fillWidth: true
                    spacing: Theme.space.xs

                    Repeater {
                        // The themes there are for how the app looks now.
                        model: [{ id: "hal-c2", label: "HAL-C2", pictures: Themes.standardPictures }].concat(Themes.available).filter(theme => theme.pictures[Theme.appearance] !== undefined)

                        delegate: Pick {
                            id: theme

                            required property var modelData

                            objectName: "onboardingTheme_" + modelData.id
                            width: customise.pickWidth
                            checked: Themes.resolvedId === modelData.id
                            text: modelData.label
                            Accessible.name: qsTr("Use %1").arg(modelData.label)
                            picture: ThemePicture {
                                colors: theme.modelData.pictures[Theme.appearance]
                            }
                            onClicked: Themes.choose(modelData.id === "hal-c2" ? "" : modelData.id)
                        }
                    }
                }

                SheetTitle {
                    text: qsTr("Layout")
                }
                Flow {
                    Layout.fillWidth: true
                    spacing: Theme.space.xs

                    Repeater {
                        model: wizard.layouts?.layouts ?? []

                        delegate: Pick {
                            id: layout

                            required property var modelData

                            objectName: "onboardingLayout_" + modelData.id
                            width: customise.pickWidth
                            checked: modelData.current
                            text: modelData.title
                            Accessible.name: qsTr("Use the %1 layout").arg(modelData.title)
                            Accessible.description: modelData.description
                            picture: LayoutPicture {
                                layout: layout.modelData.id
                            }
                            // What is chosen here is kept when the wizard is done.
                            onClicked: wizard.dispatch("shellLayout.try", { id: modelData.id })
                        }
                    }
                }
                Label {
                    objectName: "onboardingLayoutNote"
                    readonly property var failure: wizard.layouts?.error ?? null

                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.xs
                    wrapMode: Text.Wrap
                    text: failure !== null ? failure.title + ". " + failure.text : customise.shown?.description ?? ""
                    font.pixelSize: Theme.type.caption.size
                    color: failure !== null ? Theme.palette.color("errorForeground", "#ef4444") : wizard.muted
                }

                Detail {
                    objectName: "onboardingCustomiseLater"
                    Layout.topMargin: Theme.space.md
                    font.pixelSize: Theme.type.meta.size
                    text: qsTr("All of this is in Settings › Appearance later. The theme editor and a shell file of your own go further.")
                }
            }
        }
    }
}
