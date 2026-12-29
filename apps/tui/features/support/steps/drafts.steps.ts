// threads/drafts.feature: a new thread's unsent prompt, when its project loses a checkout.
import { expect } from "bun:test";

import type { TuiNewThreadState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { addProject, addThread, change, env, type EnvProject, ui } from "../environment.ts";
import { projectsMc } from "../projectsWorld.ts";
import { selectThread, statusText } from "../threadUi.ts";
import { findObject, pressKey, settle } from "../world.ts";
import { callsTo, type ComposerWorld, typeIntoPrompt } from "./composer.steps.ts";

interface DraftWorld extends ComposerWorld {
  /** The checkout the draft is in, and the one that stays. */
  leaving?: EnvProject;
  staying?: EnvProject;
}

const PROMPT = "Round the tax up";

const newThread = (ctx: DraftWorld) => ctx.host!.state.get("newThread") as TuiNewThreadState | null;

step("the time is {string}", (ctx: DraftWorld, time: string) => {
  ctx.nowMs = Date.parse(time);
});

step(
  "the desktop's MC {string} serves the environment {string}",
  (ctx: DraftWorld, mc: string, id: string) => {
    env(ctx).machines = [{ id, label: mc, online: true, projectOrganization: true }];
  },
);

step(
  "the MC has these threads:",
  (ctx: DraftWorld, [columns, ...rows]: ReadonlyArray<ReadonlyArray<string>>) => {
    for (const row of rows) {
      const cell = (name: string) => row[columns!.indexOf(name)] ?? "";
      const projectId = cell("project");
      // Titled by the step that names it.
      if (!env(ctx).projects.some(({ id }) => id === projectId))
        addProject(ctx, projectId).id = projectId;
      const createdAt = cell("createdAt");
      addThread(ctx, cell("title"), {
        id: cell("id"),
        projectId,
        branch: cell("branch") || null,
        createdAt,
        updatedAt: createdAt,
        latestUserMessageAt: createdAt,
      });
    }
  },
);

step(
  "the MC has the project {string} titled {string}",
  (ctx: DraftWorld, id: string, title: string) => {
    env(ctx).projects.find((project) => project.id === id)!.title = title;
  },
);

step("the desktop shell is connected to its MC", async (ctx: DraftWorld) => {
  projectsMc(ctx);
  await ui(ctx);
  await settle(ctx);
});

step("a grouped project has a draft in one of two checkouts", async (ctx: DraftWorld) => {
  change(ctx, (environment) => {
    environment.machines.push({ id: "env-b", label: "server", online: true });
    // One repository checked out on both machines is what makes them one project.
    const checkout = (machine: string) =>
      Object.assign(addProject(ctx, "shop", machine), {
        repositoryIdentity: { canonicalKey: "github.com/acme/shop" },
      });
    ctx.leaving = checkout("server");
    ctx.staying = checkout("mc-a");
    addThread(ctx, "Fix the cart", { projectId: ctx.leaving.id });
  });
  await settle(ctx);
  await selectThread(ctx, "Fix the cart");
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(newThread(ctx)?.projectKey).toContain(ctx.leaving!.id);
  await typeIntoPrompt(ctx, PROMPT);
});

// The terminal removes a project everywhere at once, so one checkout goes on another device
// of the user's: its MC forgets the project and the threads in it.
step("the user removes that checkout from the project", async (ctx: DraftWorld) => {
  await ctx.fake!.client.deleteProject(ctx.leaving!.id as never);
  await settle(ctx);
  expect(env(ctx).projects.map(({ id }) => id)).toEqual(["p1", "p2", ctx.staying!.id]);
});

step("the same prompt is ready to send in the remaining checkout", async (ctx: DraftWorld) => {
  expect(findObject(ctx, "composerInput").get("text")).toBe(PROMPT);
  expect(newThread(ctx)).toMatchObject({ projectName: "shop" });
  expect(newThread(ctx)?.projectKey).toContain(ctx.staying!.id);
  // The user is told where their prompt went.
  expect(statusText(ctx)).toBe("Draft moved to shop · mc-a: shop · server is gone.");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread").map((call) => call.args[0])).toMatchObject([
    { projectId: ctx.staying!.id, firstMessage: PROMPT },
  ]);
});
