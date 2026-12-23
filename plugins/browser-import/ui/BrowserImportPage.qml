pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Importing cookies from a browser installed on the MC's machine into a HAL-C2
// browser profile, for one environment at a time. Opening the page is what asks
// the MC to look: nothing is scanned until the user asks. A browser that cannot
// be imported from is listed with the reason, so an empty list is never a dead
// end. The result counts cookies in plain words, and names the first skipped
// sites briefly.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var sources: []
    property var targets: []
    property string sourceId: ""
    property string sourceDirectory: ""
    property string targetId: ""
    property bool loaded: false
    property bool importing: false
    property string refusal: ""
    property string resultTitle: ""
    property string resultDetail: ""

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")

    readonly property var offered: sources.filter(source => !source.unavailable)
    readonly property var source: offered.find(each => each.id === sourceId) ?? null
    readonly property var sourceProfiles: source?.profiles ?? []
    readonly property var target: targets.find(each => each.id === targetId) ?? null
    readonly property bool canImport: !importing && source !== null && sourceDirectory.length > 0 && target !== null

    function follow() {
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    function load() {
        page.sources = [];
        page.targets = [];
        page.sourceId = "";
        page.sourceDirectory = "";
        page.targetId = "";
        page.loaded = false;
        page.importing = false;
        page.refusal = "";
        page.resultTitle = "";
        page.resultDetail = "";
        if (page.environment.length === 0)
            return;
        const environment = page.environment;
        page.plugin.call("sources", {}, (result, error) => {
            if (page.environment !== environment)
                return;
            if (error) {
                page.refusal = error;
                page.loaded = true;
                return;
            }
            page.sources = result?.sources ?? [];
            const first = page.offered[0] ?? null;
            page.sourceId = first?.id ?? "";
            page.sourceDirectory = first?.profiles?.[0]?.directory ?? "";
            page.loaded = true;
        }, environment);
        page.plugin.call("profiles", {}, (result, error) => {
            if (page.environment !== environment)
                return;
            if (error) {
                page.refusal = error;
                return;
            }
            page.targets = (result?.profiles ?? []).filter(each => each.kind === "persistent");
            page.targetId = result?.defaultProfileId ?? page.targets[0]?.id ?? "";
        }, environment);
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    function counts(profile) {
        if (profile.cookieCount === undefined || profile.cookieCount === null)
            return profile.name;
        if (profile.cookieCount === 0)
            return qsTr("%1 · no cookies").arg(profile.name);
        if (profile.cookieCount === 1)
            return qsTr("%1 · 1 cookie").arg(profile.name);
        return qsTr("%1 · %2 cookies").arg(profile.name).arg(Number(profile.cookieCount).toLocaleString(Qt.locale(), "f", 0));
    }

    function unavailableLine(source) {
        switch (source.unavailable) {
        case "notInstalled":
            return qsTr("%1 · not installed on this machine").arg(source.name);
        case "unsupportedPlatform":
            return qsTr("%1 · importing from this browser isn't possible on this platform").arg(source.name);
        case "needsKeychainApproval":
            return qsTr("%1 · needs Keychain access to read its cookies").arg(source.name);
        case "keychainItemMissing":
            return qsTr("%1 · no encryption key in your Keychain").arg(source.name);
        case "needsFullDiskAccess":
            return qsTr("%1 · needs Full Disk Access").arg(source.name);
        case "browserRunning":
            return qsTr("%1 · quit it first so its cookies can be read").arg(source.name);
        default:
            return source.name;
        }
    }

    function skippedLine(domains) {
        if (!domains || domains.length === 0)
            return "";
        if (domains.length === 1)
            return domains[0];
        if (domains.length === 2)
            return qsTr("%1 and %2").arg(domains[0]).arg(domains[1]);
        if (domains.length === 3)
            return qsTr("%1, %2 and %3").arg(domains[0]).arg(domains[1]).arg(domains[2]);
        return qsTr("%1, %2, %3 and %4 more").arg(domains[0]).arg(domains[1]).arg(domains[2]).arg(domains.length - 3);
    }

    function runImport() {
        page.refusal = "";
        page.resultTitle = "";
        page.resultDetail = "";
        page.importing = true;
        const environment = page.environment;
        const targetName = page.target?.name ?? "";
        const where = page.environmentLabel(environment);
        page.plugin.call("import", {
            "sourceId": page.sourceId,
            "sourceProfileDirectory": page.sourceDirectory,
            "targetProfileId": page.targetId
        }, (result, error) => {
            if (page.environment !== environment)
                return;
            page.importing = false;
            if (error) {
                page.refusal = error;
                return;
            }
            const imported = result?.imported ?? 0;
            const skipped = result?.skipped ?? 0;
            const domains = page.skippedLine(result?.skippedDomains ?? []);
            if (imported > 0) {
                page.resultTitle = imported === 1 ? qsTr("Imported 1 cookie") : qsTr("Imported %1 cookies").arg(Number(imported).toLocaleString(Qt.locale(), "f", 0));
                page.resultDetail = qsTr("Added to %1 for %2.").arg(targetName).arg(where);
                if (skipped > 0)
                    page.resultDetail += " " + (skipped === 1 ? qsTr("1 cookie skipped.") : qsTr("%1 cookies skipped.").arg(Number(skipped).toLocaleString(Qt.locale(), "f", 0)));
            } else if (skipped > 0) {
                page.resultTitle = skipped === 1 ? qsTr("Skipped 1 cookie") : qsTr("Skipped %1 cookies").arg(Number(skipped).toLocaleString(Qt.locale(), "f", 0));
                page.resultDetail = qsTr("No cookies were imported for %1.").arg(where);
            } else {
                page.resultTitle = qsTr("No cookies found");
                page.resultDetail = qsTr("There were no cookies to import for %1.").arg(where);
            }
            if (domains.length > 0)
                page.resultDetail += " " + qsTr("Skipped: %1.").arg(domains);
        }, environment);
    }

    objectName: "browserImportPage"
    implicitWidth: 720
    implicitHeight: 520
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

    component Note: Text {
        Layout.fillWidth: true
        visible: text.length > 0
        color: page.muted
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.meta.size
        textFormat: Text.PlainText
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

                Text {
                    Layout.fillWidth: true
                    text: page.environment.length > 0 ? qsTr("Import cookies for %1").arg(page.environmentLabel(page.environment)) : qsTr("Import cookies")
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

            Note {
                text: qsTr("Cookies are copied from the browser you pick; that browser is not changed. Only cookies come over, never saved passwords.")
            }

            RowLayout {
                Layout.fillWidth: true
                visible: !page.loaded && page.environment.length > 0
                spacing: 6

                StatusIcon {
                    name: "circle-dashed"
                    motion: "spin"
                    size: Theme.icon.sm
                    color: page.muted
                }

                Label {
                    objectName: "browserImportLooking"
                    Layout.fillWidth: true
                    color: page.muted
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                    text: qsTr("Looking for browsers…")
                }
            }

            Note {
                objectName: "browserImportNone"
                visible: page.loaded && page.offered.length === 0
                text: qsTr("No supported browsers found")
                color: page.warningColor
            }

            Heading {
                visible: page.offered.length > 0
                text: qsTr("From")
            }

            ShellComboBox {
                objectName: "browserImportSource"
                visible: page.offered.length > 0
                Layout.fillWidth: true
                outline: true
                model: page.offered.map(each => each.name)
                currentIndex: page.offered.findIndex(each => each.id === page.sourceId)
                Accessible.name: qsTr("Browser")
                onActivated: index => {
                    page.sourceId = page.offered[index]?.id ?? "";
                    page.sourceDirectory = page.offered[index]?.profiles?.[0]?.directory ?? "";
                }
            }

            ShellComboBox {
                objectName: "browserImportSourceProfile"
                visible: page.sourceProfiles.length > 0
                Layout.fillWidth: true
                outline: true
                model: page.sourceProfiles.map(each => page.counts(each))
                currentIndex: page.sourceProfiles.findIndex(each => each.directory === page.sourceDirectory)
                Accessible.name: qsTr("Browser profile")
                onActivated: index => page.sourceDirectory = page.sourceProfiles[index]?.directory ?? ""
            }

            Repeater {
                model: page.sources.filter(each => each.unavailable)

                Note {
                    required property var modelData
                    text: page.unavailableLine(modelData)
                }
            }

            Heading {
                visible: page.targets.length > 0
                text: qsTr("Into")
            }

            ShellComboBox {
                objectName: "browserImportTarget"
                visible: page.targets.length > 0
                Layout.fillWidth: true
                outline: true
                model: page.targets.map(each => each.name)
                currentIndex: page.targets.findIndex(each => each.id === page.targetId)
                Accessible.name: qsTr("Browser profile in HAL-C2")
                onActivated: index => page.targetId = page.targets[index]?.id ?? ""
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                ShellButton {
                    objectName: "browserImportRun"
                    primary: true
                    enabled: page.canImport
                    text: page.importing ? qsTr("Importing…") : qsTr("Import cookies")
                    onClicked: page.runImport()
                }

                StatusIcon {
                    visible: page.importing
                    name: "circle-dashed"
                    motion: "spin"
                    size: Theme.icon.sm
                    color: page.muted
                }

                Item {
                    Layout.fillWidth: true
                }
            }

            Text {
                objectName: "browserImportResult"
                Layout.fillWidth: true
                visible: text.length > 0
                text: page.resultTitle
                color: page.foreground
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
                textFormat: Text.PlainText
            }

            Note {
                objectName: "browserImportResultDetail"
                text: page.resultDetail
            }

            Note {
                objectName: "browserImportProblem"
                text: page.refusal
                color: page.warningColor
            }
        }
    }
}
