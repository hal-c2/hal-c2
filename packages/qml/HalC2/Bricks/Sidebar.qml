import QtQuick
import QtQuick.Dialogs
import QtQuick.Layouts
import HalC2.Shell

// The thread sidebar, rendered from the view model the native shell publishes
// under Shell.state.sidebar (see packages/contracts/src/shell.ts). Every
// click is dispatched as a shell action; nothing here talks to the server.
Rectangle {
    id: sidebar

    // Local extensions may filter or order rows without replacing the row controls.
    property var model: Shell.state.sidebar ?? null
    // A rice that puts project scope and the app's places elsewhere (an icon
    // rail, say) turns these off so the brick is just the thread list.
    property bool showScope: true
    // The brand band ("HAL-C2" plus the collapse toggle) is shown above the
    // sidebar; a rice with its own title bar leaves it off.
    // When frameless it doubles as the window's drag handle.
    property bool showBrand: false
    // Without the brand band, the stage ("Dev", "Nightly") is a pill at the
    // top; a shell that marks the stage itself turns it off.
    property bool showStage: true
    // An empty list offers to add a project; a shell that says elsewhere
    // where projects come from (a phone's, added on the MC's machine) turns
    // it off.
    property bool offersAddProject: true
    // A list that may be under a finger (a phone's, a tablet's): a finger
    // dragging a row scrolls the list instead of arranging the row, sideways
    // uncovers the row's actions, and its long press opens the row's menu,
    // which holds every row action and Move up and Move down. A mouse or
    // trackpad arranges rows as ever.
    property bool touchRows: false
    // How the rows draw (LayoutController's sidebarMode): "full" two-line
    // rows, "slim" one line each (the slim setting a shell may pick), or
    // "rail", a column of icons whose expand button shows the full list.
    property string density: Shell.state.layout?.sidebarMode ?? "full"
    readonly property bool rail: density === "rail"
    // The build the MC is (StageController): {label, artwork, pill}.
    readonly property var stage: Shell.state.stage ?? null
    property Window window: null
    // macOS: the list's top lies under the title bar (DefaultLayout.titleBand),
    // whose traffic lights cover its first `leadingInset` across and
    // `topInset` down. The brand band starts clear of them and is the
    // window's drag handle; without it, the list starts under them.
    property bool titleBand: false
    property real leadingInset: 0
    property real topInset: 0
    readonly property var projects: model ? model.projects : []
    // The new thread buttons start in the project the list is scoped to; else,
    // with several projects, they ask which one (DraftController) unless Shift
    // is held, which starts it in the current project.
    readonly property string newThreadHint: projects.length > 1 ? qsTr("New thread\nNew thread in current project: Shift+click") : qsTr("New thread")
    function newThread() {
        const scope = model ? model.scopeProjectKey : null;
        Shell.dispatch("thread.new", scope ? {
            projectKey: scope
        } : {
            ask: true
        });
    }
    readonly property var projectNames: {
        const names = {};
        for (const project of projects) {
            names[project.key] = project.displayName;
        }
        return names;
    }
    // Each logical project's icon, drawn on its thread rows.
    readonly property var projectIcons: {
        const icons = {};
        for (const project of projects) {
            icons[project.key] = Shell.state.projectIcons?.[project.environmentId + ":" + project.projectId] ?? null;
        }
        return icons;
    }
    // What tells same-named projects apart in the scope menu: the nearest
    // folders above each root that differ (`work` against `tmp`), or the
    // environment when the roots are the same. Unique names get none.
    readonly property var projectDetails: {
        const byName = {};
        for (const project of projects) {
            (byName[project.displayName] = byName[project.displayName] ?? []).push(project);
        }
        const details = {};
        for (const name in byName) {
            const same = byName[name];
            if (same.length < 2) {
                continue;
            }
            const parents = same.map(project => (project.workspaceRoot ?? "").replace(/[\\/]+$/, "").split(/[\\/]/).slice(0, -1));
            let depth = 1;
            const tail = (parts, n) => parts.slice(-n).join("/");
            while (depth < 12 && new Set(parents.map(parts => tail(parts, depth))).size < same.length && parents.some(parts => parts.length > depth)) {
                ++depth;
            }
            const distinct = new Set(parents.map(parts => tail(parts, depth))).size === same.length;
            same.forEach((project, index) => {
                details[project.key] = distinct ? tail(parents[index], depth) : project.environmentId ?? "";
            });
        }
        return details;
    }
    readonly property string scopeLabel: {
        if (!model || model.scopeProjectKey === null) {
            return qsTr("All projects");
        }
        return projectNames[model.scopeProjectKey] ?? qsTr("All projects");
    }
    property var collapsed: ({})
    readonly property var rows: buildRows(model, collapsed)
    readonly property color foreground: Theme.palette.color("sidebarForeground", "#e4e4e7")
    readonly property color muted: Theme.palette.color("sidebarMutedForeground", "#8b8b93")
    readonly property color hairline: Theme.palette.color("sidebarBorder", "#27272a")

    // Update rows in place so live publications keep hover, focus and scroll.
    ListModel {
        id: rowModel
        dynamicRoles: true
    }

    // A local folder is picked here; without local folders the command palette asks.
    function addProject() {
        if (Shell.localFolderImportEnabled && (model?.localFolders ?? false)) {
            addProjectDialog.open();
        } else {
            Shell.dispatch("project.add");
        }
    }

    function syncRows() {
        for (let index = 0; index < rows.length; ++index) {
            const data = rows[index];
            const key = data.rowKey ?? data.kind;
            let existing = index;
            while (existing < rowModel.count && rowModel.get(existing).stableKey !== key) {
                existing += 1;
            }
            if (existing === rowModel.count) {
                rowModel.insert(index, {
                    stableKey: key,
                    rowData: data
                });
            } else {
                if (existing !== index) {
                    rowModel.move(existing, index, 1);
                }
                rowModel.setProperty(index, "rowData", data);
            }
        }
        if (rowModel.count > rows.length) {
            rowModel.remove(rows.length, rowModel.count - rows.length);
        }
    }

    // The open thread, however it was opened (search, palette, a link), is
    // brought into view once its row is in the list.
    readonly property string activeKey: model ? (model.activeThreadKey ?? "") : ""
    onActiveKeyChanged: Qt.callLater(() => list.revealActive())
    // Rows change height when the window crosses a density breakpoint, which
    // leaves the old pixel offset pointing at other rows: keep the open
    // thread in view instead (the keyboard cursor stays where it was).
    onDensityChanged: Qt.callLater(() => list.anchorActive())

    onRowsChanged: {
        syncRows();
        list.keepCursor();
    }
    Component.onCompleted: syncRows()

    // LayoutController's default, 256 or 296 in a monospace interface, and
    // the rail's 48, for a shell that sizes the list by its implicit width.
    // Settings keep the full width: a shell sizes its sections by it. Under
    // 1100 (LayoutController's kSlimBelow) a monospace list keeps 272: such a
    // shell has no sheet to put a right panel in, and at 1000 a 296 list
    // leaves no room for the thread's 360 and the panel's beside it.
    implicitWidth: rail && Shell.state.route?.kind !== "settings" ? Theme.control.lg + Theme.space.lg : !Theme.monospace ? 256 : Window.width > 0 && Window.width < 1100 ? 272 : 296
    // The narrowest a layout shows it (LayoutController's kSidebarMinWidth).
    readonly property int minimumWidth: 208
    color: Theme.palette.color("sidebar", "#0a0a0a")
    // Content keeps its width while the shell animates ours.
    clip: true

    function toggleSection(key) {
        const next = Object.assign({}, collapsed);
        // The Working section starts folded, the shelves open.
        next[key] = key === "working" ? !(next[key] ?? true) : !next[key];
        collapsed = next;
    }

    function buildRows(state, folded) {
        if (!state) {
            return [];
        }
        const out = [];
        for (const draft of state.drafts) {
            out.push({
                kind: "draft",
                section: "draft",
                rowKey: "draft:" + draft.draftId,
                item: draft
            });
        }
        if (state.mode === "tree") {
            return out.concat(buildTreeRows(state.tree));
        }
        for (const item of state.pinned) {
            out.push({
                kind: "thread",
                section: "pinned",
                rowKey: item.key,
                item: item
            });
        }
        if (state.pinned.length > 0 && state.active.length > 0) {
            out.push({
                kind: "divider"
            });
        }
        for (const item of state.active) {
            out.push({
                kind: "thread",
                section: "active",
                rowKey: item.key,
                item: item
            });
        }
        // `cards` keeps the rows full size, as the Working section's are.
        const section = (key, label, items, open, cards) => {
            if (items.length === 0) {
                return;
            }
            out.push({
                kind: "header",
                key: key,
                rowKey: "header:" + key,
                label: label,
                count: items.length,
                open: open
            });
            for (const item of items) {
                // A folded shelf still shows the open thread.
                if (!open && item.key !== state.activeThreadKey) {
                    continue;
                }
                out.push({
                    kind: cards ? "thread" : "slim",
                    section: key,
                    rowKey: item.key,
                    item: item
                });
            }
        };
        // Busy threads, folded away until opened.
        section("working", qsTr("Working"), state.working ?? [], folded.working === false, true);
        section("snoozed", qsTr("Snoozed"), state.snoozed, !folded.snoozed, false);
        section("settled", qsTr("Settled"), state.settled, !folded.settled, false);
        // The settled shelf lists a page at a time; this row lists the next.
        const hidden = state.settledTotal - state.settled.length;
        if (!folded.settled && hidden > 0) {
            out.push({
                kind: "more",
                rowKey: "more:settled",
                label: qsTr("Show %1 more").arg(Math.min(hidden, state.settledPage ?? hidden))
            });
        }
        return out;
    }

    // The legacy tree (`sidebar.tree`): each project, then the threads it
    // shows, then "Show more" or "Show less" when it has more than it shows.
    function buildTreeRows(projects) {
        const out = [];
        for (const project of projects) {
            out.push({
                kind: "project",
                rowKey: "project:" + project.key,
                item: project
            });
            for (const item of project.threads) {
                out.push({
                    kind: "thread",
                    section: item.section,
                    rowKey: item.key,
                    item: item
                });
            }
            if (project.more !== null) {
                out.push({
                    kind: "more",
                    rowKey: "more:" + project.key,
                    label: project.more === "more" ? qsTr("Show more") : qsTr("Show less"),
                    action: project.more === "more" ? "sidebar.project.more" : "sidebar.project.less",
                    payload: {
                        projectKey: project.key
                    }
                });
            }
        }
        return out;
    }

    // The rail: the way back to the full list, then search, a new thread and
    // settings, for a window too narrow for the list beside the thread.
    ColumnLayout {
        objectName: "sidebarRail"
        anchors.fill: parent
        anchors.topMargin: Theme.space.sm + sidebar.topInset
        anchors.bottomMargin: Theme.space.sm
        spacing: Theme.space.xs
        visible: sidebar.rail

        RailButton {
            objectName: "railExpand"
            iconName: "panel-left-open"
            toolTip: qsTr("Show thread list")
            Accessible.name: qsTr("Show thread list")
            onClicked: Shell.dispatch("sidebar.toggle")
        }

        RailButton {
            objectName: "railSearch"
            visible: sidebar.showScope
            iconName: "search"
            toolTip: qsTr("Search")
            Accessible.name: qsTr("Search")
            onClicked: PaletteModel.show()
        }

        RailButton {
            objectName: "railNewThread"
            visible: sidebar.showScope
            iconName: "square-pen"
            toolTip: sidebar.newThreadHint
            Accessible.name: qsTr("New thread")
            onClicked: sidebar.newThread()
        }

        RailButton {
            objectName: "railSettings"
            iconName: "settings"
            toolTip: qsTr("Settings")
            Accessible.name: qsTr("Settings")
            onClicked: Shell.dispatch("settings.open")
        }

        Item {
            Layout.fillHeight: true
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.leftMargin: Math.min(0, sidebar.width - sidebar.minimumWidth)
        anchors.topMargin: sidebar.showBrand ? 0 : sidebar.topInset
        spacing: 0
        visible: !sidebar.rail

        // Brand band: sidebar toggle and wordmark.
        Item {
            Layout.fillWidth: true
            Layout.preferredHeight: Theme.control.lg + Theme.space.lg + Theme.space.xs
            visible: sidebar.showBrand

            // A Nightly MC marks the band (StageController): a night sky, or
            // a pill by the wordmark, as Environment identification says. A
            // development shell's artwork is "DEV" in the wordmark.
            Rectangle {
                objectName: "stageArtwork"
                anchors.fill: parent
                visible: sidebar.stage !== null && sidebar.stage.artwork === "nightly"
                gradient: Gradient {
                    orientation: Gradient.Horizontal
                    GradientStop { position: 0; color: "#121a33" }
                    GradientStop { position: 0.5; color: "#1b1746" }
                    GradientStop { position: 1; color: "#2a1a5e" }
                }

                Repeater {
                    model: parent.visible ? [[14, 10, 0.85], [38, 22, 0.55], [58, 8, 0.7], [84, 16, 0.5], [104, 7, 0.8], [126, 20, 0.55], [148, 11, 0.7], [170, 24, 0.5], [192, 9, 0.8], [214, 18, 0.55], [236, 8, 0.7]] : []

                    delegate: Rectangle {
                        required property var modelData

                        x: modelData[0]
                        y: modelData[1] + 8
                        width: 2
                        height: 2
                        radius: Theme.radiusPill
                        color: Qt.rgba(1, 1, 1, modelData[2])
                    }
                }
            }

            DragHandler {
                enabled: sidebar.window !== null && (Theme.frameless || sidebar.titleBand)
                target: null
                grabPermissions: PointerHandler.CanTakeOverFromAnything
                onActiveChanged: if (active)
                    sidebar.window.startSystemMove()
            }

            ShellButton {
                id: hideToggle

                objectName: "sidebarHideToggle"
                x: Math.max(Theme.space.md, sidebar.leadingInset)
                y: Theme.space.md
                subtle: true
                implicitHeight: Theme.control.md
                iconName: "panel-left-close"
                iconSize: Theme.icon.md
                iconTint: sidebar.muted
                Accessible.name: qsTr("Hide sidebar")
                onClicked: Shell.dispatch("sidebar.toggle")
            }

            HalC2Wordmark {
                id: wordmark

                x: hideToggle.x + Theme.control.md + Theme.space.md
                size: Theme.type.caption.size
                dev: sidebar.stage !== null && sidebar.stage.artwork === "dev"
                anchors.verticalCenter: parent.verticalCenter
                // Whole at larger text too: as large as the band has room for.
                transformOrigin: Item.Left
                scale: Math.min(1, (Math.max(sidebar.width, sidebar.minimumWidth) - x - Theme.space.sm) / implicitWidth)
            }

            StagePill {
                objectName: "stagePill"
                visible: sidebar.stage !== null && !!sidebar.stage.pill
                anchors.left: wordmark.right
                anchors.leftMargin: Theme.space.sm
                anchors.verticalCenter: parent.verticalCenter
            }
        }

        // A shell without the brand band still says which build it is: the
        // stage's pill above the list, unless the shell marks it itself.
        StagePill {
            objectName: "stageBadge"
            Layout.leftMargin: Theme.space.md
            Layout.topMargin: Theme.space.sm
            visible: sidebar.showStage && !sidebar.showBrand && sidebar.stage !== null && (!!sidebar.stage.artwork || !!sidebar.stage.pill)
        }

        // Search + new thread, scope + add project.
        ColumnLayout {
            Layout.fillWidth: true
            Layout.margins: Theme.space.sm
            spacing: Theme.space.xs
            visible: sidebar.showScope

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xs

                ShellButton {
                    Layout.fillWidth: true
                    implicitHeight: Theme.control.lg
                    subtle: true
                    leading: true
                    iconName: "search"
                    iconSize: Theme.icon.md
                    iconTint: sidebar.muted
                    tint: sidebar.foreground
                    objectName: "search"
                    text: qsTr("Search")
                    fontPixelSize: Theme.type.body.size
                    onClicked: PaletteModel.show()

                    background: Rectangle {
                        radius: Theme.radiusMd
                        color: parent.hovered || parent.down ? Theme.palette.color("sidebarRowHover", "#1c1c21") : Theme.palette.color("sidebarControlSurface", "#141416")
                        border.width: parent.visualFocus ? 1 : 0
                        border.color: Theme.palette.color("focus", "#3b82f6")
                    }
                }

                FrameButton {
                    iconName: "square-pen"
                    objectName: "newThread"
                    Accessible.name: qsTr("New thread")
                    toolTip: sidebar.newThreadHint
                    onClicked: sidebar.newThread()
                }

                FrameButton {
                    id: sidebarMenuButton

                    iconName: "ellipsis"
                    objectName: "sidebarMenuButton"
                    Accessible.name: qsTr("More")
                    toolTip: qsTr("More")
                    onClicked: sidebarMenu.open()

                    ShellMenu {
                        id: sidebarMenu
                        objectName: "sidebarMenu"

                        y: parent.height + Theme.space.xs

                        ShellMenuItem {
                            objectName: "spaceMenuItem"
                            iconName: "book"
                            text: qsTr("Space")
                            onTriggered: Shell.dispatch("space.open")
                        }

                        ShellMenuItem {
                            objectName: "flowsMenuItem"
                            iconName: "git-fork"
                            text: qsTr("Flows")
                            onTriggered: Shell.dispatch("flows.open")
                        }

                        ShellMenuItem {
                            objectName: "pullRequestsMenuItem"
                            iconName: "git-pull-request"
                            text: qsTr("Pull requests")
                            onTriggered: Shell.dispatch("pullRequests.open")
                        }

                        ShellMenuItem {
                            objectName: "usageMenuItem"
                            iconName: "chart-no-axes-column"
                            text: qsTr("Usage")
                            onTriggered: Shell.dispatch("usage.open")
                        }

                        ShellMenuSeparator {}

                        ShellMenuItem {
                            objectName: "addProjectMenuItem"
                            iconName: "folder-plus"
                            text: qsTr("Add project…")
                            onTriggered: sidebar.addProject()
                        }

                        ShellMenuItem {
                            objectName: "checkUpdatesMenuItem"
                            visible: Shell.state.desktopUpdate?.shown === true
                            enabled: Shell.state.desktopUpdate?.disabled !== true
                            iconName: "refresh-cw"
                            text: Shell.state.desktopUpdate?.label ?? qsTr("Check for updates")
                            onTriggered: Shell.dispatch("desktopUpdate.press")
                        }

                        ShellMenuItem {
                            objectName: "settingsMenuItem"
                            iconName: "settings"
                            text: qsTr("Settings…")
                            onTriggered: Shell.dispatch("settings.open")
                        }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xs

                ShellButton {
                    id: scopeButton

                    Layout.fillWidth: true
                    implicitHeight: Theme.control.lg
                    subtle: true
                    leading: true
                    chevron: true
                    chevronSize: Theme.icon.md
                    iconName: "folder"
                    iconSize: Theme.icon.md
                    iconTint: sidebar.muted
                    // Muted at full strength: dimmer, it falls below 4.5:1 on the sidebar.
                    tint: sidebar.muted
                    text: sidebar.scopeLabel
                    fontPixelSize: Theme.type.body.size
                    // Begins with what it shows, so speech control reaches it by that.
                    Accessible.name: qsTr("%1, project scope").arg(sidebar.scopeLabel)
                    onClicked: scopeMenu.open()

                    ShellMenu {
                        id: scopeMenu
                        objectName: "scopeMenu"

                        y: parent.height + Theme.space.xs
                        // As wide as its rows need (220–360), never narrower than the button.
                        width: Math.max(parent.width, implicitWidth)

                        ShellMenuItem {
                            text: qsTr("All projects")
                            current: sidebar.model !== null && sidebar.model.scopeProjectKey === null
                            onTriggered: Shell.dispatch("sidebar.scope", {
                                projectKey: null
                            })
                        }

                        Instantiator {
                            model: sidebar.projects

                            delegate: ShellMenuItem {
                                required property var modelData

                                // The most urgent state among the project's threads, as
                                // the thread's, so "Limited" is not read as the project's.
                                readonly property string statusWord: ({
                                        approval: qsTr("a thread needs approval"),
                                        input: qsTr("a thread needs an answer"),
                                        working: qsTr("a thread is working"),
                                        waiting: qsTr("a thread is waiting"),
                                        limited: qsTr("a thread hit a usage limit"),
                                        failed: qsTr("a thread failed")
                                    })[modelData.status] ?? ""

                                text: modelData.displayName
                                detail: [sidebar.projectDetails[modelData.key] ?? "", statusWord].filter(part => part.length > 0).join(" · ")
                                // A folder hint keeps the folder that differs (its start)
                                // and the state word (its end), as row branches do.
                                detailElide: Text.ElideMiddle
                                badge: Shell.state.projectIcons?.[modelData.environmentId + ":" + modelData.projectId] ?? null
                                badgeName: modelData.displayName
                                current: sidebar.model !== null && sidebar.model.scopeProjectKey === modelData.key
                                onTriggered: Shell.dispatch("sidebar.scope", {
                                    projectKey: modelData.key
                                })
                            }

                            onObjectAdded: (index, object) => scopeMenu.insertItem(index + 1, object)
                            onObjectRemoved: (index, object) => scopeMenu.removeItem(object)
                        }
                    }
                }

                // The tree's sort orders (SidebarController's options menu).
                FrameButton {
                    id: sidebarOptions

                    visible: sidebar.model?.mode === "tree"
                    iconName: "arrow-up-down"
                    objectName: "sidebarOptions"
                    Accessible.name: qsTr("Sidebar options")
                    onClicked: {
                        const p = sidebarOptions.mapToItem(null, 0, sidebarOptions.height);
                        Shell.dispatch("sidebar.options", {
                            x: p.x,
                            y: p.y
                        });
                    }
                }

                FrameButton {
                    iconName: "folder-plus"
                    objectName: "addProject"
                    Accessible.name: qsTr("Add project")
                    onClicked: sidebar.addProject()
                }

                FolderDialog {
                    id: addProjectDialog
                    objectName: "addProjectDialog"
                    title: qsTr("Add a project folder")
                    onAccepted: {
                        const path = Shell.localDirectoryPath(selectedFolder);
                        if (path.length > 0) {
                            Shell.dispatch("project.add", {
                                path: path
                            });
                        }
                    }
                }
            }
        }

        ListView {
            id: list
            objectName: "list"

            // The keyboard cursor, by row key so it survives the list being
            // rebuilt around it. Up/Down/Home/End move it over the rows that
            // can be acted on, Enter opens (or folds) the row, Menu or
            // Shift+F10 opens its context menu.
            property string cursorKey: ""
            readonly property int cursorIndex: sidebar.rows.findIndex(r => r.rowKey !== undefined && r.rowKey === list.cursorKey)
            // Where the cursor last was, so a row that goes (the last "Show
            // more", an archived thread) hands the cursor to the row that
            // takes its place, or the one before it at the end of the list.
            property int cursorAt: -1
            // The row a finger pulled open, by row key; scrolling closes it.
            property string swipedKey: ""
            onMovingChanged: {
                if (moving) {
                    swipedKey = "";
                }
            }
            onCursorIndexChanged: {
                if (cursorIndex >= 0) {
                    cursorAt = cursorIndex;
                }
            }

            function keepCursor() {
                const rows = sidebar.rows;
                if (cursorKey.length === 0 || rows.some(r => r.rowKey === cursorKey)) {
                    return;
                }
                let i = Math.max(0, Math.min(cursorAt, rows.length - 1));
                while (i < rows.length && rows[i].rowKey === undefined) {
                    ++i;
                }
                if (i === rows.length) {
                    i = Math.min(cursorAt, rows.length) - 1;
                    while (i >= 0 && rows[i].rowKey === undefined) {
                        --i;
                    }
                }
                cursorKey = i >= 0 ? rows[i].rowKey : "";
            }

            function moveCursor(delta) {
                let i = cursorIndex;
                do {
                    i += delta;
                    if (i < 0 || i >= sidebar.rows.length) {
                        return;
                    }
                } while (sidebar.rows[i].rowKey === undefined);
                cursorKey = sidebar.rows[i].rowKey;
                positionViewAtIndex(i, ListView.Contain);
            }

            function moveCursorToEdge(delta) {
                const rows = sidebar.rows;
                for (let i = delta > 0 ? 0 : rows.length - 1; i >= 0 && i < rows.length; i += delta) {
                    if (rows[i].rowKey !== undefined) {
                        cursorKey = rows[i].rowKey;
                        positionViewAtIndex(i, ListView.Contain);
                        return;
                    }
                }
            }

            function activeIndex() {
                return sidebar.rows.findIndex(r => r.rowKey !== undefined && r.kind !== "draft" && r.rowKey === sidebar.activeKey);
            }

            function revealActive() {
                const i = activeIndex();
                if (i >= 0) {
                    cursorKey = sidebar.rows[i].rowKey;
                    anchorActive();
                }
            }

            // A list with no height yet (the app starts on a thread, or the
            // sidebar opens) has no view to bring the row into.
            readonly property bool laidOut: height > 0
            onLaidOutChanged: {
                if (laidOut) {
                    Qt.callLater(() => list.anchorActive());
                }
            }

            function anchorActive() {
                const i = activeIndex();
                if (i >= 0 && laidOut) {
                    // Lay the resized rows out first, or the index maps to old heights.
                    forceLayout();
                    positionViewAtIndex(i, ListView.Contain);
                }
            }

            function settleCursor() {
                if (cursorIndex >= 0) {
                    return;
                }
                const current = sidebar.rows.find(r => r.rowKey !== undefined && sidebar.model !== null && (r.kind === "draft" ? r.item.draftId === sidebar.model.activeDraftId : r.item !== undefined && r.item.key === sidebar.model.activeThreadKey));
                const first = current ?? sidebar.rows.find(r => r.rowKey !== undefined);
                cursorKey = first ? first.rowKey : "";
            }

            function activateCursor() {
                const row = sidebar.rows[cursorIndex];
                if (!row) {
                    return;
                }
                switch (row.kind) {
                case "header":
                    sidebar.toggleSection(row.key);
                    break;
                case "project":
                    Shell.dispatch("sidebar.project.fold", {
                        projectKey: row.item.key
                    });
                    break;
                case "more":
                    Shell.dispatch(row.action ?? "sidebar.more", row.payload ?? {});
                    break;
                case "draft":
                    Shell.dispatch("draft.open", {
                        draftId: row.item.draftId
                    });
                    break;
                default:
                    Shell.dispatch("thread.open", {
                        key: row.item.key
                    });
                }
            }

            // A row being dragged, and where it would land: before the row
            // `dropBeforeKey` of `dropSection` (at its end without one).
            property string dragKey: ""
            property string dropSection: ""
            property var dropBeforeKey: null
            property real dropLineY: -1

            function sectionKeys(section) {
                return sidebar.model ? (sidebar.model[section] ?? []).map(item => item.key) : [];
            }

            function trackDrop(key, windowY) {
                // The tree orders threads itself; only its projects move (trackProjectDrop).
                if (sidebar.model?.mode === "tree") {
                    return;
                }
                dragKey = key;
                const y = mapFromItem(null, 0, windowY).y;
                const index = indexAt(width / 2, y + contentY);
                const row = index >= 0 ? sidebar.rows[index] : undefined;
                const item = index >= 0 ? itemAtIndex(index) : null;
                dropSection = "";
                dropBeforeKey = null;
                dropLineY = -1;
                if (!row || !item) {
                    return;
                }
                const top = item.y - contentY;
                const upper = y < top + item.height / 2;
                if (row.kind === "header") {
                    dropSection = row.key;
                    dropLineY = top + item.height;
                } else if (row.kind === "divider") {
                    dropSection = "active";
                    dropBeforeKey = sectionKeys("active")[0] ?? null;
                    dropLineY = top + item.height;
                } else if (row.kind === "thread" || row.kind === "slim") {
                    const keys = sectionKeys(row.section);
                    const at = keys.indexOf(row.item.key);
                    // With nothing pinned, the top edge of the list pins.
                    if (row.section === "active" && at === 0 && sectionKeys("pinned").length === 0 && y < top + 12) {
                        dropSection = "pinned";
                        dropLineY = top;
                        return;
                    }
                    dropSection = row.section;
                    dropBeforeKey = upper ? row.item.key : (keys[at + 1] ?? null);
                    dropLineY = upper ? top : top + item.height;
                }
                if (!dropLands()) {
                    dropSection = "";
                    dropBeforeKey = null;
                    dropLineY = -1;
                }
            }

            // Nothing lands in the Working section, and while it is on the
            // inbox keeps the order threads came back in.
            function dropLands() {
                if (dropSection === "working") {
                    return false;
                }
                return !(dropSection === "active" && sidebar.model?.workingShelf && sectionKeys("active").includes(dragKey));
            }

            // A project of the tree being dragged, and the one it would land on.
            property string dragProjectKey: ""
            property string dropProjectKey: ""

            function trackProjectDrop(key, windowY) {
                dragProjectKey = key;
                const y = mapFromItem(null, 0, windowY).y;
                const index = indexAt(width / 2, y + contentY);
                const row = index >= 0 ? sidebar.rows[index] : undefined;
                const item = index >= 0 ? itemAtIndex(index) : null;
                dropProjectKey = "";
                dropLineY = -1;
                if (!row || !item || row.item === undefined) {
                    return;
                }
                const target = row.kind === "project" ? row.item.key : row.item.projectKey;
                if (target === undefined || target === key) {
                    return;
                }
                const at = sidebar.rows.findIndex(r => r.kind === "project" && r.item.key === target);
                const from = sidebar.rows.findIndex(r => r.kind === "project" && r.item.key === key);
                const head = itemAtIndex(at);
                dropProjectKey = target;
                // Dragged up it lands above the target, down below it (sidebar::reorderProjects).
                dropLineY = head === null ? -1 : from > at ? head.y - contentY : item.y - contentY + item.height;
            }

            function finishProjectDrop(dropped) {
                if (dropped && dragProjectKey.length > 0 && dropProjectKey.length > 0) {
                    Shell.dispatch("sidebar.project.drop", {
                        projectKey: dragProjectKey,
                        targetKey: dropProjectKey
                    });
                }
                dragProjectKey = "";
                dropProjectKey = "";
                dropLineY = -1;
            }

            function finishDrop(dropped) {
                if (dropped && dragKey.length > 0 && dropSection.length > 0 && dropBeforeKey !== dragKey) {
                    Shell.dispatch("thread.drop", {
                        key: dragKey,
                        section: dropSection,
                        beforeKey: dropBeforeKey
                    });
                }
                dragKey = "";
                dropSection = "";
                dropBeforeKey = null;
                dropLineY = -1;
            }

            // While the list goes on past an edge, a hairline marks that edge;
            // the rows under it keep their ink and are clipped clean.
            component ListEdge: Rectangle {
                id: edge

                required property bool atTop

                parent: list
                anchors.left: parent.left
                anchors.right: parent.right
                y: edge.atTop ? 0 : list.height - height
                height: 1
                z: 2
                color: sidebar.hairline
            }
            ListEdge {
                objectName: "listTopEdge"
                atTop: true
                visible: !list.atYBeginning
            }
            ListEdge {
                objectName: "listBottomEdge"
                atTop: false
                visible: !list.atYEnd
            }

            // Where the dragged row would land.
            Rectangle {
                objectName: "dropLine"
                parent: list
                visible: list.dropLineY >= 0
                x: Theme.space.xs
                y: list.dropLineY - 1
                width: list.width - Theme.space.sm
                height: Theme.space.xxs
                radius: Theme.radiusPill
                color: Theme.palette.color("focus", "#3b82f6")
            }

            function menuAtCursor() {
                const row = sidebar.rows[cursorIndex];
                const item = itemAtIndex(cursorIndex);
                if (!row || !item || row.kind === "header" || row.kind === "more") {
                    return;
                }
                const p = item.mapToItem(null, item.width / 2, item.height / 2);
                if (row.kind === "project") {
                    Shell.dispatch("sidebar.project.menu", {
                        projectKey: row.item.key,
                        x: p.x,
                        y: p.y
                    });
                    return;
                }
                if (row.kind === "draft") {
                    Shell.dispatch("draft.menu", {
                        draftId: row.item.draftId,
                        x: p.x,
                        y: p.y
                    });
                    return;
                }
                Shell.dispatch("thread.menu", {
                    key: row.item.key,
                    x: p.x,
                    y: p.y
                });
            }

            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.leftMargin: Theme.space.sm
            Layout.rightMargin: Theme.space.sm
            Layout.bottomMargin: Theme.space.xs
            clip: true
            model: rowModel
            reuseItems: true
            spacing: Theme.space.xxs
            boundsBehavior: Flickable.StopAtBounds
            // A Tab stop while it has a row for the cursor: an empty list
            // would take the keyboard and show nowhere it went.
            activeFocusOnTab: sidebar.rows.some(r => r.rowKey !== undefined)
            keyNavigationEnabled: false
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Threads")
            onActiveFocusChanged: {
                // Only the keyboard brings focus here. The cursor's row may be
                // out of view, scrolled away or under rows that came in.
                if (activeFocus) {
                    settleCursor();
                    if (cursorIndex >= 0) {
                        positionViewAtIndex(cursorIndex, ListView.Contain);
                    }
                }
            }
            Keys.onUpPressed: moveCursor(-1)
            Keys.onDownPressed: moveCursor(1)
            Keys.onPressed: event => {
                switch (event.key) {
                case Qt.Key_Home:
                    moveCursorToEdge(1);
                    break;
                case Qt.Key_End:
                    moveCursorToEdge(-1);
                    break;
                case Qt.Key_Return:
                case Qt.Key_Enter:
                case Qt.Key_Space:
                    activateCursor();
                    break;
                case Qt.Key_Menu:
                    menuAtCursor();
                    break;
                case Qt.Key_Escape:
                    if (!sidebar.model || sidebar.model.selectedKeys.length === 0) {
                        return;
                    }
                    Shell.dispatch("thread.select.clear", {});
                    break;
                case Qt.Key_F10:
                    if (!(event.modifiers & Qt.ShiftModifier)) {
                        return;
                    }
                    menuAtCursor();
                    break;
                default:
                    return;
                }
                event.accepted = true;
            }

            delegate: Item {
                id: entry

                required property var rowData
                readonly property var modelData: rowData

                readonly property string kind: modelData.kind
                // A pooled entry that turns from a thread into a divider updates its
                // row's bindings before its Loader lets the row go: they read this.
                readonly property var thread: modelData.item ?? ({})
                readonly property bool focused: list.activeFocus && modelData.rowKey !== undefined && modelData.rowKey === list.cursorKey

                width: ListView.view.width
                // Pooled by `reuseItems`: hidden, but still a child of the list.
                Accessible.ignored: !visible
                // TODO(hal-c2/ljos-ui#1303): follow macOS NSTableViewDefaultSizeMode (24 / 28 / 32) once exposed.
                implicitHeight: kind === "header" ? Theme.control.md + Theme.space.xs : kind === "divider" ? Theme.space.md : kind === "more" ? Theme.control.md : kind === "project" ? (projectLoader.item ? projectLoader.item.implicitHeight : 0) : rowLoader.item ? rowLoader.item.implicitHeight : 0

                // Collapsible section header: "Snoozed 1 ›", the chevron
                // turning down while the shelf is open.
                Item {
                    objectName: entry.kind === "header" ? "header:" + entry.modelData.key : ""
                    anchors.fill: parent
                    Accessible.role: Accessible.Button
                    Accessible.name: entry.kind === "header" ? entry.modelData.label : ""
                    Accessible.onPressAction: sidebar.toggleSection(entry.modelData.key)
                    visible: entry.kind === "header"

                    Rectangle {
                        anchors.fill: parent
                        radius: Theme.radiusMd
                        color: "transparent"
                        border.width: 1
                        border.color: Theme.palette.color("focus", "#3b82f6")
                        visible: entry.focused
                    }

                    HoverHandler {
                        id: headerHover
                    }

                    TapHandler {
                        onTapped: sidebar.toggleSection(entry.modelData.key)
                    }

                    RowLayout {
                        readonly property color ink: headerHover.hovered ? Theme.palette.color("inkSecondary", "#b8bdc7") : Theme.palette.color("inkTertiary", "#8b919e")

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        anchors.leftMargin: Theme.space.sm
                        anchors.rightMargin: Theme.space.sm
                        anchors.bottomMargin: Theme.space.xs
                        height: Theme.icon.lg
                        spacing: Theme.space.xs

                        Text {
                            objectName: "headerLabel"
                            text: entry.kind === "header" ? entry.modelData.label : ""
                            color: parent.ink
                            font.pixelSize: Theme.type.caption.size
                            font.weight: Theme.type.caption.weight
                            font.capitalization: Font.MixedCase
                        }

                        Text {
                            objectName: "headerCount"
                            visible: entry.kind === "header"
                            text: entry.kind === "header" ? entry.modelData.count : ""
                            color: parent.ink
                            font.pixelSize: Theme.type.caption.size
                        }

                        ShellChevron {
                            direction: "down"
                            size: Theme.icon.sm
                            color: parent.ink
                            rotation: entry.kind === "header" && entry.modelData.open ? 0 : -90
                            Layout.alignment: Qt.AlignVCenter

                            Behavior on rotation {
                                NumberAnimation {
                                    duration: 150
                                    easing.type: Easing.OutCubic
                                }
                            }
                        }
                        Item {
                            Layout.fillWidth: true
                        }
                    }
                }

                Rectangle {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.leftMargin: Theme.space.sm
                    anchors.rightMargin: Theme.space.sm
                    height: 1
                    visible: entry.kind === "divider"
                    color: Qt.alpha(sidebar.hairline, 0.6)
                }

                // Lists the next page of the settled shelf.
                Item {
                    objectName: entry.kind !== "more" ? "" : entry.modelData.action ? "projectMore:" + entry.modelData.payload.projectKey : "settledMore"
                    anchors.fill: parent
                    visible: entry.kind === "more"
                    Accessible.role: Accessible.Button
                    Accessible.name: moreLabel.text

                    Rectangle {
                        anchors.fill: parent
                        anchors.topMargin: Theme.space.xxs
                        anchors.bottomMargin: Theme.space.xxs
                        radius: 6
                        color: moreHover.hovered ? Qt.alpha(sidebar.muted, 0.08) : "transparent"
                        border.width: entry.focused ? 1 : 0
                        border.color: Theme.palette.color("focus", "#3b82f6")
                    }

                    HoverHandler {
                        id: moreHover
                        cursorShape: Qt.PointingHandCursor
                    }

                    TapHandler {
                        onTapped: {
                            list.cursorKey = entry.modelData.rowKey;
                            Shell.dispatch(entry.modelData.action ?? "sidebar.more", entry.modelData.payload ?? {});
                        }
                    }

                    Text {
                        id: moreLabel
                        anchors.centerIn: parent
                        text: entry.kind === "more" ? entry.modelData.label : ""
                        color: moreHover.hovered ? Theme.palette.color("inkSecondary", "#b8bdc7") : Theme.palette.color("inkTertiary", "#8b919e")
                        font.pixelSize: Theme.type.meta.size
                    }
                }

                Loader {
                    id: projectLoader

                    anchors.fill: parent
                    active: entry.kind === "project"

                    sourceComponent: SidebarProjectHeader {
                        objectName: "projectHeader:" + entry.thread.key
                        project: entry.thread
                        projectIcon: sidebar.projectIcons[entry.thread.key] ?? null
                        focused: entry.focused
                        touch: sidebar.touchRows
                        onToggled: {
                            list.cursorKey = entry.modelData.rowKey;
                            Shell.dispatch("sidebar.project.fold", {
                                projectKey: entry.thread.key
                            });
                        }
                        onMenuRequested: (windowX, windowY) => Shell.dispatch("sidebar.project.menu", {
                            projectKey: entry.thread.key,
                            x: windowX,
                            y: windowY
                        })
                        onDragMoved: windowY => list.trackProjectDrop(entry.thread.key, windowY)
                        onDragEnded: dropped => list.finishProjectDrop(dropped)
                    }
                }

                Loader {
                    id: rowLoader

                    anchors.fill: parent
                    // The tree's threads sit under their project.
                    anchors.leftMargin: sidebar.model?.mode === "tree" && entry.kind === "thread" ? Theme.space.md : 0
                    active: entry.kind === "thread" || entry.kind === "slim" || entry.kind === "draft"

                    sourceComponent: SidebarThreadRow {
                        objectName: "threadRow:" + entry.modelData.rowKey
                        listRow: entry
                        // Shelves and drafts are one line, and every row in a narrow window.
                        slim: entry.kind !== "thread" || sidebar.density !== "full" || sidebar.model?.mode === "tree"
                        section: entry.modelData.section
                        focused: entry.focused
                        touch: sidebar.touchRows
                        swipeOpen: list.swipedKey.length > 0 && list.swipedKey === entry.modelData.rowKey
                        listAtRest: !list.moving
                        onSwipeOpened: list.swipedKey = entry.modelData.rowKey
                        onSwipeClosed: {
                            if (swipeOpen) {
                                list.swipedKey = "";
                            }
                        }
                        item: entry.kind === "draft" ? {
                            title: entry.thread.label,
                            state: "",
                            unread: false,
                            branch: null,
                            updatedAt: null
                        } : entry.thread
                        projectName: sidebar.projectNames[entry.thread.projectKey] ?? ""
                        // A list scoped to one project does not repeat it on every row.
                        projectInDetail: sidebar.model === null || (sidebar.model.scopeProjectKey === null && sidebar.model.mode !== "tree")
                        // Under its project in the tree, a row does not repeat its mark.
                        markShown: sidebar.model === null || sidebar.model.mode !== "tree"
                        projectIcon: sidebar.projectIcons[entry.thread.projectKey] ?? null
                        active: sidebar.model !== null && (entry.kind === "draft" ? entry.thread.draftId === sidebar.model.activeDraftId : entry.thread.key === sidebar.model.activeThreadKey)
                        onActivated: {
                            list.cursorKey = entry.modelData.rowKey;
                            if (entry.kind === "draft") {
                                Shell.dispatch("draft.open", {
                                    draftId: entry.thread.draftId
                                });
                            } else {
                                Shell.dispatch("thread.open", {
                                    key: entry.thread.key
                                });
                            }
                        }
                        onFilesDropped: urls => {
                            const files = Shell.readImageFiles(urls);
                            if (files.length > 0) {
                                Shell.dispatch("thread.attachFiles", {
                                    key: entry.thread.key,
                                    files: files
                                });
                            }
                        }
                        onDragMoved: windowY => list.trackDrop(entry.thread.key, windowY)
                        onDragEnded: dropped => list.finishDrop(dropped)
                        onSelectionToggled: Shell.dispatch("thread.select.toggle", {
                            key: entry.thread.key
                        })
                        onRangeSelected: Shell.dispatch("thread.select.range", {
                            key: entry.thread.key
                        })
                        onMenuRequested: (windowX, windowY) => {
                            if (entry.kind === "draft") {
                                Shell.dispatch("draft.menu", {
                                    draftId: entry.thread.draftId,
                                    x: windowX,
                                    y: windowY
                                });
                            } else {
                                Shell.dispatch("thread.menu", {
                                    key: entry.thread.key,
                                    x: windowX,
                                    y: windowY
                                });
                            }
                        }
                        onSettleRequested: Shell.dispatch("thread.settle", {
                            key: entry.thread.key
                        })
                        onUnsettleRequested: Shell.dispatch("thread.unsettle", {
                            key: entry.thread.key
                        })
                        onArchiveRequested: Shell.dispatch("thread.archive", {
                            key: entry.thread.key
                        })
                        onUnpinRequested: Shell.dispatch("thread.unpin", {
                            key: entry.thread.key
                        })
                        onDiscardDraftRequested: Shell.dispatch("thread.draft.discard", {
                            key: entry.thread.key
                        })
                        onUnsnoozeRequested: Shell.dispatch("thread.unsnooze", {
                            key: entry.thread.key
                        })
                        onSnoozeRequested: (windowX, windowY) => Shell.dispatch("thread.snoozeMenu", {
                            key: entry.thread.key,
                            x: windowX,
                            y: windowY
                        })
                        onWokeDismissed: Shell.dispatch("thread.wokeDismiss", {
                            key: entry.thread.key
                        })
                    }
                }
            }

            // What an empty list says, centred under its top.
            Item {
                anchors.left: parent.left
                anchors.right: parent.right
                y: Theme.space.xl
                visible: list.count === 0

                Text {
                    id: emptyText
                    objectName: "emptyText"
                    anchors.horizontalCenter: parent.horizontalCenter
                    // With no connection the window's status says so, once.
                    text: sidebar.model === null ? (Shell.state.connection?.phase === "connected" ? qsTr("Loading threads…") : "") : sidebar.projects.length === 0 ? qsTr("No projects yet") : sidebar.projectNames[sidebar.model.scopeProjectKey ?? ""] !== undefined ? qsTr("No threads in %1 yet").arg(sidebar.scopeLabel) : qsTr("No threads yet")
                    color: sidebar.muted
                    font.pixelSize: Theme.type.meta.size
                }

                ShellButton {
                    objectName: "emptyAddProject"
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: emptyText.height + Theme.space.sm
                    visible: sidebar.offersAddProject && sidebar.model !== null && sidebar.projects.length === 0
                    subtle: true
                    iconName: "plus"
                    iconSize: Theme.icon.sm
                    text: qsTr("Add project")
                    onClicked: sidebar.addProject()
                }
            }
        }

        // Sections plugins add below the threads.
        PluginSlot {
            objectName: "sidebarSectionsSlot"
            name: "sidebar.sections"
            vertical: true
            visible: shown.length > 0
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.sm
            Layout.rightMargin: Theme.space.sm
            Layout.topMargin: Theme.space.xs
        }

        ProviderUpdateNotice {
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.sm
            Layout.rightMargin: Theme.space.sm
            Layout.topMargin: Theme.space.xs
        }

        // The Intel build on an Apple Silicon Mac says to switch.
        Text {
            readonly property var warning: Shell.state.desktopUpdate?.warning ?? null

            objectName: "sidebarUpdateWarning"
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.md
            Layout.rightMargin: Theme.space.md
            visible: warning !== null
            text: warning !== null ? warning.title + ". " + warning.description : ""
            color: Theme.palette.color("warning", "#fbbf24")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        // The window's connection, with the footer's other notices, while
        // no header or band shows it.
        ConnectionNotice {
            rank: 3
            Layout.leftMargin: Theme.space.sm
            Layout.topMargin: Theme.space.xs
            maximumWidth: sidebar.width - 2 * Theme.space.sm
        }

        // Settings and the app's pages (showScope), a pending update and
        // what plugins add.
        RowLayout {
            readonly property var desktopUpdate: Shell.state.desktopUpdate ?? null
            readonly property bool hasPendingUpdate: desktopUpdate !== null && desktopUpdate.shown === true && desktopUpdate.details === true

            objectName: "sidebarFooterRow"
            Layout.fillWidth: true
            Layout.margins: Theme.space.sm
            spacing: Theme.space.xs
            visible: sidebar.showScope || hasPendingUpdate || footerSlot.shown.length > 0

            FooterButton {
                objectName: "footerSettingsButton"
                iconName: "settings"
                toolTip: qsTr("Settings")
                Accessible.name: qsTr("Settings")
                onClicked: Shell.dispatch("settings.open")
            }

            FooterButton {
                objectName: "footerPullRequestsButton"
                iconName: "git-pull-request"
                toolTip: qsTr("Pull requests")
                Accessible.name: qsTr("Pull requests")
                onClicked: Shell.dispatch("pullRequests.open")
            }

            FooterButton {
                objectName: "footerUsageButton"
                iconName: "chart-no-axes-column"
                toolTip: qsTr("Usage")
                Accessible.name: qsTr("Usage")
                onClicked: Shell.dispatch("usage.open")
            }

            FooterButton {
                objectName: "spaceButton"
                iconName: "book"
                toolTip: qsTr("Space")
                Accessible.name: qsTr("Space")
                onClicked: Shell.dispatch("space.open")
            }

            FooterButton {
                objectName: "flowsButton"
                iconName: "git-fork"
                toolTip: qsTr("Flows")
                Accessible.name: qsTr("Flows")
                onClicked: Shell.dispatch("flows.open")
            }

            SidebarUpdateButton {
                id: updateButton
                visible: parent.hasPendingUpdate
            }

            Item {
                Layout.fillWidth: true
            }

            // What plugins add to the footer (the terminal client's "sidebar.footer").
            PluginSlot {
                id: footerSlot
                objectName: "sidebarFooterSlot"
                name: "sidebar.footer"
                visible: shown.length > 0
                Layout.alignment: Qt.AlignVCenter
            }
        }
    }

    // An icon button of the sidebar's frame. Quieter than the rows, whose
    // project marks have the accent: it lights up under the pointer. Larger
    // text makes it taller, as the buttons beside it, but no wider: the glyph
    // stays its size, and five square ones would not fit the footer.
    component FrameButton: ShellButton {
        subtle: true
        implicitHeight: Theme.control.lg
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        iconSize: Theme.icon.md
        iconTint: hovered || visualFocus ? sidebar.foreground : sidebar.muted
    }

    component FooterButton: FrameButton {
        visible: sidebar.showScope
    }

    component RailButton: FrameButton {
        Layout.alignment: Qt.AlignHCenter
        implicitWidth: Theme.control.lg
    }
}
