// source-control/agent-code-review.feature: code-review's settings on the plugins page. The
// terminal draws the schema the plugin declares (plugin.json), not the plugin's own settings
// QML, which needs Ljós; the MC's own proofs are the MC's.
import { expect } from "bun:test";
import * as NodeFS from "node:fs";

import { step } from "../../steps.ts";
import { fakePlugin, serveMcPlugins, words, type McPluginWorld } from "../mcPluginWorld.ts";
import { chooseRow } from "../settingsWorld.ts";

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
