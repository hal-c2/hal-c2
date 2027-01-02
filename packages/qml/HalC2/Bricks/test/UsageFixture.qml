import QtQuick

// What UsageController publishes, for the tests of the usage page: Claude at
// $15 and 1M tokens, Codex at $5 and 2M, over two days, by either metric.
QtObject {
    function providers(byTokens) {
        const claude = { id: "claude", label: "Claude Code", costUsd: 15, totalTokens: 1000000, sessions: 3, refreshing: false };
        const codex = { id: "codex", label: "Codex", costUsd: 5, totalTokens: 2000000, sessions: 1, refreshing: false };
        return byTokens ? [codex, claude] : [claude, codex];
    }

    function models(byTokens) {
        const opus = { provider: "claude", label: "Claude Code", model: "opus", costUsd: 15, totalTokens: 990100, unpriced: false, unpricedTokens: 9900, refreshing: false };
        const gpt = { provider: "codex", label: "Codex", model: "gpt-5", costUsd: 5, totalTokens: 1999500, unpriced: false, unpricedTokens: 0, refreshing: false };
        const mystery = { provider: "codex", label: "Codex", model: "mystery-3", costUsd: 0, totalTokens: 500, unpriced: true, unpricedTokens: 500, refreshing: false };
        return byTokens ? [gpt, opus, mystery] : [opus, gpt, mystery];
    }

    // What `total` is made of: opus' $15, and for the page Codex' $5 beside
    // it, known only as a total.
    function costs(total) {
        const part = (label, usd, text, unsplit) => ({ label: label, usd: usd, text: text, share: usd / total, unsplit: unsplit });
        const rest = total > 15 ? [part("Not split", total - 15, "$5.00", true)] : [];
        return {
            total: `$${total}.00`,
            byType: [part("Input", 4, "$4.00", false), part("Cached input", 0.004, "<$0.01", false), part("Output", 11, "$11.00", false)].concat(rest),
            bySpeed: [part("Standard speed", 9, "$9.00", false), part("Fast", 6, "$6.00", false)].concat(rest)
        };
    }

    function chart(cost, tokens) {
        return ["Mar 9", "Mar 10"].map((label, at) => ({
            key: label,
            label: label,
            heading: label,
            costUsd: cost[at],
            totalTokens: tokens[at]
        }));
    }

    function usage(metric) {
        const byTokens = metric === "tokens";
        const cost = [[4, 0], [1, 15]];
        const tokens = [[500000, 0], [1500000, 1000000]];
        return {
            open: true,
            metric: metric,
            windowDays: 7,
            shownDays: 7,
            waiting: "",
            windowLabel: "Mar 4 to Mar 10",
            environmentId: "",
            environments: [{ id: "env-1", label: "This machine", status: "ready" }],
            providers: [{ id: "codex", label: "Codex", shown: true }, { id: "claude", label: "Claude Code", shown: true }],
            scanning: false,
            refreshing: false,
            notices: [],
            message: "",
            detail: "",
            limits: {},
            summary: {
                costUsd: 20,
                totalTokens: 3000000,
                sessions: 4,
                unpricedShare: 0.0035,
                cacheSavingsUsd: 2,
                cachedInputTokens: 1200000,
                uncachedInputTokens: 1500000,
                cacheCreationTokens: 0,
                outputTokens: 300000,
                costs: costs(20),
                refreshing: false,
                providers: providers(byTokens),
                series: [{ id: "codex", label: "Codex" }, { id: "claude", label: "Claude Code" }],
                beside: [],
                models: models(byTokens),
                periods: [
                    { key: "2026-03-10", label: "Mar 10", costUsd: 16, totalTokens: 2500000, parts: { costUsd: cost[1], totalTokens: tokens[1] } },
                    { key: "2026-03-09", label: "Mar 9", costUsd: 4, totalTokens: 500000, parts: { costUsd: cost[0], totalTokens: tokens[0] } }
                ],
                chart: chart(cost, tokens)
            }
        };
    }

    // `opus` opened, or the model without a price.
    function model(name) {
        const unpriced = name === "mystery-3";
        return {
            provider: unpriced ? "codex" : "claude",
            model: name,
            costUsd: unpriced ? 0 : 15,
            totalTokens: unpriced ? 500 : 990100,
            unpriced: unpriced,
            unpricedTokens: unpriced ? 500 : 9900,
            perMillionUsd: unpriced ? null : 15.3,
            cacheHitRate: unpriced ? 0 : 0.6,
            tokens: unpriced ? [{ label: "Output", tokens: 500, share: 1 }] : [{ label: "Input", tokens: 300000, share: 0.303 }, { label: "Cached input", tokens: 450000, share: 0.4545 }, { label: "Output", tokens: 240100, share: 0.2425 }],
            reasoningTokens: unpriced ? 0 : 60000,
            costs: unpriced ? null : costs(15),
            chart: chart([[0], [unpriced ? 0 : 15]], [[0], [unpriced ? 500 : 990100]]),
            refreshing: false
        };
    }
}
