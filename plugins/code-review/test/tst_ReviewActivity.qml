// Run from a hal-c2 checkout, with QT_QPA_PLATFORM=offscreen:
//   qmltestrunner -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/code-review/test
import QtQuick
import QtTest
import "../ui" as Parts

// What the reviews page and a review thread's header show while something is under way,
// against calls answered when a test says so.
Item {
    id: test

    width: 1100
    height: 700

    QtObject {
        id: plugin

        property var environments: ["laptop"]
        property string environment: "laptop"
        property var watchers: ({})
        // Calls not yet answered, by method.
        property var waiting: ({})

        function watch(topic, callback, environment) {
            watchers[topic] = callback;
            return 1;
        }

        function unwatch(handle) {
        }

        function call(method, input, callback, environment) {
            waiting[method] = callback;
        }

        function answer(method, result, error) {
            const callback = waiting[method];
            delete waiting[method];
            callback(result, error);
        }
    }

    Item {
        id: loader

        property Item item: null

        anchors.fill: parent
    }

    Component {
        id: page

        Parts.ReviewsPage {
            anchors.fill: parent
        }
    }

    Component {
        id: header

        Parts.ReviewHeader {
            width: loader.width
            thread: ({
                    id: "t-1",
                    environmentId: "laptop"
                })
        }
    }

    TestCase {
        name: "ReviewActivity"
        when: windowShown

        function load(component) {
            plugin.watchers = {};
            plugin.waiting = {};
            if (loader.item !== null)
                loader.item.destroy();
            loader.item = component.createObject(loader, {
                plugin: plugin
            });
            verify(loader.item !== null);
        }

        function review(status, version) {
            return {
                key: "acme/api#13",
                number: 13,
                title: "Limits",
                repository: "acme/api",
                author: "dana",
                status: status,
                headSha: "a1",
                baseBranch: "main",
                headBranch: "limits",
                verdict: version ? "comment" : "",
                version: version ?? "",
                url: "https://github.com/acme/api/pull/13"
            };
        }

        // The page with these reviews, the findings of the first still being read.
        function openPage(reviews) {
            load(page);
            tryVerify(() => plugin.watchers["reviews"] !== undefined);
            plugin.watchers["reviews"]({
                watching: ["acme/api"],
                unwatched: [],
                activation: "selective",
                reviews: reviews
            });
        }

        // The page at rest, with one review waiting to be published.
        function openRead() {
            openPage([review("waiting", "v1")]);
            tryVerify(() => plugin.waiting["review"] !== undefined);
            plugin.answer("review", {
                key: "acme/api#13",
                version: "v1",
                summary: "Fine.",
                comments: []
            }, null);
            tryVerify(() => motions().length === 0);
        }

        function openHeader(status) {
            load(header);
            tryVerify(() => plugin.watchers["threads"] !== undefined);
            plugin.watchers["threads"]({
                "t-1": review(status, "v1")
            });
            tryVerify(() => loader.item.visible);
        }

        function find(name) {
            return findChild(loader.item, name);
        }

        // The motions of the activity icons shown now in `root`, or in what is loaded.
        function motions(root) {
            const found = [];
            const walk = item => {
                if (!item.visible)
                    return;
                if (item.motion !== undefined && item.agentState !== undefined)
                    found.push(item.motion);
                for (const child of item.children)
                    walk(child);
            };
            walk(root ?? loader.item);
            return found;
        }

        function test_waiting_for_the_reviews_breathes_until_they_come() {
            load(page);
            compare(motions(), ["pulse"]);
            tryVerify(() => plugin.watchers["reviews"] !== undefined);
            plugin.watchers["reviews"]({
                watching: ["acme/api"],
                unwatched: [],
                activation: "selective",
                reviews: []
            });
            tryVerify(() => motions().length === 0);
        }

        function test_a_picked_review_shows_when_the_list_gets_its_height_late() {
            load(page);
            loader.item.anchors.fill = undefined;
            loader.item.width = 900;
            loader.item.height = 0;
            loader.item.selected = "laptop|acme/api#1";
            tryVerify(() => plugin.watchers["reviews"] !== undefined);
            plugin.watchers["reviews"]({
                watching: ["acme/api"],
                unwatched: [],
                activation: "selective",
                reviews: Array.from({
                    length: 20
                }, (_, i) => Object.assign(review("waiting"), {
                        key: "acme/api#" + (i + 1),
                        number: i + 1
                    }))
            });
            const list = find("codeReviewList");
            tryCompare(list, "count", 20);
            wait(0);
            loader.item.height = 500;
            tryVerify(() => list.currentItem !== null && list.height > 0);
            compare(list.currentIndex, 0);
            waitForRendering(list);
            const top = list.currentItem.mapToItem(list, 0, 0).y;
            verify(top >= 0 && top < list.height, "the picked review is at " + top);
        }

        function answers() {
            return [
                {
                    tag: "answered",
                    error: null
                },
                {
                    tag: "refused",
                    error: "GitHub is away."
                }
            ];
        }

        function test_looking_for_pull_requests_turns_until_it_answers_data() {
            return answers();
        }

        function test_looking_for_pull_requests_turns_until_it_answers(data) {
            openRead();
            mouseClick(find("codeReviewRefresh"));
            compare(find("codeReviewRefresh").text, "Looking…");
            compare(motions(), ["spin"]);
            plugin.answer("refresh", {}, data.error);
            compare(find("codeReviewRefresh").text, "Look now");
            compare(motions(), []);
        }

        function test_reading_the_findings_turns_until_they_are_read_data() {
            return answers();
        }

        function test_reading_the_findings_turns_until_they_are_read(data) {
            openPage([review("waiting", "v1")]);
            tryVerify(() => plugin.waiting["review"] !== undefined);
            tryVerify(() => motions().length === 1);
            compare(motions(), ["spin"]);
            plugin.answer("review", {
                key: "acme/api#13",
                version: "v1",
                summary: "Fine.",
                comments: []
            }, data.error);
            tryVerify(() => motions().length === 0);
        }

        function test_reading_what_will_be_posted_turns_until_it_is_read_data() {
            return answers();
        }

        function test_reading_what_will_be_posted_turns_until_it_is_read(data) {
            openRead();
            mouseClick(find("codeReviewPublish"));
            tryVerify(() => plugin.waiting["preview"] !== undefined);
            tryVerify(() => motions().length === 1);
            compare(motions(), ["spin"]);
            plugin.answer("preview", {
                version: "v1",
                verdict: "comment",
                body: "Fine.",
                comments: []
            }, data.error);
            tryVerify(() => motions().length === 0);
        }

        function states() {
            return [
                {
                    tag: "queued",
                    motions: ["pulse"]
                },
                {
                    tag: "running",
                    motions: ["spin"]
                },
                {
                    tag: "publishing",
                    motions: ["spin"]
                },
                {
                    tag: "waiting",
                    motions: []
                },
                {
                    tag: "failed",
                    motions: []
                },
                {
                    tag: "published",
                    motions: []
                }
            ];
        }

        function test_the_list_names_a_state_with_what_moves_in_it_data() {
            return states();
        }

        function test_the_list_names_a_state_with_what_moves_in_it(data) {
            openPage([review(data.tag), Object.assign(review(data.tag), {
                    key: "acme/api#14",
                    number: 14
                })]);
            tryVerify(() => find("codeReview:acme/api#14") !== null);
            compare(motions(), data.motions);
        }

        function test_the_header_turns_while_its_agent_works_and_breathes_while_it_waits_data() {
            return states();
        }

        function test_the_header_turns_while_its_agent_works_and_breathes_while_it_waits(data) {
            openHeader(data.tag);
            compare(motions(), data.motions);
        }

        function test_the_confirmation_turns_until_the_post_is_read() {
            openHeader("waiting");
            mouseClick(find("codeReviewPublish"));
            const confirmation = find("codeReviewConfirmPublish");
            tryVerify(() => confirmation.opened);
            compare(motions(confirmation.contentItem), ["spin"]);
            const reading = confirmation.height;
            plugin.answer("preview", {
                version: "v1",
                verdict: "comment",
                body: "Fine.",
                comments: []
            }, null);
            tryVerify(() => motions(confirmation.contentItem).length === 0);
            tryVerify(() => confirmation.height > reading);
            confirmation.close();
        }
    }
}
