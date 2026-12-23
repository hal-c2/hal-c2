pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Studio page, for one project of one MC at a time: the tokens its DESIGN.md
// lists, its Ljós Studio comment pins, open and resolved, and the exports Studio
// wrote below its build folder. From it the user hands the open pins to an agent,
// exports a deck, and opens the project in Studio's window, which opens on the MC's
// machine, never on a client elsewhere: the button names that machine.
//
// Asks the plugin's MC part (`status`, `projects`, `overview`, `handPins`,
// `exportDeck`, `open`) when the machine or project changes and when the user
// refreshes; it never polls.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var status: null
    property var projects: []
    property string projectId: ""
    property var overview: null
    // The machine's projects are being asked for, until they or a refusal come.
    property bool opening: false
    property bool loading: false
    property string busy: ""
    property string refusal: ""
    property string notice: ""
    property int entryIndex: 0
    property string deckFormat: "pdf"
    // Without room for a row in full, it wraps.
    readonly property bool narrow: width < 560 * Math.max(1, Theme.fontScale)

    readonly property bool installed: !!page.status?.studio
    readonly property string host: page.status?.host ?? ""
    readonly property var tokenGroups: page.overview?.tokens?.groups ?? []
    readonly property var pins: page.overview?.pins ?? []
    readonly property var exports: page.overview?.exports ?? []
    readonly property var documents: page.overview?.documents ?? []
    readonly property int openPins: page.overview?.openPins ?? 0
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color successColor: Theme.palette.color("success", "#22c55e")

    function follow() {
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    // A reply from a machine or project the page has since left is dropped.
    function ask(method, input, done) {
        const environment = page.environment;
        const project = page.projectId;
        page.plugin.call(method, input, (result, error) => {
            if (page.environment !== environment || page.projectId !== project)
                return;
            done(result, error);
        }, environment);
    }

    function load() {
        page.status = null;
        page.projects = [];
        page.overview = null;
        page.refusal = "";
        page.notice = "";
        page.busy = "";
        page.loading = false;
        page.opening = page.environment.length > 0;
        if (!page.opening)
            return;
        page.ask("status", {}, (result, error) => page.status = error ? null : result);
        page.ask("projects", {}, (result, error) => {
            page.opening = false;
            if (error) {
                page.refusal = error;
                return;
            }
            page.projects = result ?? [];
            if (!page.projects.some(project => project.id === page.projectId))
                page.projectId = page.projects[0]?.id ?? "";
            else
                page.refresh();
        });
    }

    function refresh() {
        page.refusal = "";
        if (page.projectId.length === 0) {
            page.overview = null;
            page.loading = false;
            return;
        }
        page.loading = true;
        page.ask("overview", {
            projectId: page.projectId
        }, (result, error) => {
            page.loading = false;
            if (error)
                page.refusal = error;
            else {
                page.overview = result;
                page.status = result.status ?? page.status;
                if (page.entryIndex >= page.documents.length)
                    page.entryIndex = 0;
            }
        });
    }

    function act(method, input, done) {
        page.refusal = "";
        page.notice = "";
        page.busy = method;
        page.ask(method, Object.assign({
            projectId: page.projectId
        }, input), (result, error) => {
            page.busy = "";
            if (error)
                page.refusal = error;
            else
                done(result);
        });
    }

    function handPins() {
        page.act("handPins", {}, result => page.notice = page.count(result.pins, qsTr("Handed 1 pin to a new thread."), qsTr("Handed %1 pins to a new thread.")));
    }

    function exportDeck() {
        const entry = page.documents[page.entryIndex];
        if (!entry)
            return;
        page.act("exportDeck", {
            entry: entry,
            format: page.deckFormat
        }, result => {
            page.notice = qsTr("Wrote %1 (%2) on %3.").arg(result.path).arg(page.count(result.slides ?? 0, qsTr("1 slide"), qsTr("%1 slides"))).arg(result.host);
            page.refresh();
        });
    }

    function openInStudio() {
        page.act("open", {}, result => page.notice = qsTr("Studio opened on %1.").arg(result.host));
    }

    function count(n, one, many) {
        return n === 1 ? one : many.arg(n);
    }

    // A value a swatch can show: a hex colour, as DESIGN.md writes them.
    function colour(token) {
        for (const value of token.values ?? []) {
            if (/^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(value.value))
                return value.value;
        }
        return "";
    }

    function where(pin) {
        const parts = [pin.doc ?? ""];
        if (pin.line)
            parts.push(qsTr("line %1").arg(pin.line));
        if (pin.type)
            parts.push(pin.type);
        return parts.filter(part => part.length > 0).join(" · ");
    }

    function pinState(pin) {
        const parts = [pin.resolved ? qsTr("resolved") : qsTr("open")];
        if (pin.orphaned)
            parts.push(qsTr("its object is gone"));
        if (pin.author)
            parts.push(qsTr("by %1").arg(pin.author));
        if (pin.replies > 0)
            parts.push(page.count(pin.replies, qsTr("1 reply"), qsTr("%1 replies")));
        return parts.join(" · ");
    }

    function exportLine(item) {
        const parts = [item.target, item.entry ?? ""];
        if (item.slides !== null && item.slides !== undefined)
            parts.push(page.count(item.slides, qsTr("1 slide"), qsTr("%1 slides")));
        else
            parts.push(page.count(item.files, qsTr("1 file"), qsTr("%1 files")));
        parts.push(new Date(item.at).toISOString().slice(0, 10));
        return parts.filter(part => part.length > 0).join(" · ");
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    objectName: "studioPage"
    implicitWidth: 900
    implicitHeight: 600
    Component.onCompleted: follow()
    onEnvironmentChanged: load()
    onProjectIdChanged: refresh()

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

    // What the project and its pins say is shown as written, never read as markup.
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

            GridLayout {
                id: head

                // The controls go below the title once it has too little room beside them.
                readonly property bool stacked: width < controls.wanted + title.implicitWidth + columnSpacing

                Layout.fillWidth: true
                columns: stacked ? 1 : 2
                columnSpacing: 8
                rowSpacing: 6

                Text {
                    id: title

                    Layout.fillWidth: true
                    text: qsTr("Ljós Studio")
                    color: page.foreground
                    elide: Text.ElideRight
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    textFormat: Text.PlainText
                }

                Flow {
                    id: controls

                    readonly property real wanted: Math.ceil(Array.from(children).filter(child => child.visible).reduce((sum, child) => sum + child.width + spacing, -spacing))

                    Layout.fillWidth: head.stacked
                    Layout.preferredWidth: wanted
                    spacing: 8

                    ShellComboBox {
                        visible: page.plugin.environments.length > 1
                        outline: true
                        implicitWidth: Math.min(160 * Math.max(1, Theme.fontScale), content.width)
                        model: page.plugin.environments.map(environment => page.environmentLabel(environment))
                        currentIndex: page.plugin.environments.indexOf(page.environment)
                        Accessible.name: qsTr("Machine")
                        onActivated: index => page.environment = page.plugin.environments[index]
                    }

                    ShellComboBox {
                        objectName: "studioProject"
                        visible: page.projects.length > 0
                        outline: true
                        implicitWidth: Math.min(200 * Math.max(1, Theme.fontScale), content.width)
                        model: page.projects.map(project => project.title)
                        currentIndex: page.projects.findIndex(project => project.id === page.projectId)
                        Accessible.name: qsTr("Project")
                        onActivated: index => page.projectId = page.projects[index].id
                    }

                    StatusIcon {
                        visible: page.opening || page.loading || page.busy.length > 0
                        name: "circle-dashed"
                        motion: "spin"
                        size: Theme.icon.sm
                        color: page.muted
                    }

                    ShellButton {
                        objectName: "studioRefresh"
                        subtle: true
                        enabled: page.projectId.length > 0 && !page.loading
                        text: page.loading ? qsTr("Reading…") : qsTr("Refresh")
                        onClicked: page.refresh()
                    }
                }
            }

            Note {
                objectName: "studioNoProjects"
                Layout.fillWidth: true
                text: page.status !== null && page.projects.length === 0 ? qsTr("This machine has no projects yet.") : ""
            }

            Note {
                objectName: "studioInstall"
                Layout.fillWidth: true
                color: page.warningColor
                text: page.status !== null && !page.installed ? qsTr("Ljós Studio is not installed on %1. %2").arg(page.host).arg(page.status.install ?? "") : (page.status?.install ?? "")
            }

            Note {
                objectName: "studioProblem"
                Layout.fillWidth: true
                color: page.warningColor
                text: page.installed ? (page.overview?.problem ?? "") : ""
            }

            Note {
                objectName: "studioRefusal"
                Layout.fillWidth: true
                color: page.warningColor
                text: page.refusal
            }

            Note {
                objectName: "studioNotice"
                Layout.fillWidth: true
                color: page.successColor
                text: page.notice
            }

            // --- what to do with the project ---
            Column {
                objectName: "studioActions"
                Layout.fillWidth: true
                visible: page.installed && page.overview !== null
                spacing: 8

                Flow {
                    width: parent.width
                    spacing: 8

                    ShellButton {
                        objectName: "studioHandPins"
                        width: Math.min(implicitWidth, parent.width)
                        primary: true
                        enabled: page.openPins > 0 && page.busy.length === 0
                        text: page.busy === "handPins" ? qsTr("Starting a thread…") : page.narrow ? page.count(page.openPins, qsTr("Hand over the open pin"), qsTr("Hand over %1 open pins")) : page.count(page.openPins, qsTr("Hand the open pin to an agent"), qsTr("Hand %1 open pins to an agent"))
                        onClicked: page.handPins()
                    }

                    ShellButton {
                        objectName: "studioOpen"
                        width: Math.min(implicitWidth, parent.width)
                        enabled: page.busy.length === 0
                        text: qsTr("Open in Studio on %1").arg(page.host)
                        onClicked: page.openInStudio()
                    }
                }

                GridLayout {
                    // Wide enough for a 320 px picker, and never wider than the page.
                    width: Math.min(parent.width, 320 + formatPicker.implicitWidth + exportButton.implicitWidth + 2 * columnSpacing)
                    visible: page.documents.length > 0
                    columns: !page.narrow ? 3 : parent.width < formatPicker.implicitWidth + exportButton.implicitWidth + columnSpacing ? 1 : 2
                    columnSpacing: 8
                    rowSpacing: 8

                    ShellComboBox {
                        objectName: "studioDeckEntry"
                        outline: true
                        Layout.fillWidth: true
                        Layout.columnSpan: parent.columns === 2 ? 2 : 1
                        model: page.documents
                        currentIndex: page.entryIndex
                        Accessible.name: qsTr("Deck from")
                        onActivated: index => page.entryIndex = index
                    }

                    ShellComboBox {
                        id: formatPicker

                        objectName: "studioDeckFormat"
                        outline: true
                        implicitWidth: 100 * Math.max(1, Theme.fontScale)
                        model: ["PDF", "PowerPoint"]
                        currentIndex: page.deckFormat === "pptx" ? 1 : 0
                        Accessible.name: qsTr("Deck format")
                        onActivated: index => page.deckFormat = index === 1 ? "pptx" : "pdf"
                    }

                    ShellButton {
                        id: exportButton

                        objectName: "studioExportDeck"
                        enabled: page.busy.length === 0
                        text: page.busy === "exportDeck" ? qsTr("Exporting…") : qsTr("Export deck")
                        onClicked: page.exportDeck()
                    }
                }

                Note {
                    width: parent.width
                    text: qsTr("Studio's window and exported decks are on %1.").arg(page.host)
                }
            }

            // --- the pins ---
            Rule {
                visible: page.installed && page.overview !== null
            }

            Heading {
                objectName: "studioPinsHeading"
                visible: page.installed && page.overview !== null
                text: page.pins.length === 0 ? qsTr("No comment pins") : qsTr("Comment pins (%1 open of %2)").arg(page.openPins).arg(page.pins.length)
            }

            Repeater {
                model: page.installed ? page.pins : []

                delegate: Column {
                    id: pin

                    required property var modelData

                    objectName: "studioPin:" + modelData.id
                    Layout.fillWidth: true
                    opacity: modelData.resolved ? 0.6 : 1
                    spacing: 2

                    Text {
                        objectName: "studioPinText:" + pin.modelData.id
                        width: parent.width
                        text: pin.modelData.text ?? ""
                        color: page.foreground
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.body.size
                        textFormat: Text.PlainText
                    }

                    Note {
                        objectName: "studioPinWhere:" + pin.modelData.id
                        width: parent.width
                        text: page.where(pin.modelData)
                    }

                    Note {
                        objectName: "studioPinState:" + pin.modelData.id
                        width: parent.width
                        text: page.pinState(pin.modelData)
                    }
                }
            }

            // --- the tokens ---
            Rule {}

            Heading {
                objectName: "studioTokensHeading"
                text: page.overview?.tokens ? qsTr("Tokens in DESIGN.md") : qsTr("No DESIGN.md")
            }

            Note {
                Layout.fillWidth: true
                visible: !!page.overview?.tokens?.more
                text: qsTr("DESIGN.md lists more tokens than are shown here.")
            }

            Repeater {
                model: page.tokenGroups

                delegate: Column {
                    id: group

                    required property var modelData

                    Layout.fillWidth: true
                    spacing: 4

                    Text {
                        width: parent.width
                        topPadding: 4
                        text: group.modelData.group
                        color: page.muted
                        font.pixelSize: Theme.type.meta.size
                        font.weight: Font.Medium
                        textFormat: Text.PlainText
                    }

                    Repeater {
                        model: group.modelData.tokens

                        delegate: RowLayout {
                            id: token

                            required property var modelData
                            readonly property string swatch: page.colour(modelData)

                            objectName: "studioToken:" + modelData.name
                            width: parent.width
                            spacing: 8

                            Rectangle {
                                objectName: "studioSwatch:" + token.modelData.name
                                visible: token.swatch.length > 0
                                Layout.preferredWidth: 14
                                Layout.preferredHeight: 14
                                radius: 3
                                color: token.swatch.length > 0 ? token.swatch : "transparent"
                                border.color: page.border
                            }

                            Text {
                                Layout.maximumWidth: token.width * 0.6
                                text: token.modelData.name
                                wrapMode: Text.Wrap
                                color: page.foreground
                                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                                font.pixelSize: Theme.type.meta.size
                                textFormat: Text.PlainText
                            }

                            Text {
                                objectName: "studioTokenValues:" + token.modelData.name
                                Layout.fillWidth: true
                                text: (token.modelData.values ?? []).map(value => value.value).join(" · ")
                                color: page.muted
                                elide: Text.ElideRight
                                wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
                                font.pixelSize: Theme.type.meta.size
                                textFormat: Text.PlainText
                            }
                        }
                    }
                }
            }

            // --- the exports ---
            Rule {}

            Heading {
                objectName: "studioExportsHeading"
                text: page.exports.length === 0 ? qsTr("No exports yet") : qsTr("Recent exports")
            }

            Repeater {
                model: page.exports

                delegate: Column {
                    id: item

                    required property var modelData

                    objectName: "studioExport:" + modelData.path
                    Layout.fillWidth: true
                    spacing: 2

                    Text {
                        objectName: "studioExportLine:" + item.modelData.path
                        width: parent.width
                        text: page.exportLine(item.modelData)
                        color: page.foreground
                        elide: Text.ElideRight
                        wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
                        font.pixelSize: Theme.type.body.size
                        textFormat: Text.PlainText
                    }

                    Note {
                        width: parent.width
                        text: item.modelData.deck ? item.modelData.path + "/" + item.modelData.deck : item.modelData.path
                    }
                }
            }
        }
    }
}
