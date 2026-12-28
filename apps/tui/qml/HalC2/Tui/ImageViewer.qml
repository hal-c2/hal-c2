import OpenTUI

// An image attachment open full size (ImageLightbox; `Shell.state.imageViewer`,
// null when closed): in the conversation pane's place, the image fitted with
// its aspect kept under a row naming it. The timeline stays mounted, so
// closing (Esc via the keymap, or a click) returns to the same scroll position.
// One of several shown together has its place among them between two buttons
// that step to the others, as the arrow keys do.
Rectangle {
    id: layer
    objectName: "imageViewer"
    readonly property var viewer: Shell.state.imageViewer ?? null

    visible: viewer !== null
    flexDirection: "column"
    flexGrow: 1
    flexShrink: 1
    alignItems: "center"
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    color: Theme.colors.bg
    onMouseDown: if (layer.viewer) Qt.callLater(layer.close)

    function close() {
        Shell.dispatch("image.close")
    }
    function step(mouse, action) {
        mouse.accepted = true
        Shell.dispatch(action)
    }

    Item {
        width: Math.max(1, Shell.state.layout.chatWidth - 4)
        height: 1
        flexDirection: "row"
        justifyContent: "space-between"

        Text {
            objectName: "imageViewerTitle"
            flexShrink: 1
            wrapMode: "none"
            text: layer.viewer ? layer.viewer.title : ""
            color: Theme.colors.text
        }
        Item {
            visible: (layer.viewer?.position ?? null) !== null
            flexDirection: "row"
            flexShrink: 0

            Text {
                objectName: "imageViewerPrevious"
                text: " ← "
                color: Theme.colors.accent
                onMouseDown: (mouse) => layer.step(mouse, "image.previous")
            }
            Text {
                objectName: "imageViewerPosition"
                text: layer.viewer?.position ?? ""
                color: Theme.colors.text
            }
            Text {
                objectName: "imageViewerNext"
                text: " → "
                color: Theme.colors.accent
                onMouseDown: (mouse) => layer.step(mouse, "image.next")
            }
        }
        Text {
            objectName: "imageViewerHint"
            flexShrink: 0
            text: layer.viewer ? layer.viewer.hint : ""
            color: Theme.colors.dim
        }
    }
    Item {
        flexGrow: 1
        width: Math.max(1, Shell.state.layout.chatWidth - 2)
        alignItems: "center"
        justifyContent: "center"

        Text {
            objectName: "imageViewerNote"
            visible: (layer.viewer?.note ?? null) !== null
            text: layer.viewer?.note ?? ""
            color: Theme.colors.dim
        }
        Image {
            objectName: "imageViewerImage"
            visible: (layer.viewer?.source ?? null) !== null
            width: layer.viewer ? layer.viewer.columns : 0
            height: layer.viewer ? layer.viewer.rows : 0
            fit: "fill"
            protocol: Shell.state.graphics.protocol
            source: layer.viewer ? layer.viewer.source : null
        }
    }
}
