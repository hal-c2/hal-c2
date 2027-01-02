// providers/antigravity.feature (@shared): Settings → Providers' page of an Antigravity
// instance, its access by API key and its runtime, and an edit's approval in the conversation.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  chooseRow,
  fixture,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { hostState, plain } from "../threadWorld.ts";
import { addFileChange, addItem, itemsOf, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";

const METHODS: Record<string, string> = {
  "Gemini API key": "gemini-api-key",
  "Agent Platform": "agent-platform",
};
const page = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");
const row = (ctx: SettingsWorld, id: string) =>
  sectionState(ctx).rows.find((candidate) => candidate.id === id)?.text;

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
  let tell: (state: never) => void = () => {};
  mc(ctx).providerAuth = (_instanceId, onState) => {
    tell = onState;
    return () => {};
  };
  mc(ctx).on("provider.auth.start", () => {
    Object.assign(entry, {
      status: "ready",
      auth: { ...(entry.auth as object), status: "authenticated" },
    });
    delete entry.message;
    tell({ phase: "succeeded", message: "Connected to Antigravity." } as never);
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
  /^the Antigravity instance uses (Gemini API key|Agent Platform) and has not connected yet$/,
  usesKey,
);
step("the Antigravity instance uses a Gemini API key", (ctx: SettingsWorld) =>
  usesKey(ctx, "Gemini API key"),
);

async function openSetup(ctx: SettingsWorld) {
  await openSection(ctx, "providers");
  await chooseRow(ctx, "Antigravity");
}
step("the user opens its setup", openSetup);

/** The setup names `method` as the way in and has a "Connect", with no word of Google. */
async function offersConnect(ctx: SettingsWorld, method: string) {
  expect(page(ctx)).toMatch(new RegExp(`Connect with ${method} to (use Antigravity|load models)`));
  expect(row(ctx, "connect-antigravity")).toMatch(new RegExp(`Connect +with ${method}`));
  expect(await paneWords(ctx)).toContain(`Connect with ${method}`);
  for (const words of ["Google", "Sign in"]) expect(page(ctx)).not.toContain(words);
}

step(
  /^it describes access by (Gemini API key|Agent Platform) and offers "Connect"$/,
  async (ctx: SettingsWorld, method: string) => {
    await offersConnect(ctx, method);
    await chooseRow(ctx, "Connect");
    expect(
      mc(ctx)
        .callsTo("provider.auth.start")
        .map(({ payload }) => payload),
    ).toEqual([{ instanceId: "antigravity" }]);
  },
);

step('it does not mention Google account access or offer "Sign in"', async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Sign out");
  await pressKey(ctx, "y");
  await settle(ctx);
  // As before it connected (`offersConnect`), once it is signed out again.
  for (const words of ["Google", "Sign in"]) expect(page(ctx)).not.toContain(words);
  expect(row(ctx, "connect-antigravity")).toContain("Connect");
});

step("its authentication is cleared", async (ctx: SettingsWorld) => {
  await openSetup(ctx);
  await chooseRow(ctx, "Connect");
  expect(row(ctx, "connect-antigravity")).toBeUndefined();
  await chooseRow(ctx, "Sign out");
  expect(mc(ctx).callsTo("provider.auth.logout")).toEqual([]);
  await pressKey(ctx, "y");
  await settle(ctx);
  expect(mc(ctx).callsTo("provider.auth.logout")).toHaveLength(1);
});

step('it still describes access by Gemini API key and offers "Connect"', (ctx: SettingsWorld) =>
  offersConnect(ctx, "Gemini API key"),
);

// --- the runtime ----------------------------------------------------------------------------

step(
  "the MC has not yet reported whether the Antigravity runtime is installed",
  (ctx: SettingsWorld) => {
    fixture(ctx).local.providers = [instance({ installed: false })];
    // Followed, and nothing said of it yet.
    mc(ctx).providerInstall = () => () => {};
    mc(ctx).on("provider.install.start", () => ({}));
  },
);

step("the user opens Antigravity's provider settings", openSetup);

step("the runtime reads {string}", async (ctx: SettingsWorld, words: string) => {
  expect(row(ctx, "runtime-install")).toContain(words);
  expect(await paneWords(ctx)).toContain(words);
  expect(page(ctx)).not.toContain("not installed");
});

step("the user can install the runtime", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Install the runtime");
  expect(
    mc(ctx)
      .callsTo("provider.install.start")
      .map(({ payload }) => payload),
  ).toEqual([{ instanceId: "antigravity" }]);
});

// --- an edit's approval ---------------------------------------------------------------------

/** The call of an edit and its approval, as the MC sends them; `placed` with its counts and diff. */
async function askToEdit(ctx: TurnWorld, file: string, placed: boolean) {
  await startRun(ctx);
  const change = { id: "edit", fileName: file, status: "waiting" };
  if (placed) await addFileChange(ctx, "-const fee = 1;\n+const fee = 2;", change);
  else await addItem(ctx, "file_change", change);
  await addItem(ctx, "approval_request", {
    id: "asked",
    status: "waiting",
    requestId: "request-1",
    requestKind: "file-change",
    prompt: `Edit ${file}`,
  });
}

step(
  "Antigravity asks to edit {string} with text that matches no whole lines of the file",
  (ctx: TurnWorld, file: string) => askToEdit(ctx, file, false),
);

step("the approval is shown", async (ctx: TurnWorld) => {
  expect(hostState(ctx, "approvals").title).toBe("File change approval");
  expect(await snapshot(ctx)).toContain("Edit src/cart.ts");
});

step("it shows no inline preview of the edit", async (ctx: TurnWorld) => {
  const rows = itemsOf(ctx, "work").flatMap((item) => item.lines);
  expect(rows.length).toBeGreaterThan(0);
  expect(rows.map((row) => row.action)).not.toContain("diff.item");
  expect(rows.map((row) => plain(row.text)).join("\n")).not.toMatch(/[+-]\d/);
});
