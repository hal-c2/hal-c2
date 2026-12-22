// The model picker's favourite and hide chords reach the picker even while its
// search field has the focus (a focused field takes printable keys, so letters
// would type into the search instead).
import { afterEach, describe, expect, it } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  type ModelPreferenceChange,
  type ServerSettings,
} from "@hal-c2/contracts";

import { openOnThread, type ComposerWorld } from "../../features/support/steps/composer.steps.ts";
import { select } from "../../features/support/steps/controls.steps.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";

const METHOD = "hal-c2.updateModelPreferences";

const worlds: ComposerWorld[] = [];

/** Boot on thread t1 (its model codex/gpt-5) with the model picker open. */
async function openPicker(): Promise<ComposerWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  await pressKey(ctx, "Ctrl+Shift+M");
  await settle(ctx);
  expect(select(ctx)).toMatchObject({ open: true, kind: "model", status: "ready" });
  return ctx;
}

/** The changes the TUI sent the MC, oldest first. */
const sentChanges = (ctx: ComposerWorld): Array<Record<string, unknown>> =>
  ctx
    .fake!.settings.callsTo(METHOD)
    .flatMap((call) => (call.payload as { changes: Array<Record<string, unknown>> }).changes);

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

describe("the model picker's preference keys", () => {
  it("favourite and hide the highlighted model whether or not the search field has focus", async () => {
    const ctx = await openPicker();
    ctx.fake!.settings.on(METHOD, () => ({ version: 1 }));
    // A searchable model picker focuses its field; one without a field keeps none.
    expect(findObject(ctx, "selectSearch").get("focused")).toBe(select(ctx).searchable);

    await pressKey(ctx, "Ctrl+F");
    await settle(ctx);
    await pressKey(ctx, "Ctrl+D");
    await settle(ctx);

    const sent = sentChanges(ctx);
    expect(sent).toMatchObject([
      { type: "favorite", favorite: true },
      { type: "hidden", hidden: true },
    ]);
    // Both name the one highlighted model, and nothing was typed into the search.
    expect(sent[1]).toMatchObject({ provider: sent[0]!.provider, model: sent[0]!.model });
    expect(select(ctx).query).toBe("");
  });

  it("favourites the highlighted model, and a second press takes the favourite back", async () => {
    const ctx = await openPicker();
    // The MC keeps the favourite and pushes the settings back, as the real one does.
    let favorites: Array<{ provider: string; model: string }> = [];
    ctx.fake!.settings.on(METHOD, (payload: { changes: ModelPreferenceChange[] }) => {
      for (const change of payload.changes) {
        if (change.type !== "favorite") continue;
        favorites = favorites.filter(
          (entry) => !(entry.provider === change.provider && entry.model === change.model),
        );
        if (change.favorite) favorites.push({ provider: change.provider, model: change.model });
      }
      ctx.fake!.settings.emitServerSettings({
        ...DEFAULT_SERVER_SETTINGS,
        favorites,
      } as unknown as ServerSettings);
      return { version: 1 };
    });

    await pressKey(ctx, "Ctrl+F");
    await settle(ctx);
    expect(sentChanges(ctx)).toEqual([
      { type: "favorite", provider: "codex", model: "gpt-5", favorite: true },
    ]);
    expect(select(ctx).options[select(ctx).index]?.label).toBe("★ GPT-5");

    await pressKey(ctx, "Ctrl+F");
    await settle(ctx);
    expect(sentChanges(ctx)).toEqual([
      { type: "favorite", provider: "codex", model: "gpt-5", favorite: true },
      { type: "favorite", provider: "codex", model: "gpt-5", favorite: false },
    ]);
    expect(select(ctx).options[select(ctx).index]?.label).toBe("GPT-5");
  });
});
