// plugins/plugin-contributions.feature ("A plugin's settings live with the other settings") and
// plugins/plugin-catalog.feature (installing a zip): the plugins an MC runs, on the plugins page.
// The fake MC is features/support/mcPluginWorld.ts.
import { plannerSettingsOpener } from "./planner.steps.ts";
import { expect } from "bun:test";
import * as NodeFS from "node:fs";

import { step } from "../../steps.ts";
import {
  answer,
  closePluginPage,
  fakePlugin,
  openPluginPage,
  plugin,
  question,
  REQUEST_PERMISSION,
  serveMcPlugins,
  state,
  words,
  type McPluginWorld,
} from "../mcPluginWorld.ts";
import { openPluginList, writeFile } from "../pluginWorld.ts";
import { chooseRow, fillField, mc, sectionState } from "../settingsWorld.ts";
import { settle } from "../world.ts";

step("an environment whose MC runs the plugin {string}", (ctx: McPluginWorld, id: string) => {
  serveMcPlugins(ctx, [id]);
});

// --- The list -------------------------------------------------------------------------------

step(
  "{string} is listed under its environment with its description, version, author and screenshots",
  (ctx: McPluginWorld, id: string) => {
    const listed = plugin(ctx, id);
    const page = words(ctx);
    expect(page).toContain("Plugins on This machine");
    expect(page).toContain(`${id} running · v${listed.version} · by ${listed.author.name}`);
    expect(page).toContain(listed.description);
    expect(page).toContain("1 screenshot: The review queue");
  },
);

step(
  "{string} is listed as {word} because {string}",
  (ctx: McPluginWorld, id: string, status: string, reason: string) => {
    Object.assign(plugin(ctx, id), { status, error: reason });
  },
);

step("the card of {string} says {string}", (ctx: McPluginWorld, _id: string, text: string) => {
  expect(words(ctx)).toContain(text);
});

step("the card of {string} offers no restart", async (ctx: McPluginWorld, id: string) => {
  await openPluginPage(ctx, id);
  expect(words(ctx)).not.toContain("Restart");
  await closePluginPage(ctx);
});

step(
  "the user opens the settings of {string}",
  (ctx: McPluginWorld, id: string) =>
    // The planner's settings are the page of its command when a plan is seeded.
    plannerSettingsOpener(ctx, id)?.() ?? openPluginPage(ctx, id),
);

step("the settings say {string}", (ctx: McPluginWorld, text: string) => {
  expect(words(ctx)).toContain(text);
});

step("the settings offer no restart", (ctx: McPluginWorld) => {
  expect(words(ctx)).not.toContain("Restart");
});

// --- Turning a plugin on ----------------------------------------------------------------------

step(
  "the user enables {string} and declines its permissions",
  async (ctx: McPluginWorld, id: string) => {
    await openPluginPage(ctx, id);
    await chooseRow(ctx, "Turn on");
    await answer(ctx, false);
  },
);

step("the user is shown each permission it asks for with its reason", (ctx: McPluginWorld) => {
  expect(question(ctx)).toContain(`${REQUEST_PERMISSION.label} (${REQUEST_PERMISSION.reason})`);
  expect(mc(ctx).callsTo("plugins.enable")).toEqual([]);
});

step("{string} runs only after the user accepts them", async (ctx: McPluginWorld, id: string) => {
  expect(mc(ctx).callsTo("plugins.enable")).toEqual([]);
  await answer(ctx, true);
  expect(
    mc(ctx)
      .callsTo("plugins.enable")
      .map((call) => call.payload),
  ).toEqual([{ id, acceptPermissions: [REQUEST_PERMISSION.id] }]);
  expect(plugin(ctx, id).status).toBe("running");
});

step("{string} stays disabled", (ctx: McPluginWorld, id: string) => {
  expect(mc(ctx).callsTo("plugins.enable")).toEqual([]);
  expect(mc(ctx).callsTo("plugins.disable")).toEqual([]);
  expect(plugin(ctx, id).status).toBe("disabled");
});

// --- Settings ---------------------------------------------------------------------------------

step(
  "the plugin {string} declares a server address and a secret token",
  (ctx: McPluginWorld, id: string) => {
    state(ctx).list.push(
      fakePlugin(id, {
        settingsSchema: [
          { key: "server", label: "Server address", type: "text" },
          { key: "token", label: "Access token", type: "secret" },
        ],
      }),
    );
  },
);

step("the page shows a field for each declared setting", (ctx: McPluginWorld) => {
  expect(words(ctx)).toContain("Server address not set");
  expect(words(ctx)).toContain("Access token not set");
});

step("saving it stores the settings on the MC", async (ctx: McPluginWorld) => {
  await chooseRow(ctx, "Server address");
  await fillField(ctx, "https://ntfy.example");
  await chooseRow(ctx, "Save settings");
  expect(
    mc(ctx)
      .callsTo("plugins.saveSettings")
      .map((call) => call.payload),
  ).toEqual([{ id: "ntfy", settings: { server: "https://ntfy.example" } }]);
  expect(plugin(ctx, "ntfy").settings).toEqual({ server: "https://ntfy.example" });
});

