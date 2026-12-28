// Scenarios that start something in one thread, look at another, and come back.
import type { OrchestrationThread, ThreadPullRequestLink } from "@hal-c2/contracts";

import { shell, thread } from "./fakeClient.ts";
import { ready, scm, setDetail, settle, vcsStatus } from "./gitWorld.ts";
import { selectThread } from "./threadUi.ts";
import type { World } from "./world.ts";

export interface ThreadIn {
  readonly id: string;
  readonly title: string;
  readonly branch: string;
  readonly worktreePath: string;
  readonly pullRequests?: ReadonlyArray<ThreadPullRequestLink>;
}

/** Boots with these threads of one project listed, the first one open. */
export async function openThreads(ctx: World, threads: ReadonlyArray<ThreadIn>): Promise<void> {
  const state = scm(ctx, { title: threads[0]!.title });
  state.status = vcsStatus({ refName: threads[0]!.branch });
  setDetail(ctx, detailOf(threads[0]!));
  const [row] = shell().threads;
  await ready(ctx);
  ctx.fake!.emitShell(shell(threads.map((each) => ({ ...row!, ...each })) as never));
  await settle(ctx);
}

const detailOf = (from: ThreadIn): OrchestrationThread =>
  ({ ...thread(), ...from }) as unknown as OrchestrationThread;

/** Clicks the thread in the sidebar; the MC sends it. */
export async function goTo(ctx: World, to: ThreadIn): Promise<void> {
  await selectThread(ctx, to.title);
  setDetail(ctx, detailOf(to));
  await settle(ctx);
}
