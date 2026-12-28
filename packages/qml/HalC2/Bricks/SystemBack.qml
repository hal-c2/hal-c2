import QtQml
import Ljos

// What takes the system's back (Android's gesture, button or key) while
// `active`. Android never sends it as a key, so a `Keys` handler or a
// `Shortcut` hears nothing there; Ljós hands it to the last made `Back`, and
// with none the app goes to the background. This makes one each time it turns
// active, so of two popups the one opened last closes first.
Instantiator {
    id: root

    signal invoked

    active: false
    delegate: Back {
        onInvoked: root.invoked()
    }
}
