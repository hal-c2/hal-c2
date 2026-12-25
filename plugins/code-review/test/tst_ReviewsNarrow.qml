// Run from a hal-c2 checkout with Ljós:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     plugins/code-review/test/tst_ReviewsNarrow.qml
import QtQuick
import QtQuick.Controls.Basic
import QtTest
import HalC2.Shell
import "../ui" as Parts

// hal-c2/hal-c2#3722: at the width of a phone or a side panel, at the normal and at
// twice the text size, nothing of the page is cut at an edge.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    // A review in `status` for the topic.
    function review(number, status, more) {
        return Object.assign({
            key: "acme/api#" + number,
            number: number,
            title: "Limit how often a client may ask",
            repository: "acme/api",
            author: "octocat",
            headBranch: "feature/limits",
            baseBranch: "main",
            status: status,
            headSha: "1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            url: "https://example.com/" + number
        }, more ?? {});
    }

    readonly property var waiting: review(13, "waiting", {
        verdict: "request-changes",
        version: "v1",
        sandboxed: true,
        threadId: "t-1"
    })
    readonly property var running: review(14, "running", {
        sandboxed: true,
        trigger: "octocat",
        threadId: "t-2"
    })
    readonly property var untrusted: review(15, "ready", {
        untrusted: "Opened by stranger, who is not a member or collaborator of the repository."
    })

    width: 1280
    height: 900

    QtObject {
        id: plugin

        property var environments: ["local"]
        property var listener: null
        property string summary: "The limiter **counts** each client."

        function watch(topic, callback, environment) {
            listener = callback;
            return 1;
        }

        function unwatch(id) {
        }

        function call(method, input, callback, environment) {
            callback(method === "review" ? {
                key: input.key,
                version: "v1",
                summary: plugin.summary,
                comments: [
                    {
                        id: "c1",
                        path: "src/a/long/way/down/cache.ts",
                        line: 9,
                        severity: "medium",
                        body: "Two requests can pass the check at once."
                    }
                ],
                general: [],
                validation: {}
            } : {
                version: "v1",
                verdict: "request-changes"
            }, null);
        }
    }

    Loader {
        id: loader

        width: 1280
        height: 900
        active: false
        sourceComponent: Parts.ReviewsPage {
            plugin: test.host
        }
    }

    TestCase {
        name: "ReviewsNarrow"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        // Opens the page at `data`'s width and text size with `reviews`, the first picked.
        function openPage(data, reviews) {
            loader.width = data.width;
            Theme.fontScale = data.scale;
            plugin.listener = null;
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && plugin.listener !== null);
            plugin.listener({
                watching: ["acme/api", "acme/web"],
                unwatched: [],
                activation: "selective",
                problem: "Reviews are paused: the agent hit its usage limit.",
                pausedUntil: "2026-12-23T19:00:00Z",
                reviews: reviews
            });
            tryVerify(() => find("codeReviewTitle").visible);
            waitForRendering(loader.item);
        }

        function cleanup() {
            Theme.fontScale = 1;
            loader.width = 1280;
            loader.height = 900;
            plugin.summary = "The limiter **counts** each client.";
        }

        // What of the page lies outside it, or is a control with its words cut.
        function cut() {
            const found = [];
            const walk = (item, control) => {
                if (!item.visible)
                    return;
                const name = item.objectName || control;
                const left = item.mapToItem(loader.item, 0, 0).x;
                if (item.width > 0 && (left < -0.5 || left + item.width > loader.item.width + 0.5))
                    found.push(name + " from " + Math.round(left) + " to " + Math.round(left + item.width));
                else if (item.text !== undefined && item.implicitWidth > item.width + 0.5 && item.width < 80)
                    found.push(name + " has " + Math.round(item.width) + " px for \"" + item.text + "\"");
                else if (item.truncated === true && control.length > 0)
                    found.push(name + " cuts \"" + item.text + "\"");
                const inside = !name.startsWith("codeReview:") && (item.clicked !== undefined || item.activated !== undefined) ? name || "a control" : control;
                for (const child of item.children)
                    walk(child, inside);
            };
            walk(loader.item, "");
            return found;
        }

        function widths() {
            const rows = [];
            for (const scale of [1, 2])
                for (const width of [360, 420, 480, 640])
                    rows.push({
                        tag: width + " px, text x" + scale,
                        width: width,
                        scale: scale
                    });
            return rows;
        }

        function test_nothing_is_cut_data() {
            return widths();
        }

        function test_nothing_is_cut(data) {
            for (const reviews of [[test.waiting, test.running, test.untrusted], [test.running], [test.untrusted]]) {
                openPage(data, reviews);
                tryVerify(() => cut().length === 0, 1000, cut().join("; "));
                // The findings are under the list where there is no room beside it.
                const beside = data.width >= 560 * data.scale;
                const list = find("codeReviewList");
                const detail = find("codeReviewDetail");
                compare(detail.mapToItem(loader.item, 0, 0).y > list.mapToItem(loader.item, 0, 0).y + list.height - 1, !beside);
                verify(list.height >= 60, "the list is " + list.height + " high");
                verify(detail.height >= 200, "the findings are " + detail.height + " high");
            }
        }

        function test_what_will_be_posted_is_not_cut_data() {
            return widths();
        }

        function test_what_will_be_posted_is_not_cut(data) {
            openPage(data, [test.waiting]);
            find("codeReviewPublish").clicked();
            tryVerify(() => find("codeReviewPublishConfirm").visible);
            tryVerify(() => cut().length === 0, 1000, cut().join("; "));
        }

        function test_a_short_window_scrolls_to_the_findings() {
            loader.height = 480;
            openPage({
                width: 640,
                scale: 2
            }, [test.waiting]);
            verify(find("codeReviewList").height >= 60, "the list is " + find("codeReviewList").height + " high");
            verify(find("codeReviewDetail").height >= 200, "the findings are " + find("codeReviewDetail").height + " high");
        }

        function test_each_scrollbar_takes_the_pointer_data() {
            return [
                {
                    tag: "a page that fits",
                    width: 412,
                    height: 1100,
                    scrolls: false
                },
                {
                    tag: "a page that scrolls",
                    width: 412,
                    height: 480,
                    scrolls: true
                }
            ];
        }

        // The page scrolls beside the list and the findings, not over their bars.
        function test_each_scrollbar_takes_the_pointer(data) {
            loader.height = data.height;
            plugin.summary = "The limiter counts each client. ".repeat(80);
            const many = [];
            for (let i = 0; i < 30; i++)
                many.push(test.review(100 + i, "waiting", {
                    verdict: "request-changes",
                    version: "v1",
                    threadId: "t-" + i
                }));
            openPage({
                width: data.width,
                scale: 1
            }, many);
            let page = find("codeReviewList").parent;
            while (page.interactive === undefined)
                page = page.parent;
            compare(page.interactive, data.scrolls);
            page.contentY = page.contentHeight - page.height;
            for (const name of ["codeReviewList", "codeReviewDetail"]) {
                const area = find(name);
                const bar = area.ScrollBar.vertical;
                tryVerify(() => bar.size < 1, 1000, name + " does not scroll");
                const y = area.height - 12;
                mousePress(area, area.width - bar.width / 2, y);
                verify(bar.pressed, "the bar of " + name + " does not take the pointer");
                mouseRelease(area, area.width - bar.width / 2, y);
            }
            const bar = page.ScrollBar.vertical;
            compare(bar.visible, data.scrolls);
            if (data.scrolls) {
                mousePress(page, page.width - bar.width / 2, page.height / 2);
                verify(bar.pressed, "the page's bar does not take the pointer");
                mouseRelease(page, page.width - bar.width / 2, page.height / 2);
            }
        }

        // With room for all of it, the page is as it was: what starts a review beside what
        // is watched, and the findings beside a list of at most 380.
        function test_a_wide_page_keeps_everything_side_by_side() {
            openPage({
                width: 1280,
                scale: 1
            }, [test.waiting]);
            const refresh = find("codeReviewRefresh");
            compare(Math.round(refresh.mapToItem(loader.item, refresh.width, 0).x), 1280 - 16);
            verify(find("codeReviewWatching").y < refresh.height);
            compare(find("codeReviewList").width, 380);
            compare(Math.round(find("codeReviewDetail").mapToItem(loader.item, 0, 0).x), 381);
        }

        // At most text sizes a control's width has a fraction. The controls still get
        // room for all of them: the last one does not fall to a second row.
        function test_the_controls_of_a_wide_page_stay_on_one_row_at_every_text_size() {
            openPage({
                width: 1900,
                scale: 1
            }, [test.waiting]);
            const wrapped = [];
            for (let step = 0; step < 60; step++) {
                Theme.fontScale = 1 + step * 0.0113;
                wait(1);
                if (find("codeReviewRefresh").y !== 0)
                    wrapped.push(Theme.fontScale.toFixed(4));
            }
            compare(wrapped.join(", "), "");
        }
    }
}
