import { expect, it } from "bun:test";
import type { ProjectEntry } from "@hal-c2/contracts";

import type { PickRequest } from "./composerState.ts";
import { openMentionMenu } from "./mentionMenu.ts";

const file = (path: string, change: object = {}) =>
  ({ path, kind: "file", ...change }) as ProjectEntry;

/** The menu with its searches held open, and what it lists now. */
type Listed = (query: string) => PickRequest["options"];
function menu(above: Listed = () => [], below: Listed = () => []) {
  const asked: string[] = [];
  const answers = new Map<string, PromiseWithResolvers<ReadonlyArray<ProjectEntry>>>();
  let request!: PickRequest;
  openMentionMenu({
    pick: (opened) => {
      request = opened;
      return ({ status = "ready", ...next }) => void (request = { ...request, ...next, status });
    },
    search: (query) => {
      asked.push(query);
      const answer = Promise.withResolvers<ReadonlyArray<ProjectEntry>>();
      answers.set(query, answer);
      return answer.promise;
    },
    above,
    below,
    onChoose: () => {},
  });
  return {
    asked,
    type: (query: string) => request.onSearch!(query),
    leaves: (query: string) => request.leaves!(query),
    async answer(query: string, ...entries: ProjectEntry[]) {
      answers.get(query)!.resolve(entries);
      await answers.get(query)!.promise;
    },
    async fail(query: string) {
      answers.get(query)!.reject(new Error("no such folder"));
      await answers.get(query)!.promise.catch(() => {});
      await Promise.resolve();
    },
    get listed() {
      return request.options.map((option) => option.label);
    },
    get status() {
      return request.status;
    },
    get emptyText() {
      return request.emptyText;
    },
  };
}

it("narrows the files found last until the search is answered", async () => {
  const at = menu();
  expect(at.status).toBe("loading");
  await at.answer("", file("src/cart.ts"), file("bin.ts"), file("dist/x", { ignored: true }));
  expect(at.listed).toEqual(["src/cart.ts", "bin.ts"]);
  at.type("cart");
  expect(at.listed).toEqual(["src/cart.ts"]);
  at.type("carts");
  expect(at.listed).toEqual([]);
  expect(at.status).toBe("loading");
  await at.answer("carts", file("docs/carts", { kind: "directory" }));
  expect(at.listed).toEqual(["docs/carts/"]);
});

it("drops the answer to a search the field no longer holds", async () => {
  const at = menu();
  at.type("bi");
  at.type("mig");
  await at.answer("mig", file("migrate.ts"));
  await at.answer("bi", file("bin.ts"));
  await at.answer("", file("README.md"));
  expect(at.listed).toEqual(["migrate.ts"]);
  expect(at.asked).toEqual(["", "bi", "mig"]);
});

it("says why nothing is listed", async () => {
  const at = menu();
  await at.fail("");
  expect(at.emptyText).toBe("Can't search files right now.");
  at.type("zzz");
  await at.answer("zzz");
  expect(at.emptyText).toBe("No matching files or folders.");
});

it("leaves the field to prose", async () => {
  const at = menu();
  await at.answer("", file("my notes.md"));
  expect(at.leaves(" ")).toBe(true);
  at.type("my");
  await at.answer("my", file("my notes.md"));
  // A file's name may hold a space, a name with nothing behind it is someone's.
  expect(at.leaves("my notes")).toBe(false);
  at.type("sam");
  await at.answer("sam");
  expect(at.leaves("sam said")).toBe(true);
});

it("lists what else can be named above the files, before they arrive", () => {
  const at = menu((query) =>
    query === "opus" ? [{ label: "✻ Opus", value: "model:c/opus" }] : [],
  );
  at.type("opus");
  expect(at.listed).toEqual(["✻ Opus"]);
  expect(at.status).not.toBe("loading");
});

it("lists a thread only under the files, so that Enter still takes the file", async () => {
  const at = menu(undefined, (query) =>
    query === "cart" ? [{ label: "Fix the cart", value: "thread:t1" }] : [],
  );
  at.type("cart");
  expect(at.listed).toEqual([]);
  expect(at.status).toBe("loading");
  await at.answer("cart", file("src/cart.ts"));
  expect(at.listed).toEqual(["src/cart.ts", "Fix the cart"]);
});

it("does not leave the field while a thread's title is being typed", async () => {
  const at = menu(undefined, () => [{ label: "Deploy the API", value: "thread:t1" }]);
  at.type("Deploy");
  await at.answer("Deploy");
  expect(at.leaves("Deploy the")).toBe(false);
});
