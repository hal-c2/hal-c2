import QtQuick
import HalC2.Shell

// Controls side by side on a settings page, on as many lines as they need.
// `lineWidth` is what they take on one: whether they fit beside their text
// (Pages.stacks) follows from it, never from the width they were given.
Flow {
    id: controls

    readonly property real lineWidth: {
        let total = 0;
        for (let i = 0; i < children.length; ++i) {
            const control = children[i];
            if (control.visible && control.implicitWidth > 0) total += (total > 0 ? spacing : 0) + control.implicitWidth;
        }
        return total;
    }

    spacing: Theme.space.sm
}
