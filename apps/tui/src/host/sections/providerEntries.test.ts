import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { providerEntries } from "./providerEntries.ts";
import type { Json } from "./providerInstance.ts";

const work = { instanceId: "work", driver: "codex" };
const home = { instanceId: "home", driver: "codex" };

/** The lists over an MC whose saves the test answers one by one, in any order. */
function entriesOn(instances: Record<string, Json>) {
  let submit: ((text: string) => void) | null = null;
  const said: string[] = [];
  const saves: Array<{ land: () => Promise<void>; fail: (why: string) => Promise<void> }> = [];
  const replies: Promise<unknown>[] = [];
  const host = {
    refresh: () => {},
    select: () => {},
    keyName: () => "",
    status: (text: string) => said.push(text),
    confirm: (_question: string, yes: () => void) => yes(),
    ask: (_field: unknown, next: (text: string) => void) => {
      submit = next;
    },
    track: (reply: Promise<unknown>) => {
      replies.push(reply);
      return reply;
    },
  } as unknown as SectionHost;
  const entries = providerEntries({
    host,
    instance: (owner) => instances[owner.instanceId]!,
    settings: () => ({}),
    secretRefs: () => false,
    change: (owner, change) =>
      new Promise<void>((resolve, reject) => {
        const own = replies.length;
        saves.push({
          land: async () => {
            try {
              instances[owner.instanceId] = change(instances[owner.instanceId]!);
              resolve();
            } catch (cause) {
              reject(cause);
            }
            await replies[own];
          },
          fail: async (why) => {
            reject(new Error(why));
            await replies[own];
          },
        });
      }),
  });
  const items = (owner: typeof work) => entries.page(owner) ?? entries.rows(owner);
  const row = (owner: typeof work, id: string) =>
    items(owner).find(
      (item): item is Extract<SectionItem, { kind: "row" }> =>
        item.kind === "row" && item.id === id,
    );
  return {
    entries,
    instances,
    saves,
    said,
    value: (owner: typeof work, id: string) => row(owner, id)?.value,
    press: (owner: typeof work, id: string) => row(owner, id)!.run!(),
    type: (text: string) => {
      const answer = submit!;
      submit = null;
      answer(text);
    },
  };
}

const variable = (name: string, value: string) => ({ name, value, sensitive: false });
const token = { name: "TOKEN", value: "", sensitive: true, valueRedacted: true };

