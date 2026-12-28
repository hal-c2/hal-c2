// A new thread's draft whose project the MC forgets while it is open.
import { afterEach, expect, it } from "bun:test";

import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";
import type { TuiNewThreadState } from "./composerState.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** A draft in "p1", in a list with other projects; `keep` leaves only the ones it names. */
async function draftAmong(others: ReadonlyArray<{ id: string; [field: string]: unknown }>) {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  const shell = ctx.fake!.latestShell()!;
  const own = shell.projects.find((project) => project.id === "p1")!;
  const repositoryIdentity = { canonicalKey: "github.com/acme/one" };
  const all = [
    { ...own, repositoryIdentity },
    ...others.map((other) => ({
      ...own,
      repositoryIdentity,
      workspaceRoot: `/workspace/${other.id}`,
      ...other,
    })),
  ];
  const keep = async (...ids: string[]) => {
    ctx.fake!.emitShell({
      ...shell,
      projects: all.filter(({ id }) => ids.includes(id)),
      threads: shell.threads.filter(({ projectId }) => ids.includes(projectId)),
    } as never);
    await settle(ctx);
  };
  await keep(...all.map(({ id }) => id));
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeIntoPrompt(ctx, "Half a thought");
  const draft = () => ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  return { ctx, keep, draft };
}

it("passes over an archived checkout while another is left", async () => {
  const { ctx, keep, draft } = await draftAmong([
    { id: "p-old", archivedAt: "2026-07-01T00:00:00.000Z" },
    { id: "p-here" },
  ]);
  await keep("p-old", "p-here");
  expect(draft()?.projectKey).toContain("p-here");
  expect(findObject(ctx, "composerInput").get("text")).toBe("Half a thought");
});

it("closes with the last checkout, and never moves to another project", async () => {
  const { keep, draft } = await draftAmong([
    { id: "p-here" },
    { id: "p-other", repositoryIdentity: { canonicalKey: "github.com/acme/other" } },
  ]);
  await keep("p-here", "p-other");
  expect(draft()?.projectKey).toContain("p-here");
  await keep("p-other");
  expect(draft()).toBeNull();
});
