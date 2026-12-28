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
});

test("a custom model another client added while mine was saving stays, and mine is added", async () => {
  const page = entriesOn({ work: {} });
  page.press(work, "add-model");
  page.type("mine");
  page.instances.work = { config: { customModels: ["theirs"] } };
  await page.saves[0]!.land();
  expect(page.instances.work).toEqual({ config: { customModels: ["theirs", "mine"] } });
});
