import Ljos.Blocks

// Each window's root: the user's layout, `<config>/shell.ljos` or
// `shell.qml` (the runtime gives the loader the one there is), when there is
// one that loads, else the built-in one: the Liquid Glass shell on macOS
// (Bricks/GlassShell.qml), and elsewhere the one desktop-qt loads by default
// (Bricks/DefaultShell.qml). The window shows the shell's Window, and a save
// of the user's file is applied with what the window holds kept
// (src/runtime.rs).
ShellLoader {
    objectName: "shellLoader"
    source: "shell.qml"
    fallback: Qt.platform.os === "osx" ? "HalC2/Bricks/GlassShell.qml" : "HalC2/Bricks/DefaultShell.qml"
}
