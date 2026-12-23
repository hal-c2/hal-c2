pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Memory page, for one MC at a time: the memory its agents share, by scope (the
// user's, and each repository's or project's), with where each fact came from and how
// far to trust it; the proposals waiting for the user to approve or reject; and the
// user's own changes: edit or delete a fact, delete an entity or a relation, add a
// fact, forget a whole scope. Memory the plugin could not read is held until the user
// reads it again or starts afresh.
//
// Follows the plugin's `memory` topic (the scopes' sizes and the proposals) and asks
// for an open scope's contents by `scope`, again each time the topic changes; it
// never polls.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var watching: null
    property var summary: null
    property string openKey: ""
    property var opened: null
    // The scope just opened is being read, until its contents or a refusal come.
    property bool opening: false
    property string refusal: ""
    property string editing: ""
    property string forgetting: ""
    // What the user is typing, kept here: each change to memory replaces the scope's
    // delegates, and the fields in them with it.
    property string editDraft: ""
    property string addEntityDraft: ""
    property string addFactDraft: ""

    readonly property var scopes: summary?.scopes ?? []
    readonly property var pending: summary?.pending ?? []
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")
    readonly property color accent: Theme.palette.color("accent", "#0d9488")
    readonly property bool narrow: width < 560

    function follow() {
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    function load() {
        if (page.watching !== null)
            page.plugin.unwatch(page.watching);
        page.watching = null;
        page.summary = null;
        page.openKey = "";
        page.opened = null;
        page.opening = false;
        page.refusal = "";
        page.editing = "";
        page.forgetting = "";
        page.editDraft = "";
        page.addEntityDraft = "";
        page.addFactDraft = "";
        if (page.environment.length === 0)
            return;
        const environment = page.environment;
        page.watching = page.plugin.watch("memory", value => {
            if (page.environment !== environment)
                return;
            page.summary = value;
            page.reopen();
        }, environment);
    }

    // The open scope again, as it is now; one that is gone closes.
    function reopen() {
        if (page.openKey.length === 0)
            return;
        if (!page.scopes.some(scope => scope.key === page.openKey)) {
            page.openKey = "";
            page.opened = null;
            page.opening = false;
            return;
        }
        const key = page.openKey;
        const environment = page.environment;
        page.plugin.call("scope", {
            key: key
        }, (result, error) => {
            if (page.environment !== environment || page.openKey !== key)
                return;
            page.opening = false;
            if (error)
                page.refusal = error;
            else
                page.opened = result;
        }, environment);
    }

    function open(key) {
        page.editing = "";
        page.forgetting = "";
        page.addEntityDraft = "";
        page.addFactDraft = "";
        if (page.openKey === key) {
            page.openKey = "";
            page.opened = null;
            page.opening = false;
            return;
        }
        page.openKey = key;
        page.opened = null;
        page.opening = true;
        page.reopen();
    }

    // A reply from an environment the page has since left is dropped.
    function start(method, input, done) {
        page.refusal = "";
        const environment = page.environment;
        page.plugin.call(method, input, (result, error) => {
            if (page.environment !== environment)
                return;
            if (error)
                page.refusal = error;
            else if (done)
                done(result);
        }, environment);
    }

    function kindLabel(kind) {
        return ({
                "user": qsTr("yours, read in every project"),
                "repository": qsTr("repository, shared by every clone"),
                "project": qsTr("project without a remote")
            })[kind] ?? kind;
    }

    function tierLabel(tier) {
        return ({
                "human-approved": qsTr("approved by you"),
                "agent": qsTr("written by an agent"),
                "flow": qsTr("saved by a flow without asking"),
                "untrusted-external": qsTr("untrusted")
            })[tier] ?? tier;
    }

    function count(n, one, many) {
        return n === 1 ? one : many.arg(n);
    }

    function day(at) {
        return (at ?? "").slice(0, 10);
    }

    // Who wrote a fact or proposed a change, and when.
    function provenance(by, at) {
        const parts = [];
        if (by?.threadTitle)
            parts.push(by.provider ? qsTr("by %1 on %2").arg(by.threadTitle).arg(by.provider) : qsTr("by %1").arg(by.threadTitle));
        else if (by?.provider)
            parts.push(qsTr("by an agent on %1").arg(by.provider));
        else if (by?.threadId)
            parts.push(qsTr("by a thread"));
        else
            parts.push(qsTr("by you"));
        if (by?.tier)
            parts.push(page.tierLabel(by.tier));
        if (at)
            parts.push(page.day(at));
        return parts.join(" · ");
    }

    // What a proposal would change, in a line or a few.
    function change(proposal) {
        const input = proposal.input ?? {};
        const lines = [];
        switch (proposal.op) {
        case "create":
            for (const entity of input.entities ?? [])
                lines.push((entity.observations ?? []).length > 0 ? qsTr("Remember %1: %2").arg(entity.name).arg(entity.observations.join(" · ")) : qsTr("Remember %1 (%2)").arg(entity.name).arg(entity.type ?? ""));
            for (const relation of input.relations ?? [])
                lines.push(qsTr("Relate %1 %2 %3").arg(relation.from).arg(relation.type).arg(relation.to));
            break;
        case "observe":
            for (const observation of input.observations ?? [])
                lines.push(qsTr("Add to %1: %2").arg(observation.entity).arg((observation.contents ?? []).join(" · ")));
            break;
        case "delete":
            if ((input.entities ?? []).length > 0)
                lines.push(qsTr("Delete %1").arg(input.entities.join(", ")));
            if ((input.observations ?? []).length > 0)
                lines.push(page.count(input.observations.length, qsTr("Delete 1 fact"), qsTr("Delete %1 facts")));
            for (const relation of input.relations ?? [])
                lines.push(qsTr("Unrelate %1 %2 %3").arg(relation.from).arg(relation.type).arg(relation.to));
            break;
        }
        return lines.join("\n");
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    objectName: "memoryPage"
    implicitWidth: 900
    implicitHeight: 600
    Component.onCompleted: follow()
    onEnvironmentChanged: load()

    Connections {
        target: page.plugin

        function onEnvironmentsChanged() {
            page.follow();
        }
    }

    component Heading: Text {
        Layout.fillWidth: true
        Layout.topMargin: 8
        color: page.foreground
        font.pixelSize: Theme.type.body.size
        font.weight: Font.Medium
        elide: Text.ElideRight
        textFormat: Text.PlainText
    }

    // What agents wrote is shown as written, never read as markup.
    component Note: Text {
        visible: text.length > 0
        color: page.muted
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.meta.size
        textFormat: Text.PlainText
    }

    component Rule: Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: 1
        color: page.border
    }

    Flickable {
        anchors.fill: parent
        clip: true
        contentHeight: content.implicitHeight + 32
        boundsBehavior: Flickable.StopAtBounds

        ScrollBar.vertical: ScrollBar {}

        ColumnLayout {
            id: content

            x: 16
            y: 16
            width: page.width - 32
            spacing: 8

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                StatusIcon {
                    visible: page.summary === null && page.environment.length > 0
                    name: "circle-dashed"
                    motion: "pulse"
                    size: Theme.icon.sm
                    color: page.muted
                }

                Text {
                    objectName: "memoryState"
                    Layout.fillWidth: true
                    text: page.summary === null ? qsTr("Waiting for the memory plugin…") : qsTr("Memory every agent shares, whatever its provider")
                    color: page.foreground
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    textFormat: Text.PlainText
                }

                ShellComboBox {
                    visible: page.plugin.environments.length > 1
                    outline: true
                    implicitWidth: 160
                    model: page.plugin.environments.map(environment => page.environmentLabel(environment))
                    currentIndex: page.plugin.environments.indexOf(page.environment)
                    Accessible.name: qsTr("Machine")
                    onActivated: index => page.environment = page.plugin.environments[index]
                }
            }

            // --- held, unsaved, refused ---
            Column {
                objectName: "memoryHeld"
                Layout.fillWidth: true
                visible: !!page.summary?.held
                spacing: 6

                Note {
                    objectName: "memoryHeldText"
                    width: parent.width
                    color: page.errorColor
                    text: page.summary?.held ? qsTr("Memory is held: %1 Agents can neither read nor change it until you read it again or start afresh. Starting afresh keeps the unreadable file beside the new memory.").arg(page.summary.held) : ""
                }

                Row {
                    spacing: 8

                    ShellButton {
                        objectName: "memoryReadAgain"
                        text: qsTr("Read it again")
                        onClicked: page.start("readAgain", {})
                    }

                    ShellButton {
                        objectName: "memoryStartAfresh"
                        destructive: true
                        text: qsTr("Start afresh")
                        onClicked: page.start("startAfresh", {})
                    }
                }
            }

            Note {
                objectName: "memoryUnsaved"
                Layout.fillWidth: true
                text: page.summary?.unsaved ?? ""
                color: page.warningColor
            }

            Note {
                objectName: "memoryProblem"
                Layout.fillWidth: true
                text: page.refusal
                color: page.warningColor
            }

            // --- the review queue ---
            Rule {
                visible: page.pending.length > 0
            }

            Heading {
                visible: page.pending.length > 0
                text: qsTr("Waiting for you (%1)").arg(page.pending.length)
            }

            Note {
                Layout.fillWidth: true
                visible: page.pending.length > 0
                text: qsTr("Changes from conversations that took in outside content, such as a web page or an issue, or that the plugin could not follow. Nothing here is in memory until you approve it.")
            }

            Repeater {
                model: page.pending

                delegate: RowLayout {
                    id: proposal

                    required property var modelData

                    objectName: "memoryProposal:" + modelData.id
                    Layout.fillWidth: true
                    spacing: 8

                    Column {
                        Layout.fillWidth: true
                        spacing: 2

                        Text {
                            objectName: "memoryProposalChange:" + proposal.modelData.id
                            width: parent.width
                            text: page.change(proposal.modelData)
                            color: page.foreground
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.body.size
                            textFormat: Text.PlainText
                        }

                        Note {
                            objectName: "memoryProposalFrom:" + proposal.modelData.id
                            width: parent.width
                            text: [qsTr("In %1").arg(proposal.modelData.title ?? proposal.modelData.scope), page.provenance(Object.assign({}, proposal.modelData.by, {
                                    tier: null
                                }), proposal.modelData.at)].join(" · ")
                        }

                        Note {
                            objectName: "memoryProposalReason:" + proposal.modelData.id
                            width: parent.width
                            text: qsTr("Waiting because %1.").arg(proposal.modelData.reason)
                            color: page.warningColor
                        }
                    }

                    ShellButton {
                        objectName: "memoryApprove:" + proposal.modelData.id
                        primary: true
                        text: qsTr("Approve")
                        onClicked: page.start("approve", {
                            id: proposal.modelData.id
                        })
                    }

                    ShellButton {
                        objectName: "memoryReject:" + proposal.modelData.id
                        subtle: true
                        text: qsTr("Reject")
                        onClicked: page.start("reject", {
                            id: proposal.modelData.id
                        })
                    }
                }
            }

            // --- the scopes ---
            Rule {}

            Heading {
                text: qsTr("Memory")
            }

            Repeater {
                model: page.scopes

                delegate: Column {
                    id: scope

                    required property var modelData
                    readonly property bool isOpen: page.openKey === modelData.key

                    objectName: "memoryScope:" + modelData.key
                    Layout.fillWidth: true
                    spacing: 6

                    RowLayout {
                        width: parent.width
                        spacing: 8

                        ShellButton {
                            objectName: "memoryOpen:" + scope.modelData.key
                            subtle: true
                            text: (scope.isOpen ? "▾ " : "▸ ") + scope.modelData.title
                            Accessible.name: scope.isOpen ? qsTr("Close %1").arg(scope.modelData.title) : qsTr("Open %1").arg(scope.modelData.title)
                            onClicked: page.open(scope.modelData.key)
                        }

                        Note {
                            objectName: "memoryScopeSize:" + scope.modelData.key
                            Layout.fillWidth: true
                            visible: true
                            text: [page.kindLabel(scope.modelData.kind), page.count(scope.modelData.entities, qsTr("1 entity"), qsTr("%1 entities")), page.count(scope.modelData.observations, qsTr("1 fact"), qsTr("%1 facts"))].join(" · ")
                        }

                        StatusIcon {
                            visible: scope.isOpen && page.opening
                            name: "circle-dashed"
                            motion: "spin"
                            size: Theme.icon.sm
                            color: page.muted
                        }

                        ShellButton {
                            objectName: "memoryForget:" + scope.modelData.key
                            visible: scope.isOpen && page.forgetting !== scope.modelData.key && scope.modelData.entities > 0
                            subtle: true
                            destructive: true
                            text: qsTr("Forget all")
                            onClicked: page.forgetting = scope.modelData.key
                        }
                    }

                    // Forgetting a whole scope asks once more.
                    RowLayout {
                        objectName: "memoryForgetConfirm:" + scope.modelData.key
                        width: parent.width
                        visible: scope.isOpen && page.forgetting === scope.modelData.key
                        spacing: 8

                        Note {
                            Layout.fillWidth: true
                            color: page.warningColor
                            visible: true
                            text: qsTr("Forget everything in %1? Agents will no longer find any of it.").arg(scope.modelData.title)
                        }

                        ShellButton {
                            objectName: "memoryForgetYes:" + scope.modelData.key
                            destructive: true
                            text: qsTr("Forget")
                            onClicked: page.start("forget", {
                                key: scope.modelData.key
                            }, () => page.forgetting = "")
                        }

                        ShellButton {
                            objectName: "memoryForgetNo:" + scope.modelData.key
                            subtle: true
                            text: qsTr("Keep")
                            onClicked: page.forgetting = ""
                        }
                    }

                    Item {
                        width: parent.width
                        implicitHeight: scopeLoader.implicitHeight
                        visible: scope.isOpen

                        Loader {
                            id: scopeLoader

                            x: 16
                            width: parent.width - 16
                            active: scope.isOpen
                            visible: active
                            sourceComponent: openScope
                        }
                    }
                }
            }
        }
    }

    // The open scope: its entities, each fact with where it came from, its relations,
    // and a fact to add.
    Component {
        id: openScope

        Column {
            spacing: 6

            Note {
                objectName: "memoryEmpty"
                width: parent.width
                visible: page.opened !== null && (page.opened.entities ?? []).length === 0
                text: qsTr("Nothing remembered here yet.")
            }

            Repeater {
                model: page.opened?.entities ?? []

                delegate: Column {
                    id: entity

                    required property var modelData

                    objectName: "memoryEntity:" + modelData.name
                    width: parent.width
                    spacing: 4

                    RowLayout {
                        width: parent.width
                        spacing: 8

                        Text {
                            Layout.fillWidth: true
                            text: qsTr("%1 · %2").arg(entity.modelData.name).arg(entity.modelData.type)
                            color: page.foreground
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            textFormat: Text.PlainText
                        }

                        ShellButton {
                            objectName: "memoryDeleteEntity:" + entity.modelData.name
                            subtle: true
                            destructive: true
                            text: qsTr("Delete")
                            Accessible.name: qsTr("Delete %1").arg(entity.modelData.name)
                            onClicked: page.start("delete", {
                                key: page.openKey,
                                entities: [entity.modelData.name]
                            })
                        }
                    }

                    Repeater {
                        model: entity.modelData.observations ?? []

                        delegate: Item {
                            id: fact

                            required property var modelData
                            readonly property bool isEditing: page.editing === modelData.id

                            objectName: "memoryFact:" + modelData.id
                            width: parent.width
                            implicitHeight: factColumn.implicitHeight

                            Column {
                                id: factColumn

                                x: 12
                                width: parent.width - 12
                                spacing: 2

                                RowLayout {
                                    width: parent.width
                                    visible: !fact.isEditing
                                    spacing: 8

                                    Text {
                                        objectName: "memoryFactText:" + fact.modelData.id
                                        Layout.fillWidth: true
                                        text: fact.modelData.content
                                        color: page.foreground
                                        wrapMode: Text.Wrap
                                        font.pixelSize: Theme.type.meta.size
                                        textFormat: Text.PlainText
                                    }

                                    ShellButton {
                                        objectName: "memoryEdit:" + fact.modelData.id
                                        subtle: true
                                        text: qsTr("Edit")
                                        onClicked: {
                                            page.editDraft = fact.modelData.content;
                                            page.editing = fact.modelData.id;
                                            editor.text = fact.modelData.content;
                                        }
                                    }

                                    ShellButton {
                                        objectName: "memoryDeleteFact:" + fact.modelData.id
                                        subtle: true
                                        destructive: true
                                        text: qsTr("Delete")
                                        onClicked: page.start("delete", {
                                            key: page.openKey,
                                            observations: [fact.modelData.id]
                                        })
                                    }
                                }

                                RowLayout {
                                    width: parent.width
                                    visible: fact.isEditing
                                    spacing: 8

                                    ShellTextField {
                                        id: editor

                                        objectName: "memoryEditor:" + fact.modelData.id
                                        Layout.fillWidth: true
                                        text: fact.isEditing ? page.editDraft : ""
                                        Accessible.name: qsTr("Fact")
                                        onTextChanged: if (fact.isEditing)
                                            page.editDraft = text
                                        onAccepted: save.clicked()
                                    }

                                    ShellButton {
                                        id: save

                                        objectName: "memorySave:" + fact.modelData.id
                                        primary: true
                                        enabled: editor.text.trim().length > 0
                                        text: qsTr("Save")
                                        onClicked: page.start("edit", {
                                            key: page.openKey,
                                            id: fact.modelData.id,
                                            content: editor.text
                                        }, () => page.editing = "")
                                    }

                                    ShellButton {
                                        objectName: "memoryCancelEdit:" + fact.modelData.id
                                        subtle: true
                                        text: qsTr("Cancel")
                                        onClicked: page.editing = ""
                                    }
                                }

                                Note {
                                    objectName: "memoryFactFrom:" + fact.modelData.id
                                    width: parent.width
                                    text: page.provenance(fact.modelData, fact.modelData.editedAt ?? fact.modelData.at) + (fact.modelData.editedAt ? qsTr(" · edited") : "")
                                }
                            }
                        }
                    }
                }
            }

            Repeater {
                model: page.opened?.relations ?? []

                delegate: RowLayout {
                    id: relation

                    required property var modelData

                    objectName: "memoryRelation:" + modelData.from + ":" + modelData.type + ":" + modelData.to
                    width: parent.width
                    spacing: 8

                    Text {
                        Layout.fillWidth: true
                        text: qsTr("%1 %2 %3").arg(relation.modelData.from).arg(relation.modelData.type).arg(relation.modelData.to)
                        color: page.muted
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.meta.size
                        textFormat: Text.PlainText
                    }

                    ShellButton {
                        objectName: "memoryDeleteRelation:" + relation.modelData.from + ":" + relation.modelData.type + ":" + relation.modelData.to
                        subtle: true
                        destructive: true
                        text: qsTr("Delete")
                        onClicked: page.start("delete", {
                            key: page.openKey,
                            relations: [
                                {
                                    from: relation.modelData.from,
                                    type: relation.modelData.type,
                                    to: relation.modelData.to
                                }
                            ]
                        })
                    }
                }
            }

            // A fact the user adds is theirs: approved as they write it.
            Item {
                width: parent.width
                implicitHeight: addRow.implicitHeight + 4

                GridLayout {
                    id: addRow

                    y: 4
                    width: parent.width
                    columns: page.narrow ? 1 : 3
                    columnSpacing: 8
                    rowSpacing: 6

                    ShellTextField {
                        id: addEntity

                        objectName: "memoryAddEntity"
                        Layout.preferredWidth: page.narrow ? -1 : 200
                        Layout.fillWidth: page.narrow
                        text: page.addEntityDraft
                        placeholderText: qsTr("Entity, such as auth-service")
                        Accessible.name: qsTr("Entity")
                        onTextChanged: page.addEntityDraft = text
                    }

                    ShellTextField {
                        id: addFact

                        objectName: "memoryAddFact"
                        Layout.fillWidth: true
                        text: page.addFactDraft
                        placeholderText: qsTr("A fact to remember")
                        Accessible.name: qsTr("Fact")
                        onTextChanged: page.addFactDraft = text
                        onAccepted: add.clicked()
                    }

                    ShellButton {
                        id: add

                        objectName: "memoryAdd"
                        enabled: addEntity.text.trim().length > 0 && addFact.text.trim().length > 0
                        text: qsTr("Add")
                        onClicked: page.start("add", {
                            key: page.openKey,
                            entity: addEntity.text.trim(),
                            content: addFact.text
                        }, () => {
                            page.addFactDraft = "";
                            if (addFact)
                                addFact.clear();
                        })
                    }
                }
            }
        }
    }
}
