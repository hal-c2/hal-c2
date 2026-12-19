// Something kept to a shape, as shadcn/ui's aspect-ratio: its height
// follows its width at `ratio`, width over height, so a picture, a video or
// a map keeps its shape as the layout gives it more or less room. What is
// in it fills it and is cut at its edges, rounded by `radius`.
//
//     AspectRatio {
//         width: parent.width
//         ratio: 16 / 9
//         radius: Look.radiusBox
//         Image { anchors.fill: parent; source: url("photo.jpg"); fillMode: Image.PreserveAspectCrop }
//     }
//
// Setting `height` yourself lets go of the shape; a layout that sizes it by
// width (a Column, a Flow) keeps it.
import Ljos.Ui
import Ljos.Core

Item {
    id: frame

    // Width over height: 16 / 9, 4 / 3, 1 for a square.
    property real ratio: 1
    // Round corners, cutting what is in it.
    property real radius: 0
    default property alias content: inside.data

    // A ratio of nothing or less is taken as a square, so the height is
    // never infinite or negative.
    readonly property real shape: ratio > 0 ? ratio : 1
    readonly property bool rounded: radius > 0

    implicitWidth: 240
    implicitHeight: width / shape
    height: width / shape
    clip: true

    // What is in it: drawn as it is when the corners are square, or
    // through a mask of the rounded shape when they are not.
    Item {
        id: inside
        anchors.fill: parent
        layer.enabled: frame.rounded
        opacity: frame.rounded ? 0 : 1
    }
    Rectangle {
        id: cut
        anchors.fill: parent
        radius: frame.radius
        // Only the mask's coverage counts, never its colour.
        fill: rgba(0, 0, 0, 1)
        layer.enabled: true
        visible: false
    }
    MultiEffect {
        anchors.fill: parent
        visible: frame.rounded
        source: inside
        maskSource: cut
        maskEnabled: true
    }
}
