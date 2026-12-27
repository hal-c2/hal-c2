// The composer's notice that a new thread starts on the fallback model, and the two ways
// off it: back to the default, or hidden for this usage window.
import { afterEach, describe, expect, it } from "bun:test";
import type { ModelSelection } from "@hal-c2/contracts";

import {
  emitRows,
  fallbackMc,
  type FallbackWorld,
  FALLBACK_PROVIDERS,
  HAIKU,
  inHours,
  openFallback,
  SOL,
} from "../../features/support/fallbackWorld.ts";
import { project } from "../../features/support/fakeClient.ts";
import { callsTo, composer, typeIntoPrompt } from "../../features/support/steps/composer.steps.ts";
import { pressKey, settle } from "../../features/support/world.ts";

const worlds: FallbackWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** Codex out of usage until `resetsAt`, and the prompt on a new thread. */
async function fellBack(
  resetsAt: string | null = inHours(2),
  arrange: (ctx: FallbackWorld) => void = () => {},
): Promise<FallbackWorld> {
  const ctx = { tags: [], cleanups: [] } as unknown as FallbackWorld;
  worlds.push(ctx);
  fallbackMc(ctx).spent.set("codex", resetsAt);
  arrange(ctx);
  await openFallback(ctx);
  await newThread(ctx);
  return ctx;
}

const newThread = async (ctx: FallbackWorld) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
};

const act = async (ctx: FallbackWorld, action: string) => {
  ctx.host!.dispatch(action);
  await settle(ctx);
};

const noticeText = (ctx: FallbackWorld) => {
  const fallback = composer(ctx).fallback;
  return fallback && [...fallback.lines, fallback.lastLine].filter(Boolean).join(" ");
};

const sendAndRead = async (ctx: FallbackWorld): Promise<ModelSelection> => {
  await typeIntoPrompt(ctx, "Build the cart");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  return (callsTo(ctx, "createThread").at(-1)!.args[0] as { modelSelection: ModelSelection })
    .modelSelection;
};

describe("a new thread on the fallback model", () => {
  it("says which, why and until when, and starts on it", async () => {
    const ctx = await fellBack();
    expect(noticeText(ctx)).toStartWith("Using Haiku: Codex is out of usage · resets ");
    expect(composer(ctx).fallback!.use).toBe("Use GPT-6.1 Sol");
    expect(await sendAndRead(ctx)).toMatchObject(HAIKU);
  });

  it("leaves the time out when nobody knows it", async () => {
    expect(noticeText(await fellBack(null))).toBe("Using Haiku: Codex is out of usage");
  });

  it("names the model when the fallback is on the same account", async () => {
    const ctx = await fellBack(null, (world) => {
      fallbackMc(world).spent.clear();
      const gpt55 = { instanceId: "codex", model: "gpt-5.5" };
      fallbackMc(world).projects = [
        {
          ...project,
          defaultModelSelection: null,
          newThreadModelSelection: gpt55,
          newThreadFallback: { defaultModelSelection: SOL, resetsAt: null },
        },
      ];
    });
    expect(noticeText(ctx)).toBe("Using GPT-5.5: GPT-6.1 Sol is out of usage");
  });

  it("goes when the default has usage again", async () => {
    const ctx = await fellBack();
    fallbackMc(ctx).spent.clear();
    await emitRows(ctx);
    expect(composer(ctx).fallback).toBeNull();
    expect(composer(ctx).selectedModel).toBe(SOL.model);
  });

  it("keeps the actions on screen in a narrow terminal", async () => {
    const ctx = { tags: [], cleanups: [], columns: 40, rows: 30 } as unknown as FallbackWorld;
    worlds.push(ctx);
    fallbackMc(ctx).spent.set("codex", inHours(2));
    await openFallback(ctx);
    await newThread(ctx);
    const screen = await settle(ctx);
    expect(screen).toContain("[Use GPT-6.1 Sol] ×");
  });
});

