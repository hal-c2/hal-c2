// A line of text that, when it changes, rolls the old text up and out as
// the new one comes up from under it; with reduced motion nothing moves,
// the old text fades out where it is as the new one fades in. Countdown
// rolls each digit with it, and TextRotate its words.
//
//     Roll { text: `${seconds}`; font.size: 32 }
//
// It is as wide as its text and clips what rolls; the one that holds it
// gives a screen reader the whole, so it reads nothing itself.
import Ljos.Ui
import Ljos.Core
import Ljos.Design

Item {
    id: roll

    property string text: ""
    property color color: Look.baseContent
    property alias font: incoming.font
    property alias align: incoming.align
    // How long a change takes.
    property int duration: Motion.movePanel

    // Whether it rolls, or with reduced motion fades.
    readonly property bool rolling: !Motion.reduced
    // The text it shows before this change, set by hand so that it keeps
    // the old one while the new comes in.
    property string was: ""
    // How far the new text still is below its place: 1 is a line down,
    // 0 is in place. (Reduced motion finishes an animation of a number of
    // our own at once; the fade is the new text's opacity, which it keeps.)
    property real below: 0
    // How far the change has come, 0 to 1, rolling or fading.
    readonly property real progress: rolling ? 1 - below : incoming.opacity
    readonly property bool changing: roller.running || fader.running

    implicitWidth: incoming.implicitWidth
    implicitHeight: incoming.implicitHeight
    clip: true

    Accessible.ignored: true

    // Whether it is made: the first text it is given shows as it is.
    property bool ready: false
    Component.onCompleted: {
        was = text
        ready = true
    }
    onTextChanged: {
        if (!ready || text === was && !changing) {
            was = text
        } else if (rolling) {
            fader.stop()
            incoming.opacity = 1
            roller.restart()
        } else {
            roller.stop()
            below = 0
            fader.restart()
        }
    }

    NumberAnimation {
        id: roller
        target: roll
        property: "below"
        from: 1
        to: 0
        duration: roll.duration
        easing.type: Easing.OutCubic
        onFinished: roll.was = roll.text
    }
    NumberAnimation {
        id: fader
        target: incoming
        property: "opacity"
        from: 0
        to: 1
        duration: roll.duration
        easing.type: Easing.InOutCubic
        onFinished: roll.was = roll.text
    }

    Text {
        id: outgoing
        visible: roll.was !== roll.text
        width: roll.width
        y: roll.rolling ? -roll.height * (1 - roll.below) : 0
        opacity: roll.rolling ? 1 : 1 - incoming.opacity
        text: roll.was
        color: roll.color
        font: incoming.font
        align: incoming.align
        elide: Text.ElideNone
        Accessible.ignored: true
    }
    Text {
        id: incoming
        width: roll.width
        y: roll.rolling ? roll.height * roll.below : 0
        text: roll.text
        color: roll.color
        align: Text.AlignHCenter
        elide: Text.ElideNone
        Accessible.ignored: true
    }
}