step("the plugin {string} declares a setting that takes JSON", (ctx: McPluginWorld, id: string) => {
  state(ctx).list.push(
    fakePlugin(id, { settingsSchema: [{ key: "topics", label: "Topics", type: "object" }] }),
  );
});

step("the user changes that setting to JSON that does not parse", async (ctx: McPluginWorld) => {
  await chooseRow(ctx, "Topics");
  await fillField(ctx, '{"alerts": ');
});

step("the page says the setting is not valid JSON", (ctx: McPluginWorld) => {
  expect(words(ctx)).toContain("Topics is not valid JSON.");
  expect(words(ctx)).not.toContain("Save settings");
});

step("it can be saved again once the JSON parses", async (ctx: McPluginWorld) => {
  await chooseRow(ctx, "Topics");
  await fillField(ctx, '{"alerts": true}');
  expect(words(ctx)).not.toContain("not valid JSON");
  await chooseRow(ctx, "Save settings");
  expect(
    mc(ctx)
      .callsTo("plugins.saveSettings")
      .map((call) => call.payload),
  ).toEqual([{ id: "ntfy", settings: { topics: { alerts: true } } }]);
});

const declare = (ctx: McPluginWorld, settingsSchema: any[]) => {
  state(ctx).list.push(fakePlugin("ntfy", { settingsSchema }));
};

const lastSave = (ctx: McPluginWorld) =>
  mc(ctx)
    .callsTo("plugins.saveSettings")
    .map((call) => call.payload as { id: string; settings: Record<string, unknown> })
    .at(-1);

step("the page is titled {string}", (ctx: McPluginWorld, title: string) => {
  expect(sectionState(ctx).title).toBe(title);
});

step("the plugin {string} declares a yes-or-no setting that starts off", (ctx: McPluginWorld) =>
  declare(ctx, [{ key: "sound", label: "Sound", type: "boolean", default: false }]),
);

step(
  "the plugin {string} declares a priority setting with the options low, high and a disabled urgent",
  (ctx: McPluginWorld) =>
    declare(ctx, [
      {
        key: "priority",
        label: "Priority",
        type: "choice",
        default: "high",
        options: [
          { value: "low", label: "Low" },
          { value: "high", label: "High" },
          { value: "urgent", label: "Urgent", disabled: true },
        ],
      },
    ]),
);

step("the plugin {string} declares a number setting", (ctx: McPluginWorld) =>
  declare(ctx, [{ key: "retries", label: "Retries", type: "number" }]),
);

step("the plugin {string} declares a long text setting", (ctx: McPluginWorld) =>
  declare(ctx, [{ key: "message", label: "Message", type: "longText" }]),
);

step("the user chooses the setting {string}", async (ctx: McPluginWorld, label: string) => {
  await chooseRow(ctx, label);
});

step(
  "the user types {string} into the setting {string}",
  async (ctx: McPluginWorld, text: string, label: string) => {
    await chooseRow(ctx, label);
    await fillField(ctx, text);
  },
);

step("the setting {string} reads {string}", (ctx: McPluginWorld, label: string, value: string) => {
  expect(words(ctx)).toContain(`${label} ${value}`);
});

step("no setting is waiting to be saved", (ctx: McPluginWorld) => {
  expect(words(ctx)).not.toContain("Save settings");
});

step(
  "saving it stores {string} as {word}",
  async (ctx: McPluginWorld, key: string, literal: string) => {
    await chooseRow(ctx, "Save settings");
    expect(lastSave(ctx)?.settings[key]).toEqual(JSON.parse(literal));
  },
);

step(
  "saving it stores {string} as the text {string}",
  async (ctx: McPluginWorld, key: string, text: string) => {
    await chooseRow(ctx, "Save settings");
    expect(lastSave(ctx)?.settings[key]).toBe(text);
  },
);

step("the user saves settings that {string} refuses", async (ctx: McPluginWorld, id: string) => {
  state(ctx).refuseSettings = "Reviewers must name at least one person.";
  await openPluginPage(ctx, id);
  await chooseRow(ctx, "Reviewers");
  await fillField(ctx, "nobody");
  await chooseRow(ctx, "Save settings");
});

step("the plugin's message is shown", (ctx: McPluginWorld) => {
  expect(words(ctx)).toContain("Reviewers must name at least one person.");
});

step("the saved settings are unchanged", (ctx: McPluginWorld) => {
  expect(plugin(ctx, "code-review").settings).toEqual({});
});

// --- Looking for plugins, restarting, checking the code ---------------------------------------

step("the MC runs no plugins", (ctx: McPluginWorld) => {
  state(ctx).list.length = 0;
});

step("the MC's plugins folder gains the plugin {string}", (ctx: McPluginWorld, id: string) => {
  state(ctx).pending.push(fakePlugin(id, { status: "disabled" }));
});

step("the user looks for plugins on that environment", async (ctx: McPluginWorld) => {
  await openPluginList(ctx);
  await chooseRow(ctx, "Look for plugins");
});

