// providers/{codex,claude,opencode}.feature: a stopped turn resumes from an empty prompt
// (`run.resume`) on a provider the MC says resumes them (`resumesStoppedTurns`).
import { expect } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  type OrchestrationThread,
  type ServerProvider,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { findObject, pressKey, settle, type World } from "../world.ts";
import { shownText } from "../threadWorld.ts";
import { callsTo, openOnThread, updateThread, type ComposerWorld } from "./composer.steps.ts";

const composer = (ctx: World) =>
  ctx.host!.state.get("composer") as { primaryAction: string; text: string };

// Codex as the first MC to resume served it, saying nothing; Claude and OpenCode as the
// MC that resumes them says so.
const resuming = [
  ...PROVIDERS.map((provider) =>
    provider.instanceId === "claude" ? { ...provider, resumesStoppedTurns: true } : provider,
  ),
  {
    instanceId: "opencode",
    driver: "opencode",
    displayName: "OpenCode",
    enabled: true,
    resumesStoppedTurns: true,
    models: [{ slug: "default", name: "Default", isCustom: false, capabilities: null }],
  },
] as unknown as ReadonlyArray<ServerProvider>;

// The thread's latest run, taken up by the provider on `instanceId` and stopped: the
// composer offers to resume it, and Enter in the empty prompt does.
const resumeStopped = async (ctx: ComposerWorld, instanceId: string) => {
  await openOnThread(ctx, thread(), {
    getServerConfig: async () =>
      ({ settings: DEFAULT_SERVER_SETTINGS, providers: resuming }) as never,
  });
  await updateThread(
    ctx,
    (detail) =>
      ({
        ...detail,
        stoppedRun: { runId: "run-1", instanceId, accepted: true },
      }) as unknown as OrchestrationThread,
  );
  expect(composer(ctx).text).toBe("");
  expect(composer(ctx).primaryAction).toBe("Resume thread");
  expect(shownText(findObject(ctx, "composerPrimaryAction").get("text"))).toContain(
    "Resume thread",
  );
  await pressKey(ctx, "Enter");
  await settle(ctx);
};

// The MC continues the provider's saved session with no input; no message is sent.
const resumed = (ctx: World) => {
  expect(callsTo(ctx, "resumeRun").map((call) => call.args[0])).toEqual(["t1"]);
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect((ctx.host!.state.get("status") as { text: string }).text).toBe("Resumed.");
};

step("the user resumes a stopped Codex turn whose input was accepted", (ctx: ComposerWorld) =>
  resumeStopped(ctx, "codex"),
);
step("Codex continues its saved session with an empty prompt", resumed);

step(
  "the user resumes an interrupted Claude turn whose input was accepted",
  (ctx: ComposerWorld) => resumeStopped(ctx, "claude"),
);
step(
  "Claude continues from the last valid history entry without interruption markers or another user message",
  resumed,
);

step(
  "the user resumes a stopped OpenCode turn whose input was accepted",
  (ctx: ComposerWorld) => resumeStopped(ctx, "opencode"),
);
step("OpenCode continues its saved session with an empty prompt", resumed);
