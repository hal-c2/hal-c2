// Run from a hal-c2 checkout:
//   ljos test --import apps/desktop/shell/tests/imports --import packages/qml \
//     packages/qml/HalC2/Bricks/test/tst_UsagePage.qml
import QtQuick
import QtTest
import HalC2.Bricks
import HalC2.Shell

// The usage page's figures: what a cost is made of, the order the metric
// ranks by, the model opened, and which figures are the last ones.
Item {
    id: test

    width: 900
    height: 2400

    // The fake shell of tests/imports: the app's own has no dispatchedActions.
    readonly property var fake: Shell

    UsageFixture {
        id: fixture
    }

    UsagePage {
        id: page

        anchors.fill: parent
    }

    TestCase {
        name: "UsagePage"
        when: windowShown

        function show(usage, model) {
            Shell.state = {
                usage: usage,
                usageModel: model ?? null
            };
            wait(0);
        }

        function init() {
            page.touch = false;
            page.breakdown = "model";
            test.fake.dispatchedActions = [];
            show(fixture.usage("cost"));
        }

        function cleanup() {
            Shell.state = {};
        }

        function all(item, name, found) {
            if (item.objectName === name && item.visible)
                found.push(item);
            for (const child of item.children)
                all(child, name, found);
            return found;
        }

        // Every text on screen under `item`, top to bottom as declared.
        function texts(item) {
            if (!item.visible)
                return [];
            const own = typeof item.text === "string" && item.text.length > 0 && item.contentItem === undefined ? [item.text] : [];
            return Array.from(item.children).reduce((said, child) => said.concat(texts(child)), own);
        }

        function shows(item, line) {
            verify(texts(item).includes(line), "\"" + line + "\" in: " + texts(item).join(" | "));
        }

        function modelNames() {
            return all(page, "usageModelRow", []).map(row => row.modelData.model);
        }

        function test_a_cost_says_what_it_is_made_of() {
            const byType = findChild(page, "usageCostByType");
            shows(byType, "Cost by token type · $20.00");
            shows(byType, "Not split · known only as a total");
            shows(byType, "<$0.01");
            shows(findChild(page, "usageCostBySpeed"), "Fast");
            // Not of tokens, nor where nothing is split.
            show(fixture.usage("tokens"));
            verify(!texts(page).some(line => line.startsWith("Cost by")));
            const whole = fixture.usage("cost");
            whole.summary.costs = null;
            show(whole);
            verify(!texts(page).some(line => line.startsWith("Cost by")));
        }

        function test_the_estimate_says_what_it_leaves_out() {
            shows(page, "4 sessions · API estimate · leaves out 0.4% of the tokens, which have no known price");
            show(fixture.usage("tokens"));
            shows(page, "4 sessions");
        }

        function test_the_metric_ranks_the_rows_and_the_chart_stays() {
            const chart = findChild(page, "usageChart");
            compare(modelNames(), ["opus", "gpt-5", "mystery-3"]);
            compare(chart.series.map(line => line.label), ["Codex", "Claude Code"]);
            show(fixture.usage("tokens"));
            compare(modelNames(), ["gpt-5", "opus", "mystery-3"]);
            compare(chart.series.map(line => line.label), ["Codex", "Claude Code"]);
            // A model without a price has its real share of the tokens.
            compare(texts(all(page, "usageModelRow", [])[2])[1], "<0.1%");
        }

        function test_the_chart_names_no_period_twice() {
            const dates = () => texts(findChild(page, "usageChart")).filter(line => line.startsWith("Mar"));
            compare(dates(), ["Mar 9", "Mar 10"]);
            const usage = fixture.usage("cost");
            const [first, last] = usage.summary.chart;
            usage.summary.chart = [Object.assign({}, first, { key: "Mar 8", label: "Mar 8" }), first, last];
            show(usage);
            compare(dates(), ["Mar 8", "Mar 9", "Mar 10"]);
        }

        function test_a_model_says_its_tokens_and_cost() {
            const [opus, , mystery] = all(page, "usageModelRow", []);
            compare(texts(opus), ["opus", "75.0%", "$15.00", "Claude Code · 990K tokens · 9.9K without a known price"]);
            compare(texts(mystery), ["mystery-3", "Unpriced", "Codex · 500 tokens"]);
        }

        function test_each_day_names_its_providers_in_place() {
            mouseClick(findChild(page, "usageBreakdown_period"));
            compare(modelNames(), []);
            const days = all(page, "usagePeriodRow", []);
            compare(texts(days[0]), ["Mar 10", "$16.00", "2.5M tokens · Codex $1.00 · Claude Code $15.00"]);
            show(fixture.usage("tokens"));
            compare(texts(all(page, "usagePeriodRow", [])[0]), ["Mar 10", "2.5M", "$16.00 · Codex 1.5M · Claude Code 1M"]);
        }

        function test_a_pressed_model_opens_its_figures_and_leaves_the_rows() {
            const row = all(page, "usageModelRow", [])[0];
            const button = findChild(row, "usageModelButton");
            mouseClick(button);
            const [asked] = test.fake.dispatchedActions.slice(-1);
            compare(asked.action, "usage.model");
            compare(asked.payload.model, "opus");
            const usage = Shell.state.usage;
            Shell.state = {
                usage: usage,
                usageModel: fixture.model("opus")
            };
            wait(0);
            compare(all(page, "usageModelRow", [])[0], row);
            for (const line of ["Cost per million tokens", "$15.30", "Output · 60K reasoning", "Cache hit rate, of input tokens", "60.0%", "Tokens without a known price", "Cost by speed · $15.00"])
                shows(row, line);
            verify(findChild(row, "usageModelTrend").visible);
            verify(!findChild(row, "usageModelNotSplit").visible);
        }

        function test_a_model_without_a_price_offers_to_set_one() {
            show(fixture.usage("cost"), fixture.model("mystery-3"));
            const row = all(page, "usageModelRow", [])[2];
            shows(row, "No known price");
            shows(row, "The cost of each token type and speed is not counted.");
            verify(!texts(row).some(line => line.includes("$")), texts(row).join(" | "));
            mouseClick(findChild(row, "usageSetPrice"));
            const asked = test.fake.dispatchedActions.slice(-2);
            compare(asked.map(each => each.action), ["usagePrices.open", "usagePrices.add"]);
            compare(asked[1].payload.model, "mystery-3");
            // The table of prices needs a wide window.
            page.touch = true;
            verify(!findChild(row, "usageSetPrice").visible);
        }

        function test_a_provider_left_out_stays_to_be_brought_back() {
            const codex = findChild(page, "usageProvider_codex");
            verify(codex.Accessible.checked);
            mouseClick(codex);
            const [asked] = test.fake.dispatchedActions.slice(-1);
            compare(asked.action, "usage.provider");
            compare(asked.payload.id, "codex");
            const usage = fixture.usage("cost");
            usage.providers[0].shown = false;
            show(usage);
            compare(findChild(page, "usageProvider_codex"), codex);
            verify(!codex.Accessible.checked);
            compare(codex.iconName, "");
        }

        function test_only_what_is_still_read_is_muted() {
            const usage = fixture.usage("cost");
            usage.summary.refreshing = true;
            usage.summary.providers[1].refreshing = true;
            usage.summary.models[1].refreshing = true;
            show(usage);
            const ink = name => findChild(page, name).color;
            const muted = page.muted;
            compare(ink("usageTotal"), muted);
            const amounts = all(page, "modelAmount", []).map(label => Qt.colorEqual(label.color, muted));
            compare(amounts, [false, true, false]);
            const said = name => texts(findChild(page, "usageProviderRow_" + name))[0];
            compare(said("codex"), "Codex  1 session · refreshing");
            compare(said("claude"), "Claude Code  3 sessions");
        }

        function test_the_window_before_stays_muted_until_the_next_has_figures() {
            const usage = fixture.usage("cost");
            usage.windowDays = 30;
            usage.waiting = "Reading the past 30 days… The past 7 days stay until then.";
            show(usage);
            shows(page, usage.waiting);
            verify(all(page, "modelAmount", []).every(label => Qt.colorEqual(label.color, page.muted)));
            verify(findChild(page, "usageWindow_30").selected);
        }

        function test_under_a_finger_every_control_is_a_finger_high() {
            page.touch = true;
            for (const name of ["usageProvider_codex", "usageBreakdown_period", "usageModelButton"])
                verify(findChild(page, name).height >= 44, name);
        }
    }
}