describe("a provider instance's variables", () => {
  test("a failed save keeps what was typed, on its own instance, until it is saved again", async () => {
    const page = entriesOn({ work: { environment: [] }, home: { environment: [] } });
    page.press(work, "add-variable");
    page.type("API_URL");
    page.type("https://api");
    // The user moved to another instance before the answer.
    page.entries.close();
    await page.saves[0]!.fail("disk full");
    expect(page.value(home, "env-API_URL")).toBeUndefined();
    expect(page.value(work, "env-API_URL")).toBe("https://api · not saved: disk full");
    page.press(work, "env-API_URL");
    page.press(work, "entry-retry");
    await page.saves[1]!.land();
    expect(page.instances.work!.environment).toEqual([variable("API_URL", "https://api")]);
    expect(page.value(work, "env-API_URL")).toBe("https://api");
  });

  test("another client's variable, added while a save is out, stays", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "source-typed");
    page.type("2");
    page.instances.work = { environment: [variable("B", "theirs"), variable("A", "1")] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([variable("B", "theirs"), variable("A", "2")]);
  });

  test("an older save's failure does not replace the value typed since", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    for (const text of ["2", "3"]) {
      page.press(work, "env-A");
      page.press(work, "source-typed");
      page.type(text);
    }
    await page.saves[0]!.fail("connection lost");
    expect(page.value(work, "env-A")).toBe("3 · saving…");
    await page.saves[1]!.land();
    expect(page.value(work, "env-A")).toBe("3");
  });

  test("an empty field changes neither a stored secret nor one that failed to save", async () => {
    const page = entriesOn({ work: { environment: [token] } });
    const leaveEmpty = () => {
      page.press(work, "env-TOKEN");
      page.press(work, "source-typed");
      page.type("");
      page.entries.back();
    };
    leaveEmpty();
    expect(page.saves).toHaveLength(0);
    page.press(work, "env-TOKEN");
    page.press(work, "source-typed");
    page.type("s3cret");
    await page.saves[0]!.fail("disk full");
    leaveEmpty();
    expect(page.saves).toHaveLength(1);
    expect(page.value(work, "env-TOKEN")).toBe("set · not saved: disk full");
    expect(page.said.join("\n")).not.toContain("s3cret");
  });

  test("a rename onto a name another client took meanwhile is refused, and keeps both", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    page.instances.work = { environment: [variable("A", "1"), variable("B", "theirs")] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([variable("A", "1"), variable("B", "theirs")]);
    expect(page.value(work, "env-A")).toContain("not saved: B is already set.");
  });

  test("a rename keeps the value another client gave the variable meanwhile", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "original")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    page.instances.work = { environment: [variable("A", "updated elsewhere")] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([variable("B", "updated elsewhere")]);
  });

  test("a change that failed shows, and saves again, over what is stored by then", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "original")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    await page.saves[0]!.fail("disk full");
    page.instances.work = { environment: [variable("A", "updated elsewhere")] };
    expect(page.value(work, "env-A")).toBe("updated elsewhere · not saved: disk full");
    page.press(work, "env-A");
    page.press(work, "entry-retry");
    await page.saves[1]!.land();
    expect(page.instances.work!.environment).toEqual([variable("B", "updated elsewhere")]);
  });

  test("two renames in a row leave one variable, of the last name", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    for (const name of ["B", "C"]) {
      page.press(work, "env-A");
      page.press(work, "variable-name");
      page.type(name);
    }
    await page.saves[0]!.land();
    expect(page.value(work, "env-A")).toBe("1 · saving…");
    expect(page.value(work, "env-B")).toBeUndefined();
    await page.saves[1]!.land();
    expect(page.instances.work!.environment).toEqual([variable("C", "1")]);
  });

  test("a change after one that failed saves both", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "source-typed");
    page.type("2");
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    await page.saves[0]!.fail("connection lost");
    await page.saves[1]!.land();
    expect(page.instances.work!.environment).toEqual([variable("B", "2")]);
  });

  test("a secret just typed is renamed with its value, though the MC no longer sends it", async () => {
    const page = entriesOn({ work: { environment: [token] } });
    page.press(work, "env-TOKEN");
    page.press(work, "source-typed");
    page.type("s3cret");
    page.press(work, "env-TOKEN");
    page.press(work, "variable-name");
    page.type("KEY");
    await page.saves[0]!.land();
    // The MC keeps the value to itself from here on.
    page.instances.work = { environment: [token] };
    await page.saves[1]!.land();
    expect(page.instances.work!.environment).toEqual([
      { name: "KEY", value: "s3cret", sensitive: true },
    ]);
  });

  test("a name a change has not left yet is not free for a new variable", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    await page.saves[0]!.fail("disk full");
    page.press(work, "add-variable");
    page.type("A");
    expect(page.said.at(-1)).toBe("A is already set.");
    expect(page.value(work, "env-A")).toBe("1 · not saved: disk full");
  });

  test("a page left open on a variable follows it to its new name", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    page.press(work, "env-A");
    await page.saves[0]!.land();
    expect(page.value(work, "source-typed")).toBe("1");
    expect(page.value(work, "entry-remove")).toBeDefined();
  });

  test("a rename of a variable another client removed is refused", async () => {
    const page = entriesOn({ work: { environment: [variable("A", "1")] } });
    page.press(work, "env-A");
    page.press(work, "variable-name");
    page.type("B");
    page.instances.work = { environment: [] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([]);
    expect(page.value(work, "env-A")).toContain("not saved: A is no longer set.");
  });

  test("a rename of a variable another client made a secret asks for its value", async () => {
    const page = entriesOn({ work: { environment: [variable("TOKEN", "1")] } });
    page.press(work, "env-TOKEN");
    page.press(work, "variable-name");
    page.type("KEY");
    page.instances.work = { environment: [token] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([token]);
    expect(page.value(work, "env-TOKEN")).toContain("not saved: Enter a new value");
  });

  test("a new variable does not replace one of its name another client added meanwhile", async () => {
    const page = entriesOn({ work: { environment: [] } });
    page.press(work, "add-variable");
    page.type("B");
    page.type("mine");
    page.instances.work = { environment: [variable("B", "theirs")] };
    await page.saves[0]!.land();
    expect(page.instances.work!.environment).toEqual([variable("B", "theirs")]);
    expect(page.value(work, "env-B")).toBe("mine · not saved: B is already set.");
    page.press(work, "env-B");
    page.press(work, "entry-discard");
    expect(page.value(work, "env-B")).toBe("theirs");
  });

  test("an instance that is removed takes its failed changes with it, no other's", async () => {
    const page = entriesOn({ work: { environment: [token] }, home: { environment: [token] } });
    for (const owner of [work, home]) {
      page.press(owner, "env-TOKEN");
      page.press(owner, "source-typed");
      page.type("s3cret");
      await page.saves.at(-1)!.fail("disk full");
    }
    page.entries.forget(work);
    expect(page.value(work, "env-TOKEN")).toBe("set");
    expect(page.value(home, "env-TOKEN")).toBe("set · not saved: disk full");
  });
});

test("a name given to a custom model still being added is saved once it is", async () => {
  const page = entriesOn({ work: {} });
  page.press(work, "add-model");
  page.type("mine");
  page.press(work, "custom-model-mine");
  page.press(work, "model-name");
  page.type("Renamed");
  await page.saves[0]!.land();
  await page.saves[1]!.land();
  expect(page.instances.work).toEqual({
    config: { customModels: [{ slug: "mine", name: "Renamed" }] },
  });
});

test("a name for a custom model another client removed does not add it again", async () => {
  const page = entriesOn({ work: { config: { customModels: ["mine"] } } });
  page.press(work, "custom-model-mine");
  page.press(work, "model-name");
  page.type("Renamed");
  page.instances.work = { config: { customModels: [] } };
  await page.saves[0]!.land();
  expect(page.instances.work).toEqual({ config: { customModels: [] } });
  expect(page.value(work, "custom-model-mine")).toContain("not saved: mine is no longer saved.");
});

test("a custom model another client added while mine was saving stays, and mine is added", async () => {
  const page = entriesOn({ work: {} });
  page.press(work, "add-model");
  page.type("mine");
  page.instances.work = { config: { customModels: ["theirs"] } };
  await page.saves[0]!.land();
  expect(page.instances.work).toEqual({ config: { customModels: ["theirs", "mine"] } });
});
