import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import {
  applyPriceDrafts,
  mappedTo,
  mappingLoop,
  parseRate,
  type PriceDraft,
} from "./usagePriceDrafts.ts";
import { createPriceEditor } from "./usagePrices.ts";

const PRICE = { inputCostPerMillionTokens: 3, outputCostPerMillionTokens: 15 };
const staged = (rates: Record<string, number | null>): PriceDraft =>
  new Map(Object.entries(rates)) as unknown as PriceDraft;

describe("a typed rate", () => {
  test.each([
    ["0", 0],
    ["2.5", 2.5],
    [".075", 0.075],
    ["1.", 1],
    ["3e-2", 0.03],
  ])("%s is taken", (text, rate) => {
    expect(parseRate(text)).toBe(rate);
  });
  test.each(["-1", "abc", "1,2,3", "$3", "Infinity", "NaN", "1e999", "0x10", "", "."])(
    "%s is refused",
    (text) => {
      expect(parseRate(text)).toBeNull();
    },
  );
});

describe("the model another is counted as", () => {
  const mapped = (usageModelAliases: Record<string, string>, model = "a") =>
    mappedTo({ usageModelAliases }, model);

  test("follows a chain to its end", () => {
    expect(mapped({ a: "b", b: "c" })).toBe("c");
    expect(mapped({ " a ": " b " })).toBe("b");
    expect(mapped({ b: "c" })).toBeNull();
  });

  test("is itself when the chain loops, as the MC reads it", () => {
    expect(mapped({ a: "a" })).toBeNull();
    expect(mapped({ a: "b", b: "a" })).toBeNull();
    expect(mapped({ a: "b", b: "b" })).toBeNull();
    expect(mapped({ a: "b", b: "c", c: "b" })).toBeNull();
  });
});

describe("staged mappings", () => {
  const loop = (
    saved: Record<string, string>,
    drafts: Record<string, string | null>,
    model = "a",
  ) => mappingLoop({ usageModelAliases: saved }, new Map(Object.entries(drafts)), model);
  const save = (settings: object, drafts: Record<string, string | null>, prices = {}) =>
    applyPriceDrafts(
      settings as Record<string, unknown>,
      new Map(Object.entries(prices)) as Map<string, PriceDraft>,
      "laptop",
      new Map(Object.entries(drafts)),
    );

  test("loop as a whole draft over what is saved, however long the way around", () => {
    expect(loop({}, { a: "a" })).toBe("a → a");
    expect(loop({ b: "a" }, { a: "b" })).toBe("a → b → a");
    expect(loop({ b: "c" }, { a: "b", c: "a" })).toBe("a → b → c → a");
    // Into a loop it is not in: the MC would ignore it all the same.
    expect(loop({ b: "c", c: "b" }, { a: "b" })).toBe("a → b → c → b");
    expect(loop({ b: "a" }, { a: "b", b: null })).toBeNull();
    expect(loop({ b: "a" }, { a: "b", b: "c" })).toBeNull();
    expect(loop({}, { constructor: "__proto__" }, "constructor")).toBeNull();
  });

  test("are saved together, and refused together when one loops", () => {
    expect(save({ theme: "dark", usageModelAliases: { a: "b" } }, { a: null, b: "a" })).toEqual({
      theme: "dark",
      usageModelAliases: { b: "a" },
    });
    expect(save({ usageModelAliases: { a: "b" } }, { a: null })).toEqual({});
    expect(save({ usageModelAliases: { a: "b" } }, { a: "b" })).toBeNull();
    expect(() => save({}, { a: "b", b: "c", c: "a" })).toThrow(
      "a would loop on laptop: a → b → c → a. Count one of them as itself first.",
    );
  });

  test("leave a loop saved elsewhere alone, and a cleared model takes a price at once", () => {
    const looped = { usageModelAliases: { x: "y", y: "x" } };
    expect(save(looped, {}, { m: staged(PRICE) })).toEqual({
      ...looped,
      usagePriceOverrides: { m: PRICE },
    });
    expect(save({ usageModelAliases: { m: "b" } }, { m: null }, { m: staged(PRICE) })).toEqual({
      usagePriceOverrides: { m: PRICE },
    });
    expect(() => save({}, { m: "b" }, { m: staged(PRICE) })).toThrow("still maps m to b");
  });
});

