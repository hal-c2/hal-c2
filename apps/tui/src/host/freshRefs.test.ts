import { expect, it } from "bun:test";

import type { TuiClient } from "../connection.ts";
import { withFreshRefs } from "./freshRefs.ts";

/** A client whose reads answer when the test says so, and the lists its followers were given. */
function setup() {
  const reads: Array<PromiseWithResolvers<unknown> & { readonly asked: unknown[] }> = [];
  const reconnects: Array<(listed: unknown) => void> = [];
  const listed: unknown[] = [];
  let refusal: Error | null = null;
  const change = async () => {
    if (refusal) throw refusal;
    return "changed";
  };
  const client = withFreshRefs({
    createRef: change,
    switchRef: change,
    createWorktree: change,
    removeWorktree: change,
    preparePullRequest: change,
    listRefs: (...asked: unknown[]) => {
      const read = Object.assign(Promise.withResolvers<unknown>(), { asked });
      reads.push(read);
      return read.promise;
    },
    followRefs: (_cwd: string, onListed: (listed: unknown) => void) => {
      reconnects.push(onListed);
      return () => {};
    },
  } as unknown as TuiClient);
  const follow = (cwd: string, projectId?: string) =>
    client.followRefs(cwd, (next) => listed.push([cwd, next]), projectId);
  const prepare = () => client.preparePullRequest({} as never, null);
  return {
    client,
    reads,
    reconnects,
    listed,
    follow,
    prepare,
    refuse: (e: Error) => (refusal = e),
  };
}
const arrived = () => new Promise<void>((resolve) => setImmediate(resolve));

it("reads every open list again after a branch or worktree changed, on its own machine", async () => {
  const { client, reads, listed, follow } = setup();
  follow("/src/shop", "env-desktop:p1");
  follow("/trees/tax");
  expect<unknown>(await client.switchRef("/src/shop", "tax")).toBe("changed");
  expect(reads.map(({ asked }) => asked)).toEqual([
    ["/src/shop", undefined, "env-desktop:p1"],
    ["/trees/tax", undefined, undefined],
  ]);
  reads[0]!.resolve("a");
  reads[1]!.resolve("b");
  await arrived();
  expect(listed).toEqual([
    ["/src/shop", "a"],
    ["/trees/tax", "b"],
  ]);
});

it("keeps the newest answer when an older one arrives after it", async () => {
  const { reads, reconnects, listed, follow, prepare } = setup();
  follow("/src/shop");
  await prepare();
  await prepare();
  reads[1]!.resolve("second");
  await arrived();
  reads[0]!.resolve("first");
  await arrived();
  expect(listed).toEqual([["/src/shop", "second"]]);

  // A reconnect's list is newer than a read asked for before it.
  await prepare();
  reconnects[0]!("reconnected");
  reads[2]!.resolve("third");
  await arrived();
  expect(listed.at(-1)).toEqual(["/src/shop", "reconnected"]);
});

it("gives a closed list nothing", async () => {
  const { reads, listed, follow, prepare } = setup();
  const close = follow("/src/shop");
  await prepare();
  close();
  reads[0]!.resolve("late");
  await prepare();
  await arrived();
  expect(reads).toHaveLength(1);
  expect(listed).toEqual([]);
});

it("leaves the list as it was when the read fails, and reads nothing after a refused change", async () => {
  const { reads, listed, follow, prepare, refuse } = setup();
  follow("/src/shop");
  await prepare();
  reads[0]!.reject(new Error("no git here"));
  await arrived();
  expect(listed).toEqual([]);
  refuse(new Error("local changes"));
  await expect(prepare()).rejects.toThrow("local changes");
  expect(reads).toHaveLength(1);
});
