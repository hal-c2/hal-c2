pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/providerIcons.js" as ProviderIcons

// The usage page (UsageController publishes `usage`): cost or tokens over a
// window, merged across the chosen environments, or how much of each
// provider's limits is left.
Rectangle {
    id: page

    // A screen that has a bar of its own and is worked by hand (Mobile's
    // UsageScreen): no title or connection notice here, controls a finger
    // high, one column, and no model prices, whose table needs a wide window.
    property bool touch: false
    // Whether the reset question is up, as ShellWindow's `asking`.
    readonly property bool asking: resetDialog.opened
    readonly property real controlHeight: touch ? 44 : Theme.control.md
    readonly property var model: Shell.state.usage ?? null
    readonly property string metric: model ? model.metric : "limits"
    readonly property bool limitsShown: metric === "limits"
    readonly property var summary: model ? model.summary : null
    readonly property var limits: model && model.limits ? model.limits : ({ pools: [], notices: [] })
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color warning: Theme.palette.color("warningForeground", "#f59e0b")

    function usd(value) {
        return "$" + Number(value).toLocaleString(Qt.locale("en_US"), "f", 2);
    }

    // K, M, B and T with three significant figures.
    function tokens(value) {
        const units = ["", "K", "M", "B", "T"];
        let scaled = Number(value);
        let unit = 0;
        while (Math.abs(scaled) >= 1000 && unit < units.length - 1) {
            scaled /= 1000;
            ++unit;
        }
        return (unit === 0 ? String(Math.round(scaled)) : String(Number(scaled.toPrecision(3)))) + units[unit];
    }

    function amount(row) {
        return page.metric === "tokens" ? page.tokens(row.totalTokens) : page.usd(row.costUsd);
    }

    // A row's part of the whole window, 0 to 1; 0 when nothing was used.
    function share(row) {
        const whole = page.metric === "tokens" ? page.summary?.totalTokens : page.summary?.costUsd;
        const part = page.metric === "tokens" ? row.totalTokens : row.costUsd;
        return whole > 0 ? Math.max(0, Math.min(1, part / whole)) : 0;
    }

    // `12.3%`; a part too small to round to a tenth still says it is there.
    function percent(part) {
        return part > 0 && part < 0.0005 ? qsTr("<0.1%") : qsTr("%1%").arg((part * 100).toFixed(1));
    }

    // The colour a provider's line is drawn in:
    // Codex in the text colour, Grok between it and the chart's muted chrome.
    function providerColor(id) {
        if (id === "claude")
            return ProviderIcons.fill("claudeAgent", ProviderIcons.darkFor(page.foreground));
        return id === "grok" ? Qt.tint(page.color, Qt.alpha(page.foreground, 0.72)) : page.foreground;
    }

    function driverKind(id) {
        return id === "claude" ? "claudeAgent" : id;
    }

    function sessions(count) {
        return count === 1 ? qsTr("1 session") : qsTr("%1 sessions").arg(Math.round(count));
    }

    function requests(count) {
        const n = Math.round(count);
        return n === 1 ? qsTr("1 request") : qsTr("%1 requests").arg(n);
    }

    // How long until `iso`: `2d 3h`, `3h 20m` or `5m`; "" once it has passed.
    function until(iso) {
        const minutes = Math.max(0, Math.round((Date.parse(iso) - Date.now()) / 60000));
        if (minutes === 0)
            return "";
        const days = Math.floor(minutes / 1440);
        const hours = Math.floor((minutes % 1440) / 60);
        if (days > 0)
            return qsTr("%1d %2h").arg(days).arg(hours);
        if (hours > 0)
            return qsTr("%1h %2m").arg(hours).arg(minutes % 60);
        return qsTr("%1m").arg(minutes);
    }

    function resetsIn(iso) {
        if (!iso)
            return "";
        const left = page.until(iso);
        return left ? qsTr("resets in %1").arg(left) : qsTr("resets now");
    }

    // `2 reset credits banked · next expires in 27d 23h` (resetCreditsSummary), or for one kind
    // of reset, `Weekly reset: 2 banked · next expires in 3d 3h`, and its name once used up.
    function credits(row) {
        if (row.available === 0)
            return row.label || qsTr("No reset credits banked");
        const banked = row.label ? qsTr("%1: %2 banked").arg(row.label).arg(row.available) : row.available === 1 ? qsTr("1 reset credit banked") : qsTr("%1 reset credits banked").arg(row.available);
        const left = row.nextExpiresAt ? page.until(row.nextExpiresAt) : "";
        return left ? qsTr("%1 · next expires in %2").arg(banked).arg(left) : banked;
    }

    // The columns of shares and amounts, so they line up down the page.
    readonly property int shareWidth: Math.round(44 * Theme.fontScale)
    readonly property int amountWidth: Math.round(84 * Theme.fontScale)

    color: Theme.palette.color("canvas", "#0b0b0d")

    // The one chosen: a raised fill and the accent's ink, as every settings
    // choice is; the accent's fill is the primary action's.
    component Toggle: ShellButton {
        required property bool selected

        subtle: true
        checked: selected
        implicitHeight: page.controlHeight
        hoverFill: selected ? Theme.palette.color("surfaceRaised", "#1f1f24") : accentSurface
        tint: selected ? Theme.palette.color("accentText", "#60a5fa") : Theme.palette.color("text", "#e4e4e7")
    }

    // A row's part of the total, in a column of its own.
    component Share: Label {
        required property real part

        horizontalAlignment: Text.AlignRight
        text: page.percent(part)
        color: page.muted
        font.pixelSize: Theme.type.meta.size
    }

    component Section: Label {
        Layout.topMargin: Theme.space.md
        color: page.muted
        font.pixelSize: Theme.type.meta.size
        font.weight: Font.DemiBold
    }

    ColumnLayout {
        id: pageContent

        anchors.fill: parent
        anchors.margins: 16
        spacing: 8

        RowLayout {
            id: pageHeader

            Layout.fillWidth: true
            spacing: 8

            // Gives way to the chip where the page is narrow.
            Label {
                id: pageTitle

                visible: !page.touch
                Layout.fillWidth: true
                Layout.maximumWidth: Math.ceil(implicitWidth)
                text: qsTr("Usage")
                elide: Text.ElideRight
                color: page.foreground
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
            }

            ConnectionNotice {
                id: pageChip

                rank: 2
                compact: true
                maximumWidth: page.touch ? 0 : pageChip.besideTitle(pageHeader, pageTitle, pageContent.width)
                Layout.alignment: Qt.AlignVCenter
            }

            Label {
                objectName: "usageWindowLabel"
                // Its own width where there is room for it, and the first to give
                // way where the centre is narrow.
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                // Whole pixels: a width rounded down from the text's would elide it.
                Layout.maximumWidth: Math.ceil(implicitWidth)
                // Beside the chip only where the title keeps its room.
                visible: !page.limitsShown && !(pageChip.visible && pageContent.width < 480 * Theme.fontScale)
                text: page.model ? page.model.windowLabel : ""
                color: page.muted
                font.pixelSize: Theme.type.meta.size
                elide: Text.ElideRight
            }

            Item {
                Layout.fillWidth: true
            }

            ShellComboBox {
                id: environmentBox

                readonly property var choices: [{ id: "", label: qsTr("All environments") }].concat((page.model ? page.model.environments : []).map(environment => ({
                    id: environment.id,
                    label: page.limitsShown || environment.status === "ready" ? environment.label : environment.status === "scanning" ? qsTr("%1 · Scanning…").arg(environment.label) : environment.status === "outdated" ? qsTr("%1 · Update required").arg(environment.label) : qsTr("%1 · Unavailable").arg(environment.label)
                })))

                objectName: "usageEnvironment"
                implicitHeight: page.controlHeight
                Layout.minimumWidth: 0
                Accessible.name: qsTr("Environment")
                visible: page.model !== null && page.model.environments.length > 1
                outline: true
                textRole: "label"
                valueRole: "id"
                model: choices
                currentIndex: Math.max(0, choices.findIndex(choice => choice.id === (page.model ? page.model.environmentId : "")))
                onActivated: index => Shell.dispatch("usage.environment", { id: choices[index].id })
            }

            ShellButton {
                objectName: "usagePrices"
                visible: !page.touch
                text: qsTr("Model prices")
                onClicked: Shell.dispatch("usagePrices.open")
            }

            ShellButton {
                objectName: "usageRefresh"
                implicitHeight: page.controlHeight
                Layout.preferredWidth: page.touch ? page.controlHeight : -1
                iconName: "refresh-cw"
                enabled: page.model !== null && !page.model.refreshing
                Accessible.name: page.limitsShown ? qsTr("Refresh limits") : qsTr("Refresh usage")
                onClicked: Shell.dispatch("usage.refresh")
            }
        }

        // Wraps where the centre is narrow, so the page never runs wider than it.
        Flow {
            Layout.fillWidth: true
            spacing: 4

            Repeater {
                model: [["cost", qsTr("Cost")], ["tokens", qsTr("Tokens")], ["limits", qsTr("Limits")]]

                delegate: Toggle {
                    required property var modelData

                    objectName: "usageMetric_" + modelData[0]
                    text: modelData[1]
                    selected: page.metric === modelData[0]
                    onClicked: Shell.dispatch("usage.metric", { metric: modelData[0] })
                }
            }

            Item {
                visible: !page.limitsShown
                width: 12
                height: 1
            }

            // Limits are what is left now: they have no window to pick.
            Repeater {
                model: page.limitsShown ? [] : [[1, qsTr("Past 24h")], [7, qsTr("7 days")], [30, qsTr("30 days")], [90, qsTr("90 days")]]

                delegate: Toggle {
                    required property var modelData

                    objectName: "usageWindow_" + modelData[0]
                    text: modelData[1]
                    selected: page.model !== null && page.model.windowDays === modelData[0]
                    onClicked: Shell.dispatch("usage.window", { days: modelData[0] })
                }
            }
        }

        Repeater {
            model: page.limitsShown ? page.limits.notices : (page.model ? page.model.notices : [])

            delegate: Label {
                required property string modelData

                Layout.fillWidth: true
                text: modelData
                color: page.warning
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }
        }

        // Why there is nothing to show, or that history is still being read, and
        // what will show here and when.
        Item {
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.xxl
            implicitHeight: usageMessage.implicitHeight
            visible: usageMessage.title.length > 0

            ShellEmptyState {
                id: usageMessage

                objectName: "usageMessage"
                anchors.horizontalCenter: parent.horizontalCenter
                width: Math.min(implicitWidth, parent.width)
                status: page.model && page.model.scanning && !page.limitsShown ? "loading" : "empty"
                iconName: "chart-no-axes-column"
                title: page.model ? page.model.message : ""
                description: page.model?.detail ?? ""
            }
        }

        ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            contentWidth: availableWidth
            clip: true

            ColumnLayout {
                width: parent.width
                spacing: Theme.space.sm

                // Limits: one section per provider, one line per window.
                Repeater {
                    model: page.limitsShown ? page.limits.pools : []

                    delegate: Column {
                        id: pool

                        required property var modelData

                        Layout.fillWidth: true
                        topPadding: Theme.space.sm
                        spacing: Theme.space.sm

                        RowLayout {
                            width: parent.width
                            spacing: Theme.space.sm

                            ProviderIcon {
                                driverKind: pool.modelData.driver
                            }

                            Label {
                                Layout.fillWidth: true
                                elide: Text.ElideRight
                                text: pool.modelData.label
                                color: page.foreground
                                font.pixelSize: Theme.type.body.size
                                font.weight: Font.DemiBold
                            }
                        }

                        Repeater {
                            model: pool.modelData.windows

                            delegate: ShellCard {
                                id: card

                                required property var modelData

                                width: parent.width
                                height: cardColumn.implicitHeight + 20

                                ColumnLayout {
                                    id: cardColumn

                                    anchors.fill: parent
                                    anchors.margins: Theme.space.sm
                                    spacing: Theme.space.sm

                                    RowLayout {
                                        Layout.fillWidth: true

                                        Label {
                                            Layout.fillWidth: true
                                            text: card.modelData.label
                                            wrapMode: Text.Wrap
                                            color: page.muted
                                            font.pixelSize: Theme.type.meta.size
                                        }

                                        Label {
                                            text: page.resetsIn(card.modelData.resetsAt)
                                            color: page.muted
                                            font.pixelSize: Theme.type.caption.size
                                        }
                                    }

                                    Label {
                                        text: qsTr("%1% left").arg(card.modelData.remainingPercent)
                                        color: page.foreground
                                        font.pixelSize: Theme.type.display.size
                                        font.weight: Font.DemiBold
                                    }

                                    // One share per account, the soonest reset first.
                                    Row {
                                        id: accounts

                                        Layout.fillWidth: true
                                        Layout.fillHeight: true
                                        spacing: 2

                                        Repeater {
                                            id: accountList

                                            model: card.modelData.accounts

                                            delegate: Column {
                                                id: account

                                                required property var modelData

                                                width: (accounts.width - accounts.spacing * (accountList.count - 1)) / Math.max(1, accountList.count)
                                                spacing: 2

                                                Rectangle {
                                                    width: parent.width
                                                    height: 6
                                                    radius: Theme.radiusPill
                                                    color: Theme.palette.color("surfaceRaised", "#1f1f24")

                                                    // The accent, then a warning at a quarter left
                                                    // and an error at a tenth.
                                                    Rectangle {
                                                        readonly property real remaining: Math.max(0, 100 - account.modelData.usedPercent)

                                                        objectName: "limitLeft"
                                                        width: parent.width * remaining / 100
                                                        height: parent.height
                                                        radius: Theme.radiusPill
                                                        color: remaining <= 10 ? Theme.palette.color("error", "#ef4444") : remaining <= 25 ? Theme.palette.color("warning", "#f59e0b") : Theme.palette.color("accent", "#3b82f6")
                                                    }
                                                }

                                                Label {
                                                    width: parent.width
                                                    text: qsTr("%1 · %2%").arg(account.modelData.name).arg(Math.round(100 - account.modelData.usedPercent))
                                                    color: page.muted
                                                    font.pixelSize: Theme.type.caption.size
                                                    elide: Text.ElideRight
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // Banked reset credits, spent only once the user confirms.
                        Repeater {
                            model: pool.modelData.credits ?? []

                            delegate: GridLayout {
                                id: credit

                                required property var modelData

                                objectName: "usageCredits_" + credit.modelData.key
                                width: parent.width
                                columns: page.touch ? 1 : 3
                                columnSpacing: 8
                                rowSpacing: 4

                                Label {
                                    Layout.fillWidth: page.touch
                                    wrapMode: page.touch ? Text.Wrap : Text.NoWrap
                                    text: pool.modelData.credits.some(other => other.account !== credit.modelData.account) ? qsTr("%1: %2").arg(credit.modelData.name).arg(page.credits(credit.modelData)) : page.credits(credit.modelData)
                                    color: page.muted
                                    font.pixelSize: Theme.type.meta.size
                                }

                                ShellButton {
                                    objectName: "useReset"
                                    implicitHeight: page.controlHeight
                                    visible: credit.modelData.available > 0 || (credit.modelData.busy && !!credit.modelData.label)
                                    enabled: !credit.modelData.busy && !credit.modelData.waiting
                                    subtle: true
                                    text: credit.modelData.busy ? qsTr("Using…") : qsTr("Use reset")
                                    onClicked: {
                                        resetDialog.credit = credit.modelData;
                                        resetDialog.open();
                                    }
                                }

                                Label {
                                    objectName: "resetStatus"
                                    Layout.fillWidth: true
                                    visible: !page.touch || text.length > 0
                                    text: credit.modelData.status
                                    color: page.foreground
                                    font.pixelSize: Theme.type.meta.size
                                    wrapMode: Text.Wrap
                                }
                            }
                        }
                    }
                }

                // Usage: the total, each provider's part, then the breakdowns.
                ColumnLayout {
                    Layout.fillWidth: true
                    visible: !page.limitsShown && !!page.summary
                    spacing: 4

                    Label {
                        objectName: "usageTotal"
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: page.summary ? page.amount(page.summary) : ""
                        color: page.foreground
                        font.pixelSize: Theme.type.display.size
                        font.weight: Font.DemiBold
                    }

                    Label {
                        Layout.fillWidth: true
                        wrapMode: Text.Wrap
                        text: {
                            if (!page.summary)
                                return "";
                            const count = page.sessions(page.summary.sessions);
                            if (page.metric === "tokens")
                                return count;
                            if (page.summary.unpricedShare > 0)
                                return qsTr("%1 · API estimate excludes %2% unpriced records").arg(count).arg((page.summary.unpricedShare * 100).toFixed(1));
                            return qsTr("%1 · API estimate").arg(count);
                        }
                        color: page.muted
                        font.pixelSize: Theme.type.meta.size
                    }

                    // Each provider's part of the total, the rows below its key.
                    Row {
                        id: providerShare

                        readonly property var shown: (page.summary?.providers ?? []).filter(provider => page.share(provider) > 0)

                        objectName: "providerShare"
                        Layout.fillWidth: true
                        Layout.preferredHeight: 8
                        Layout.topMargin: Theme.space.sm
                        Layout.bottomMargin: Theme.space.xs
                        visible: shown.length > 1
                        spacing: 2
                        Accessible.ignored: true

                        Repeater {
                            model: providerShare.shown

                            delegate: Rectangle {
                                required property var modelData

                                objectName: "providerShare_" + modelData.id
                                width: Math.max(2, (providerShare.width - providerShare.spacing * (providerShare.shown.length - 1)) * page.share(modelData))
                                height: providerShare.height
                                radius: 2
                                color: page.providerColor(modelData.id)
                            }
                        }
                    }

                    Repeater {
                        model: page.summary ? page.summary.providers : []

                        delegate: RowLayout {
                            id: providerRow

                            required property var modelData

                            Layout.fillWidth: true
                            spacing: Theme.space.sm

                            // The provider's colour in the chart.
                            Rectangle {
                                implicitWidth: 8
                                implicitHeight: 8
                                radius: Theme.radiusPill
                                color: page.providerColor(providerRow.modelData.id)
                                Accessible.ignored: true
                            }

                            ProviderIcon {
                                driverKind: page.driverKind(providerRow.modelData.id)
                            }

                            Label {
                                Layout.fillWidth: true
                                text: qsTr("%1  %2").arg(providerRow.modelData.label).arg(page.sessions(providerRow.modelData.sessions))
                                color: page.foreground
                                font.pixelSize: Theme.type.body.size
                                elide: Text.ElideRight
                            }

                            Share {
                                Layout.preferredWidth: page.shareWidth
                                visible: providerShare.visible
                                part: page.share(providerRow.modelData)
                            }

                            Label {
                                text: page.amount(providerRow.modelData)
                                color: page.foreground
                                font.pixelSize: Theme.type.body.size
                                horizontalAlignment: Text.AlignRight
                                Layout.preferredWidth: page.amountWidth
                                elide: Text.ElideRight
                            }
                        }
                    }

                    // What a plugin saw that the rows above already count,
                    // such as the requests CLIProxyAPI handed out: shown, not
                    // added in, with each account it pools under it.
                    Repeater {
                        model: page.summary ? (page.summary.beside ?? []) : []

                        delegate: Column {
                            id: besideRow

                            required property var modelData

                            Layout.fillWidth: true
                            spacing: Theme.space.xs

                            RowLayout {
                                width: parent.width
                                spacing: Theme.space.sm

                                Label {
                                    Layout.fillWidth: true
                                    text: qsTr("%1  %2 · not in the total").arg(besideRow.modelData.label).arg(page.requests(besideRow.modelData.requests))
                                    color: page.muted
                                    font.pixelSize: Theme.type.body.size
                                    elide: Text.ElideRight
                                }

                                Label {
                                    text: page.amount(besideRow.modelData)
                                    color: page.muted
                                    font.pixelSize: Theme.type.body.size
                                }
                            }

                            Repeater {
                                model: besideRow.modelData.accounts ?? []

                                delegate: RowLayout {
                                    id: accountRow

                                    required property var modelData

                                    objectName: "besideAccount"
                                    width: parent.width
                                    spacing: Theme.space.sm

                                    Label {
                                        Layout.fillWidth: true
                                        Layout.leftMargin: Theme.space.lg
                                        text: qsTr("%1  %2").arg(accountRow.modelData.label).arg(page.requests(accountRow.modelData.requests))
                                        color: page.muted
                                        font.pixelSize: Theme.type.caption.size
                                        elide: Text.ElideMiddle
                                    }

                                    Label {
                                        text: page.amount(accountRow.modelData)
                                        color: page.muted
                                        font.pixelSize: Theme.type.caption.size
                                    }
                                }
                            }
                        }
                    }

                    Section {
                        visible: usageChart.visible
                        text: usageChart.description
                    }

                    UsageChart {
                        id: usageChart

                        readonly property bool hourly: page.model !== null && page.model.windowDays === 1

                        objectName: "usageChart"
                        Layout.fillWidth: true
                        visible: series.length > 0 && columns.length > 0
                        description: page.metric === "tokens" ? (hourly ? qsTr("Hourly processed tokens") : qsTr("Daily processed tokens")) : (hourly ? qsTr("Hourly cost") : qsTr("Daily cost"))
                        series: (page.summary?.providers ?? []).map(provider => ({
                            label: provider.label,
                            color: page.providerColor(provider.id),
                            driverKind: page.driverKind(provider.id)
                        }))
                        columns: (page.summary?.chart ?? []).map(period => ({
                            label: period.label,
                            heading: period.heading,
                            values: page.metric === "tokens" ? period.totalTokens : period.costUsd
                        }))
                        format: page.metric === "tokens" ? page.tokens : page.usd
                    }

                    Section {
                        text: qsTr("Totals")
                    }

                    Repeater {
                        model: page.summary ? [[qsTr("Processed tokens"), page.tokens(page.summary.totalTokens)], [qsTr("Cached input"), page.tokens(page.summary.cachedInputTokens)], [qsTr("Uncached input"), page.tokens(page.summary.uncachedInputTokens)], [qsTr("Output"), page.tokens(page.summary.outputTokens)], [qsTr("Cache savings"), page.usd(page.summary.cacheSavingsUsd)]] : []

                        delegate: RowLayout {
                            id: total

                            required property var modelData

                            Layout.fillWidth: true

                            Label {
                                Layout.fillWidth: true
                                text: total.modelData[0]
                                wrapMode: Text.Wrap
                                color: page.muted
                                font.pixelSize: Theme.type.meta.size
                            }

                            Label {
                                text: total.modelData[1]
                                color: page.foreground
                                font.pixelSize: Theme.type.meta.size
                            }
                        }
                    }

                    Section {
                        text: qsTr("Models")
                    }

                    Repeater {
                        model: page.summary ? page.summary.models : []

                        // Named and counted on one line, its part of the total a bar
                        // under it in its provider's colour.
                        delegate: Column {
                            id: modelRow
                            objectName: "usageModelRow"

                            required property var modelData
                            readonly property bool unpriced: page.metric === "cost" && modelData.unpriced
                            readonly property real part: page.share(modelData)

                            Layout.fillWidth: true
                            spacing: Theme.space.xs

                            RowLayout {
                                width: parent.width
                                spacing: Theme.space.sm

                                Label {
                                    Layout.fillWidth: true
                                    text: modelRow.modelData.model
                                    color: page.foreground
                                    font.pixelSize: Theme.type.meta.size
                                    elide: Text.ElideRight
                                }

                                Share {
                                    objectName: "modelShare"
                                    Layout.preferredWidth: page.shareWidth
                                    visible: !modelRow.unpriced
                                    part: modelRow.part
                                }

                                Label {
                                    objectName: "modelAmount"
                                    Layout.preferredWidth: page.amountWidth
                                    elide: Text.ElideRight
                                    horizontalAlignment: Text.AlignRight
                                    text: modelRow.unpriced ? qsTr("Unpriced") : page.amount(modelRow.modelData)
                                    color: page.foreground
                                    font.pixelSize: Theme.type.meta.size
                                }
                            }

                            Rectangle {
                                width: parent.width
                                height: 4
                                radius: 2
                                visible: !modelRow.unpriced
                                color: Theme.palette.color("surfaceRaised", "#1f1f24")

                                Rectangle {
                                    objectName: "modelShareBar"
                                    width: modelRow.part > 0 ? Math.max(2, parent.width * modelRow.part) : 0
                                    height: parent.height
                                    radius: 2
                                    color: page.providerColor(modelRow.modelData.provider)
                                }
                            }
                        }
                    }

                    Section {
                        text: page.model && page.model.windowDays === 1 ? qsTr("Hourly") : qsTr("Daily")
                    }

                    // Newest first, each a bar against the busiest period.
                    Repeater {
                        id: periods

                        readonly property real peak: {
                            let most = 0;
                            for (const period of (page.summary ? page.summary.periods : []))
                                most = Math.max(most, page.metric === "tokens" ? period.totalTokens : period.costUsd);
                            return most;
                        }

                        model: page.summary ? page.summary.periods : []

                        delegate: RowLayout {
                            id: periodRow

                            required property var modelData

                            Layout.fillWidth: true
                            spacing: 8

                            Label {
                                Layout.preferredWidth: Math.round(64 * Theme.fontScale)
                                text: periodRow.modelData.label
                                elide: Text.ElideRight
                                color: page.muted
                                font.pixelSize: Theme.type.caption.size
                            }

                            Item {
                                Layout.fillWidth: true
                                implicitHeight: 8

                                Rectangle {
                                    objectName: "periodBar"
                                    height: parent.height
                                    radius: 2
                                    width: periods.peak > 0 ? parent.width * (page.metric === "tokens" ? periodRow.modelData.totalTokens : periodRow.modelData.costUsd) / periods.peak : 0
                                    color: Theme.palette.color("accent", "#3b82f6")
                                }
                            }

                            Label {
                                Layout.preferredWidth: page.amountWidth
                                horizontalAlignment: Text.AlignRight
                                text: page.amount(periodRow.modelData)
                                elide: Text.ElideRight
                                color: page.foreground
                                font.pixelSize: Theme.type.caption.size
                            }
                        }
                    }
                }
            }
        }
    }
    UsageModelPrices {
        anchors.fill: parent
    }

    Dialog {
        id: resetDialog

        // The row as it was when asked about: what the user confirms, whatever is read since.
        property var credit: ({})

        objectName: "resetDialog"
        parent: Overlay.overlay
        modal: true
        anchors.centerIn: parent
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: Item.TopLeft
        width: Math.min(440, (parent?.width ?? 472) / scale - 32)
        padding: Theme.space.xl
        title: credit.label ? qsTr("Use %1?").arg(credit.label) : qsTr("Use a reset credit?")
        onAccepted: Shell.dispatch("usage.resetCredit", credit.label ? { key: credit.key, creditId: credit.creditId } : { key: credit.key })

        // A popup closes itself on Escape only; a phone's Back closes this one.
        Shortcut {
            sequences: ["Back"]
            enabled: resetDialog.opened
            onActivated: resetDialog.reject()
        }

        Overlay.modal: ShellScrim {}
        background: ShellPopoverSurface {}
        header: Label {
            text: resetDialog.title
            padding: Theme.space.xl
            bottomPadding: Theme.space.xs
            font.pixelSize: Theme.type.title.size
            font.weight: Font.DemiBold
            color: page.foreground
        }
        contentItem: ColumnLayout {
            spacing: Theme.space.md

            Label {
                Layout.fillWidth: true
                Layout.fillHeight: true
                verticalAlignment: Text.AlignTop
                objectName: "resetWhat"
                text: resetDialog.credit.label ? qsTr("%1\n\nThis uses one of your banked resets and cannot be undone.").arg(resetDialog.credit.description) : qsTr("This redeems one credit on your account and clears the current rate-limit windows. It cannot be undone.")
                color: page.muted
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Item { Layout.fillWidth: true }

                ShellButton {
                    objectName: "cancel"
                    implicitHeight: page.controlHeight
                    subtle: true
                    text: qsTr("Cancel")
                    onClicked: resetDialog.reject()
                }

                ShellButton {
                    objectName: "confirm"
                    implicitHeight: page.controlHeight
                    primary: true
                    text: resetDialog.credit.label ? qsTr("Use reset") : qsTr("Use credit")
                    onClicked: resetDialog.accept()
                }
            }
        }
    }
}
