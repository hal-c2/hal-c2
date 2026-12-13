pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// An attachment opened to look at (`attachmentViewer`,
// AttachmentViewerController): an image, Markdown, a table or a page rendered
// or as its source, other text (coloured by the language its name says), or a
// note that it cannot be shown here. A draft's can be taken off the draft from
// here; a sent one's can be saved.
Dialog {
    id: dialog

    readonly property var attachment: Shell.state.attachmentViewer ?? null
    readonly property string kind: attachment?.kind ?? ""
    readonly property bool hasSource: kind === "markdown" || kind === "table" || kind === "page"
    property string shownId
    property bool source: false
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color surface: Theme.palette.color("surfaceOverlay", "#18181b")

    objectName: "attachmentViewer"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(720, (parent?.width ?? 752) / scale - 32)
    height: Math.min(560, (parent?.height ?? 592) / scale - 32)
    padding: 16
    closePolicy: Popup.CloseOnEscape
    onAttachmentChanged: {
        if (attachment === null) {
            close();
            return;
        }
        // The same attachment published again keeps how it is being read.
        if (attachment.id !== shownId) source = false;
        shownId = attachment.id;
        open();
    }
    onRejected: {
        shownId = "";
        Shell.dispatch("attachment.viewer.close");
    }

    Overlay.modal: ShellScrim {}
    background: ShellPopoverSurface {}
    contentItem: Item {
        implicitWidth: viewerCol.implicitWidth
        implicitHeight: viewerCol.implicitHeight

        ColumnLayout {
            id: viewerCol

            width: parent.width
            spacing: Theme.space.sm

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Label {
                    objectName: "attachmentViewerName"
                    Layout.fillWidth: true
                    text: dialog.attachment?.name ?? ""
                    color: dialog.foreground
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                    elide: Text.ElideMiddle
                }
                Label {
                    text: dialog.attachment?.origin ?? ""
                    color: dialog.muted
                    font.pixelSize: Theme.type.meta.size
                }
                ShellButton {
                    objectName: "attachmentViewerSource"
                    visible: dialog.hasSource
                    subtle: true
                    text: dialog.source ? qsTr("Rendered") : qsTr("Source")
                    onClicked: {
                        dialog.source = !dialog.source;
                        // A sent page's source is read fresh; it may not be text at all.
                        if (dialog.source && dialog.kind === "page")
                            Shell.dispatch("attachment.viewer.source");
                    }
                }
                ShellButton {
                    objectName: "attachmentViewerCopy"
                    visible: (dialog.attachment?.text ?? null) !== null
                    subtle: true
                    text: dialog.attachment?.truncated ? qsTr("Copy part shown") : qsTr("Copy")
                    onClicked: Shell.dispatch("attachment.viewer.copy")
                }
                ShellButton {
                    objectName: "attachmentViewerSave"
                    visible: dialog.attachment?.origin === qsTr("Sent") && dialog.kind !== "loading" && dialog.kind !== "failed"
                    subtle: true
                    text: qsTr("Save")
                    onClicked: Shell.dispatch("attachment.viewer.save")
                }
                ShellButton {
                    objectName: "attachmentViewerRemove"
                    visible: dialog.attachment?.removable === true
                    text: qsTr("Remove")
                    tint: Theme.palette.color("errorForeground", "#ef4444")
                    onClicked: Shell.dispatch("attachment.viewer.remove")
                }
                ShellButton {
                    objectName: "attachmentViewerClose"
                    subtle: true
                    iconName: "x"
                    Accessible.name: qsTr("Close")
                    onClicked: dialog.reject()
                }
            }

            Image {
                objectName: "attachmentViewerImage"
                Accessible.name: dialog.attachment?.name ?? ""
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: dialog.kind === "image"
                source: dialog.kind === "image" ? dialog.attachment.url : ""
                sourceSize: Qt.size(1440, 1120)
                fillMode: Image.PreserveAspectFit
                asynchronous: true
            }
            // Its own files behind a Loader, so a machine without the Qt module says
            // the attachment cannot be shown.
            Loader {
                id: media

                readonly property bool wanted: dialog.kind === "video" || dialog.kind === "audio" || dialog.kind === "document"

                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: wanted && status !== Loader.Error
                onWantedChanged: load()
                Component.onCompleted: load()
                function load() {
                    if (!wanted)
                        setSource("");
                    else if (dialog.kind === "document")
                        setSource("DocumentView.qml", { source: dialog.attachment.url });
                    else
                        setSource("MediaPlayerView.qml", { source: dialog.attachment.url, video: dialog.kind === "video", autoPlay: true });
                }

                Connections {
                    target: media.item
                    function onFailed() {
                        Shell.dispatch("attachment.viewer.mediaFailed");
                    }
                }
            }
            Flickable {
                id: page

                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: dialog.kind === "text" || dialog.hasSource
                clip: true
                contentHeight: (body.item as Item)?.implicitHeight ?? 0
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ScrollBar {
                    Accessible.name: qsTr("Scroll attachment")
                }

                Loader {
                    id: body

                    width: page.width
                    active: page.visible
                    sourceComponent: dialog.kind === "text" || dialog.source ? plain : dialog.kind === "page" ? page_ : rendered
                }
                Component {
                    id: rendered

                    Markdown {
                        objectName: "attachmentViewerMarkdown"
                        text: dialog.attachment?.rendered ?? dialog.attachment?.text ?? ""
                        onLinkActivated: link => Shell.openExternal(link)
                    }
                }
                Component {
                    id: page_

                    Text {
                        objectName: "attachmentViewerPage"
                        text: dialog.attachment?.text ?? ""
                        textFormat: Text.RichText
                        color: dialog.foreground
                        wrapMode: Text.Wrap
                        onLinkActivated: link => Shell.openExternal(link)
                    }
                }
                Component {
                    id: plain

                    // Coloured by the attachment's name (its extension picks the language).
                    TextEdit {
                        id: plainText

                        readonly property string problem: dialog.kind === "page" ? (dialog.attachment?.sourceProblem ?? "") : ""

                        objectName: "attachmentViewerText"
                        text: problem.length > 0 ? problem : dialog.kind === "page" ? (dialog.attachment?.source ?? "") : (dialog.attachment?.text ?? "")
                        textFormat: TextEdit.PlainText
                        // Drawn as a Text would be: a drag still scrolls, a click takes no focus.
                        readOnly: true
                        selectByMouse: false
                        activeFocusOnPress: false
                        color: dialog.foreground
                        font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                        font.pixelSize: Theme.fontSizeCode
                        wrapMode: TextEdit.Wrap

                        CodeHighlighter {
                            objectName: "attachmentViewerHighlighter"
                            document: plainText.textDocument
                            // A note that the source could not be read is not code.
                            path: plainText.problem.length > 0 ? "" : (dialog.attachment?.name ?? "")
                            background: dialog.surface
                        }
                    }
                }
            }
            Label {
                objectName: "attachmentViewerLoading"
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: dialog.kind === "loading"
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                text: qsTr("Loading the attachment…")
                color: dialog.muted
            }
            ColumnLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: dialog.kind === "failed"
                spacing: Theme.space.sm

                Item { Layout.fillHeight: true }
                Label {
                    objectName: "attachmentViewerProblem"
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: dialog.attachment?.problem ?? ""
                    color: dialog.foreground
                    wrapMode: Text.Wrap
                }
                ShellButton {
                    objectName: "attachmentViewerRetry"
                    Layout.alignment: Qt.AlignHCenter
                    text: qsTr("Try again")
                    onClicked: Shell.dispatch("attachment.viewer.retry")
                }
                Item { Layout.fillHeight: true }
            }
            Label {
                objectName: "attachmentViewerUnsupported"
                Layout.fillWidth: true
                Layout.fillHeight: true
                visible: dialog.kind === "unsupported" || (media.wanted && media.status === Loader.Error)
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                text: qsTr("This attachment cannot be shown here.")
                color: dialog.muted
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
        }
    }
}
