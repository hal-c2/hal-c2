pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// One thread (or draft) row of the Sidebar brick: the project's mark, the
// title, and under it "project · branch"; `slim` keeps the title alone (the
// shelves, and every row in a narrow window). A plugin's mark sits beside the
// lines, or on the second one when the row is short of room, which a slim row
// then grows for. The fixed slot on the right shows one thing: the section's
// actions while hovered or focused (unpin or snooze, and settle; wake;
// un-settle), else the jump key while its modifier is held, else the status
// icon, else the age.
Item {
    id: row

    required property var item
    required property bool active
    property bool slim: false
    property string projectName: ""
    // Whether line 2 names the project; a list of one project's threads leaves it to the mark.
    property bool projectInDetail: true
    // The project's icon as `projectIcons` publishes it; null draws a folder.
    property var projectIcon: null
    // Whether the row draws its project's mark (the legacy tree's rows sit under their project).
    property bool markShown: true
    // Which sidebar group the row sits in: pinned, active, snoozed, settled
    // or draft. Decides the hover actions.
    property string section: "active"
    // Keyboard cursor: draws the focus ring and shows the actions.
    property bool focused: false
    // A row that may be under a finger: a finger's drag is left to the list,
    // which scrolls, and its long press asks for the menu a right click
    // opens. A finger pulling it sideways uncovers its actions (RowSwipe). A
    // mouse or trackpad still arranges the row by dragging it.
    property bool touch: false
    // Whether the row is pulled open, which its list decides, and whether
    // that list is still.
    property bool swipeOpen: false
    property bool listAtRest: true
    // The list's delegate the row is in, for its status icon (StatusIcon).
    property Item listRow: null
    property double ageNow: Date.now()

    signal activated
    // Ctrl/Cmd+click adds the row to the selection, Shift+click selects the range to it.
    signal selectionToggled
    signal rangeSelected
    // A drag arranges the row: where the pointer is in the window while it
    // lasts, and whether it ended in a drop.
    signal dragMoved(real windowY)
    signal dragEnded(bool dropped)
    // Image files dropped on the row go to the thread's composer.
    signal filesDropped(var urls)
    signal menuRequested(real windowX, real windowY)
    signal settleRequested
    signal unsettleRequested
    signal snoozeRequested(real windowX, real windowY)
    signal unsnoozeRequested
    signal unpinRequested
    signal discardDraftRequested
    signal wokeDismissed
    signal archiveRequested
    signal swipeOpened
    signal swipeClosed

    readonly property color textColor: Theme.palette.color("ink", "#e4e4e7")
    readonly property color secondaryColor: Theme.palette.color("inkSecondary", "#b8bdc7")
    readonly property color tertiaryColor: Theme.palette.color("inkTertiary", "#8b919e")
    readonly property color accentColor: Theme.palette.color("accent", "#346bf1")
    readonly property color selectedBackground: Theme.palette.color("selectedContentBackground", accentColor)
    readonly property color unemphasizedSelectedBackground: Theme.palette.color("unemphasizedSelectedContentBackground", Theme.palette.color("sidebarRowActive", "#2a2a30"))
    readonly property color selectedForeground: Theme.palette.color("selectedText", Theme.palette.color("accentForeground", "#ffffff"))
    // Themes may colour the project and branch and mark the active row with
    // a bar; without those roles the text stays neutral and the project's
    // colour is only in its mark.
    readonly property color projectColor: Theme.palette.color("projectForeground", tertiaryColor)
    readonly property color branchColor: Theme.palette.color("branchForeground", tertiaryColor)
    readonly property color indicatorColor: Theme.palette.color("sidebarActiveIndicator", "transparent")
    readonly property color focusColor: Theme.palette.color("focus", "#3b82f6")
    readonly property bool draft: section === "draft"
    readonly property bool selected: item.selected === true
    readonly property bool highlighted: row.active || row.selected
    readonly property bool windowActive: row.Window.active
    // Selected rows in a key window carry the emphasized accent fill with
    // selectedText; inactive windows step down to the neutral fill and keep
    // normal sidebar text colours.
    readonly property bool emphasized: row.highlighted && row.windowActive
    readonly property bool parked: section === "snoozed" || section === "settled"
    // The thread's environment is unreachable: the row stays, says so, and
    // recedes until the environment comes back.
    readonly property bool offline: item.offline === true
    // The thread is on its way to another machine: the row says where to
    // until it is listed there.
    readonly property string movingTo: item.movingTo ?? ""
    readonly property bool canSettle: !draft && !parked && item.canSettle === true
    readonly property bool canSnooze: !draft && !parked && item.canSnooze === true
    readonly property bool pinned: !draft && item.pinned === true
    // The thread's composer holds something unsent (not the open thread's):
    // the row is marked and can discard it, offline too, as the draft is local.
    readonly property bool unsentDraft: !draft && item.unsentDraft === true
    readonly property bool hasActions: unsentDraft || !offline && (parked || pinned || canSettle || canSnooze)
    readonly property bool canSwipe: touch && !draft && !offline && movingTo.length === 0
    // What a full swipe does: the way out of the row's section, or Archive
    // where the environment cannot settle.
    readonly property var swipeAction: section === "settled" ? { label: qsTr("Un-settle"), icon: "undo-2", run: unsettleRequested }
        : section === "snoozed" ? { label: qsTr("Wake"), icon: "alarm-clock-off", run: unsnoozeRequested }
        : item.canSettle === true ? { label: qsTr("Settle"), icon: "check", run: settleRequested }
        : { label: qsTr("Archive"), icon: "archive", run: archiveRequested }
    readonly property real swiped: swipeLoader.item?.offset ?? 0
    // The key that opens the row, shown in the status slot while the jump
    // modifier is held.
    readonly property string jumpLabel: item.jumpLabel ?? ""
    readonly property bool showActions: hasActions && (hover.hovered || focused)
    // What the status slot shows: "actions", "jump", "status" or "age".
    readonly property string slot: showActions ? "actions" : jumpLabel.length > 0 ? "jump" : AgentState.icon(threadState).length > 0 ? "status" : "age"
    // The row's state, a key of AgentState; empty when the row is at rest,
    // then the slot shows the age (or the wake time).
    readonly property string threadState: item.state ?? ""
    // The state's word, with where a thread is moving to and how long a
    // working one has been at it.
    readonly property string statusWord: threadState === "moving" ? qsTr("Moving to %1").arg(movingTo) : threadState === "working" && item.workingLabel ? qsTr("Working %1").arg(item.workingLabel) : AgentState.word(threadState)
    // What a screen reader says for the status marker.
    readonly property string spokenStatus: threadState === "moving" ? statusWord : AgentState.spoken(threadState)
    // Rows at work and at rest recede: prominence is for the ones that need
    // the user and the one that is open.
    readonly property bool recedes: offline || !active && ["", "preparing", "queued", "starting", "working", "waiting", "moving"].includes(threadState)
    // Titles keep the prompt's line breaks; the row shows them on one line,
    // so a multi-line title never overflows the card.
    readonly property string oneLineTitle: (item.title ?? "").replace(/\s+/g, " ").trim()
    readonly property string ageLabel: item.wakeLabel ? item.wakeLabel : relativeAge(item.timeAt ?? item.updatedAt, ageNow)
    // Line 2: "project · branch", either alone when the other is missing.
    readonly property string branchName: item.branch ?? ""
    // On a line shared with a plugin's mark there is room for one of them: the
    // branch, as the project also has its icon.
    readonly property string detailProject: projectInDetail && !(markBelow && branchName.length > 0) ? projectName : ""
    readonly property bool hasDetail: detailProject.length > 0 || branchName.length > 0
    // How much larger the system asks for text to be drawn. The theme's sizes
    // leave it out, as text grows by it on its own.
    property real systemTextScale: Qt.styleHints.accessibility.fontScale
    // Too narrow, for the size of its text, to hold a plugin's mark beside the
    // title. Only the row's width and the text size say so, never the mark,
    // the state or the hover, so no change of those moves the mark. At the
    // normal size that is under 208px: the default list's rows are wider, the
    // narrowest list's are not.
    readonly property bool shortOfRoom: width > 0 && width < 16 * Theme.type.body.size * systemTextScale
    readonly property bool markBelow: shortOfRoom && lineMark.drawn
    // DIRECTION's 44px slot: two 20px actions and the gap between them.
    readonly property int slotWidth: Theme.icon.lg * 2 + Theme.space.xs
    // The slot holding only the age or the state: 28px, or the age's own
    // width where that is more (large text, "11mo"). It is measured while the
    // state shows too, so the title and the marks stay put when a thread
    // starts or stops.
    readonly property int restingSlotWidth: Math.max(Theme.icon.lg + Theme.space.sm, Math.ceil(ageText.implicitWidth))

    function relativeAge(iso, now) {
        if (!iso) {
            return "";
        }
        const seconds = Math.max(0, (now - Date.parse(iso)) / 1000);
        if (seconds < 60) {
            return qsTr("now");
        }
        if (seconds < 3600) {
            return qsTr("%1m").arg(Math.floor(seconds / 60));
        }
        if (seconds < 86400) {
            return qsTr("%1h").arg(Math.floor(seconds / 3600));
        }
        if (seconds < 86400 * 30) {
            return qsTr("%1d").arg(Math.floor(seconds / 86400));
        }
        return qsTr("%1mo").arg(Math.floor(seconds / (86400 * 30)));
    }

    Timer {
        id: ageRefreshTimer
        objectName: "ageRefreshTimer"

        interval: 60000
        repeat: true
        // A pooled row shown again has another thread, or an old clock.
        triggeredOnStart: true
        running: row.visible && !row.item.wakeLabel
        onTriggered: row.ageNow = Date.now()
    }

    function requestSnooze(button) {
        const p = button.mapToItem(null, 0, button.height);
        row.snoozeRequested(p.x, p.y);
    }

    // Two lines and their padding (52 at the default type), or one sidebar
    // row's height, which large text outgrows.
    // TODO(hal-c2/ljos-ui#1303): follow macOS NSTableViewDefaultSizeMode (24 / 28 / 32) once exposed.
    implicitHeight: slim && !markBelow ? Math.max(Theme.control.md, Theme.type.body.lineHeight + Theme.space.xs) : Theme.space.sm * 2 + Theme.type.body.lineHeight + Theme.space.xxs + Theme.type.meta.lineHeight
    clip: swiped > 0
    Accessible.role: Accessible.ListItem
    Accessible.name: item.title
    // The open thread, as a page a navigation is on.
    Accessible.current: row.active
    Accessible.description: [statusWord, unsentDraft ? qsTr("Unsent draft") : "", projectName, branchName].filter(part => part.length > 0).join(", ")
    // The keyboard opens a row from the Sidebar's list (Enter at its cursor).
    Accessible.onPressAction: row.activated()
    // A pooled delegate (the list reuses them) is hidden but stays a child of
    // the list; without this a screen reader reads it with the live rows.
    Accessible.ignored: !row.visible

    Rectangle {
        id: rowBackground
        objectName: "rowBackground"
        anchors.fill: parent
        radius: 6
        // Fade alpha without interpolating through black on light themes.
        readonly property color hoverColor: Theme.palette.color("sidebarRowHover", "#1c1c21")
        color: row.highlighted ? (row.windowActive ? row.selectedBackground : row.unemphasizedSelectedBackground) : Qt.alpha(hoverColor, hover.hovered ? hoverColor.a : 0)
        border.width: row.focused ? 1 : 0
        border.color: row.focusColor
    }

    Rectangle {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.topMargin: Theme.space.sm
        anchors.bottomMargin: Theme.space.sm
        width: Theme.space.xxs
        radius: Theme.radiusPill
        color: row.indicatorColor
        visible: row.active && !row.emphasized && row.indicatorColor.a > 0
    }

    HoverHandler {
        id: hover
    }

    // Resting the pointer on a row previews the thread in a standard
    // tooltip: the status icon's word, the whole title, project, branch and
    // the latest activity. A hidden list (the phone's, under the thread a tap
    // opened) keeps its hover, so the row must be on screen too. The tip
    // stays in the row's column, under the row (above it when the window ends
    // first), so it covers the rows beside it for a moment and never the
    // thread beside the list. It never covers the row itself: a popup takes
    // the presses that land on it, so the row could not be clicked. It is
    // built only while the pointer rests here.
    readonly property ToolTip previewCard: previewLoader.item?.card ?? null

    Loader {
        id: previewLoader

        active: row.visible && hover.hovered && !slotHover.hovered && !row.draft && !!row.item.preview
        sourceComponent: Item {
            readonly property alias card: card

            ToolTip {
                id: card

                objectName: "rowPreview"
                parent: row
                x: 0
                // Read when it opens: the row stays put while it is hovered.
                y: {
                    const below = row.height + Theme.space.xxs;
                    const room = row.Window.window ? row.Window.height : Number.MAX_VALUE;
                    return row.mapToItem(null, 0, below).y + height <= room ? below : -height - Theme.space.xxs;
                }
                // Wraps rather than reach past the column.
                width: Math.min(implicitWidth, row.width)
                visible: true
                delay: 600
                text: {
                    const preview = row.item.preview;
                    if (!preview) {
                        return "";
                    }
                    return [row.statusWord, row.oneLineTitle, preview.project, preview.branch, preview.activity].filter(line => !!line).join("\n");
                }
            }
            ShellToolTip {
                tip: card
            }
        }
    }

    DropArea {
        anchors.fill: parent
        enabled: !row.draft
        keys: ["text/uri-list"]
        onDropped: drop => {
            if (drop.hasUrls) {
                row.filesDropped(drop.urls);
                drop.accept(Qt.CopyAction);
            }
        }
    }

    TapHandler {
        acceptedButtons: Qt.LeftButton
        onTapped: {
            if (row.swipeOpen) {
                row.swipeClosed();
            } else if (!row.draft && (point.modifiers & (Qt.ControlModifier | Qt.MetaModifier))) {
                row.selectionToggled();
            } else if (!row.draft && (point.modifiers & Qt.ShiftModifier)) {
                row.rangeSelected();
            } else {
                row.activated();
            }
        }
    }

    DragHandler {
        id: drag

        property bool cancelled: false

        target: null
        // A busy thread in the Working section stays where it is.
        enabled: !row.draft && !row.offline && row.section !== "working"
        acceptedDevices: row.touch ? PointerDevice.Mouse | PointerDevice.TouchPad : PointerDevice.AllDevices
        acceptedButtons: Qt.LeftButton
        onActiveChanged: {
            if (active) {
                cancelled = false;
            } else {
                row.dragEnded(!cancelled);
            }
        }
        onCanceled: cancelled = true
        onCentroidChanged: {
            if (active) {
                row.dragMoved(centroid.scenePosition.y);
            }
        }
    }

    // The menu opens on press, anywhere on the row. A
    // finger has no buttons to tell apart, so it would open the menu too.
    TapHandler {
        acceptedButtons: Qt.RightButton
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        gesturePolicy: TapHandler.WithinBounds
        onPressedChanged: {
            if (pressed) {
                row.menuRequested(point.scenePosition.x, point.scenePosition.y);
            }
        }
    }

    TapHandler {
        enabled: row.touch
        acceptedDevices: PointerDevice.TouchScreen
        onLongPressed: row.menuRequested(point.scenePosition.x, point.scenePosition.y)
    }

    // Row actions never take focus: the keyboard cursor stays on the list
    // and reaches them through the context menu.
    // Drawn 20px wide with 4px between two, and pressed as far as halfway to
    // the next. Not a stop for Tab: the row takes the keys and opens the menu.
    component RowAction: ShellButton {
        subtle: true
        focusPolicy: Qt.NoFocus
        Accessible.focusable: false
        implicitHeight: Theme.icon.lg + 2 * Theme.space.xxs
        implicitWidth: Theme.icon.lg + 2 * Theme.space.xxs
        topInset: Theme.space.xxs
        bottomInset: Theme.space.xxs
        leftInset: Theme.space.xxs
        rightInset: Theme.space.xxs
        iconSize: Theme.icon.sm
        iconTint: row.emphasized ? row.selectedForeground : (hovered ? row.textColor : row.secondaryColor)
    }

    RowLayout {
        anchors.fill: parent
        transform: Translate {
            x: -row.swiped
        }
        anchors.leftMargin: Theme.space.sm
        anchors.rightMargin: Theme.space.xs
        spacing: Theme.space.sm

        // The project's mark; the project's colour is here and nowhere else
        // on the row.
        ProjectIcon {
            objectName: "projectMark"
            // Centred on the title's line, one or two lines alike.
            Layout.alignment: Qt.AlignTop
            Layout.topMargin: Math.round((row.height - lines.implicitHeight) / 2 + (Theme.type.body.lineHeight - size) / 2)
            implicitWidth: size
            implicitHeight: size
            // DIRECTION's 14px mark.
            size: Theme.icon.sm + Theme.space.xxs
            icon: row.projectIcon
            name: row.projectName
            defaultTint: row.accentColor
            emphasized: row.emphasized
            visible: row.markShown && kind.length > 0
        }

        ColumnLayout {
            id: lines
            Layout.fillWidth: true
            Layout.alignment: Qt.AlignVCenter
            spacing: Theme.space.xxs

            Text {
                id: cardTitle

                objectName: "cardTitle"
                Layout.fillWidth: true
                text: row.oneLineTitle
                color: row.emphasized ? row.selectedForeground : (row.recedes ? row.secondaryColor : row.textColor)
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
                lineHeight: Theme.type.body.lineHeight
                lineHeightMode: Text.FixedHeight
                verticalAlignment: Text.AlignVCenter
                elide: Text.ElideRight
                maximumLineCount: 1
                // The whole title, which the row's width cuts short; the
                // hover preview says it too, but only while built.
                Accessible.description: truncated ? text : ""
            }

            // "project · branch": the project keeps at most half the line,
            // the branch takes the rest and loses its middle. A plugin's mark
            // that found no room beside the title comes first, where the
            // actions of a hovered row do not push it.
            Item {
                id: detail

                // Where the text starts, and whether the mark leaves it enough
                // to say anything.
                readonly property real textX: row.markBelow ? lineMark.width + Theme.space.sm : 0
                readonly property bool textShown: !row.slim && (!row.markBelow || width - textX >= 2 * Theme.type.meta.size)

                objectName: "rowDetail"
                Layout.fillWidth: true
                implicitHeight: Theme.type.meta.lineHeight
                visible: !row.slim && row.hasDetail || row.markBelow

                PluginMark {
                    id: lineMark

                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.min(implicitWidth, parent.width)
                    wanted: row.shortOfRoom
                }

                Text {
                    id: projectText
                    objectName: "rowDetailProject"
                    x: detail.textX
                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.min(implicitWidth, row.branchName.length > 0 ? parent.width / 2 : parent.width - x)
                    visible: detail.textShown && row.detailProject.length > 0
                    text: row.detailProject
                    color: row.emphasized ? row.selectedForeground : row.projectColor
                    font.pixelSize: Theme.type.meta.size
                    elide: Text.ElideRight
                }

                Text {
                    id: detailSeparator
                    anchors.left: projectText.visible ? projectText.right : projectText.left
                    anchors.verticalCenter: parent.verticalCenter
                    visible: projectText.visible && row.branchName.length > 0
                    width: visible ? implicitWidth : 0
                    text: " · "
                    color: row.emphasized ? row.selectedForeground : row.tertiaryColor
                    font.pixelSize: Theme.type.meta.size
                }

                Text {
                    objectName: "rowDetailBranch"
                    anchors.left: detailSeparator.right
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    visible: detail.textShown && row.branchName.length > 0
                    text: row.branchName
                    color: row.emphasized ? row.selectedForeground : row.branchColor
                    font.pixelSize: Theme.type.meta.size
                    elide: Text.ElideMiddle
                }
            }
        }

        PluginMark {
            Layout.alignment: Qt.AlignVCenter
            wanted: !row.shortOfRoom
        }

        ShellIcon {
            objectName: "unsentDraftMark"
            Layout.alignment: Qt.AlignVCenter
            visible: row.unsentDraft
            name: "pencil"
            size: Theme.icon.sm
            color: row.emphasized ? row.selectedForeground : row.secondaryColor
            Accessible.role: Accessible.Graphic
            Accessible.name: qsTr("Unsent draft")
        }

        // The status slot: one thing at a time. It takes DIRECTION's 44px
        // for the actions and the jump key, which the pointer or a key
        // brings; the age and the state share one width, so a thread changing
        // state moves nothing, and the title gets the rest. Both sit on the
        // title's line, as the project's mark does.
        Item {
            id: statusSlot

            readonly property real titleCenter: lines.y + cardTitle.y + cardTitle.height / 2

            objectName: "statusSlot"
            // The discard action takes a third place beside the two.
            implicitWidth: row.slot === "age" || row.slot === "status" ? row.restingSlotWidth
                : row.slot === "actions" && row.unsentDraft ? row.slotWidth + Theme.icon.lg + Theme.space.xs : row.slotWidth
            Layout.fillHeight: true

            // Over the actions their own tooltips speak, not the preview.
            HoverHandler {
                id: slotHover
            }

            Row {
                anchors.right: parent.right
                anchors.rightMargin: -Theme.space.xxs
                anchors.verticalCenter: parent.verticalCenter
                visible: row.slot === "actions"

                RowAction {
                    visible: row.unsentDraft
                    iconName: "x"
                    objectName: "discardDraftAction"
                    Accessible.name: qsTr("Discard draft")
                    toolTip: qsTr("Discard draft")
                    onClicked: row.discardDraftRequested()
                }

                // Built only for pinned rows, so the hundreds of others pay nothing.
                Loader {
                    active: row.pinned && !row.offline && row.showActions
                    visible: active
                    sourceComponent: RowAction {
                        objectName: "unpinAction"
                        iconName: "pin-off"
                        Accessible.name: qsTr("Unpin thread")
                        onClicked: row.unpinRequested()
                    }
                }

                RowAction {
                    id: snoozeButton

                    visible: !row.pinned && row.canSnooze
                    iconName: "clock"
                    objectName: "snoozeAction"
                    Accessible.name: qsTr("Snooze")
                    onClicked: row.requestSnooze(snoozeButton)
                }

                RowAction {
                    visible: row.canSettle
                    iconName: "check"
                    objectName: "settleAction"
                    Accessible.name: qsTr("Settle")
                    onClicked: row.settleRequested()
                }

                RowAction {
                    visible: row.section === "snoozed" && !row.offline
                    iconName: "alarm-clock-off"
                    objectName: "wakeAction"
                    Accessible.name: qsTr("Wake")
                    toolTip: row.item.wakeDescription ? qsTr("Wakes %1").arg(row.item.wakeDescription) : ""
                    onClicked: row.unsnoozeRequested()
                }

                RowAction {
                    visible: row.section === "settled" && !row.offline
                    iconName: "undo-2"
                    objectName: "unsettleAction"
                    Accessible.name: qsTr("Un-settle")
                    onClicked: row.unsettleRequested()
                }
            }

            Rectangle {
                objectName: "jumpHint"
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                visible: row.slot === "jump"
                width: Math.min(parent.width, jumpText.implicitWidth + Theme.space.md)
                height: Theme.icon.lg
                radius: Theme.radiusPill
                color: Theme.palette.color("surfaceOverlay", "#18181b")
                border.width: 1
                border.color: Theme.palette.color("border", "#27272a")

                Text {
                    id: jumpText

                    anchors.centerIn: parent
                    text: row.jumpLabel
                    color: row.textColor
                    font.pixelSize: Theme.type.caption.size
                    font.weight: Font.Medium
                }
            }

            // A woke row's alarm acknowledges the wake when clicked.
            RowAction {
                objectName: "wokeDismiss"
                anchors.right: parent.right
                anchors.rightMargin: -Theme.space.xxs
                y: Math.round(statusSlot.titleCenter - height / 2)
                visible: row.slot === "status" && row.threadState === "woke"
                iconName: "alarm-clock"
                iconTint: row.emphasized ? row.selectedForeground : Theme.palette.color("warningForeground", "#f59e0b")
                toolTip: qsTr("Dismiss woke")
                Accessible.name: qsTr("Dismiss woke")
                onClicked: row.wokeDismissed()
            }

            StatusIcon {
                objectName: "statusIcon"
                Accessible.ignored: false
                Accessible.role: Accessible.Indicator
                Accessible.name: row.spokenStatus
                anchors.right: parent.right
                anchors.rightMargin: (Theme.icon.lg - size) / 2
                y: Math.round(statusSlot.titleCenter - height / 2)
                visible: row.slot === "status" && row.threadState !== "woke"
                agentState: row.threadState
                listRow: row.listRow
                color: row.emphasized ? row.selectedForeground : AgentState.color(row.threadState)
            }

            // Never elided: the title gives way to it.
            Text {
                id: ageText
                objectName: "rowAge"
                anchors.right: parent.right
                y: lines.y + cardTitle.y + cardTitle.baselineOffset - baselineOffset
                visible: row.slot === "age"
                text: row.ageLabel
                color: row.emphasized ? row.selectedForeground : row.tertiaryColor
                font.pixelSize: Theme.type.meta.size
            }
        }
    }

    Loader {
        id: swipeLoader

        anchors.fill: parent
        active: row.canSwipe
        sourceComponent: RowSwipe {
            open: row.swipeOpen
            atRest: row.listAtRest
            primary: row.swipeAction
            snoozes: row.item.canSnooze === true
            onOpened: row.swipeOpened()
            onClosed: row.swipeClosed()
            onPrimaryChosen: row.swipeAction.run()
            onSnoozeChosen: (windowX, windowY) => row.snoozeRequested(windowX, windowY)
        }
    }

    // The mark of a thread an MC plugin started, while the plugin runs; made
    // only for such threads, in the one of its two places that is `wanted`.
    component PluginMark: Loader {
        property bool wanted: true
        // Whether the plugin drew a mark; not item.visible, which is false
        // while this Loader is hidden.
        readonly property bool drawn: item !== null && item.item !== null

        implicitWidth: drawn ? item.implicitWidth : 0
        implicitHeight: drawn ? item.implicitHeight : 0
        active: wanted && !!row.item.plugin
        visible: drawn
        sourceComponent: PluginThreadPart {
            objectName: "pluginRowMark"
            thread: row.item.plugin ? { id: row.item.threadId, title: row.item.title, environmentId: row.item.environmentId, plugin: row.item.plugin } : null
        }
    }
}
