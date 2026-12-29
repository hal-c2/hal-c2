// A thread whose MC can show one commit (`commitDiffs`), and the commits of its checkout.
import type { ReviewCommit, ReviewCommitUnavailableError } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../src/host/composerState.ts";
import { thread } from "./fakeClient.ts";
import { ready, scm, setDetail, settle } from "./gitWorld.ts";
import { message } from "./threadWorld.ts";
import { pressKey, snapshot, type World } from "./world.ts";

/** The open thread's checkout. */
export const CHECKOUT = "/workspace/shop";

export const newFile = (path: string, line: string) =>
  [
    `diff --git a/${path} b/${path}`,
    "new file mode 100644",
    "--- /dev/null",
    `+++ b/${path}`,
    "@@ -0,0 +1,1 @@",
    `+${line}`,
    "",
  ].join("\n");

/** A commit of the checkout, whose hash starts with `hash`, and its diff. */
export const commit = (
  hash: string,
  subject: string,
  diff: string | ReviewCommitUnavailableError,
) => ({
  ...({
    sha: hash.padEnd(40, "0"),
    subject,
    authorName: "Ada",
    committedAt: "2026-07-13T00:00:00Z",
  } as ReviewCommit),
  diff,
});

/**
 * Boots the client with the thread open; `able: false` is an MC from before `commitDiffs`. The
 * result says anew whether it is able, as after an update of the MC.
 */
export async function commitThread(ctx: World, able = true): Promise<(able: boolean) => void> {
  scm(ctx);
  const followers = new Set<(able: boolean) => void>();
  ctx.fake!.override("subscribeConfig", (onConfig) => {
    const follower = (now: boolean) =>
      onConfig({ environment: { capabilities: now ? { commitDiffs: true } : {} } } as never);
    followers.add(follower);
    follower(able);
    return () => void followers.delete(follower);
  });
  await ready(ctx);
  return (now) => followers.forEach((follower) => follower(now));
}

/** An answer of the agent's, in Markdown. */
export async function answer(ctx: World, text: string): Promise<void> {
  setDetail(ctx, {
    ...thread(),
    worktreePath: CHECKOUT,
    messages: [message("m1", "assistant", text, 1)],
  } as never);
  await settle(ctx);
}

/** Clicks `text` with Ctrl held. */
export async function ctrlClick(ctx: World, text: string): Promise<void> {
  const screen = (await snapshot(ctx)).split("\n");
  const row = screen.findIndex((line) => line.includes(text));
  if (row < 0) throw new Error(`"${text}" is not on screen\n${screen.join("\n")}`);
  const column = Bun.stringWidth(screen[row]!.slice(0, screen[row]!.indexOf(text)));
  await ctx.app!.mockMouse.click(column, row, 0, {
    modifiers: { shift: false, alt: false, ctrl: true },
  });
  await settle(ctx);
}

export const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
export const diffState = (ctx: World) =>
  ctx.host!.state.get("diff") as {
    readonly open: boolean;
    readonly title: string;
    readonly scopeLabel: string;
    readonly header: string;
    readonly message: string;
    readonly files: ReadonlyArray<{ readonly path: string }>;
  };

/** Chooses the option of the open picker whose label has `label`, from the keyboard. */
export async function pick(ctx: World, label: string): Promise<void> {
  const { options, index } = select(ctx);
  const at = options.findIndex((option) => option.label.includes(label));
  if (at < 0) throw new Error(`no "${label}" in ${options.map((o) => o.label).join(", ")}`);
  for (let i = 0; i < Math.abs(at - index); i += 1) await pressKey(ctx, at > index ? "Down" : "Up");
  await pressKey(ctx, "Enter");
  await settle(ctx);
}
