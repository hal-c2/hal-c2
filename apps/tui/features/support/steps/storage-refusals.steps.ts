// mc/orchestration/commands.feature on the terminal client: commands the MC's own storage
// failed. The MC proves what it answers (`HalC2.StoreFailure`); here its answer comes back as
// the client's connection gives it, and the user reads what to do and can open the rest.
import { expect } from "bun:test";

import { OrchestrationV2DispatchCommandError } from "@hal-c2/contracts";

import { ClusterRpcError } from "../../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import { step } from "../../steps.ts";
import { chooseCommand, chooseMenuItem, contextMenu, statusText } from "../threadUi.ts";
import { hostState, openThread, recorded } from "../threadWorld.ts";
import { addItem, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";
import { adopt, queueRun } from "./queue-steer.steps.ts";

const GUIDANCE: Record<string, { readonly message: string; readonly said: string }> = {
  "cannot be opened": {
    message:
      "The MC could not open its database. On the machine running the MC, check free space and that its data folder is writable.",
    said: "unable to open database file",
  },
  "has run out of space": {
    message:
      "The MC has run out of disk space. On the machine running the MC, free disk space and try again.",
    said: "database or disk is full",
  },
  "is read-only": {
    message:
      "The MC may not write its database. On the machine running the MC, make the data folder writable and try again.",
    said: "attempt to write a readonly database",
  },
};

interface StorageWorld extends TurnWorld {
  storage?: { readonly message: string; readonly said: string };
  /** What "the user sends a message" does here. */
  send?: () => Promise<void>;
}

const refused = (ctx: StorageWorld, commandType: string) => {
  const { message, said } = ctx.storage!;
  const told = {
    _tag: "OrchestrationV2DispatchCommandError",
    commandId: "c1",
    commandType,
    message,
    explanation: `${message}\n\nThe database is /srv/hal-c2.sqlite. SQLite said: ${said}.`,
  };
  // As the session wraps it: the short message, and the MC's answer as the cause.
  return new OrchestrationV2DispatchCommandError({
    commandId: "c1" as never,
    commandType: commandType as never,
    message,
    cause: new ClusterRpcError(message, told),
  });
};

/** What the user sees of the refusal, without having opened anything. */
const expectGuided = async (ctx: StorageWorld, guidance: string) => {
  expect(statusText(ctx)).toContain(`On the machine running the MC, ${guidance}`);
  expect(hostState(ctx, "statusError").text).toBe(statusText(ctx));
  expect(await snapshot(ctx)).not.toContain(ctx.storage!.said);
};

step(
  /^the MC's database (cannot be opened|has run out of space|is read-only)$/,
  async (ctx: StorageWorld, problem: string) => {
    ctx.storage = GUIDANCE[problem]!;
    if (!ctx.app) await openThread(ctx);
    await adopt(ctx);
    ctx.send = async () => {
      ctx.fake!.override("sendReply", async () => {
        throw refused(ctx, "message.dispatch");
      });
      await typeText(ctx, "Round per line");
      await pressKey(ctx, "Enter");
      await settle(ctx);
      expect(recorded(ctx, "sendReply")).toHaveLength(1);
    };
  },
);

step(
  /^the user is told to (.+) on the machine running the MC$/,
  (ctx: StorageWorld, guidance: string) => expectGuided(ctx, guidance),
);

step("the database's own error text is not shown", async (ctx: StorageWorld) => {
  expect(statusText(ctx)).not.toContain(ctx.storage!.said);
  expect(await snapshot(ctx)).not.toMatch(/SQLite|\.sqlite/);
});

step("the full explanation can be opened from the thread's error", async (ctx: StorageWorld) => {
  await chooseCommand(ctx, "Show status history");
  // Once, though the status line said what failed as well.
  expect(hostState(ctx, "select").options).toHaveLength(1);
  const words = (await snapshot(ctx)).replace(/\s+/g, " ");
  expect(words).toContain("/srv/hal-c2.sqlite");
  expect(words).toContain("SQLite said");
});

const ACTIONS: Record<string, (ctx: StorageWorld) => Promise<void>> = {
  "snoozes the thread": async (ctx) => {
    ctx.fake!.override("snoozeThread", async () => {
      throw refused(ctx, "thread.snooze");
    });
    await chooseCommand(ctx, "Snooze thread…");
    const hour = contextMenu(ctx)!.items.find(({ label }) => label.startsWith("In 1 hour"))!;
    await chooseMenuItem(ctx, hour.label);
  },
  "stops the turn": async (ctx) => {
    await startRun(ctx, 5);
    ctx.fake!.override("interrupt", async () => {
      throw refused(ctx, "run.interrupt");
    });
    await pressKey(ctx, "Escape");
  },
  "answers an approval": async (ctx) => {
    await startRun(ctx, 5, "waiting");
    await addItem(ctx, "approval_request", {
      requestId: "approval-a",
      requestKind: "command",
      prompt: "rm -rf build",
    });
    ctx.fake!.override("approve", async () => {
      throw refused(ctx, "runtime-request.respond");
    });
    await settle(ctx);
    ctx.host!.dispatch("approval.approve");
  },
  "steers with a queued message": async (ctx) => {
    await startRun(ctx, 5);
    const runId = await queueRun(ctx, "then run the tests", 1, 0);
    ctx.fake!.override("sendQueuedNow", async () => {
      throw refused(ctx, "queued-message.promote-to-steer");
    });
    ctx.host!.dispatch("composer.queue.sendNow", { runId });
  },
};

step(
  /^the user (snoozes the thread|stops the turn|answers an approval|steers with a queued message) in "t1"$/,
  async (ctx: StorageWorld, action: string) => {
    await ACTIONS[action]!(ctx);
    await settle(ctx);
  },
);

step("the user is told to free disk space and try again", async (ctx: StorageWorld) => {
  await expectGuided(ctx, "free disk space and try again.");
  await chooseCommand(ctx, "Show status history");
  expect((await snapshot(ctx)).replace(/\s+/g, " ")).toContain("SQLite said");
});
