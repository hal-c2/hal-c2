// Steps for a subagent's approval read and answered from its parent
// (timeline/plans-and-subagents.feature): one that runs on another machine of the
// cluster, against two fake MCs, and one whose answer does not get there.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { makeClusterClient } from "../../../src/clusterClient.ts";
import type { Environment } from "../environment.ts";
import { fakeClient, project, shell, thread } from "../fakeClient.ts";
import { selectThread } from "../threadUi.ts";
import { approvalRequest, hostState, recorded, settle } from "../threadWorld.ts";
import { addItem, startRun, type TurnWorld } from "../turnWorld.ts";
import { boot, clickObject, findObject, pressKey, resize, snapshot, useClient } from "../world.ts";
import { CHILD, listChildThread, SUBAGENT } from "./timeline-subagents.steps.ts";

interface ApprovalWorld extends TurnWorld {
  /** The Background's environment. */
  env?: Environment;
  /** The machine the subagent runs on, its label and its environment. */
  there?: ReturnType<typeof fakeClient> & { label: string; environmentId: string };
}

const PARENT = { id: "thread-parent", title: "Release the shop" };

const listed = (row: Record<string, unknown>) => ({
  projectId: project.id,
  updatedAt: "2026-07-13T00:00:00.000Z",
  session: { status: "idle" },
  latestTurn: null,
  archivedAt: null,
  ...row,
});

step(
  "the MC is clustered with {string}, which serves {string}",
  async (ctx: ApprovalWorld, label: string, environmentId: string) => {
    const there = fakeClient({ shellSnapshot: shell([] as never, [project] as never) });
    ctx.there = Object.assign(there, { label, environmentId });
    // These two machines are the Background's connection.
    if (ctx.env) ctx.env.connected = true;
    const home = useClient(ctx, {
      shellSnapshot: shell([listed(PARENT)] as never, [project] as never),
    });
    home.cluster.members = [
      { id: environmentId, label, addresses: [`${label}:47730`], connected: true },
    ];
    ctx.hostClient = makeClusterClient(home.client, () => there.client);
    await boot(ctx);
    await resize(ctx, 120, 34);
    home.connect();
    there.connect();
    await settle();
  },
);

const REMOTE_CHILD = {
  ...CHILD,
  lineage: {
    rootThreadId: PARENT.id,
    parentThreadId: PARENT.id,
    relationshipToParent: "subagent",
  },
};

step(
  "a subagent the parent delegated on {string} asks for approval to run a command",
  async (ctx: ApprovalWorld, environmentId: string) => {
    const there = ctx.there!;
    expect(there.environmentId).toBe(environmentId);
    there.emitShell(
      shell([listed({ ...REMOTE_CHILD, hasPendingApprovals: true })] as never, [project] as never),
    );
    // Only the subagent's own machine has its thread.
    there.emitThread({
      ...thread(),
      ...REMOTE_CHILD,
      activities: [approvalRequest("request-1", "npm test", 1)],
    } as never);
    await settle();
  },
);

step("the user opens the approval from the parent thread", async (ctx: ApprovalWorld) => {
  await selectThread(ctx, PARENT.title);
  ctx.fake!.emitThread({ ...thread(), ...PARENT } as never);
  await settle();
  expect(await snapshot(ctx)).toContain("A subagent needs approval");
  await clickObject(ctx, "composerChildRequestOpen");
  await settle();
});

step(
  "the subagent's thread on {string} is opened with its approval",
  async (ctx: ApprovalWorld, environmentId: string) => {
    const there = ctx.there!;
    expect(there.environmentId).toBe(environmentId);
    expect(hostState(ctx, "page").title).toBe(CHILD.title);
    expect(there.subscribedThreadIds).toContain(CHILD.id);
    expect(ctx.fake!.subscribedThreadIds).not.toContain(CHILD.id);
    expect(hostState(ctx, "approvals")).toMatchObject({ count: 1, canRespond: true });
    const screen = await snapshot(ctx);
    expect(screen).toContain("Approval required");
    expect(screen).toContain("npm test");
    // It is that machine's to answer.
    await pressKey(ctx, "Ctrl+A");
    await settle();
    const answers = (machine: ReturnType<typeof fakeClient>) =>
      machine.calls.filter((call) => call.method === "approve").map((call) => call.args);
    expect(answers(there)).toEqual([[CHILD.id, "request-1", "accept"]]);
    expect(answers(ctx.fake!)).toEqual([]);
  },
);

// --- an answer that does not get there ---------------------------------------------------

step("a subagent's approval request is listed in the parent thread", async (ctx: ApprovalWorld) => {
  await listChildThread(ctx);
  await startRun(ctx);
  await addItem(ctx, "subagent", { ...SUBAGENT, status: "waiting", result: null });
  for (const n of [1, 2]) {
    await addItem(ctx, "approval_request", {
      id: `approval-${n}`,
      requestId: `request-${n}`,
      requestKind: "command",
      prompt: `Bash: npm test ${n}`,
      status: "waiting",
    });
  }
  expect(hostState(ctx, "approvals").count).toBe(2);
});

const LOST = "The subagent is not reachable";

step(
  "the user answers it and the answer does not reach the subagent",
  async (ctx: ApprovalWorld) => {
    ctx.respond!.approve = async () => {
      throw new Error(`\u001b[2J${LOST}`);
    };
    await pressKey(ctx, "Down");
    await pressKey(ctx, "Ctrl+A");
    await settle();
    expect(recorded(ctx, "approve")).toEqual([["t1", "request-2", "accept"]]);
  },
);

step("the parent shows the error by the request", async (ctx: ApprovalWorld) => {
  expect(findObject(ctx, "approvalFailure-request-2").get("visible")).toBe(true);
  expect(findObject(ctx, "approvalFailure-request-1").get("visible")).toBe(false);
  const { items } = hostState(ctx, "approvals") as {
    items: { requestId: string; failure: string }[];
  };
  expect(items.map((item) => [item.requestId, item.failure.includes(LOST)])).toEqual([
    ["request-1", false],
    ["request-2", true],
  ]);
  const rows = (await snapshot(ctx)).split("\n");
  const request = rows.findLastIndex((row) => row.includes("npm test 2"));
  expect(request).toBeGreaterThan(-1);
  expect(rows[request + 1]).toContain(LOST);
  expect(rows.join("\n")).not.toContain("\u001b");
});

step("the user can answer it again", async (ctx: ApprovalWorld) => {
  ctx.respond!.approve = async () => {};
  await pressKey(ctx, "Ctrl+A");
  await settle();
  expect(recorded(ctx, "approve")).toEqual([
    ["t1", "request-2", "accept"],
    ["t1", "request-2", "accept"],
  ]);
  expect(findObject(ctx, "approvalFailure-request-2").get("visible")).toBe(false);
});
