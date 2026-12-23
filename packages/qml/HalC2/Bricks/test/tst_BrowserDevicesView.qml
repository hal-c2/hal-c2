// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_BrowserDevicesView.qml
import QtQuick
import QtTest
import QtWebEngine
import HalC2.Bricks

// The frames follow the tab's page, whatever order the engine reports a
// superseded load in. The stand-in web view (tests/imports/QtWebEngine) loads
// nothing: each test plays the engine's reports.
Item {
    id: test

    readonly property string first: "http://localhost:1/"
    readonly property string other: "http://localhost:1/other"
    readonly property string third: "http://localhost:1/third"

    width: 800
    height: 600

    Component {
        id: devices

        BrowserDevicesView {
            width: 800
            height: 600
            presetIds: ["ipad-air"]
            pageUrl: test.first
        }
    }

    TestCase {
        name: "BrowserDevicesView"
        when: windowShown

        property var brick: null
        property var frame: null

        function init() {
            brick = createTemporaryObject(devices, test);
            frame = findChild(brick, "browserDevicesFrame-ipad-air");
            compare(frame.asked, [test.first]);
            frame.load(WebEngineView.LoadStartedStatus, test.first);
        }

        // The first page is in.
        function arrive() {
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
        }

        // The tab goes to `address` while the frame's load of `from` is on its
        // way, which the engine says stopped.
        function supersede(from, address) {
            brick.pageUrl = address;
            frame.load(WebEngineView.LoadStoppedStatus, from);
            frame.load(WebEngineView.LoadStartedStatus, address);
        }

        // What the frame shows, and where it was sent, once all is quiet.
        function settled(address, asked) {
            wait(1);
            compare(frame.url.toString(), address);
            compare(frame.asked, asked);
        }

        function test_follows_the_page() {
            arrive();
            brick.pageUrl = test.other;
            settled(test.other, [test.first, test.other]);
        }

        // The new page's load is given up as the old page comes in. The view
        // was told nothing loads any more, so nothing says the old one ended.
        function test_old_page_named_after_the_last_load_ended() {
            supersede(test.first, test.other);
            frame.load(WebEngineView.LoadStoppedStatus, test.other);
            frame.report(test.first);
            settled(test.other, [test.first, test.other, test.other]);
        }

        // The old page's end is taken for the new page's.
        function test_old_page_ends_as_the_new_one() {
            supersede(test.first, test.other);
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
            settled(test.other, [test.first, test.other, test.other]);
            frame.load(WebEngineView.LoadStoppedStatus, test.other);
            frame.report(test.other);
            settled(test.other, [test.first, test.other, test.other]);
        }

        function test_page_moves_twice_before_the_first_comes_in() {
            supersede(test.first, test.other);
            supersede(test.other, test.third);
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
            settled(test.third, [test.first, test.other, test.third, test.third]);
            frame.report(test.other);
            frame.load(WebEngineView.LoadSucceededStatus, test.other);
            settled(test.third, [test.first, test.other, test.third, test.third, test.third]);
        }

        // Each move of the page has its own late reports.
        function test_page_goes_back_and_forth() {
            supersede(test.first, test.other);
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
            wait(1);
            supersede(test.other, test.first);
            supersede(test.first, test.other);
            const sent = frame.asked.length;
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
            wait(1);
            compare(frame.url.toString(), test.other);
            compare(frame.asked.length, sent + 1);
        }

        function test_where_the_page_went_stays_data() {
            return [
                { tag: "redirect", address: "http://localhost:1/login" },
                { tag: "trailing slash", address: "http://localhost:1/other/" },
                { tag: "fragment", address: "http://localhost:1/other#top" }
            ];
        }

        function test_where_the_page_went_stays(data) {
            arrive();
            brick.pageUrl = test.other;
            frame.load(WebEngineView.LoadStartedStatus, test.other);
            frame.report(data.address);
            frame.load(WebEngineView.LoadSucceededStatus, data.address);
            settled(data.address, [test.first, test.other]);
        }

        // Nothing tells it from the old page coming in late, so it is sent on
        // once; a page that redirects again has answered.
        function test_redirect_to_the_page_it_left_is_no_loop() {
            arrive();
            brick.pageUrl = test.other;
            for (let i = 0; i < 3; ++i) {
                frame.load(WebEngineView.LoadStartedStatus, test.other);
                frame.report(test.first);
                frame.load(WebEngineView.LoadSucceededStatus, test.first);
                wait(1);
            }
            settled(test.first, [test.first, test.other, test.other]);
        }

        // A link followed in the frame itself, once it is on the page.
        function test_a_link_back_in_the_frame_stays() {
            arrive();
            brick.pageUrl = test.other;
            frame.load(WebEngineView.LoadStartedStatus, test.other);
            frame.report(test.other);
            frame.load(WebEngineView.LoadSucceededStatus, test.other);
            frame.load(WebEngineView.LoadStartedStatus, test.first);
            frame.report(test.first);
            frame.load(WebEngineView.LoadSucceededStatus, test.first);
            settled(test.first, [test.first, test.other]);
        }
    }
}
