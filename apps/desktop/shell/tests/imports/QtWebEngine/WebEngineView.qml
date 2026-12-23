import QtQuick

// A web view with no engine behind it: `asked` is every address it was sent
// to, and the test says what the engine reports, in the order it likes.
Item {
    id: view

    enum LoadStatus { LoadStartedStatus, LoadStoppedStatus, LoadSucceededStatus, LoadFailedStatus }

    property url url
    property var profile: null
    property var asked: []
    property bool reporting: false
    readonly property QtObject settings: QtObject {
        property bool errorPageEnabled: true
        property bool focusOnNavigationEnabled: true
    }
    readonly property QtObject userScripts: QtObject {
        function clear() {
        }
        function insert(script) {
        }
    }

    signal loadingChanged(var info)

    // The engine names the page it shows. As in Ljós (ljos_webengine's
    // take_url), an address written while it does is shown and not gone to.
    function report(address) {
        reporting = true;
        url = address;
        reporting = false;
    }

    function load(status, address) {
        loadingChanged({ status: status, url: address });
    }

    function reload() {
    }

    onUrlChanged: if (!reporting)
        asked = asked.concat(url.toString())
}
