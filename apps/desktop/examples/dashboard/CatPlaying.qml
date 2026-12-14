import QtQuick
import Qt.labs.lottieqt
import HalC2.Shell

// The cat at play (cat-playing.json), fitted into whatever box it is given.
// Qt Lottie paints at the frame size the file declares, so the painter is
// scaled instead of the item. Needs the Qt Lottie module (qt6-lottie); the
// dashboard falls back to the agent's initial when the import fails.
//
// It plays once as it is made and rests on its last frame, so an open drawer
// paints nothing; replay() plays it again. When the system or the "Reduce
// motion" setting asks for less motion it only shows that last frame.
LottieAnimation {
    id: cat

    // The file's frame (its "w" and "h"); the host resizes the item.
    readonly property size frame: Qt.size(1070, 456)
    readonly property bool still: Terminals.reduceMotion

    function replay() {
        if (!still)
            gotoAndPlay(startFrame);
    }

    function rest() {
        if (still && status === LottieAnimation.Ready)
            gotoAndStop(endFrame);
    }

    implicitHeight: width * frame.height / frame.width
    source: "cat-playing.json"
    autoPlay: !still
    loops: 1
    quality: LottieAnimation.HighQuality
    contentsScale: Math.min(width / frame.width, height / frame.height)

    onStillChanged: rest()
    onStatusChanged: rest()
    Component.onCompleted: rest()
}
