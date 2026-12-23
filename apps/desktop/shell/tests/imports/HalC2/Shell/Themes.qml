pragma Singleton
import QtQuick

// ThemeController as state a test sets directly; `calls` records what the
// bricks asked for.
QtObject {
    property string mode: "system"
    property bool editorOpen: false
    property string themeId: ""
    property var halves: ({})
    property string resolvedId: "hal-c2"
    property var chosen: ({ light: "hal-c2", dark: "hal-c2" })
    property var available: []
    property var standardPictures: ({})
    property var roles: ["canvas", "accent"]
    property var families: [{ title: "Foundation", roles: ["canvas"] }, { title: "Brand & content", roles: ["accent"] }]
    // The editor's draft, and what an import waits on.
    property var editing: ({})
    property var opened: ({})
    property bool inspecting: false
    property var picked: ({})
    property string importError: ""
    property var importConflicts: []
    property bool importOpen: false
    property string exportId: ""
    property var calls: []
    // restoreDefaults fails, as a device that cannot save does.
    property bool failSaves: false

    function record(name, args) {
        calls = calls.concat([{ name: name, args: args }]);
        return true;
    }
    function setMode(next) {
        mode = next;
        return record("setMode", [next]);
    }
    function choose(id) {
        themeId = id;
        resolvedId = id || "hal-c2";
        return record("choose", [id]);
    }
    function chooseHalf(appearance, id) {
        return record("chooseHalf", [appearance, id]);
    }
    // The active theme here is one of this device's own, so its draft carries its id.
    function draft(id) {
        record("draft", [id]);
        return { id: id || "active-custom", label: "HAL-C2", appearance: "dark", colors: { canvas: "#000000", accent: "#ffffff" } };
    }
    function edit(next) {
        editing = next;
        opened = next;
        editorOpen = true;
        return record("edit", [next]);
    }
    // Like the controller: a change with the editor closed is dropped.
    function setEditing(next) {
        if (!editorOpen)
            return;
        editing = next;
    }
    // The close a press outside is: the draft stays only when it differs
    // from what the editor opened on, as in the controller.
    function hideEditor() {
        if (!editorOpen)
            return;
        editorOpen = false;
        if (JSON.stringify(editing) === JSON.stringify(opened))
            editing = {};
        record("hideEditor", []);
    }
    function derive(canvas, accent) {
        return ({});
    }
    function pick(color) {
        inspecting = false;
        picked = { color: color, role: "", roles: [], count: 0 };
    }
    function requestRemoveMany(ids) {
        return record("requestRemoveMany", [ids]);
    }
    function requestRemove(id) {
        return record("requestRemove", [id]);
    }
    function clearImport() {
        importError = "";
        importConflicts = [];
    }
    function resolveImport(choice) {
        // Records every call faithfully; the brick guards its own cancel.
        clearImport();
        return record("resolveImport", [choice]);
    }
    function saveCustom(theme) {
        record("saveCustom", [theme]);
        return "saved";
    }
    function duplicate(id) {
        record("duplicate", [id]);
        return id + "-copy";
    }
    function duplicateStandard() {
        record("duplicateStandard", []);
        return "hal-c2-copy";
    }
    function removeCustom(id) {
        return record("removeCustom", [id]);
    }
    function restoreDefaults() {
        record("restoreDefaults", []);
        if (failSaves) return false;
        mode = "system";
        themeId = "";
        halves = {};
        return true;
    }
    function clear() {
        failSaves = false;
        mode = "system";
        themeId = "";
        halves = {};
        resolvedId = "hal-c2";
        available = [];
        editing = {};
        opened = {};
        editorOpen = false;
        importOpen = false;
        exportId = "";
        calls = [];
    }
}
