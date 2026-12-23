pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/spaceLinks.js" as SpaceLinks

// One block of a page (a row of Spaces.blocks): its text drawn as Markdown (the
// chat's Markdown brick, untrusted) until the user clicks or tabs into it, then
// edited in place as its source and written when the user leaves it or presses
// Return; a click on a link opens it instead. A heading sized by its
// level, a checklist item's tick, a callout's tint, a subpage link that opens
// the page, an image above its caption, a chart drawn from its description,
// what a page's update wrote (Markdown nobody edits by hand), Markdown the page
// keeps as written (a raw block: its source in a fixed-width face, never
// wrapped, scrolled sideways, and written with Ctrl+Return or by leaving it),
// a table and a code block drawn as the chat draws them and edited as such a
// source (#854),
// a list item drawn with its marker (#869), what the MC writes around a block
// a page does not draw yet (a list item's indent, an alert's kind, a divider, a footnote's label, a section's tags,
// math's fences and an image's address, #869 and #877), a Mermaid diagram drawn from a "mermaid" code block or a raw block's fence, and
// the block's own actions (comment, add a block below, ask again for a chart,
// switch a diagram to its source, move up or down, delete).
Item {
    id: block

    required property string blockId
    required property string kind
    required property string text
    required property bool checked
    required property string linkedPageId
    required property string linkedTitle
    required property bool byAgent
    required property int openComments
    required property string imageId
    required property string imageState
    required property string imageUrl
    required property int imageWidth
    required property int imageHeight
    // Where it is on the page, and the blocks either side ("" at an end).
    required property int index
    property string previousId: ""
    property string beforePreviousId: ""
    property string nextId: ""
    property bool readOnly: false
    property bool highlighted: false
    // A heading's level, 1 to 6 (0 or none counts as 2).
    property int level: 0
    // A code block's language ("" for none).
    property string language: ""
    // A chart block's description (SpaceChart in packages/contracts).
    property var chart: ({})
    // The Markdown the MC writes above, before, after and below the text (SpaceController).
    property string markdownAbove: ""
    property string markdownLead: ""
    property string markdownTail: ""
    property string markdownBelow: ""
    // The bulleted and numbered lists a list item sits inside (SpaceController).
    property int listBullets: 0
    property int listNumbers: 0
    // The block's revision, the last edit's summary of itself, and a concurrent
    // edit that could not be merged (its refused words and its summary), which
    // the reader settles here. Empty and 0 on a block that has none.
    property int revision: 0
    property string editSummary: ""
    property string conflictText: ""
    property string conflictSummary: ""
    // The words and revision this edit started from, taken when the editor
    // takes the keyboard, so the MC merges concurrent words instead of
    // overwriting them.
    property string editBaseText: ""
    property int editBaseRevision: 0
    property bool editBaseCaptured: false

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color info: Theme.palette.color("info", "#3b82f6")
    // The source editor: made while the user edits a drawn block, and always
    // for a block that is shown as its source.
    readonly property TextEdit editor: editorLoader.item as TextEdit
    readonly property bool editing: editor !== null && editor.activeFocus
    readonly property string mono: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
    // Edited as lines of source: Markdown kept as written, a table and code.
    readonly property bool sourceKind: kind === "raw" || kind === "table" || kind === "code"
    // Shown as its source now: a raw block always, a table or code while edited.
    readonly property bool raw: sourceKind && editor !== null
    // Level 2 keeps the page's usual heading; 1 is larger, 3 to 6 step down.
    readonly property int headingSize: [26, 20, 17, 16, 15, 14][Math.max(1, Math.min(6, level || 2)) - 1]
    // A "mermaid" code block, or a raw block that is one "mermaid" fence, is
    // drawn in place of its text until the user switches to the source; what
    // they write there is drawn once it is saved.
    readonly property string diagramCode: block.kind === "code" ? (block.language.toLowerCase() === "mermaid" ? block.text : "")
                                        : block.kind === "raw" ? block.mermaidOf(block.text) : ""
    property bool diagramSource: false
    readonly property bool diagramShown: diagramCode.length > 0 && diagram.drawn && !diagramSource
    // The block shows text: a link, a chart, what an update wrote, a divider,
    // a section's end and a drawn diagram show something else.
    readonly property bool textShown: !diagramShown && ["subpage_link", "chart", "generated", "divider", "details_end"].indexOf(kind) < 0
    // Text drawn as Markdown while it is not edited. A raw block is its source,
    // a diagram's or math's code is drawn otherwise (or is its source), and an
    // image's caption and a section's summary sit between Markdown the MC
    // writes around them on their line.
    readonly property bool drawn: textShown && kind !== "raw" && !(kind === "code" && (diagramCode.length > 0 || language === "math")) && kind !== "details" && kind !== "image"
    // The user is writing in a drawn block: its source shows.
    property bool sourceShown: false
    // A drawn bullet or numbered item has its marker drawn with its text, as
    // the chat draws a list; the lead keeps the indent that nests it. A text
    // the brick would read out of the item keeps its marker in the lead.
    readonly property string marker: drawn && editor === null && (kind === "bullet" || kind === "numbered") && !leavesItem(block.markdownLead.replace(/^ +/, ""), text) ? block.markdownLead.replace(/^ +/, "") : ""
    // What the brick draws: an item's further lines are indented under its
    // marker, so a second paragraph stays in the item.
    // Code is drawn inside a fence longer than any it holds.
    readonly property string drawnSource: kind === "code" ? fenced(text, language)
                                        : marker === "" ? renderWikilinks(text)
                                        : marker + renderWikilinks(text).replace(/\n/g, "\n" + " ".repeat(marker.length))

    signal commentRequested(string blockId)
    signal addBelowRequested(string blockId)
    signal askAgainRequested(string blockId, string request)

    // The source of the one fenced "mermaid" block `text` is, or "".
    function mermaidOf(text) {
        const fence = /^ {0,3}(`{3,}|~{3,})[ \t]*mermaid[ \t]*\r?\n([\s\S]*?)\r?\n {0,3}\1[`~]*[ \t]*(?:\r?\n)?$/i.exec(text);
        return fence ? fence[2] : "";
    }

    // `code` in a backtick fence naming `language`, longer than any fence in it.
    function fenced(code, language) {
        let ticks = 3;
        for (const line of code.split("\n")) {
            const fence = /^ {0,3}(`{3,})/.exec(line);
            if (fence)
                ticks = Math.max(ticks, fence[1].length + 1);
        }
        const fence = "`".repeat(ticks);
        return fence + language + "\n" + code + "\n" + fence;
    }

    // Writes what the user typed, if it differs from the block's text. The
    // words and revision the edit started from go with it, so words someone
    // wrote meanwhile merge with these instead of being overwritten; words
    // both sides changed come back as this block's conflict.
    function commit() {
        if (editor === null)
            return;
        const typed = editor.text;
        if (typed === block.text || block.readOnly)
            return;
        const edit = { blockId: block.blockId, text: typed };
        if (block.editBaseCaptured) {
            edit.baseRevision = block.editBaseRevision;
            edit.baseText = block.editBaseText;
        }
        Shell.dispatch("space.block.update", edit);
    }

    function renderWikilinks(source) {
        return SpaceLinks.renderWikilinks(source);
    }

    function openable(link) {
        return SpaceLinks.openable(link);
    }

    function openTarget(target) {
        const parsed = SpaceLinks.parseTarget(target);
        if (parsed === null)
            return;
        if (parsed.kind === "page")
            Shell.dispatch("space.openLink", { targetPageId: parsed.targetPageId, targetTitle: parsed.targetTitle });
        else
            Shell.openExternal(parsed.url);
    }

    function linkTip(target) {
        const parsed = SpaceLinks.parseTarget(target);
        if (parsed === null)
            return "";
        if (parsed.kind === "page")
            return parsed.targetTitle !== "" ? qsTr("Open page: %1").arg(parsed.targetTitle) : qsTr("Open the linked page");
        return parsed.url;
    }

    // Whether an item's text, after its marker, is Markdown that is no list
    // item: a rule of the bullet's own character (`- ---`), a quote, a fence or
    // a table, read as js/markdown.js reads one: a row with a `|` over a
    // delimiter row of as many cells.
    function leavesItem(marker, text) {
        const lines = text.split("\n");
        const cells = row => row.trim().replace(/\\\|/g, "").replace(/^\||\|$/g, "").split("|").length;
        const table = lines.length > 1 && lines[0].includes("|") && /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/.test(lines[1]) && cells(lines[0]) === cells(lines[1]);
        return table || /^[ \t]{0,3}(>|```|~~~)/.test(lines[0]) || /^(-{3,}|\*{3,}|_{3,})$/.test((marker + lines[0]).replace(/[ \t]/g, ""));
    }

    // Shows a drawn block's source to edit, the caret near (x, y) in the drawn
    // text, or at its end with no point.
    function edit(x, y) {
        sourceShown = true;
        editor.forceActiveFocus();
        if (x === undefined) {
            editor.cursorPosition = editor.length;
        } else {
            const at = editor.mapFromItem(renderedLoader, x, y);
            editor.cursorPosition = editor.positionAt(at.x, at.y);
        }
    }

    objectName: "spaceBlock:" + text
    implicitHeight: Math.max(row.implicitHeight, 28) + (block.kind === "heading" ? 10 : block.raw ? 16 : 4) + (picture.visible ? picture.height + 6 : 0) + diagramNote.height

    // The editor follows the block, and a diagram is drawn again, while the
    // user is not writing in it. The editor's focus is read, not `editing`: a
    // write it makes as it loses the keyboard lands before that follows.
    onTextChanged: {
        if (editor !== null && editor.activeFocus)
            return;
        if (editor !== null)
            editor.text = block.text;
        block.diagramSource = false;
    }

    HoverHandler {
        id: hover
    }

    Rectangle {
        anchors.fill: parent
        anchors.topMargin: 1
        anchors.bottomMargin: 1
        radius: Theme.radiusMd
        visible: block.kind === "callout"
        color: Qt.alpha(block.info, Theme.appearance === "dark" ? 0.14 : 0.08)
        border.color: Qt.alpha(block.info, 0.4)
    }

    Rectangle {
        anchors.fill: parent
        anchors.topMargin: 1
        anchors.bottomMargin: 1
        radius: Theme.radiusMd
        visible: block.raw && !block.diagramShown
        color: Theme.palette.color("codeBackground", "#111111")
        border.color: Theme.palette.color("border", "#191919")
    }

    // The mark a Space search hit leaves: above the block's own backgrounds, below its content.
    Rectangle {
        objectName: "spaceBlockHighlight"
        anchors.fill: parent
        anchors.topMargin: 1
        anchors.bottomMargin: 1
        radius: Theme.radiusMd
        visible: block.highlighted
        color: Qt.alpha(Theme.palette.color("accent", "#3b82f6"), Theme.appearance === "dark" ? 0.22 : 0.14)
        border.color: Qt.alpha(Theme.palette.color("accent", "#3b82f6"), 0.55)
    }

    SpaceBlockImage {
        id: picture

        objectName: "spaceBlockImage:" + block.text
        anchors.top: parent.top
        anchors.left: parent.left
        width: Math.min(parent.width, 720)
        // An image by its address is never fetched: its caption and address show instead.
        visible: block.kind === "image" && block.imageId.length > 0
        imageId: block.imageId
        caption: block.text
        state_: block.imageState
        url: block.imageUrl
        naturalWidth: block.imageWidth
        naturalHeight: block.imageHeight
        readOnly: block.readOnly
    }

    // Why the diagram is not drawn (yet), under its source.
    MermaidDiagram {
        id: diagramNote

        objectName: "spaceDiagramNote:" + block.text
        anchors.top: row.bottom
        anchors.left: row.left
        anchors.right: row.right
        height: implicitHeight
        active: block.diagramCode.length > 0
        code: block.diagramCode
        showPicture: false
        padding: 0
    }

    RowLayout {
        id: row

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.verticalCenterOffset: (picture.visible ? (picture.height + 6) / 2 : 0) - diagramNote.height / 2
        anchors.leftMargin: block.kind === "callout" || block.raw ? Theme.space.sm : 0
        spacing: 8

        ShellIcon {
            visible: block.kind === "callout"
            name: "info"
            size: 16
            color: block.info
        }

        ShellIcon {
            visible: block.kind === "subpage_link"
            name: "file-text"
            size: 16
            color: block.muted
        }

        Item {
            Layout.fillWidth: true
            implicitHeight: link.visible ? link.implicitHeight
                : chartLoader.visible ? chartLoader.implicitHeight
                : diagram.visible ? diagram.implicitHeight
                : textBody.visible ? textBody.implicitHeight
                : generatedLoader.visible ? generatedLoader.implicitHeight
                : 0

            Text {
                id: link

                objectName: "spaceLink:" + block.linkedTitle
                width: parent.width
                visible: block.kind === "subpage_link"
                text: block.linkedTitle
                color: Theme.palette.color("accent", "#3b82f6")
                font.pixelSize: Theme.type.title.size
                font.underline: linkMouse.containsMouse || activeFocus
                elide: Text.ElideRight
                activeFocusOnTab: true
                Accessible.role: Accessible.Link
                Accessible.name: block.linkedTitle
                Accessible.onPressAction: link.open()
                Keys.onEnterPressed: link.open()
                Keys.onReturnPressed: link.open()
                Keys.onSpacePressed: link.open()

                function open() {
                    Shell.dispatch("space.openLink", {
                        targetPageId: block.linkedPageId,
                        targetTitle: block.linkedTitle
                    });
                }

                MouseArea {
                    id: linkMouse

                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: link.open()
                }
            }

            Loader {
                id: chartLoader

                width: parent.width
                active: block.kind === "chart"
                visible: active

                sourceComponent: SpaceChart {
                    chart: block.chart
                }
            }

            MermaidDiagram {
                id: diagram

                objectName: "spaceDiagram:" + block.text
                width: parent.width
                visible: block.diagramShown
                active: block.diagramCode.length > 0
                code: block.diagramCode
                showNote: false
                padding: 0
            }

            // The text, between what the MC writes around it.
            ColumnLayout {
                id: textBody

                width: parent.width
                visible: block.kind !== "subpage_link" && block.kind !== "chart" && block.kind !== "generated" && !block.diagramShown
                spacing: 2

                Text {
                    objectName: "spaceMarkdownAbove:" + block.text
                    visible: block.markdownAbove.length > 0
                    text: block.markdownAbove
                    color: block.muted
                    font.family: block.mono
                    font.pixelSize: Theme.fontSizeCode
                    font.features: { "liga": 0, "calt": 0 }
                }

                Item {
                    id: blockLine

                    readonly property real leadWidth: leadText.visible ? leadText.implicitWidth + Theme.space.sm : 0
                    readonly property real tickWidth: spaceTick.visible ? spaceTick.implicitWidth + 8 : 0
                    readonly property real tailWidth: tailText.visible ? tailText.implicitWidth : 0
                    readonly property real availWidth: Math.max(0, width - leadWidth - tickWidth - tailWidth)

                    Layout.fillWidth: true
                    implicitHeight: Math.max(
                        leadText.visible ? leadText.implicitHeight : 0,
                        spaceTick.visible ? spaceTick.implicitHeight : 0,
                        scroller.visible ? scroller.implicitHeight : 0,
                        tailText.visible ? tailText.implicitHeight : 0
                    )

                    // Under the line above, as the MC writes it: a section's summary under its tag.
                    Text {
                        id: leadText

                        objectName: "spaceMarkdownLead:" + block.text
                        visible: text.length > 0
                        x: 0
                        anchors.verticalCenter: parent.verticalCenter
                        text: block.markdownLead.slice(0, block.markdownLead.length - block.marker.length)
                        color: block.muted
                        font.family: block.mono
                        font.pixelSize: Theme.fontSizeCode
                        font.features: { "liga": 0, "calt": 0 }
                    }

                    ShellCheckBox {
                        id: spaceTick

                        objectName: "spaceTick:" + block.text
                        Accessible.name: block.text
                        visible: block.kind === "checklist"
                        x: blockLine.leadWidth
                        anchors.verticalCenter: parent.verticalCenter
                        padding: 0
                        checked: block.checked
                        enabled: !block.readOnly
                        onToggled: {
                            Shell.dispatch("space.block.setChecked", { blockId: block.blockId, checked: checked });
                            // The pending tick, then the stream, says what it is.
                            checked = Qt.binding(() => block.checked);
                        }
                    }

                    // The editor, which a raw block's long lines scroll sideways in: the
                    // wheel's sideways axis or shift, as code in a reply does.
                    Flickable {
                        id: scroller

                        objectName: "spaceBlockScroll:" + block.text
                        x: blockLine.leadWidth + blockLine.tickWidth
                        anchors.verticalCenter: parent.verticalCenter
                        // A divider and a section's end have no text: their Markdown is all they show.
                        visible: block.textShown
                        // Up to its text's width when something follows it on its line.
                        width: block.markdownTail.length > 0
                            ? Math.min(blockLine.availWidth, Math.max(40, (block.editor?.implicitWidth ?? 0) + 2))
                            : blockLine.availWidth
                        implicitHeight: block.editor !== null ? editorLoader.height : renderedLoader.height
                        height: implicitHeight
                        clip: block.raw
                        interactive: false
                        flickableDirection: Flickable.HorizontalFlick
                        boundsBehavior: Flickable.StopAtBounds
                        contentWidth: block.editor !== null ? editorLoader.width : width
                        contentHeight: height

                        // The text drawn, at its size and with its tick's strikeout. A
                        // click on a link opens it; anywhere else edits the source, as
                        // the keyboard's focus does.
                        Loader {
                            id: renderedLoader

                            active: block.drawn
                            visible: block.editor === null
                            width: scroller.width

                            sourceComponent: FocusScope {
                                height: Math.max(drawnText.implicitHeight, 22)
                                activeFocusOnTab: true
                                Accessible.role: Accessible.EditableText
                                Accessible.name: block.text
                                onActiveFocusChanged: {
                                    if (activeFocus)
                                        block.edit();
                                }

                                Markdown {
                                    id: drawnText

                                    objectName: "spaceBlockText:" + block.text
                                    width: parent.width
                                    selectable: false
                                    spaceLinks: true
                                    text: block.drawnSource
                                    bulletDepth: block.listBullets
                                    numberDepth: block.listNumbers
                                    textColor: block.foreground
                                    fontSize: block.kind === "heading" ? Math.round(block.headingSize * Theme.fontScale) : Theme.type.prose.size
                                    fontWeight: block.kind === "heading" ? Font.DemiBold : Font.Normal
                                    struck: block.kind === "checklist" && block.checked
                                    opacity: block.kind === "checklist" && block.checked ? 0.7 : 1
                                    onLinkActivated: link => {
                                        const target = block.openable(link);
                                        if (target.length > 0)
                                            block.openTarget(target);
                                    }
                                }

                                MouseArea {
                                    id: drawnMouse

                                    objectName: "spaceBlockPointer"

                                    property string link: ""
                                    property bool control: false

                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: drawnMouse.link.length > 0 || drawnMouse.control ? Qt.PointingHandCursor : Qt.IBeamCursor
                                    // The brick's own controls (a code block's copy, a table's) take their press.
                                    onPressed: mouse => mouse.accepted = !drawnText.controlAt(mouse.x, mouse.y)
                                    onPositionChanged: mouse => {
                                        drawnMouse.link = block.openable(drawnText.linkAt(mouse.x, mouse.y));
                                        drawnMouse.control = drawnText.controlAt(mouse.x, mouse.y);
                                    }
                                    onExited: {
                                        drawnMouse.link = "";
                                        drawnMouse.control = false;
                                    }
                                    onClicked: mouse => {
                                        const target = block.openable(drawnText.linkAt(mouse.x, mouse.y));
                                        if (target.length > 0)
                                            block.openTarget(target);
                                        else
                                            block.edit(mouse.x, mouse.y);
                                    }
                                    ToolTip.visible: drawnMouse.link.length > 0
                                    ToolTip.text: block.linkTip(drawnMouse.link)
                                    ToolTip.delay: 600
                                }
                            }
                        }

                        Loader {
                            id: editorLoader

                            // A diagram keeps its source while it is drawn, a tap away.
                            active: (block.textShown || block.diagramCode.length > 0) && (!block.drawn || block.sourceShown)
                            sourceComponent: editorComponent
                        }

                        Component {
                            id: editorComponent

                            TextEdit {
                                id: sourceEditor

                                objectName: "spaceBlockEditor:" + block.text
                                width: block.sourceKind ? Math.max(implicitWidth, scroller.width) : scroller.width
                                readOnly: block.readOnly
                                textFormat: TextEdit.PlainText
                                wrapMode: block.sourceKind ? TextEdit.NoWrap : TextEdit.Wrap
                                selectByMouse: true
                                color: block.foreground
                                selectionColor: Theme.palette.color("accent", "#2563eb")
                                selectedTextColor: Theme.palette.color("accentForeground", "#ffffff")
                                font.family: block.sourceKind ? (Theme.fontMono.length > 0 ? Theme.fontMono : "monospace") : Qt.application.font.family
                                font.pixelSize: block.sourceKind ? Theme.fontSizeCode : block.kind === "heading" ? Math.round(block.headingSize * Theme.fontScale) : Theme.type.prose.size
                                font.weight: block.kind === "heading" ? Font.DemiBold : Font.Normal
                                font.strikeout: block.kind === "checklist" && block.checked
                                // Source shows each character as typed, so no ligatures turn "---" or "->" into one glyph.
                                font.features: block.sourceKind ? { "liga": 0, "calt": 0 } : ({})
                                opacity: block.kind === "checklist" && block.checked ? 0.7 : 1
                                Component.onCompleted: text = block.text
                                // Leaving it writes it, and a drawn block is drawn again.
                                onActiveFocusChanged: {
                                    if (activeFocus) {
                                        block.editBaseText = block.text;
                                        block.editBaseRevision = block.revision;
                                        block.editBaseCaptured = true;
                                    }
                                    if (!activeFocus) {
                                        block.commit();
                                        sourceEditor.text = block.text;
                                        block.sourceShown = false;
                                    }
                                }
                                // The caret stays in sight on a line wider than the block.
                                onCursorRectangleChanged: {
                                    if (!block.sourceKind)
                                        return;
                                    if (cursorRectangle.x < scroller.contentX)
                                        scroller.contentX = cursorRectangle.x;
                                    else if (cursorRectangle.x + cursorRectangle.width > scroller.contentX + scroller.width)
                                        scroller.contentX = cursorRectangle.x + cursorRectangle.width - scroller.width;
                                }
                                // Return writes the block (by leaving it); Shift+Return starts a
                                // new line in it. In a raw block, which is lines of source,
                                // Return starts a line and Ctrl+Return writes it.
                                Keys.onReturnPressed: event => {
                                    if ((event.modifiers & Qt.ShiftModifier) || (block.sourceKind && !(event.modifiers & Qt.ControlModifier))) {
                                        event.accepted = false;
                                        return;
                                    }
                                    sourceEditor.focus = false;
                                }
                                Keys.onEscapePressed: {
                                    sourceEditor.text = block.text;
                                    sourceEditor.focus = false;
                                }
                            }
                        }

                        MouseArea {
                            parent: scroller
                            anchors.fill: parent
                            enabled: block.raw
                            acceptedButtons: Qt.NoButton
                            onWheel: wheel => {
                                const dx = wheel.angleDelta.x !== 0 ? wheel.angleDelta.x : (wheel.modifiers & Qt.ShiftModifier) ? wheel.angleDelta.y : 0;
                                if (dx === 0 || scroller.contentWidth <= scroller.width) {
                                    wheel.accepted = false;
                                    return;
                                }
                                scroller.contentX = Math.max(0, Math.min(scroller.contentWidth - scroller.width, scroller.contentX - dx));
                            }
                        }
                    }

                    Text {
                        id: tailText

                        objectName: "spaceMarkdownTail:" + block.text
                        visible: block.markdownTail.length > 0
                        x: scroller.x + (scroller.visible ? scroller.width : 0)
                        anchors.verticalCenter: parent.verticalCenter
                        text: block.markdownTail
                        color: block.muted
                        font.family: block.mono
                        font.pixelSize: Theme.fontSizeCode
                        font.features: { "liga": 0, "calt": 0 }
                    }
                }

                Text {
                    objectName: "spaceMarkdownBelow:" + block.text
                    visible: block.markdownBelow.length > 0
                    text: block.markdownBelow
                    color: block.muted
                    font.family: block.mono
                    font.pixelSize: Theme.fontSizeCode
                    font.features: { "liga": 0, "calt": 0 }
                }

                // What the last edit said of itself, under the words it wrote.
                Text {
                    objectName: "spaceEditSummary:" + block.text
                    visible: block.editSummary.length > 0
                    text: block.editSummary
                    color: block.muted
                    font.pixelSize: Theme.type.caption.size
                    font.italic: true
                }

                // A concurrent edit that could not be merged: its words stay here,
                // beside the words the block kept, until the reader settles it.
                ColumnLayout {
                    Layout.fillWidth: true
                    visible: block.conflictText.length > 0
                    spacing: 2

                    Text {
                        objectName: "spaceConflict:" + block.text
                        Layout.fillWidth: true
                        text: block.conflictSummary.length > 0 ? qsTr("A concurrent edit could not be merged (%1):").arg(block.conflictSummary) : qsTr("A concurrent edit could not be merged:")
                        wrapMode: Text.Wrap
                        color: block.muted
                        font.pixelSize: Theme.type.caption.size
                    }

                    Text {
                        objectName: "spaceConflictText:" + block.text
                        Layout.fillWidth: true
                        text: block.conflictText
                        color: block.foreground
                        font.pixelSize: Theme.type.body.size
                        wrapMode: Text.Wrap
                    }

                    RowLayout {
                        spacing: 4

                        ShellButton {
                            objectName: "spaceConflictKeep:" + block.text
                            subtle: true
                            text: qsTr("Keep the block's words")
                            implicitHeight: 26
                            Accessible.name: text
                            visible: !block.readOnly
                            onClicked: Shell.dispatch("space.block.resolveConflict", { blockId: block.blockId })
                        }

                        ShellButton {
                            objectName: "spaceConflictTake:" + block.text
                            subtle: true
                            text: qsTr("Take the other edit")
                            implicitHeight: 26
                            Accessible.name: text
                            visible: !block.readOnly
                            onClicked: Shell.dispatch("space.block.resolveConflict", { blockId: block.blockId, text: block.conflictText })
                        }
                    }
                }
            }

            Loader {
                id: generatedLoader

                width: parent.width
                active: block.kind === "generated"
                visible: active

                sourceComponent: Item {
                    implicitWidth: generatedCol.implicitWidth
                    implicitHeight: generatedCol.implicitHeight

                    ColumnLayout {
                        id: generatedCol

                        width: parent.width
                        spacing: 2

                        Markdown {
                            objectName: "spaceGenerated"
                            Layout.fillWidth: true
                            spaceLinks: true
                            text: SpaceLinks.renderWikilinks(block.text)
                            onLinkActivated: link => {
                                const target = block.openable(link);
                                if (target.length > 0)
                                    block.openTarget(target);
                            }
                        }

                        Text {
                            text: qsTr("Written by this page's update")
                            color: block.muted
                            font.pixelSize: Theme.type.caption.size
                        }
                    }
                }
            }
        }

        Text {
            visible: block.byAgent
            text: qsTr("agent")
            color: block.muted
            font.pixelSize: Theme.type.caption.size
        }

        Item {
            Layout.fillHeight: true
            implicitWidth: actionsRow.implicitWidth
            implicitHeight: actionsRow.implicitHeight

            RowLayout {
                id: actionsRow

                y: block.kind === "chart" || block.diagramShown ? 0 : Math.round((parent.height - height) / 2)
                spacing: 0
                // Kept in the layout so the text does not reflow on hover.
                opacity: hover.hovered || block.editing || block.openComments > 0 ? 1 : 0

                ShellButton {
                    objectName: "spaceComment:" + block.text
                    subtle: true
                    iconName: "message-square-plus"
                    text: block.openComments > 0 ? String(block.openComments) : ""
                    implicitHeight: 26
                    toolTip: qsTr("Comment")
                    Accessible.name: block.openComments > 0 ? qsTr("Comments, %1 open").arg(block.openComments) : qsTr("Comment")
                    onClicked: block.commentRequested(block.blockId)
                }

                ShellButton {
                    objectName: "spaceAddBelow:" + block.text
                    subtle: true
                    iconName: "plus"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: qsTr("Add a block below")
                    visible: !block.readOnly
                    onClicked: block.addBelowRequested(block.blockId)
                }

                ShellButton {
                    objectName: "spaceAskAgain:" + block.text
                    subtle: true
                    iconName: "refresh-cw"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: qsTr("Ask again")
                    toolTip: qsTr("Ask again")
                    visible: block.kind === "chart" && !block.readOnly
                    onClicked: block.askAgainRequested(block.blockId, block.chart.request ?? "")
                }

                ShellButton {
                    objectName: "spaceDiagramSource:" + block.text
                    subtle: true
                    iconName: block.diagramSource ? "image" : "code"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: block.diagramSource ? qsTr("Show the diagram") : qsTr("Show the source")
                    toolTip: Accessible.name
                    visible: block.diagramCode.length > 0 && diagram.drawn
                    onClicked: block.diagramSource = !block.diagramSource
                }

                ShellButton {
                    objectName: "spaceMoveUp:" + block.text
                    subtle: true
                    iconName: "arrow-up"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: qsTr("Move up")
                    visible: !block.readOnly
                    enabled: block.previousId !== ""
                    // After the block before the one above it; first when there is none.
                    onClicked: Shell.dispatch("space.block.move", { blockId: block.blockId, afterBlockId: block.beforePreviousId })
                }

                ShellButton {
                    objectName: "spaceMoveDown:" + block.text
                    subtle: true
                    iconName: "arrow-down"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: qsTr("Move down")
                    visible: !block.readOnly
                    enabled: block.nextId !== ""
                    onClicked: Shell.dispatch("space.block.move", { blockId: block.blockId, afterBlockId: block.nextId })
                }

                ShellButton {
                    objectName: "spaceDeleteBlock:" + block.text
                    subtle: true
                    iconName: "x"
                    implicitHeight: 26
                    implicitWidth: 26
                    Accessible.name: qsTr("Delete block")
                    visible: !block.readOnly
                    onClicked: Shell.dispatch("space.block.delete", { blockId: block.blockId })
                }
            }
        }
    }
}
