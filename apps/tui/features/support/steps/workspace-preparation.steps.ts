// A worktree thread whose workspace could not be prepared (mc/orchestration/launching-threads.feature):
// the MC leaves a failed run with an error item; the terminal shows it in the timeline and
// offers Retry in the palette, which asks the MC to run the same preparation again.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { chooseCommand } from "../threadUi.ts";
import { recorded, settle } from "../threadWorld.ts";
import { addItem, settleRun, startRun, type TurnWorld } from "../turnWorld.ts";
import { snapshot } from "../world.ts";

const RETRY = "Retry workspace preparation";
const REASON = "fatal: could not create the worktree";

step("a run failed with {string}", async (ctx: TurnWorld, title: string) => {
  await startRun(ctx, 5, "failed");
  // The MC's error item for the run (`Orchestration.fail_prepared`).
  await addItem(ctx, "error", {
    id: "preparation-failure",
    status: "failed",
    title,
    failure: { class: "unknown", message: REASON, code: null, retryable: false },
  });
  await settleRun(ctx, "failed", 5);
  // The failure is on the screen before anything is chosen.
  const screen = await snapshot(ctx);
  expect(screen).toContain(title);
  expect(screen).toContain(REASON);
});

step("the user chooses Retry", async (ctx: TurnWorld) => {
  await chooseCommand(ctx, RETRY);
});

step(
  "the preparation runs again for the same run, reusing a worktree the failed attempt created",
  async (ctx: TurnWorld) => {
    await settle();
    // The thread is the one request: the MC keeps the run and the worktree, so the client
    // names only the thread; it must not send a message or start a run of its own.
    expect(recorded(ctx, "retryWorktreeSetup")).toEqual([[ctx.thread!.id]]);
    expect(recorded(ctx, "sendReply")).toEqual([]);
    const status = ctx.host!.state.get("status") as { text: string; kind: string };
    expect(status).toEqual({ text: "Retrying the preparation.", kind: "success" });
    expect(await snapshot(ctx)).toContain("Retrying the preparation.");
  },
);
