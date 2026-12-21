// features/providers/claude.feature on the terminal client: Claude's refusal to bypass
// permissions as root, which the MC records as the failed run's error item. Kept apart
// from claude.steps.ts, which the approvals scenarios own.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { openThread } from "../threadWorld.ts";
import {
  addItem,
  linesOf,
  setThread,
  settleRun,
  shownItems,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import { prepareHost, type ComposerWorld } from "./composer.steps.ts";

// What `claude` prints before it says anything else, as the MC records it
// (apps/server-ex/test/steps/providers/claude_steps.exs, `@root_refusal`).
const ROOT_REFUSAL =
  "--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons";

step(
  "Claude exits before starting a turn because it refuses to bypass permissions as root",
  async (ctx: TurnWorld & ComposerWorld) => {
    prepareHost(ctx);
    await openThread(ctx, undefined, { providers: PROVIDERS });
    await setThread(ctx, {
      runtimeMode: "full-access",
      modelSelection: { instanceId: "claudeAgent", model: "claude-opus-5-5" },
    });
    await startRun(ctx);
    await addItem(ctx, "error", {
      id: "root-refusal",
      status: "failed",
      title: null,
      failure: {
        class: "provider_error",
        code: "turn_failed",
        message: ROOT_REFUSAL,
        retryable: false,
      },
    });
    await settleRun(ctx, "failed", 1);
  },
);

// The whole refusal reaches the screen, wrapped under the error row, not cut to one line of it.
step("the user sees Claude's explanation of the refusal", async (ctx: TurnWorld) => {
  const rows = shownItems(ctx).flatMap(linesOf);
  const at = rows.findIndex((row) => row.startsWith("✗ Error"));
  expect(at).toBeGreaterThanOrEqual(0);
  const wrapped = rows.slice(at + 1).map((row) => row.trim());
  expect(wrapped.join(" ")).toBe(ROOT_REFUSAL);
  const screen = await snapshot(ctx);
  for (const row of wrapped) expect(screen).toContain(row);
});
