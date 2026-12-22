// Steps for plugins/provider-manifest-settings.feature (@tui): the Providers
// page builds an instance's form from the `instanceSettings` the MC publishes
// on its provider entry, in the manifest's order, hidden fields left out.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

// Declared out of order on purpose: the page must follow `order`, not the array.
const GROK_FIELDS = [
  { key: "apiKey", label: "xAI API key", type: "secret", order: 1 },
  { key: "binaryPath", label: "Grok binary", type: "text", order: 0 },
  { key: "enabled", label: "enabled", type: "boolean", hidden: true },
];

step("the MC reports instance settings for Grok from its manifest", (ctx: SettingsWorld) => {
  fixture(ctx).local.providers = [
    {
      instanceId: "grok",
      driver: "grok",
      displayName: "Grok",
      enabled: true,
      instanceSettings: GROK_FIELDS,
    },
  ];
});

step("the user opens Settings › Providers in the terminal", async (ctx: SettingsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, "Grok");
});

step("Grok's form shows the fields the manifest declares, in their order", (ctx: SettingsWorld) => {
  const text = pageText(ctx);
  const binary = text.indexOf("Grok binary");
  const key = text.indexOf("xAI API key");
  expect(binary, text).toBeGreaterThanOrEqual(0);
  expect(key, text).toBeGreaterThan(binary);
  expect(text).not.toContain("enabled  ");
});

// --- providers/installed-clis.feature: the CLI a provider runs ------------------------------------

interface BinaryWorld extends SettingsWorld {
  binary?: { path: string; skipped: string };
}

step("Codex runs {string} because {string}", (ctx: BinaryWorld, path: string, skipped: string) => {
  ctx.binary = { path, skipped };
  fixture(ctx).local.providers = [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      binary: ctx.binary,
    },
  ];
});

step("the user looks at Codex in the provider settings", async (ctx: SettingsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  await chooseRow(ctx, "Codex");
});

step("it names the CLI it runs and why the other was skipped", (ctx: BinaryWorld) => {
  const text = pageText(ctx).replace(/\s+/g, " ");
  expect(text).toContain(`Runs ${ctx.binary?.path}`);
  expect(text).toContain(`${ctx.binary?.skipped}`);
});
