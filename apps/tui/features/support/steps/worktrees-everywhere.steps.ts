// tui/git.feature: the worktrees of a project that is open on more than one machine.
import { expect } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { addProject, addThread, flush, threadNamed, ui } from "../environment.ts";
import { thread } from "../fakeClient.ts";
import { hostMode, statusText, vcsStatus } from "../gitWorld.ts";
import { chooseCommand, selectThread } from "../threadUi.ts";
import { snapshot, type World } from "../world.ts";
import { pick } from "./slice-repository.steps.ts";

/** Both machines keep the project in the same folder: only the project says whose it is. */
const ROOT = "/work/shop";
const MACHINES = { laptop: "fix/tax", server: "fix/login" } as const;

step("{string} is open on two environments", async (ctx: World, title: string) => {
  const branches = new Map<string, string>();
  for (const [machine, branch] of Object.entries(MACHINES)) {
    const project = addProject(ctx, title, machine);
    project.workspaceRoot = ROOT;
    project.repositoryIdentity = { canonicalKey: `github.com/acme/${title}` };
    branches.set(project.id, branch);
    addThread(ctx, `Fix on ${machine}`, { projectId: project.id });
  }
  addProject(ctx, "docs", "server");
  await ui(ctx);
  ctx.fake!.override("listRefs", async (_cwd, _query, projectId) => {
    const branch = branches.get(projectId!);
    if (!branch) throw new Error(`no checkout of ${projectId}`);
    const path = `${ROOT}-worktrees/${branch.replace("/", "-")}`;
    return {
      refs: [
        { name: "main", current: true, isDefault: true, worktreePath: null },
        { name: branch, current: false, isDefault: false, worktreePath: path },
      ],
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: 2,
    } as never;
  });
  await selectThread(ctx, "Fix on laptop");
  const { id, projectId } = threadNamed(ctx, "Fix on laptop");
  ctx.fake!.emitThread({
    ...thread(),
    id,
    projectId,
    worktreePath: null,
  } as unknown as OrchestrationThread);
  ctx.fake!.setVcsStatus(vcsStatus());
  await flush(ctx);
});

step("worktrees on both are listed under the one project", async (ctx: World) => {
  await chooseCommand(ctx, "Worktrees…");
  await flush(ctx);
  const { title, options } = ctx.host!.state.get("select") as TuiSelectState;
  expect(title).toBe("worktrees");
  expect(options.slice(1)).toMatchObject([
    { label: "fix/tax", description: `laptop · ${ROOT}-worktrees/fix-tax` },
    { label: "fix/login", description: `server · ${ROOT}-worktrees/fix-login` },
  ]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("laptop · /work/shop-worktrees/fix-tax");
  expect(screen).toContain("server · /work/shop-worktrees/fix-login");
  // The one on the server is removed there, though the open thread's machine has that folder too.
  await pick(ctx, "fix/login");
  await pick(ctx, "Remove the worktree");
  expect(hostMode(ctx)).not.toBe("select");
  expect(
    ctx.fake!.calls.filter(({ method }) => method === "removeWorktree").map(({ args }) => args),
  ).toEqual([[ROOT, `${ROOT}-worktrees/fix-login`, "p-shop-server"]]);
  expect(statusText(ctx)).toBe(
    `Removed the worktree at server · ${ROOT}-worktrees/fix-login; fix/login is kept.`,
  );
});
