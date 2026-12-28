import { expect, it } from "bun:test";

import type { TuiClient } from "../connection.ts";
import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import { forgettingDeletedThreads } from "./deletedThreads.ts";

const row = (id: string, projectId: string, parent?: string, sideChat = false) =>
  ({
    id,
    projectId,
    lineage: parent
      ? { rootThreadId: parent, parentThreadId: parent, relationshipToParent: "fork", sideChat }
      : { rootThreadId: id },
  }) as unknown as TuiThreadShell;

/** An MC that answers a deletion when the test says, and whose list is `rows`. */
function mc() {
  const world = {
    rows: [
      row("t1", "shop"),
      row("aside", "shop", "t1", true),
      row("fork", "shop", "t1"),
      row("t2", "site"),
    ],
  };
  const answer = Promise.withResolvers<void>();
  const forgotten: string[] = [];
  const client = forgettingDeletedThreads(
    {
      deleteThread: () => answer.promise,
      deleteProject: () => answer.promise,
    } as never as TuiClient,
    () => world.rows,
    (id) => forgotten.push(id),
  );
  return { world, answer, forgotten, client };
}

it("forgets a thread and its side chats, not its forks, once the MC has deleted them", async () => {
  const { world, answer, forgotten, client } = mc();
  const deleting = client.deleteThread("t1" as never);
  // The list is ahead of the answer.
  world.rows = world.rows.filter(({ id }) => id === "t2");
  expect(forgotten).toEqual([]);
  answer.resolve();
  await deleting;
  expect(forgotten).toEqual(["t1", "aside"]);
});

it("keeps everything when the MC refuses", async () => {
  const { answer, forgotten, client } = mc();
  const deleting = client.deleteThread("t1" as never);
  answer.reject(new Error("busy"));
  await expect(deleting).rejects.toThrow("busy");
  expect(forgotten).toEqual([]);
});

it("forgets an archived thread, which no list here names", async () => {
  const { answer, forgotten, client } = mc();
  answer.resolve();
  await client.deleteThread("old" as never);
  expect(forgotten).toEqual(["old"]);
});

it("forgets a removed project's threads", async () => {
  const { answer, forgotten, client } = mc();
  answer.resolve();
  await client.deleteProject("shop" as never);
  expect(forgotten).toEqual(["t1", "aside", "fork"]);
});
