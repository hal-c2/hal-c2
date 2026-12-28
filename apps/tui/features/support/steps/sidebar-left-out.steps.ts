// The settled threads a limited connect leaves out (features/threads/sidebar-list.feature).
// Only the MC holds them, so these run against a real one (support/realMc.ts): its rows are
// copies of one real settled thread's, as hundreds of real threads would show nothing more.
import { expect } from "bun:test";
import type { ThreadId } from "@hal-c2/contracts";
import * as NodePath from "node:path";

import { makeClusterClient } from "../../../src/clusterClient.ts";
import type { OrchestrationShellSnapshot, TuiClient } from "../../../src/connection.ts";
import { step } from "../../steps.ts";
import { connected, connectRealMc, elixir, startRealMc, type RealMc } from "../realMc.ts";
import { clickText, listedRow, scrollListToEnd, sidebar, threadRows } from "../threadUi.ts";
import { boot, settle, snapshot, type World } from "../world.ts";

const PAGE = 25;
const OLD = "Old billing fix";

interface LeftOutWorld extends World {
  real: TuiClient;
  /** The thread a link names (`the user opens a link to`). */
  served?: { readonly id: string };
}

const newer = (n: number) => `Newer ${String(n).padStart(3, "0")}`;
const settledOf = (shell: OrchestrationShellSnapshot) =>
  shell.threads.filter((thread) => thread.settledOverride === "settled");
const settledListed = (ctx: World) =>
  threadRows(ctx).flatMap((row) => (row.thread.section === "settled" ? [row.thread.title] : []));

/** The first list this client is sent, once `enough` of it is there. */
async function shellWith(
  client: TuiClient,
  enough: (shell: OrchestrationShellSnapshot) => boolean,
): Promise<OrchestrationShellSnapshot> {
  const { promise, resolve } = Promise.withResolvers<OrchestrationShellSnapshot>();
  const stop = client.subscribeShell((shell) => {
    if (enough(shell)) resolve(shell);
  });
  return promise.finally(stop);
}

/** `OLD`, really settled, in a project of its own; its id. */
async function settleOld(mc: RealMc, project: string): Promise<string> {
  const maker = await connectRealMc(mc);
  try {
    await connected(maker);
    const projectId = await maker.createProject(NodePath.join(mc.home, project));
    const id = `thread-old`;
    await mc.eval(
      `for command <- [
         %{"type" => "thread.create", "projectId" => ${elixir(projectId)}, "title" => "${OLD}",
           "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}},
         %{"type" => "thread.settle"}
       ], do: {:ok, _} = HalC2.Orchestration.dispatch(Map.put(command, "threadId", "${id}"))
       :ok = HalC2.Streams.flush_shell("${id}")
       true`,
    );
    return id;
  } finally {
    await maker.dispose();
  }
}

/** `count` threads settled after `OLD`, "Newer 001" last. */
const settleNewer = (mc: RealMc, id: string, count: number) =>
  mc.eval(
    `{"thread", row} = HalC2.Shell.row(node(), "${id}")
     {:ok, at, _} = DateTime.from_iso8601(row["settledAt"])
     for n <- 1..${count} do
       copy = "newer-#{n}"
       title = "Newer " <> String.pad_leading(Integer.to_string(n), 3, "0")
       settled_at = at |> DateTime.add(${count} + 1 - n, :millisecond) |> DateTime.to_iso8601()
       HalC2.Shell.put_row(copy, {"thread", Map.merge(row, %{"id" => copy, "title" => title, "settledAt" => settled_at})})
     end
     :ok = HalC2.Shell.sync()
     true`,
  );

/** The terminal, first connected once `count` threads of `project` are settled, `OLD` the oldest. */
async function connectAfter(ctx: LeftOutWorld, project: string, count: number): Promise<void> {
  const mc = await startRealMc();
  ctx.cleanups.push(() => mc.stop());
  const id = await settleOld(mc, project);
  await settleNewer(mc, id, count - 1);
  const real = await connectRealMc(mc);
  ctx.cleanups.push(() => real.dispose());
  ctx.real = real;
  ctx.served = { id };
  // As the terminal connects: through the cluster its MC is in, here on its own.
  ctx.hostClient = makeClusterClient(real, () => real);
  await connected(real);
  const shell = await shellWith(real, (sent) => sent.threads.length > 0);
  expect(settledOf(shell).map((thread) => thread.title)).toEqual(
    expect.arrayContaining(Array.from({ length: PAGE }, (_, i) => newer(i + 1))),
  );
  expect(settledOf(shell)).toHaveLength(PAGE);
  // The background opened the client on the fake MC; it starts again on this one.
  await ctx.app?.destroy();
  ctx.host?.destroy();
  delete ctx.app;
  delete ctx.host;
  await boot(ctx);
  await settle(ctx);
}

step(
  "a client was sent {int} of the {int} settled threads of {string}",
  async (ctx: LeftOutWorld, sent: number, count: number, project: string) => {
    expect(sent).toBe(PAGE);
    await connectAfter(ctx, project, count);
  },
);
step(
  "a client was not sent the older settled thread {string}",
  async (ctx: LeftOutWorld, title: string) => {
    expect(title).toBe(OLD);
    await connectAfter(ctx, "shop", PAGE + 5);
    expect(listedRow(ctx, title)).toBeUndefined();
  },
);

step(
  "the next {int} older settled threads are read from the MC and listed below the others",
  async (ctx: LeftOutWorld, count: number) => {
    await shellWith(ctx.real, (shell) => settledOf(shell).length === PAGE + count);
    await settle(ctx);
    const inOrder = (length: number) => Array.from({ length }, (_, i) => newer(i + 1));
    // The list opens on 10 of those it was sent, so the first page ends inside the next ones.
    expect(settledListed(ctx)).toEqual(inOrder(10 + PAGE));
    await scrollListToEnd(ctx);
    await clickText(ctx, `Show ${PAGE} more`);
    await settle(ctx);
    expect(settledListed(ctx).slice(0, PAGE + count)).toEqual(inOrder(PAGE + count));
    const header = sidebar(ctx).rows.find(
      (row) => row.kind === "section" && row.section === "settled",
    );
    expect(header).toMatchObject({ count: 900 });
  },
);

step("{string} is among the results", async (ctx: LeftOutWorld, title: string) => {
  await shellWith(ctx.real, (shell) => shell.threads.some((thread) => thread.title === title));
  await settle(ctx);
  expect(settledListed(ctx)).toEqual([title]);
  expect(await snapshot(ctx)).toContain(title);
});

step(
  "{string} opens and is listed in the settled section",
  async (ctx: LeftOutWorld, title: string) => {
    await shellWith(ctx.real, (shell) => shell.threads.some((thread) => thread.title === title));
    await settle(ctx);
    expect(ctx.host!.state.get("page")).toMatchObject({ threadId: ctx.served!.id });
    expect(listedRow(ctx, title)).toMatchObject({ selected: true, thread: { section: "settled" } });
    expect(await snapshot(ctx)).toContain(title);
    expect(ctx.real.peekThread(ctx.served!.id as ThreadId)?.title).toBe(title);
  },
);
