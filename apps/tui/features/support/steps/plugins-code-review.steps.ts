// source-control/agent-code-review.feature: code-review's settings on the plugins page. The
// terminal draws the schema the plugin declares (plugin.json), not the plugin's own settings
// QML, which needs Ljós; the MC's own proofs are the MC's.
import { expect } from "bun:test";
import * as NodeFS from "node:fs";

import { step } from "../../steps.ts";
import {
  fakePlugin,
  openPluginPage,
  plugin,
  serveMcPlugins,
  words,
  type McPluginWorld,
} from "../mcPluginWorld.ts";
import { chooseRow, fillField, mc } from "../settingsWorld.ts";

const MANIFEST = new URL("../../../../../plugins/code-review/plugin.json", import.meta.url);

step('an MC running the plugin "code-review" with GitHub as its host', (ctx: McPluginWorld) => {
  const manifest = JSON.parse(NodeFS.readFileSync(MANIFEST, "utf8"));
  const state = serveMcPlugins(ctx, []);
  state.list.push(
    fakePlugin("code-review", {
      name: manifest.name,
      settingsSchema: manifest.settings,
      settings: { host: "github" },
    }),
  );
});

step(
  "GitHub, GitLab, Forgejo, Bitbucket and Azure DevOps are offered as hosts",
  (ctx: McPluginWorld) => {
    expect(words(ctx)).toContain(
      "Offered: GitHub, GitLab (coming later), Forgejo, Bitbucket (coming later), Azure DevOps (coming later)",
    );
  },
);

step("only GitHub and Forgejo can be chosen today", async (ctx: McPluginWorld) => {
  // Each Enter takes the next host that can be chosen; the ones coming later are passed over.
  await chooseRow(ctx, "Source control host");
  expect(words(ctx)).toContain("Source control host Forgejo");
  await chooseRow(ctx, "Source control host");
  expect(words(ctx)).toContain("Source control host GitHub");
});

// --- An agent only a sandbox runs --------------------------------------------------------------

const UNNAMED = "Claude is not installed on this machine, so its reviews fail until you type the";

step("pull requests are not trusted and OpenShell is installed", (ctx: McPluginWorld) => {
  Object.assign(plugin(ctx, "code-review").settings, {
    provider: "codex",
    sandbox: "openshell",
    reviewTrustedOnThisMachine: false,
  });
});

step("Claude is not installed on this machine", (ctx: McPluginWorld) => {
  // As the MC lists it: known, able to run in the sandbox, with no models to pick from.
  const listed = (instanceId: string, name: string, models: ReadonlyArray<unknown>) => ({
    instanceId,
    name,
    installed: models.length > 0,
    sandboxable: true,
    agentSandboxable: true,
    sandboxRefusal: null,
    models,
  });
  mc(ctx).on("plugins.call", (payload: { method: string }) => {
    expect(payload.method).toBe("settings");
    return {
      providers: [
        listed("codex", "Codex", [{ slug: "gpt-5.6", name: "GPT-5.6", isDefault: true }]),
        listed("claudeAgent", "Claude", []),
      ],
      sandboxMachines: {},
      trustedWarnings: [],
    };
  });
});

step("the user picks Claude in the review settings", async (ctx: McPluginWorld) => {
  await openPluginPage(ctx, "code-review");
  expect(words(ctx)).not.toContain("not installed on this machine");
  await chooseRow(ctx, "Agent");
  await fillField(ctx, "claudeAgent");
  expect(words(ctx)).toContain("Agent claudeAgent");
});

step("the settings let them type the model to review with", async (ctx: McPluginWorld) => {
  expect(words(ctx)).toContain(UNNAMED);
  await chooseRow(ctx, "Model");
  await fillField(ctx, "claude-haiku-4-5");
  expect(words(ctx)).toContain("Model claude-haiku-4-5");
  expect(words(ctx)).not.toContain(UNNAMED);
  await chooseRow(ctx, "Save settings");
  const saves = mc(ctx).callsTo("plugins.saveSettings");
  expect(saves).toHaveLength(1);
  expect(saves[0]!.payload).toMatchObject({
    id: "code-review",
    settings: { provider: "claudeAgent", model: "claude-haiku-4-5" },
  });
});
