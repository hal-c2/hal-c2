import { describe, expect, it } from "bun:test";

import { createUnlistedLinks } from "./unlistedLinks.ts";

function asking() {
  const asks: Array<{ ids: readonly string[] } & PromiseWithResolvers<ReadonlyArray<string>>> = [];
  let changes = 0;
  const links = createUnlistedLinks({
    client: {
      readSettledThreads: (ask) => {
        const answer = Promise.withResolvers<ReadonlyArray<string>>();
        asks.push({ ids: "threadIds" in ask ? ask.threadIds : [], ...answer });
        return answer.promise;
      },
    },
    changed: () => void (changes += 1),
  });
  return { links, asks, changes: () => changes };
}

/** Lets what is queued now run: the batch, then what follows an answer. */
const turn = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("threads a message links to that the list left out", () => {
  it("are asked for together and once, and only one the MC does not have is gone", async () => {
    const { links, asks, changes } = asking();
    for (const id of ["a", "b", "a"]) links.ask(id);
    await turn();
    links.ask("b");
    await turn();
    expect(asks.map(({ ids }) => ids)).toEqual([["a", "b"]]);
    expect([links.gone("a"), links.gone("b")]).toEqual([false, false]);

    asks[0]!.resolve(["a"]);
    await turn();
    expect([links.gone("a"), links.gone("b")]).toEqual([false, true]);
    expect(changes()).toBe(1);
  });

  it("are asked for again after a failure, but only once a new list came", async () => {
    const { links, asks, changes } = asking();
    links.ask("a");
    await turn();
    asks[0]!.reject(new Error("offline"));
    await turn();
    links.ask("a");
    await turn();
    expect(asks).toHaveLength(1);
    expect(links.gone("a")).toBe(false);
    expect(changes()).toBe(0);

    links.listed();
    links.ask("a");
    await turn();
    expect(asks).toHaveLength(2);
  });
});