step("{string} is listed as disabled", (ctx: McPluginWorld, id: string) => {
  expect(mc(ctx).callsTo("plugins.rescan")).toHaveLength(1);
  expect(words(ctx)).toContain(`${id} disabled`);
});

step("{string} is listed as failed with its last error", (ctx: McPluginWorld, id: string) => {
  Object.assign(plugin(ctx, id), { status: "failed", lastError: "the review worker crashed" });
});

step("the user restarts {string}", async (ctx: McPluginWorld, id: string) => {
  await openPluginPage(ctx, id);
  expect(words(ctx)).toContain("Failed: the review worker crashed");
  await chooseRow(ctx, "Restart");
});

step("{string} runs again", (ctx: McPluginWorld, id: string) => {
  expect(
    mc(ctx)
      .callsTo("plugins.restart")
      .map((call) => call.payload),
  ).toEqual([{ id }]);
  expect(plugin(ctx, id).status).toBe("running");
  expect(words(ctx)).not.toContain("Failed");
});

step(
  "the code of {string} does not compile at line {int} of {string} because {string}",
  (ctx: McPluginWorld, _id: string, line: number, file: string, reason: string) => {
    state(ctx).compile = { ok: false, error: `${file}:${line}: ${reason}` };
  },
);

step("the code of {string} is fixed", (ctx: McPluginWorld) => {
  state(ctx).compile = { ok: true };
});

step("the user checks that {string} compiles", async (ctx: McPluginWorld, id: string) => {
  await openPluginPage(ctx, id);
  await chooseRow(ctx, "Check that its code compiles");
});

step(
  "the card of {string} says of its code {string}",
  (ctx: McPluginWorld, _id: string, text: string) => {
    expect(words(ctx)).toContain(text);
  },
);

step(
  "the sandbox of {string} cannot start because {string}",
  (ctx: McPluginWorld, id: string, reason: string) => {
    plugin(ctx, id).sandboxError = reason;
  },
);

step(
  "the card of {string} says of its sandbox {string}",
  (ctx: McPluginWorld, _id: string, text: string) => {
    expect(words(ctx)).toContain(text);
  },
);

step("the card of {string} offers no compile check", async (ctx: McPluginWorld, id: string) => {
  await openPluginPage(ctx, id);
  expect(words(ctx)).toContain("Running");
  expect(words(ctx)).not.toContain("Check that its code compiles");
  await closePluginPage(ctx);
});

// --- Installing from a zip --------------------------------------------------------------------

const gitea = () =>
  fakePlugin("gitea", { status: "disabled", permissions: [{ ...REQUEST_PERMISSION }] });

step("a zip file of the package {string}", (ctx: McPluginWorld) => {
  if (!ctx.mcPlugin) serveMcPlugins(ctx, []);
  state(ctx).installable = gitea();
  state(ctx).zipPath = writeFile(ctx, "gitea.zip", "PK");
  expect(NodeFS.existsSync(state(ctx).zipPath!)).toBe(true);
});

step("the user installs it on an environment", async (ctx: McPluginWorld) => {
  await openPluginList(ctx);
  await chooseRow(ctx, "Install a plugin from a zip file");
  await fillField(ctx, state(ctx).zipPath!);
});

step(
  "{string} is listed on that environment as disabled",
  async (ctx: McPluginWorld, id: string) => {
    expect(
      mc(ctx)
        .callsTo("plugins.install")
        .map((call) => call.payload),
    ).toEqual([{ attachmentId: "attachment-zip" }]);
    await settle(ctx);
    expect(words(ctx)).toContain(`${id} disabled`);
  },
);

step("turning it on asks for its permissions like any plugin", async (ctx: McPluginWorld) => {
  await openPluginPage(ctx, "gitea");
  await chooseRow(ctx, "Turn on");
  expect(question(ctx)).toContain(REQUEST_PERMISSION.label);
  await answer(ctx, false);
});

step("the package {string} is served as a zip at an address", (ctx: McPluginWorld) => {
  if (!ctx.mcPlugin) serveMcPlugins(ctx, []);
  state(ctx).installable = gitea();
  state(ctx).zipUrl = "https://plugins.example/gitea.zip";
});

step("the user installs that address on an environment", async (ctx: McPluginWorld) => {
  await openPluginList(ctx);
  await chooseRow(ctx, "Install a plugin from an address");
  await fillField(ctx, state(ctx).zipUrl!);
});

// "the user is warned that the plugin is not signed" is rest-plugins.steps.ts's.

step(
  "{string} is listed on that environment as disabled only after the user confirms",
  async (ctx: McPluginWorld, id: string) => {
    expect(mc(ctx).callsTo("plugins.install")).toEqual([]);
    expect(words(ctx)).not.toContain(`${id} disabled`);
    await answer(ctx, true);
    expect(
      mc(ctx)
        .callsTo("plugins.install")
        .map((call) => call.payload),
    ).toEqual([{ url: state(ctx).zipUrl, acceptUnsigned: true }]);
    expect(words(ctx)).toContain(`${id} disabled`);
  },
);