describe("using the default after all", () => {
  it("picks it, so the MC does not fall back again", async () => {
    const ctx = await fellBack();
    await act(ctx, "composer.fallback.useDefault");
    expect(composer(ctx).fallback).toBeNull();
    await emitRows(ctx);
    expect(composer(ctx).selectedModel).toBe(SOL.model);
    expect(await sendAndRead(ctx)).toMatchObject(SOL);
  });

  it("does nothing once the notice is gone", async () => {
    const ctx = await fellBack();
    await act(ctx, "composer.fallback.dismiss");
    await act(ctx, "composer.fallback.useDefault");
    expect(composer(ctx).selectedModel).toBe(HAIKU.model);
  });
});

describe("a dismissed fallback notice", () => {
  const reopen = async (ctx: FallbackWorld) => {
    await openFallback(ctx);
    await newThread(ctx);
  };

  it("stays away over a restart, and in another project with the same default", async () => {
    const ctx = await fellBack();
    fallbackMc(ctx).projects.push({
      ...project,
      id: "p2",
      title: "Project two",
      defaultModelSelection: null,
    });
    await act(ctx, "composer.fallback.dismiss");
    expect(composer(ctx).fallback).toBeNull();
    await reopen(ctx);
    expect(composer(ctx).selectedModel).toBe(HAIKU.model);
    expect(composer(ctx).fallback).toBeNull();
    fallbackMc(ctx).projects.shift();
    await reopen(ctx);
    expect(composer(ctx).selectedModel).toBe(HAIKU.model);
    expect(composer(ctx).fallback).toBeNull();
  });

  it("comes back for another default", async () => {
    const ctx = await fellBack();
    await act(ctx, "composer.fallback.dismiss");
    fallbackMc(ctx).settings.defaultModelSelection = { instanceId: "codex", model: "gpt-5.5" };
    await emitRows(ctx);
    expect(composer(ctx).fallback!.use).toBe("Use GPT-5.5");
  });

  it("without a reset time comes back once the default was in use in between", async () => {
    const ctx = await fellBack(null);
    await act(ctx, "composer.fallback.dismiss");
    await emitRows(ctx);
    expect(composer(ctx).fallback).toBeNull();
    fallbackMc(ctx).spent.clear();
    await emitRows(ctx);
    fallbackMc(ctx).spent.set("codex", null);
    await emitRows(ctx);
    expect(composer(ctx).fallback).not.toBeNull();
  });

  it("is that machine's own", async () => {
    const ctx = await fellBack();
    await act(ctx, "composer.fallback.dismiss");
    fallbackMc(ctx).projects = [{ ...fallbackMc(ctx).projects[0], machineId: "laptop" }];
    await emitRows(ctx);
    expect(composer(ctx).fallback).not.toBeNull();
  });
});

describe("a project on another machine", () => {
  const OPUS = { instanceId: "claudeAgent", model: "opus" } as ModelSelection;
  /** That machine calls its accounts and models by its own names. */
  const there = [
    { ...FALLBACK_PROVIDERS[0]!, displayName: "Codex Work" },
    { ...FALLBACK_PROVIDERS[1]!, models: [{ slug: "opus", name: "Opus", isCustom: false }] },
  ];

  it("follows its own MC's fallback, not this machine's settings", async () => {
    const ctx = await fellBack(null, (world) => {
      fallbackMc(world).spent.clear();
      fallbackMc(world).settings.fallbackModelSelection = null;
    });
    ctx.fake!.override("getServerConfig", (async () => ({ providers: there })) as never);
    fallbackMc(ctx).projects = [
      {
        ...project,
        machineId: "laptop",
        newThreadModelSelection: OPUS,
        newThreadFallback: { defaultModelSelection: SOL, resetsAt: null },
      },
    ];
    await emitRows(ctx);
    await pressKey(ctx, "Escape");
    await newThread(ctx);
    expect(noticeText(ctx)).toBe("Using Opus: Codex Work is out of usage");
    await act(ctx, "composer.fallback.useDefault");
    expect(await sendAndRead(ctx)).toMatchObject(SOL);
  });
});
