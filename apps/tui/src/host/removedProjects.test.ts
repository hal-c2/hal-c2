import { expect, it } from "bun:test";

import type { TuiClient } from "../connection.ts";
import { leavingOutRemovedProjects } from "./removedProjects.ts";

/** An MC whose list and whose answer to a removal come when the test says. */
function mc() {
  let tell: (shell: unknown) => void = () => {};
  const seen: string[][] = [];
  const answers: Array<{ yes: () => void; no: () => void }> = [];
  const made: string[] = [];
  const client = leavingOutRemovedProjects({
    subscribeShell: (listener: (shell: unknown) => void) => {
      tell = listener;
      return () => {};
    },
    deleteProject: () =>
      new Promise<void>((resolve, reject) => {
        answers.push({ yes: resolve, no: () => reject(new Error("busy")) });
      }),
    createThread: async ({ projectId }: { projectId: string }) => {
      made.push(projectId);
      return "t-new";
    },
  } as unknown as TuiClient);
  client.subscribeShell((shell) => {
    seen.push([...shell.projects, ...shell.threads].map(({ id }) => id));
  });
  const list = (...ids: string[]) =>
    tell({
      projects: ids.map((id) => ({ id })),
      threads: ids.map((projectId) => ({ id: `t-${projectId}`, projectId })),
    });
  const start = (projectId: string) => client.createThread({ projectId } as never);
  return { client, seen, answers, made, list, start };
}

it("leaves a removed project out from the MC's yes on, however late its list is", async () => {
  const { client, seen, answers, list } = mc();
  list("shop", "site");
  const removing = client.deleteProject("shop" as never);
  // Not before the answer.
  list("shop", "site");
  expect(seen.at(-1)).toEqual(["shop", "site", "t-shop", "t-site"]);
  answers[0]!.yes();
  await removing;
  expect(seen.at(-1)).toEqual(["site", "t-site"]);
  // A list from before the removal (another machine's news, a reconnect) does not bring it back.
  list("shop", "site");
  list("site");
  list("shop", "site");
  expect(seen.slice(-3)).toEqual(Array.from({ length: 3 }, () => ["site", "t-site"]));
});

it("tells nobody twice when the list was first", async () => {
  const { client, seen, answers, list } = mc();
  list("shop", "site");
  const removing = client.deleteProject("shop" as never);
  list("site");
  answers[0]!.yes();
  await removing;
  expect(seen).toHaveLength(2);
});

it("keeps a project whose removal was refused, and threads can start in it", async () => {
  const { client, seen, answers, made, list, start } = mc();
  list("shop");
  const removing = client.deleteProject("shop" as never);
  answers[0]!.no();
  await expect(removing).rejects.toThrow("busy");
  list("shop");
  expect(seen.at(-1)).toEqual(["shop", "t-shop"]);
  await start("shop");
  expect(made).toEqual(["shop"]);
});

it("starts no thread in a project that was removed", async () => {
  const { client, answers, made, list, start } = mc();
  list("shop", "site");
  const removing = client.deleteProject("shop" as never);
  answers[0]!.yes();
  await removing;
  await expect(start("shop")).rejects.toThrow("its project was removed");
  await start("site");
  expect(made).toEqual(["site"]);
});
