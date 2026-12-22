
import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// A settings page's title, naming where the user is: "Settings / <section>",
// and what acts on the whole page (its children) at the right, or on lines of
// their own under the title where both do not fit. Give a label among them the
// height of a button (Theme.control.md), so its text sits on their line.
Item {
    id: crumb

    property string section: ""
    default property alias actions: controls.data
    readonly property string text: qsTr("Settings / %1").arg(section)

    readonly property real titleWidth: Math.ceil(prefix.implicitWidth) + Theme.space.sm + sectionLabel.implicitWidth
    readonly property bool wraps: controls.lineWidth > 0 && width < titleWidth + Theme.space.sm + controls.lineWidth

    objectName: "settingsBreadcrumb"
    implicitWidth: titleWidth + (controls.lineWidth > 0 ? Theme.space.sm + controls.lineWidth : 0)
    implicitHeight: sectionLabel.implicitHeight + (wraps ? Theme.space.sm + controls.implicitHeight : 0)
    Accessible.role: Accessible.Heading
    Accessible.name: text

    // The section alone where the title does not fit: the navigation beside it
    // says these are the settings.
    Label {
        id: prefix

        visible: crumb.titleWidth <= crumb.width
        text: qsTr("Settings /")
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.title.size
        Accessible.ignored: true
    }

    Label {
        id: sectionLabel

        x: prefix.visible ? Math.ceil(prefix.implicitWidth) + Theme.space.sm : 0
        width: crumb.width - x - (crumb.wraps || controls.lineWidth === 0 ? 0 : controls.lineWidth + Theme.space.sm)
        text: crumb.section
        color: Theme.palette.color("ink", "#e4e4e7")
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
        wrapMode: Text.Wrap
        Accessible.ignored: true
    }

    // Beside the title they are centred on it, and it stays no taller than it
    // is: a page with buttons up here starts its title where every other does.
    SettingsControls {
        id: controls

        x: crumb.wraps ? 0 : crumb.width - width
        y: crumb.wraps ? sectionLabel.implicitHeight + Theme.space.sm : (sectionLabel.implicitHeight - implicitHeight) / 2
        width: crumb.wraps ? crumb.width : controls.lineWidth
    }
}
