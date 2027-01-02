// A branch and the checkout it is out in: the thread's branch menu keeps a thread where it works,
// and takes it to another worktree only between turns.
import { expect } from "bun:test";
import type { OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { project, shell, thread } from "../fakeClient.ts";
import { ready, scm, setCheckout, setDetail, settle, statusText, vcsStatus } from "../gitWorld.ts";
import { useClient, type World } from "../world.ts";
import { select } from "./controls.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

const SWITCH = "Switch or create a branch…";
const CHECKOUT = "/workspace/shop";
const SEARCH = "/workspace/worktrees/search";

/**
 * The branches of the repository, each with the checkout it is out in, and the one that is
 * current in each folder they are listed from.
 */
function serve(
  ctx: World,
  currentIn: (cwd: string) => string,
  checkouts: Readonly<Record<string, string | null>>,
) {
  ctx.fake!.override(
    "listRefs",
    async (cwd) =>
      ({
        refs: Object.entries(checkouts).map(([name, worktreePath]) => ({
          name,
          current: name === currentIn(cwd),
          isDefault: name === "main",
          worktreePath,
        })),
        isRepo: true,
        hasPrimaryRemote: true,
        nextCursor: null,
        totalCount: Object.keys(checkouts).length,
      }) as never,
  );
}

const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method).map((call) => [...call.args]);

// --- a project that is a folder of its repository ---

interface FolderWorld extends World {
  folder?: string;
}

step(
  "the project {string} is the folder {string} inside the repository {string}",
  (ctx: FolderWorld, name: string, folder: string, repository: string) => {
    ctx.folder = `/workspace/${repository}/${folder}`;
    ctx.connectOnBoot = true;
    useClient(ctx, {
      detail: thread(),
      shellSnapshot: shell(undefined, [
        { ...project, title: name, workspaceRoot: ctx.folder },
      ] as never),
    });
  },
);

step(
  "a thread of {string} works in the project folder, which is on {string}",
  async (ctx: FolderWorld, _name: string, branch: string) => {
    ctx.fake!.setVcsStatus(vcsStatus({ refName: branch, isDefaultRef: branch === "main" }));
    // The MC names the checkout around the folder as where the branch is out.
    serve(ctx, () => branch, { [branch]: CHECKOUT, "feature/tax": null });
  },
);

step(
  "the user picks {string} from the thread's branches",
  async (ctx: FolderWorld, branch: string) => {
    await command(ctx, SWITCH);
    await pick(ctx, branch);
  },
);

step(
  "the thread still works in {string} and not in a worktree",
  (ctx: FolderWorld, folder: string) => {
    expect(statusText(ctx)).toBe("Switched to main.");
    expect(ctx.folder).toEndWith(folder);
    expect(callsTo(ctx, "switchRef")).toEqual([[ctx.folder, "main"]]);
    expect(callsTo(ctx, "moveThreadToCheckout")).toEqual([]);
  },
);

step("its agent and terminal keep running there", async (ctx: FolderWorld) => {
  ctx.host!.dispatch("terminal.toggle");
  await settle(ctx);
  expect(ctx.fake!.terminals.get("t1:term-1")!.attach).toMatchObject({
    cwd: ctx.folder,
    worktreePath: null,
  });
});

const TAX = "/workspace/worktrees/tax";

step(
  "a thread of {string} works in a worktree on {string}, and the project folder is on {string}",
  async (ctx: FolderWorld, _name: string, branch: string, own: string) => {
    ctx.fake!.emitThread({ ...thread(), branch, worktreePath: TAX } as OrchestrationThread);
    ctx.fake!.setVcsStatus(vcsStatus({ refName: branch, isDefaultRef: false }));
    // Every checkout of the repository lists the same branches; which is current is its own.
    const checkouts = { [own]: CHECKOUT, [branch]: TAX };
    serve(ctx, (cwd) => (cwd === ctx.folder ? own : branch), checkouts);
  },
);

step(
  "the thread works in {string} again and not in a worktree",
  (ctx: FolderWorld, folder: string) => {
    expect(statusText(ctx)).toBe("The thread now works on main in the project folder.");
    expect(ctx.folder).toEndWith(folder);
    expect(callsTo(ctx, "switchRef")).toEqual([]);
    expect(callsTo(ctx, "moveThreadToCheckout")).toEqual([
      ["t1", { branch: "main", worktreePath: null }],
    ]);
  },
);

// --- a branch out in another worktree ---

/** The open thread with a turn running, or with none. */
const turn = (ctx: World, running: boolean) =>
  setDetail(ctx, {
    ...scm(ctx).detail,
    latestTurn: running ? { turnId: "run-1", state: "running" } : null,
  } as unknown as OrchestrationThread);

step(
  "{string} is checked out in another worktree of {string}",
  async (ctx: World, branch: string) => {
    scm(ctx);
    setCheckout(ctx, vcsStatus());
    await ready(ctx);
    serve(ctx, () => "feature/tax", { "feature/tax": CHECKOUT, main: null, [branch]: SEARCH });
  },
);

step("the thread's turn is running", (ctx: World) => turn(ctx, true));

// "the user opens the branch list" is source-control-surfaces.steps.ts.

const optionOf = (ctx: World, branch: string) => {
  const option = select(ctx).options.find((candidate) => candidate.label === branch);
  if (!option) throw new Error(`${branch} is not in the list`);
  return option;
};

step("{string} cannot be picked until the turn ends", async (ctx: World, branch: string) => {
  expect(optionOf(ctx, branch).disabled).toBe(true);
  expect(await settle(ctx)).toContain("once the turn ends");
  // Neither the keys nor a click take it.
  const index = select(ctx).options.findIndex((option) => option.label === branch);
  ctx.host!.dispatch("select.choose", { index });
  await settle(ctx);
  expect(select(ctx).open).toBe(true);
  expect(callsTo(ctx, "moveThreadToCheckout")).toEqual([]);
  // The open list follows the turn: once it ends the branch takes the thread to its worktree.
  turn(ctx, false);
  expect(await settle(ctx)).not.toContain("once the turn ends");
  await pick(ctx, branch);
  expect(callsTo(ctx, "moveThreadToCheckout")).toEqual([["t1", { branch, worktreePath: SEARCH }]]);
  expect(callsTo(ctx, "switchRef")).toEqual([]);
  expect(statusText(ctx)).toBe(`The thread now works on ${branch} in ${SEARCH}.`);
});

step("branches of the thread's own worktree can still be picked", async (ctx: World) => {
  turn(ctx, true);
  await command(ctx, SWITCH);
  expect(optionOf(ctx, "feature/search").disabled).toBe(true);
  expect(optionOf(ctx, "main").disabled).toBeFalsy();
  await pick(ctx, "main");
  expect(callsTo(ctx, "switchRef")).toEqual([[CHECKOUT, "main"]]);
});