describe("staged prices applied to an environment's settings", () => {
  test("replace only the rates staged, and nothing else the settings hold", () => {
    const settings = {
      theme: "dark",
      usagePriceOverrides: { a: { ...PRICE, note: "kept" }, b: { ...PRICE } },
    };
    expect(
      applyPriceDrafts(settings, new Map([["a", staged({ inputCostPerMillionTokens: 4 })]]), "x"),
    ).toEqual({
      theme: "dark",
      usagePriceOverrides: {
        a: { ...PRICE, note: "kept", inputCostPerMillionTokens: 4 },
        b: PRICE,
      },
    });
    expect(settings.usagePriceOverrides.a.inputCostPerMillionTokens).toBe(3);
  });

  test("are null when the settings hold them already", () => {
    const settings = { usagePriceOverrides: { a: PRICE } };
    expect(applyPriceDrafts(settings, new Map([["a", staged(PRICE)]]), "x")).toBeNull();
    expect(applyPriceDrafts(settings, new Map([["b", "reset"]]), "x")).toBeNull();
  });

  test("take the whole setting out with its last price", () => {
    const settings = { theme: "dark", usagePriceOverrides: { a: PRICE } };
    expect(applyPriceDrafts(settings, new Map([["a", "reset"]]), "x")).toEqual({ theme: "dark" });
  });

  test("empty a cache rate, never an input or output one", () => {
    const settings = {
      usagePriceOverrides: { a: { ...PRICE, cacheReadCostPerMillionTokens: 1 } },
    };
    const empty = (key: string) =>
      applyPriceDrafts(settings, new Map([["a", staged({ [key]: null })]]), "laptop");
    expect(empty("cacheReadCostPerMillionTokens")).toEqual({ usagePriceOverrides: { a: PRICE } });
    expect(() => empty("outputCostPerMillionTokens")).toThrow("Output is required on laptop.");
  });

  test("a mapped model's price can still be reset", () => {
    const settings = { usageModelAliases: { a: "b" }, usagePriceOverrides: { a: PRICE } };
    expect(applyPriceDrafts(settings, new Map([["a", "reset"]]), "x")).toEqual({
      usageModelAliases: { a: "b" },
    });
  });
});

/** An MC per id, whose settings writes can be held, refused or preceded by another client's. */
function harness(ids: readonly string[], unpriced: readonly string[] = []) {
  const environments = new Map(
    ids.map((id) => [
      id,
      {
        settings: {} as Record<string, any>,
        version: 1,
        online: true,
        refuse: null as string | null,
        writes: 0,
        /** Runs once, between this client's read and its write. */
        between: null as (() => void) | null,
        gate: null as Promise<void> | null,
      },
    ]),
  );
  const at = (id: string) => environments.get(id)!;
  const pending: Promise<unknown>[] = [];
  const statuses: Array<{ text: string; kind: string | undefined }> = [];
  let asked: { value: string; submit: (text: string) => void; label: string } | null = null;
  let question: { text: string; yes: () => void } | null = null;
  let saves = 0;
  const host = {
    client: {
      mcCall: async (method: string, payload: any, id = ids[0]!) => {
        const environment = at(id);
        if (method === "hal-c2.readSettings")
          return { settings: environment.settings, version: environment.version };
        environment.between?.();
        environment.between = null;
        await environment.gate;
        if (environment.refuse !== null) throw new Error(environment.refuse);
        if (payload.version !== environment.version) throw new Error("settings changed");
        environment.settings = payload.settings;
        environment.version += 1;
        environment.writes += 1;
        return { version: environment.version };
      },
    },
    machines: async () =>
      [...environments].map(([id, { online }]) => ({
        id,
        label: id,
        local: id === ids[0],
        online,
        version: null,
        capabilities: null,
        host: null,
      })),
    refresh: () => {},
    select: () => {},
    isOpen: () => true,
    ask: (field: { label: string; value?: string }, submit: (text: string) => void) => {
      asked = { label: field.label, value: field.value ?? "", submit };
    },
    confirm: (text: string, yes: () => void) => {
      question = { text, yes };
    },
    status: (text: string, kind?: string) => statuses.push({ text, kind }),
    track: <T>(promise: Promise<T>) => {
      pending.push(promise);
      return promise;
    },
  } as unknown as SectionHost;
  const editor = createPriceEditor(host, {
    connected: () => true,
    unpriced: () => unpriced,
    saved: () => {
      saves += 1;
    },
  });
  const settle = async () => {
    while (pending.length > 0) await pending.shift();
  };
  const row = (id: string) =>
    editor.page().items.find((item: SectionItem) => item.kind === "row" && item.id === id) as
      | { label: string; value?: string; run?: () => void }
      | undefined;
  const type = (text: string) => {
    const field = asked!;
    asked = null;
    field.submit(text);
  };
  const price = (model: string, rates: Record<string, string>) => {
    row(`model:${model}`)?.run?.();
    if (!row("rate:inputCostPerMillionTokens")) {
      row("add")!.run!();
      type(model);
    }
    for (const [key, rate] of Object.entries(rates)) {
      row(`rate:${key}`)!.run!();
      type(rate);
    }
    editor.back(() => {});
  };
  /** Stages what the model counts as, at its own page and back to the list. */
  const map = (model: string, target: string) => {
    row("add")!.run!();
    type(model);
    row("counts-as")!.run!();
    type(target);
    editor.back(() => {});
  };
  return {
    at,
    environments,
    editor,
    settle,
    row,
    type,
    price,
    map,
    statuses,
    asked: () => asked,
    question: () => question,
    saves: () => saves,
    open: async (scope: string | null = null) => {
      editor.open(scope);
      await settle();
    },
    save: async () => {
      row("save")!.run!();
      await settle();
    },
    text: () => JSON.stringify(editor.page().items),
  };
}

