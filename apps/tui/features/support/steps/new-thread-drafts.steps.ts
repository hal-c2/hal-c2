// Steps for a new thread's draft that is not the open one, and for where a draft starts, in
// threads/creating.feature (@tui).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { addProject, addThread, env, flush, ui } from "../environment.ts";
import { project, PROVIDERS, shell, thread } from "../fakeClient.ts";
import { findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { callsTo, composer, openOnThread, type ComposerWorld } from "./composer.steps.ts";
import { chooseInPicker, newThread, openModelPicker, runPaletteCommand } from "./controls.steps.ts";

interface DraftsWorld extends ComposerWorld {
  /** Refuses the start that was sent. */
  refuseStart?: () => Promise<void>;
}

const promptText = (ctx: World) => findObject(ctx, "composerInput").get("text");

/** Clicks the thread list's row that reads `text`. */
async function clickRow(ctx: World, text: string): Promise<void> {
  const lines = (await snapshot(ctx)).split("\n");
  const y = lines.findIndex((line) => line.includes(text));
  expect(y).toBeGreaterThan(-1);
  await ctx.app!.mockMouse.click(lines[y]!.indexOf(text), y);
  await settle(ctx);
}

// --- A start that fails after the user moved on ---------------------------------------------------

step("the user sent a draft and opened a new draft while it set up", async (ctx: DraftsWorld) => {
  await openOnThread(ctx);
  const { promise, reject } = Promise.withResolvers<never>();
  ctx.fake!.override("createThread", () => promise);
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeText(ctx, "Build the cart");
  ctx.held = (ctx.held ?? 0) + 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread")).toHaveLength(1);
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeText(ctx, "Then the tests");
  await settle(ctx);
  ctx.refuseStart = async () => {
    reject(new Error("no worktree"));
    ctx.held = ctx.held! - 1;
    await settle(ctx);
  };
});

step("the sent thread fails to start", (ctx: DraftsWorld) => ctx.refuseStart!());

step("its prompt is back in its own draft", async (ctx: DraftsWorld) => {
  expect(await snapshot(ctx)).toContain("create failed");
  await clickRow(ctx, "+ Build the cart");
  expect(promptText(ctx)).toBe("Build the cart");
  // It can be sent again from there.
  ctx.fake!.override("createThread", () => Promise.resolve("t-again" as never));
  expect(composer(ctx).isSendBusy).toBe(false);
});

step("the new draft is unchanged", async (ctx: DraftsWorld) => {
  await clickRow(ctx, "+ Then the tests");
  expect(promptText(ctx)).toBe("Then the tests");
});

// --- Coming back to a draft that was moving to another machine ------------------------------------

const elsewhere = { ...project, id: "env-desk:shop", title: "shop", workspaceRoot: "/desk/shop" };

step(
  "the user left a new thread draft while it was switching machines",
  async (ctx: DraftsWorld) => {
    const detail = thread();
    const answers: Array<() => void> = [];
    const config = { providers: PROVIDERS, settings: {}, environment: { capabilities: {} } };
    await openOnThread(ctx, detail, {
      shellSnapshot: {
        ...shell(
          [{ ...detail, updatedAt: "2026-07-13T00:00:00.000Z" }] as never,
          [
            { ...project, machineId: "env-laptop", machine: "Laptop" },
            { ...elsewhere, machineId: "env-desk", machine: "Desk" },
          ] as never,
        ),
        machines: [
          { id: "env-laptop", label: "Laptop", online: true },
          { id: "env-desk", label: "Desk", online: true },
        ],
      } as never,
    });
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await openModelPicker(ctx);
    await chooseInPicker(ctx, "Opus");
    await typeText(ctx, "Build the cart");
    // From here the other machine does not say what it can run until it is let.
    ctx.fake!.override(
      "getServerConfig",
      () => new Promise((resolve) => answers.push(() => resolve(config as never))),
    );
    ctx.held = (ctx.held ?? 0) + 1;
    await runPaletteCommand(ctx, "Change project");
    await chooseInPicker(ctx, "shop");
    expect(answers.length).toBeGreaterThan(0);
    // It is being moved: sending waits for the machine.
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "createThread")).toHaveLength(0);
    expect(await snapshot(ctx)).toContain("Still asking");
    ctx.host!.dispatch("thread.open", { key: `local:${detail.id}` });
    await settle(ctx);
    expect(newThread(ctx)).toBeNull();
    // The switch the user walked away from never ends, so it stays counted as held.
    ctx.fake!.override("getServerConfig", () => Promise.resolve(config as never));
  },
);

step("the user comes back to that draft", async (ctx: DraftsWorld) => {
  await clickRow(ctx, "+ Build the");
  expect(promptText(ctx)).toBe("Build the cart");
});

step("the draft is not shown preparing a machine", async (ctx: DraftsWorld) => {
  expect(newThread(ctx)).toMatchObject({ projectName: "shop", pending: false });
  expect(composer(ctx).isSendBusy).toBe(false);
  expect(await snapshot(ctx)).not.toContain("Still asking");
});

step("the user can send from it", async (ctx: DraftsWorld) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread")[0]?.args[0]).toMatchObject({
    projectId: elsewhere.id,
    firstMessage: "Build the cart",
  });
});

// --- Where a new thread starts --------------------------------------------------------------------

step(
  "the environments {string} and {string} both have the project {string} and other projects",
  (ctx: World, home: string, other: string, title: string) => {
    env(ctx).machines.push(
      { id: `m-${home}`, label: home, online: true },
      { id: `m-${other}`, label: other, online: true },
    );
    for (const name of ["aardvark", title, "zebra"])
      for (const machine of [home, other]) addProject(ctx, name, machine);
  },
);

step(
  "the user last worked in {string} on {string}",
  async (ctx: World, title: string, machine: string) => {
    const at = addProject(ctx, title, machine);
    for (const one of env(ctx).projects)
      addThread(ctx, `In ${one.title} on ${one.machine}`, {
        projectId: one.id,
        machine: one.machine,
      } as never);
    await ui(ctx);
    const worked = env(ctx).threads.find((one) => one.projectId === at.id)!;
    ctx.host!.dispatch("thread.open", { key: `local:${worked.id}` });
    await flush(ctx);
  },
);

step("the user starts a new thread from Settings", async (ctx: World) => {
  await runPaletteCommand(ctx, "Open settings");
  await flush(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
});

step("the draft is in {string} on {string}", async (ctx: World, title: string, machine: string) => {
  const at = addProject(ctx, title, machine);
  expect(newThread(ctx)?.projectKey).toBe(`local:${at.id}`);
  expect(await snapshot(ctx)).toContain(`What should we build in ${title}`);
});
