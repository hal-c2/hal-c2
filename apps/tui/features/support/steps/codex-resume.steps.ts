// providers/codex.feature: a stopped Codex turn resumes from an empty prompt (`run.resume`).
import { expect } from "bun:test";

import { DEFAULT_SERVER_SETTINGS, type OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { findObject, pressKey, settle, type World } from "../world.ts";
import { shownText } from "../threadWorld.ts";
import { callsTo, openOnThread, updateThread, type ComposerWorld } from "./composer.steps.ts";

const composer = (ctx: World) =>
  ctx.host!.state.get("composer") as { primaryAction: string; text: string };

step(
  "the user resumes a stopped Codex turn whose input was accepted",
  async (ctx: ComposerWorld) => {
    // The MC's providers say which instance runs Codex.
    await openOnThread(ctx, thread(), {
      getServerConfig: async () =>
        ({ settings: DEFAULT_SERVER_SETTINGS, providers: PROVIDERS }) as never,
    });
    // The adapter's shape for a thread whose latest run Codex took up and the user stopped.
    await updateThread(
      ctx,
      (detail) =>
        ({
          ...detail,
          stoppedRun: { runId: "run-1", instanceId: "codex", accepted: true },
        }) as unknown as OrchestrationThread,
    );
    expect(composer(ctx).text).toBe("");
    expect(composer(ctx).primaryAction).toBe("Resume thread");
    expect(shownText(findObject(ctx, "composerPrimaryAction").get("text"))).toContain(
      "Resume thread",
    );
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step("Codex continues its saved session with an empty prompt", async (ctx: World) => {
  // The MC continues the saved Codex thread with no input; no message is sent.
  expect(callsTo(ctx, "resumeRun").map((call) => call.args[0])).toEqual(["t1"]);
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect((ctx.host!.state.get("status") as { text: string }).text).toBe("Resumed.");
});
