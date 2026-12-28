// `Composer.pick` hands back an updater: an open picker's options change under the user
// (the archive follows other devices) while the cursor stays on its row and an active
// search keeps narrowing the list.
import { describe, expect, test } from "bun:test";
import { createPropertyMap } from "opentui-qml";

import { createComposer, type PickRequest } from "./composerState.ts";

const option = (value: string) => ({ label: `Thread ${value}`, description: "", value });

const setup = (request: Partial<PickRequest> = {}) => {
  const state = createPropertyMap();
  let mode = "compose";
  const composer = createComposer({
    client: { listModels: async () => [], getServerConfig: async () => ({}) } as never,
    store: {
      getState: () => ({ shell: null, selection: null, detail: null }),
      subscribe: () => () => {},
    } as never,
    state,
    mode: () => mode as never,
    setMode: (next) => {
      mode = next;
    },
    chatWidth: () => 80,
    openProvider: () => {},
    env: {},
    homeDir: "/home/test",
    runEditor: async () => {},
    readLocalImage: async () => new Uint8Array(),
  });
  const update = composer.pick({
    title: "archive",
    options: [option("a"), option("b"), option("c")],
    searchable: true,
    ...request,
  } as PickRequest);
  const select = () =>
    state.get("select") as { options: { label: string }[]; index: number; query: string };
  const labels = () => select().options.map((row) => row.label);
  return { composer, update, select, labels };
};

describe("an open pick updated in place", () => {
  test("the cursor stays on its option when another device changes the list", () => {
    const { composer, update, select, labels } = setup();
    composer.dispatch("select.next", {});
    expect(select().index).toBe(1);
    // "a" is archived away above the cursor: "b" moves up a row and keeps the cursor.
    update({ options: [option("b"), option("c")] });
    expect(labels()).toEqual(["Thread b", "Thread c"]);
    expect(select().index).toBe(0);
    // A new row lands above it: the cursor follows "b" down.
    update({ options: [option("x"), option("b"), option("c")] });
    expect(select().index).toBe(1);
  });

  test("the cursor falls to the first choosable row when its option goes away", () => {
    const { composer, update, select } = setup({
      options: [{ ...option("a"), disabled: true }, option("b"), option("c")],
    });
    // The cursor starts on the first choosable row, "b"; move it to "c".
    expect(select().index).toBe(1);
    composer.dispatch("select.next", {});
    expect(select().index).toBe(2);
    update({ options: [{ ...option("a"), disabled: true }, option("b"), option("d")] });
    expect(select().index).toBe(1);
    expect(select().options[1]?.label).toBe("Thread b");
  });

  test("a search typed stays applied when an update arrives", () => {
    const { composer, update, select, labels } = setup();
    composer.dispatch("select.query.set", { query: "thread b" });
    expect(labels()).toEqual(["Thread b"]);
    update({ options: [option("a"), option("b"), option("b2"), option("c")] });
    expect(select().query).toBe("thread b");
    expect(labels()).toEqual(["Thread b", "Thread b2"]);
  });
});
