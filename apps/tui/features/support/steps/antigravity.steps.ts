// providers/antigravity.feature (@shared): Settings → Providers' page of an Antigravity
// instance, its access by API key and its runtime, and an edit's approval in the conversation.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  mc,
  openSection,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { hostState } from "../threadWorld.ts";
import { addItem, itemsOf, linesOf, setItem, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";

const METHODS: Record<string, string> = {
  "Gemini API key": "gemini-api-key",
  "Agent Platform": "agent-platform",
};
const page = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");
const rowLabelled = (ctx: SettingsWorld, label: string) =>
  sectionState(ctx).rows.find((row) => row.label === label);

/** An Antigravity instance as the MC's entry gives it, before its account is known. */
const instance = (fields: object = {}) => ({
  instanceId: "antigravity",
  driver: "antigravity",
  displayName: "Antigravity",
  enabled: true,
  installed: true,
  setup: { canAuthenticate: true, canInstall: true },
  models: [],
  ...fields,
});

step(
  "a connected environment with the project {string}",
  (_ctx: SettingsWorld, _project: string) => {},
);
step("Antigravity is enabled on that environment", (ctx: SettingsWorld) => {
  fixture(ctx).local.providers = [instance()];
});

// --- access by an API key -------------------------------------------------------------------

/** The instance's entry in the MC's words for access by `method` (`HalC2.Acp.Antigravity`). */
function usesKey(ctx: SettingsWorld, method: string) {
  const entry = instance({
    status: "warning",
    message: `Antigravity is installed. Connect with ${method} to load models.`,
    auth: { status: "unknown", type: METHODS[method], label: method },
  }) as Record<string, unknown>;
  fixture(ctx).local.providers = [entry];
  mc(ctx).on("provider.auth.start", () => {
    Object.assign(entry, {
      status: "ready",
      auth: { ...(entry.auth as object), status: "authenticated" },
    });
    delete entry.message;
    return { flowId: "flow-1" };
  });
  mc(ctx).on("provider.auth.logout", () => {
    Object.assign(entry, {
      status: "warning",
      message: `Connect with ${method} to use Antigravity and load models.`,
      auth: { ...(entry.auth as object), status: "unauthenticated" },
    });
    return {};
  });
}

step(
  "the Antigravity instance uses {word} {word} {word} and has not connected yet",
  (ctx: SettingsWorld, ...words: string[]) => usesKey(ctx, words.join(" ")),
);
