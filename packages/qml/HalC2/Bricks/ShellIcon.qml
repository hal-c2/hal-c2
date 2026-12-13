import QtQuick
import QtQuick.Controls.impl
import QtQuick.Shapes
import HalC2.Shell
import "js/lucide.js" as Lucide
import "js/sfSymbols.js" as SfSymbols

// An icon identified by its lucide id ("panel-left"; see js/lucide.js).
// On Apple platforms, mapped names render as SF Symbols through IconImage
// when the platform icon theme provides the symbol; elsewhere and for any
// symbol the platform lacks, it falls back to the lucide stroke path. The
// lucide stroke follows the icon scale (Theme.icon.stroke): thinner as the
// icon grows, so every size reads at the same weight.
Item {
    id: icon

    property string name: ""
    property real size: 16
    property color color: Theme.palette.color("text", "#e4e4e7")
    property real strokeWidth: Theme.icon.stroke(size)
    // Fills the outline too, for the filled variants (the favourites star).
    property bool filled: false
    property bool preferSystemSymbols: Qt.platform.os === "osx" || Qt.platform.os === "ios"

    readonly property string systemSymbol: icon.preferSystemSymbols
        ? SfSymbols.symbol(icon.name, icon.filled)
        : ""
    readonly property bool useSystemSymbol: sfImage.status === Image.Ready

    implicitWidth: size
    implicitHeight: size
    Accessible.ignored: true

    IconImage {
        id: sfImage
        objectName: "sfSymbolImage"
        anchors.fill: parent
        visible: icon.useSystemSymbol
        name: icon.systemSymbol
        color: icon.color
        sourceSize: Qt.size(Math.max(0, Math.ceil(icon.size)), Math.max(0, Math.ceil(icon.size)))
        fillMode: Image.PreserveAspectFit
    }

    Shape {
        objectName: "lucideFallback"
        visible: !icon.useSystemSymbol
        width: 24
        height: 24
        preferredRendererType: Shape.CurveRenderer
        transform: Scale {
            xScale: icon.size / 24
            yScale: icon.size / 24
        }

        ShapePath {
            strokeColor: icon.color
            strokeWidth: icon.strokeWidth
            fillColor: icon.filled ? icon.color : "transparent"
            capStyle: ShapePath.RoundCap
            joinStyle: ShapePath.RoundJoin

            PathSvg {
                path: Lucide.path(icon.name)
            }
        }
    }
}