const RATES = { inputCostPerMillionTokens: "3", outputCostPerMillionTokens: "15" };

describe("the model prices page", () => {
  test("a price another client saves meanwhile stays, for another model and another rate", async () => {
    const page = harness(["laptop"]);
    page.at("laptop").settings = { usagePriceOverrides: { mine: PRICE, theirs: PRICE } };
    await page.open();
    page.price("mine", { inputCostPerMillionTokens: "4" });
    page.at("laptop").between = () => {
      page.at("laptop").settings = {
        usagePriceOverrides: {
          mine: { ...PRICE, outputCostPerMillionTokens: 20 },
          theirs: { ...PRICE, inputCostPerMillionTokens: 9 },
        },
      };
      page.at("laptop").version += 1;
    };
    await page.save();
    expect(page.at("laptop").settings.usagePriceOverrides).toEqual({
      mine: { inputCostPerMillionTokens: 4, outputCostPerMillionTokens: 20 },
      theirs: { ...PRICE, inputCostPerMillionTokens: 9 },
    });
    expect(page.at("laptop").writes).toBe(1);
  });

  test("an environment that maps the model by the time it is saved refuses it, alone", async () => {
    const page = harness(["laptop", "server"]);
    await page.open();
    page.price("m", RATES);
    page.at("server").settings = { usageModelAliases: { m: "other" } };
    await page.save();
    expect(page.at("laptop").settings.usagePriceOverrides).toEqual({ m: PRICE });
    expect(page.at("server").writes).toBe(0);
    expect(page.row("environment:server")!.value).toContain("server still maps m to other.");
    expect(page.row("save")!.label).toBe("Retry failed saves");
  });

  test("the list says what a model counts as where that is known, and alike everywhere", async () => {
    const page = harness(["laptop", "server"]);
    for (const id of ["laptop", "server"]) page.at(id).settings = { usageModelAliases: { a: "b" } };
    await page.open();
    expect(page.row("model:a")!.value).toBe("counts as b");
    page.at("server").settings = { usageModelAliases: { a: "c" } };
    await page.open();
    expect(page.row("model:a")!.value).toBe("counts as another model on some environments");
    page.at("server").online = false;
    await page.open();
    expect(page.row("model:a")!.value).toBe("Unavailable");
  });

  test("a mapping another client saved meanwhile that would close a loop refuses the save", async () => {
    const page = harness(["laptop"]);
    await page.open();
    page.map("a", "b");
    page.at("laptop").between = () => {
      page.at("laptop").settings = { usageModelAliases: { b: "a" } };
      page.at("laptop").version += 1;
    };
    await page.save();
    expect(page.at("laptop").writes).toBe(0);
    expect(page.row("environment:laptop")!.value).toContain("a would loop on laptop: a → b → a.");
  });

  test("one environment that cannot take the price keeps all of them from being written", async () => {
    const page = harness(["laptop", "server"]);
    page.at("laptop").settings = { usagePriceOverrides: { m: PRICE } };
    await page.open();
    page.price("m", { inputCostPerMillionTokens: "4" });
    await page.save();
    expect(page.statuses.at(-1)).toEqual({
      text: "Output is required on server.",
      kind: "warning",
    });
    expect([page.at("laptop").writes, page.at("server").writes]).toEqual([0, 0]);
  });

  test("a retry goes only where the save failed, whichever failed and in whatever order they answer", async () => {
    const ids = ["a", "b", "c"];
    for (let failing = 1; failing < 2 ** ids.length; failing += 1)
      for (const last of ids) {
        const page = harness(ids);
        await page.open();
        page.price("m", RATES);
        const failed = ids.filter((_, index) => failing & (1 << index));
        for (const id of failed) page.at(id).refuse = "no";
        const gate = Promise.withResolvers<void>();
        page.at(last).gate = gate.promise;
        page.row("save")!.run!();
        expect(page.row("save")).toBeUndefined();
        gate.resolve();
        await page.settle();
        for (const id of ids) page.at(id).refuse = null;
        const before = ids.map((id) => page.at(id).writes);
        expect(before).toEqual(ids.map((id) => (failed.includes(id) ? 0 : 1)));
        // A second write there would undo what someone else saved since.
        for (const id of ids)
          if (!failed.includes(id)) page.at(id).settings = { usagePriceOverrides: {} };
        await page.save();
        expect(ids.map((id) => page.at(id).writes)).toEqual([1, 1, 1]);
        expect(page.row("save")).toBeUndefined();
      }
  });

  test("a save that settles after the page was left changes nothing on the next visit", async () => {
    const page = harness(["laptop"]);
    await page.open();
    page.price("m", RATES);
    const gate = Promise.withResolvers<void>();
    page.at("laptop").gate = gate.promise;
    page.row("save")!.run!();
    page.editor.close();
    page.editor.open(null);
    await new Promise((resolve) => setImmediate(resolve));
    page.price("other", RATES);
    gate.resolve();
    await page.settle();
    expect(page.statuses.at(-1)).toEqual({ text: "Model prices saved.", kind: "success" });
    expect(page.row("model:other")!.value).toContain("not saved yet");
    expect(page.row("environment:laptop")!.value).toBe("yes");
    expect(page.saves()).toBe(1);
  });

  test("leaving with a price staged asks first", async () => {
    const page = harness(["laptop"]);
    await page.open();
    let left = 0;
    const leave = () => page.editor.back(() => (left += 1));
    leave();
    expect(left).toBe(1);
    page.price("m", RATES);
    leave();
    expect(left).toBe(1);
    expect(page.question()!.text).toBe("Leave without saving 1 price change?");
    page.question()!.yes();
    expect(left).toBe(2);
  });

  test("typing the rate it has, or nothing over rates that differ, stages nothing", async () => {
    const page = harness(["laptop", "server"]);
    page.at("laptop").settings = { usagePriceOverrides: { m: PRICE } };
    page.at("server").settings = {
      usagePriceOverrides: { m: { ...PRICE, inputCostPerMillionTokens: 4 } },
    };
    await page.open();
    page.price("m", { inputCostPerMillionTokens: "", outputCostPerMillionTokens: "15.0" });
    expect(page.row("save")).toBeUndefined();
  });

  test("a refused rate is asked for again as it was typed", async () => {
    const page = harness(["laptop"]);
    await page.open();
    page.price("m", { inputCostPerMillionTokens: "-3" });
    expect(page.statuses.at(-1)!.text).toBe("Use non-negative numbers for prices.");
    expect(page.asked()!.value).toBe("-3");
    expect(page.row("save")).toBeUndefined();
  });

  test("the models without a price are listed until they have one, and say what they are safely", async () => {
    const page = harness(["laptop"], ["new-model", "m\u001b[2J"]);
    await page.open();
    expect(page.row("model:new-model")).toMatchObject({ label: "new-model", value: "Set price" });
    expect(page.row("model:m\u001b[2J")!.label).not.toContain("\u001b");
    page.row("model:m\u001b[2J")!.run!();
    page.row("rate:inputCostPerMillionTokens")!.run!();
    expect(page.asked()!.label).not.toContain("\u001b");
    expect(page.editor.page().title).not.toContain("\u001b");
    page.editor.back(() => {});
    page.price("new-model", RATES);
    await page.save();
    expect(page.row("model:new-model")!.value).toContain("in 3 · out 15");
    expect(page.saves()).toBe(1);
  });

  test("with no environment chosen it asks for one, and one is chosen by the usage page's", async () => {
    const page = harness(["laptop", "server"]);
    await page.open("server");
    expect(page.row("environment:laptop")!.value).toBe("no");
    page.row("environment:server")!.run!();
    expect(page.text()).toContain("Choose an environment to see and change its model prices.");
    expect(page.row("add")).toBeUndefined();
  });
});
