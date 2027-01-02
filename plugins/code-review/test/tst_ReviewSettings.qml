// Run from a hal-c2 checkout, with QT_QPA_PLATFORM=offscreen:
//   qmltestrunner -import apps/desktop/shell/tests/imports -import packages/qml \
//     -input plugins/code-review/test
import QtQuick
import QtTest
import "../ui" as Parts

// A TestCase is never visible, so what it types into lives beside it.
Item {
    id: test

    // The page has a `plugin` of its own, which hides the id below.
    readonly property QtObject host: plugin

    width: 900
    height: 3200

    readonly property var saved: ({
            host: "github",
            repositories: ["acme/api"],
            activation: "selective",
            ignoredAuthors: ["dependabot[bot]"],
            trustedLogins: [],
            reviewsPerAuthorPerDay: 10,
            reviewsPerRepositoryPerDay: 50,
            maxChangedLines: 2000,
            concurrency: 2,
            pollMinutes: 5,
            provider: "codex",
            model: "",
            prompt: "Review {{pr.number}}."
        })

    readonly property var sandboxMachines: ({
            os: { ready: true, reason: null },
            microvm: { ready: false, reason: "KVM is not available on this machine." },
            openshell: { ready: false, reason: "OpenShell is not installed on this MC. Install it from Settings › Review sandboxes." }
        })

    // The agents the `settings` call lists: built-in agents all run in HAL-C2's
    // AgentSandbox (OS / MicroVM), while OpenShell only runs Codex and Claude (and
    // Claude without an API key has no OpenShell route). `custom` cannot run in either.
    readonly property var providers: [
        { instanceId: "codex", name: "Codex", sandboxable: true, agentSandboxable: true, sandboxRefusal: null, models: [] },
        { instanceId: "antigravity", name: "Antigravity", sandboxable: false, agentSandboxable: true, sandboxRefusal: null, models: [] },
        { instanceId: "opencode", name: "OpenCode", sandboxable: false, agentSandboxable: true, sandboxRefusal: null, models: [] },
        { instanceId: "claudeAgent", name: "Claude", sandboxable: true, agentSandboxable: true, sandboxRefusal: "A review sandbox needs ANTHROPIC_API_KEY for Claude. Pick Claude via CLIProxyAPI as the review agent in Settings › Code review.", models: [] },
        { instanceId: "custom", name: "Custom", sandboxable: false, agentSandboxable: false, sandboxRefusal: null, models: [] }
    ]

    // The plugin object a settings page gets, with the MC part faked:
    // `settings` answers what is saved, and each save is recorded.
    QtObject {
        id: plugin

        property var environments: ["local"]
        property var saves: []

        property var trustedWarnings: []
        // The `reviews` topic's listener while the page follows it.
        property var listener: null

        function watch(topic, onValue, environment) {
            listener = topic === "reviews" ? onValue : listener;
            return 1;
        }

        function unwatch(watch) {
            listener = null;
        }

        function call(method, input, callback, environment) {
            callback({
                settings: test.saved,
                providers: test.providers,
                sandboxMachines: test.sandboxMachines,
                repositories: [],
                trustedWarnings: trustedWarnings
            }, null);
        }

        function saveSettings(values, callback, environment) {
            saves = saves.concat([values]);
            callback({}, null);
        }
    }

    Loader {
        id: loader

        width: test.width

        active: false
        sourceComponent: Parts.ReviewSettings {
            plugin: test.host
        }
    }

    TestCase {
        name: "ReviewSettings"
        when: windowShown

        function find(name) {
            return findChild(loader.item, name);
        }

        function init() {
            plugin.saves = [];
            plugin.trustedWarnings = [];
            loader.active = false;
            loader.active = true;
            tryVerify(() => loader.status === Loader.Ready && loader.item.loaded);
            // The window is sized once, when it opens, so it cannot follow the page:
            // a page taller than it puts Save and Discard out of the clicks' reach.
            verify(loader.item.implicitHeight <= test.height,
                   `the page is ${loader.item.implicitHeight}px tall: raise the test's height`);
        }

        function type(field, text) {
            field.forceActiveFocus();
            for (const each of text)
                keyClick(each);
        }

        function test_a_second_login_can_be_typed_after_a_comma() {
            const field = find("codeReviewSetting:trustedLogins");
            type(field, "a,");
            compare(field.text, "a,");
            type(field, " b");
            compare(field.text, "a, b");
            compare(loader.item.values.trustedLogins, ["a", "b"]);
            verify(loader.item.dirty);

            // Once editing ends the text is shown as the setting has it.
            type(field, ",");
            field.editingFinished();
            compare(field.text, "a, b");

            mouseClick(find("codeReviewSave"));
            compare(plugin.saves.length, 1);
            compare(plugin.saves[0].trustedLogins, ["a", "b"]);
        }

        function test_ignored_authors_take_a_second_login_too() {
            const field = find("codeReviewSetting:ignoredAuthors");
            field.forceActiveFocus();
            field.cursorPosition = field.text.length;
            type(field, ", renovate[bot]");
            compare(field.text, "dependabot[bot], renovate[bot]");
            compare(loader.item.values.ignoredAuthors, ["dependabot[bot]", "renovate[bot]"]);
        }

        // Unset, the sandbox is OpenShell: the page shows it picked, and says so when this
        // machine has none, or the agent cannot run in it.
        function test_an_unset_sandbox_is_openshell_and_warns_as_it_does() {
            compare(find("codeReviewSetting:sandbox").value, "openshell");
            const machineWarning = find("codeReviewSandboxMachine");
            verify(machineWarning.visible);
            verify(machineWarning.text.indexOf("Install it from Settings") >= 0);

            const agentWarning = find("codeReviewSandboxAgent");
            verify(!agentWarning.visible);
            loader.item.set("provider", "antigravity");
            verify(agentWarning.visible);
            verify(agentWarning.text.indexOf("Pick Claude or Codex") >= 0);

            loader.item.set("sandbox", "os");
            verify(!machineWarning.visible);
            verify(!agentWarning.visible);
        }

        // Under the OS sandbox, Antigravity, OpenCode, and Claude all run
        // without OpenShell agent or route warnings; only an unsupported agent warns.
        function test_built_in_os_sandbox_allows_antigravity_and_warns_only_when_unsupported() {
            loader.item.set("sandbox", "os");
            const agentWarning = find("codeReviewSandboxAgent");
            const routeWarning = find("codeReviewSandboxRoute");
            const machineWarning = find("codeReviewSandboxMachine");

            verify(!agentWarning.visible);
            verify(!routeWarning.visible);
            verify(!machineWarning.visible);

            loader.item.set("provider", "antigravity");
            verify(!agentWarning.visible);
            verify(!routeWarning.visible);

            loader.item.set("provider", "claudeAgent");
            verify(!agentWarning.visible);
            verify(!routeWarning.visible);

            loader.item.set("provider", "custom");
            verify(agentWarning.visible);
            verify(agentWarning.text.indexOf("its reviews fail") >= 0);

            // Picking an unavailable built-in sandbox tier warns with the machine reason.
            loader.item.set("provider", "antigravity");
            verify(!agentWarning.visible);
            loader.item.set("sandbox", "microvm");
            verify(machineWarning.visible);
            verify(machineWarning.text.indexOf("KVM is not available") >= 0);
        }

        // Under OpenShell, every review fails closed on an agent that cannot run in
        // OpenShell, so the settings say so before the first review does.
        function test_an_agent_that_cannot_run_in_openshell_is_warned_of() {
            loader.item.set("sandbox", "openshell");
            const warning = find("codeReviewSandboxAgent");
            verify(!warning.visible);
            loader.item.set("provider", "opencode");
            verify(warning.visible);
            verify(warning.text.indexOf("its reviews fail") >= 0);

            // Reviewing trusted pull requests here leaves only those that need a sandbox failing.
            loader.item.set("reviewTrustedOnThisMachine", true);
            verify(warning.visible);
            verify(warning.text.indexOf("that need one fail") >= 0);

            loader.item.set("provider", "codex");
            verify(!warning.visible);
        }

        // Under OpenShell, a sign-in that does not reach a sandbox shows the MC's reason
        // naming what to pick instead before the first review fails on it.
        function test_an_agent_with_no_way_to_its_model_in_openshell_is_warned_of() {
            loader.item.set("sandbox", "openshell");
            const warning = find("codeReviewSandboxRoute");
            verify(!warning.visible);
            loader.item.set("provider", "claudeAgent");
            verify(warning.visible);
            verify(warning.text.indexOf("Every review runs in a sandbox, where Claude fails") >= 0);
            verify(warning.text.indexOf("Pick Claude via CLIProxyAPI") >= 0);
            verify(!find("codeReviewSandboxAgent").visible);

            loader.item.set("reviewTrustedOnThisMachine", true);
            verify(warning.text.indexOf("that need a sandbox fail with") >= 0);

            loader.item.set("provider", "opencode");
            verify(!warning.visible);
        }

        // A trusted login another account holds now is named, so the user can take
        // it off the list instead of wondering why its pull requests wait.
        function test_a_trusted_login_in_other_hands_is_warned_of() {
            plugin.trustedWarnings = [{
                login: "hubot",
                message: "Trusted login hubot is held by another account now, so its new holder is not trusted."
            }];
            loader.item.load();
            tryVerify(() => loader.item.trustedWarnings.length === 1);
            const warning = find("codeReviewTrustedWarning");
            verify(warning !== null && warning.visible);
            verify(warning.text.indexOf("another account") >= 0);
        }

        // A look that reads a login in other hands warns of it on the page already
        // open, and one that reads it back in its account's takes the warning away.
        function test_a_look_warns_of_a_login_while_the_page_is_open() {
            compare(loader.item.trustedWarnings.length, 0);
            plugin.listener({
                reviews: [],
                trustedWarnings: [{
                        login: "hubot",
                        message: "Trusted login hubot is held by another account now, so its new holder is not trusted."
                    }]
            });
            tryVerify(() => find("codeReviewTrustedWarning") !== null && find("codeReviewTrustedWarning").visible);
            plugin.listener({
                reviews: [],
                trustedWarnings: []
            });
            tryVerify(() => loader.item.trustedWarnings.length === 0);
            verify(!loader.item.dirty, "a look's warnings are no edit of the user's");
        }

        function test_a_repository_can_post_its_verdicts_its_own_way() {
            const choice = find("codeReviewVerdicts:acme/api");
            compare(choice.value, "");
            choice.picked("decision");
            compare(choice.value, "decision");
            compare(loader.item.values.verdictAsCommentByRepository, { "acme/api": false });
            choice.picked("comment");
            compare(choice.value, "comment");
            mouseClick(find("codeReviewSave"));
            compare(plugin.saves[0].verdictAsCommentByRepository, { "acme/api": true });
            choice.picked("");
            compare(choice.value, "");
            compare(loader.item.values.verdictAsCommentByRepository, {});
        }

        // A host reads a repository's name in any case, and so do the reviews.
        function test_a_repository_saved_in_another_case_shows_and_loses_its_own_choice_data() {
            return [
                { tag: "activation", key: "activationByRepository", choice: "codeReviewActivation:acme/api", saved: "selective", shown: "selective", next: "automatic", stored: "automatic" },
                { tag: "publishing", key: "publishingByRepository", choice: "codeReviewPublishing:acme/api", saved: "automatic", shown: "automatic", next: "draft", stored: "draft" },
                { tag: "verdicts", key: "verdictAsCommentByRepository", choice: "codeReviewVerdicts:acme/api", saved: true, shown: "comment", next: "decision", stored: false }
            ];
        }

        function test_a_repository_saved_in_another_case_shows_and_loses_its_own_choice(data) {
            loader.item.set(data.key, { "Acme/API": data.saved, "acme/web": data.saved });
            const choice = find(data.choice);
            compare(choice.value, data.shown);
            choice.picked(data.next);
            compare(loader.item.values[data.key], { "acme/web": data.saved, "acme/api": data.stored });
            loader.item.set(data.key, { "Acme/API": data.saved });
            choice.picked("");
            compare(choice.value, "");
            compare(loader.item.values[data.key], {});
        }

        function test_discarding_shows_the_saved_logins_again() {
            const field = find("codeReviewSetting:trustedLogins");
            type(field, "a,");
            verify(loader.item.dirty);
            mouseClick(find("codeReviewDiscard"));
            compare(field.text, "");
            verify(!loader.item.dirty);
        }
    }
}
