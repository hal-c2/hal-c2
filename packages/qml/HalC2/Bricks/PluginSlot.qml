import QtQuick
import HalC2.Shell

// A named place in the shell that plugins contribute to (Contribution.slot).
// Its children are the built-in content: shown alone when no plugin
// contributes, and then by `mode`: "replace" puts the contributions in its
// place, "append" after it, "single_winner" only the first by plugin order.
// A slot that `fill`s hands each contribution the slot's whole area instead
// of a cell in a row (the window's overlays: a part over everything). A
// `vertical` slot stacks them, each as wide as the slot.
//
//   PluginSlot { name: "statusbar"; Text { text: qsTr("Ready") } }
Item {
    id: slot

    property string name: ""
    property string mode: "replace"
    property bool fill: false
    // Handed to contributions that declare `property var slotData`.
    property var slotData: ({})
    property bool vertical: false
    property real spacing: Theme.space.sm
    default property alias builtIn: fallback.data
    // The plugins shown here, in order.
    property var shown: []
    readonly property bool builtInVisible: slot.mode === "append" || slot.shown.length === 0
    property var items: []

    function rebuild() {
        for (const item of slot.items)
            item.destroy();
        const items = [];
        const shown = [];
        const offered = slot.name.length > 0 ? PluginRegistry.contributionsFor(slot.name) : [];
        for (const contribution of slot.mode === "single_winner" ? offered.slice(0, 1) : offered) {
            const holder = slot.fill ? fillContent : content;
            const given = Object.assign({}, contribution.given ?? {});
            if (slot.fill && contribution.mc === true)
                given.fill = true;
            const item = contribution.delegate.createObject(holder, given);
            if (slot.fill && item !== null && item instanceof Item)
                item.anchors.fill = holder;
            else if (slot.vertical && item !== null && item instanceof Item)
                item.width = Qt.binding(() => slot.width);
            if (contribution.mc === true && item !== null) {
                // An MC plugin's part is a PluginPart, which loads its file itself.
                if (item.slotData !== undefined)
                    item.slotData = Qt.binding(() => slot.slotData);
                items.push(item);
                shown.push(contribution.pluginId);
                continue;
            }
            let problem = "";
            if (item === null)
                problem = contribution.delegate.errorString();
            else if (!(item instanceof Item))
                problem = qsTr("the contribution cannot be drawn");
            if (problem.length > 0) {
                if (item !== null)
                    item.destroy();
                PluginRegistry.noteRender(contribution.pluginId, contribution.file, slot.name, problem);
                continue;
            }
            PluginRegistry.noteRender(contribution.pluginId, contribution.file, slot.name, "");
            if (item.slotData !== undefined)
                item.slotData = Qt.binding(() => slot.slotData);
            items.push(item);
            shown.push(contribution.pluginId);
        }
        slot.items = items;
        slot.shown = shown;
    }

    readonly property Item content: slot.vertical ? columnContent : rowContent

    // A vertical slot's items take its width, so its own is the widest
    // item's wish, not the column's.
    implicitWidth: slot.fill ? 0 : slot.vertical ? slot.items.reduce((widest, item) => Math.max(widest, item.implicitWidth), fallback.visible ? fallback.implicitWidth : 0) : content.implicitWidth
    implicitHeight: slot.fill ? 0 : content.implicitHeight
    onModeChanged: rebuild()
    onFillChanged: rebuild()
    onVerticalChanged: rebuild()
    Component.onCompleted: {
        PluginRegistry.mount(slot.name, 1);
        rebuild();
    }
    Component.onDestruction: PluginRegistry.mount(slot.name, -1)

    Connections {
        target: PluginRegistry
        function onRevisionChanged() {
            slot.rebuild();
        }
    }

    Item {
        id: fillContent

        anchors.fill: parent
        visible: slot.fill
    }

    Grid {
        id: rowContent

        visible: !slot.fill && !slot.vertical
        rows: 1
        columnSpacing: slot.spacing
        rowSpacing: 0
        verticalItemAlignment: Grid.AlignVCenter
    }

    Column {
        id: columnContent

        visible: !slot.fill && slot.vertical
        spacing: slot.spacing
    }

    Item {
        id: fallback

        parent: slot.content
        visible: slot.builtInVisible && children.length > 0
        implicitWidth: childrenRect.width
        implicitHeight: childrenRect.height
    }
}
