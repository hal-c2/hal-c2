// Steps for settings/usage.feature, "Model prices": the price editor of the usage page,
// worked with its rows and one-line field. "laptop" is the machine the terminal is
// connected to, any other name another member of its cluster.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  linkMachine,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
  syncMembers,
} from "../settingsWorld.ts";
import { pressKey, settle } from "../world.ts";

const MODEL = "my-model";
const PRICE = { inputCostPerMillionTokens: 3, outputCostPerMillionTokens: 15 };

/** A machine by name, made on first use, and its settings document. */
function documentAt(ctx: SettingsWorld, label: string) {
  if (label !== "laptop") {
    const known = fixture(ctx).links.find((link) => link.label === label);
    return documentOf(ctx, (known ?? linkMachine(ctx, label)).id);
  }
  fixture(ctx).local.label = "laptop";
  return documentOf(ctx);
}

const priceAt = (ctx: SettingsWorld, label: string) =>
  documentAt(ctx, label).settings.usagePriceOverrides?.[MODEL];

const openPrices = (ctx: SettingsWorld) => openSection(ctx, "usage", { prices: true });

/** The page's line starting with `label`, with the lines its value goes on over. */
const rowOf = (ctx: SettingsWorld, label: string): string => {
  const lines = pageText(ctx).split("\n");
  const at = lines.findIndex((line) => line.trim().startsWith(label));
  expect(at, `no "${label}" on the page:\n${lines.join("\n")}`).toBeGreaterThanOrEqual(0);
  return lines[at]!.trim().replace(/\s+/g, " ");
};

async function setRate(ctx: SettingsWorld, label: string, rate: string) {
  await chooseRow(ctx, label);
  await fillField(ctx, rate);
}

/** Opens a new row for the model, as "Add model" does. */
async function addModel(ctx: SettingsWorld, model = MODEL) {
  await openPrices(ctx);
  await chooseRow(ctx, "Add model");
  await fillField(ctx, model);
}

async function stagePrice(ctx: SettingsWorld, ...labels: string[]) {
  for (const label of labels) documentAt(ctx, label);
  await addModel(ctx);
  await setRate(ctx, "Input", "3");
  await setRate(ctx, "Output", "15");
}

step("the user sets only input and output prices for a model", async (ctx: SettingsWorld) => {
  await stagePrice(ctx, "laptop");
});
step("cache reads and writes are priced at the input rate", async (ctx: SettingsWorld) => {
  for (const row of ["Cache read", "Cache write"]) expect(rowOf(ctx, row)).toEndWith("Input rate");
  await chooseRow(ctx, "Save");
  // The MC prices a rate that is not there at the input rate.
  expect(priceAt(ctx, "laptop")).toEqual(PRICE);
  await chooseRow(ctx, MODEL);
  for (const row of ["Cache read", "Cache write"]) expect(rowOf(ctx, row)).toEndWith("Input rate");
});

step("the user sets a cache read rate of 0 for a model", async (ctx: SettingsWorld) => {
  await stagePrice(ctx, "laptop");
  await setRate(ctx, "Cache read", "0");
  expect(rowOf(ctx, "Cache read")).toBe("Cache read 0");
  expect(rowOf(ctx, "Cache write")).toEndWith("Input rate");
  await chooseRow(ctx, "Save");
});
step("cache reads of that model cost nothing", (ctx: SettingsWorld) => {
  expect(priceAt(ctx, "laptop").cacheReadCostPerMillionTokens).toBe(0);
});
step("a blank cache rate still uses the input rate", async (ctx: SettingsWorld) => {
  expect(priceAt(ctx, "laptop")).toEqual({ ...PRICE, cacheReadCostPerMillionTokens: 0 });
  await chooseRow(ctx, MODEL);
  expect(rowOf(ctx, "Cache write")).toEndWith("Input rate");
});

step("a model with a custom price", (ctx: SettingsWorld) => {
  documentAt(ctx, "laptop").settings = { usagePriceOverrides: { [MODEL]: PRICE } };
});
step("the user resets it to automatic", async (ctx: SettingsWorld) => {
  await openPrices(ctx);
  await chooseRow(ctx, MODEL);
  await chooseRow(ctx, "Reset to automatic");
  expect(rowOf(ctx, "Input")).toEndWith("Automatic");
  expect(pageText(ctx)).toContain("Save");
});
step("the user discards the change", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Undo");
});
step("the custom price remains", async (ctx: SettingsWorld) => {
  expect(rowOf(ctx, "Input")).toBe("Input 3");
  expect(rowOf(ctx, "Output")).toBe("Output 15");
  expect(pageText(ctx)).not.toContain("Save");
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(rowOf(ctx, MODEL)).toStartWith(`${MODEL} in 3 · out 15`);
  expect(priceAt(ctx, "laptop")).toEqual(PRICE);
  expect(documentAt(ctx, "laptop").writes).toEqual([]);
});

step("the user applies a price to {string}", (ctx: SettingsWorld, label: string) =>
  stagePrice(ctx, label),
);
step(
  "the user applies a price to {string} and {string}",
  (ctx: SettingsWorld, one: string, other: string) => stagePrice(ctx, one, other),
);
step("{string} is unreachable", (ctx: SettingsWorld, label: string) => {
  linkMachine(ctx, label, false);
});
step("{string} refuses the change", (ctx: SettingsWorld, label: string) => {
  documentAt(ctx, label).refuseWrites = "the disk is full";
});
step("the user saves the price", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Save");
});
step(
  "{string} reports saved and {string} reports not saved",
  async (ctx: SettingsWorld, saved: string, failed: string) => {
    expect(rowOf(ctx, saved)).toEndWith("· Saved");
    expect(rowOf(ctx, failed)).toContain("Not saved ·");
    expect(await paneWords(ctx)).toContain("Not saved ·");
    expect(priceAt(ctx, saved)).toEqual(PRICE);
    expect(documentAt(ctx, failed).writes).toEqual([]);
  },
);
step("retrying only saves to {string}", async (ctx: SettingsWorld, label: string) => {
  linkMachine(ctx, label, true);
  const others = ["laptop", "server"].filter((name) => name !== label);
  const before = others.map((name) => documentAt(ctx, name).version);
  // A price another client gave the saved one since: a second save there would undo it.
  for (const name of others)
    documentAt(ctx, name).settings = {
      usagePriceOverrides: { [MODEL]: { ...PRICE, inputCostPerMillionTokens: 9 } },
    };
  await chooseRow(ctx, "Retry failed saves");
  expect(priceAt(ctx, label)).toEqual(PRICE);
  expect(rowOf(ctx, label)).toEndWith("· Saved");
  expect(others.map((name) => documentAt(ctx, name).version)).toEqual(before);
  expect(pageText(ctx)).not.toContain("Retry failed saves");
});
step("{string} reports {string}", async (ctx: SettingsWorld, label: string, result: string) => {
  expect(rowOf(ctx, label)).toStartWith(label);
  expect(await paneWords(ctx)).toContain(result);
});
step("the staged price is kept for another try", async (ctx: SettingsWorld) => {
  expect(rowOf(ctx, MODEL)).toContain("in 3 · out 15");
  documentAt(ctx, "laptop").refuseWrites = null;
  await chooseRow(ctx, "Retry failed saves");
  expect(priceAt(ctx, "laptop")).toEqual(PRICE);
});

step("a price could not be saved to {string}", async (ctx: SettingsWorld, label: string) => {
  await stagePrice(ctx, "laptop", label);
  linkMachine(ctx, label, false);
  await chooseRow(ctx, "Save");
  expect(rowOf(ctx, label)).toContain("Not saved ·");
});
step("the user removed {string} from this app", (ctx: SettingsWorld, label: string) => {
  const links = fixture(ctx).links;
  links.splice(
    links.findIndex((link) => link.label === label),
    1,
  );
  syncMembers(ctx);
});
step("the user retries the failed saves", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Retry failed saves");
});

step("no environment is connected", async (ctx: SettingsWorld) => {
  await connected(ctx);
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
});
step("the user opens model prices", async (ctx: SettingsWorld) => {
  await openPrices(ctx);
});
step(
  "the user is told to connect an environment to set model prices",
  async (ctx: SettingsWorld) => {
    expect(await paneWords(ctx)).toContain("Connect an environment to set model prices.");
    expect(pageText(ctx)).not.toContain("Add model");
  },
);

step("the selected environment has no custom prices", async (ctx: SettingsWorld) => {
  documentAt(ctx, "laptop");
  documentAt(ctx, "server").settings = { usagePriceOverrides: { [MODEL]: PRICE } };
  await openPrices(ctx);
  await chooseRow(ctx, "server");
});
step(
  "the user is told there are no custom prices and that a row overrides automatic pricing",
  async (ctx: SettingsWorld) => {
    // Opening the page starts from every environment again.
    if (rowOf(ctx, "server").startsWith("server yes")) await chooseRow(ctx, "server");
    expect(await paneWords(ctx)).toContain(
      "No custom prices. Add a row to override automatic pricing.",
    );
    expect(pageText(ctx)).toContain("Add model");
  },
);

step(
  "{string} and {string} have different prices for {string}",
  (ctx: SettingsWorld, one: string, other: string, model: string) => {
    documentAt(ctx, one).settings = { usagePriceOverrides: { [model]: PRICE } };
    documentAt(ctx, other).settings = {
      usagePriceOverrides: { [model]: { ...PRICE, inputCostPerMillionTokens: 4 } },
    };
  },
);
step("the user views prices for all environments", async (ctx: SettingsWorld) => {
  await openPrices(ctx);
  for (const label of ["laptop", "server"]) expect(rowOf(ctx, label)).toBe(`${label} yes`);
});
step("the price for {string} shows as mixed", async (ctx: SettingsWorld, model: string) => {
  // Only the rate that differs: the others are the same everywhere.
  expect(rowOf(ctx, model)).toStartWith(`${model} in Mixed · out 15`);
  await chooseRow(ctx, model);
  expect(rowOf(ctx, "Input")).toBe("Input Mixed");
  expect(rowOf(ctx, "Output")).toBe("Output 15");
});

step(
  "{string} has its own price on {string} and maps to {string} on {string}",
  (ctx: SettingsWorld, model: string, priced: string, target: string, mapped: string) => {
    documentAt(ctx, priced).settings = { usagePriceOverrides: { [model]: PRICE } };
    documentAt(ctx, mapped).settings = { usageModelAliases: { [model]: target } };
  },
);
step(
  "the user edits the price of {string} for {string} and {string}",
  async (ctx: SettingsWorld, model: string) => {
    await openPrices(ctx);
    await chooseRow(ctx, model);
    await setRate(ctx, "Input", "4");
    await setRate(ctx, "Output", "15");
  },
);
step(
  "the user is told {string} still maps the model, to remove it from the environments the price applies to or clear its mapping first",
  async (ctx: SettingsWorld, label: string) => {
    expect(await paneWords(ctx)).toContain(
      `${label} still maps ${MODEL} to other-model. Remove ${label} from the environments the price applies to, or clear its mapping first.`,
    );
  },
);
step("the price cannot be saved until that is resolved", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Save");
  for (const label of ["laptop", "server"]) expect(documentAt(ctx, label).writes).toEqual([]);
  await pressKey(ctx, "Esc");
  await chooseRow(ctx, "server");
  expect(pageText(ctx)).not.toContain("still maps");
  await chooseRow(ctx, "Save");
  expect(priceAt(ctx, "laptop").inputCostPerMillionTokens).toBe(4);
  expect(documentAt(ctx, "server").writes).toEqual([]);
});

// providers/usage.feature: models that count as another, on the same page.

/** Stages what the model counts as; empty is itself. The page is left at the list. */
async function countAs(ctx: SettingsWorld, model: string, target: string) {
  const listed = pageText(ctx)
    .split("\n")
    .some((line) => line.trim().startsWith(`${model} `));
  // Its own row, not that of a model that counts as it.
  if (listed) await chooseRow(ctx, `  ${model} `);
  else {
    await chooseRow(ctx, "Add model");
    await fillField(ctx, model);
  }
  await chooseRow(ctx, "Count as");
  await fillField(ctx, target);
  await pressKey(ctx, "Esc");
}

const mappingsAt = (ctx: SettingsWorld) => documentAt(ctx, "laptop").settings.usageModelAliases;

step(
  "the model prices map {string} to {string}",
  (ctx: SettingsWorld, model: string, target: string) => {
    documentAt(ctx, "laptop").settings = { usageModelAliases: { [model]: target } };
  },
);
step("the user maps {string} to {string}", async (ctx: SettingsWorld, from: string, to: string) => {
  await openPrices(ctx);
  expect(rowOf(ctx, to)).toBe(`${to} counts as ${from}`);
  await countAs(ctx, from, to);
});
step("the mapping says it would loop", async (ctx: SettingsWorld) => {
  expect(rowOf(ctx, "model-b")).toStartWith("model-b counts as model-a · would loop");
  expect(await paneWords(ctx)).toContain(
    "model-b would loop on laptop: model-b → model-a → model-b. Count one of them as itself first.",
  );
});
step("the model prices cannot be saved until the loop is removed", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Save");
  expect(documentAt(ctx, "laptop").writes).toEqual([]);
  // Around three models, and a model as itself, are loops too.
  await countAs(ctx, "model-b", "model-c");
  expect(pageText(ctx)).not.toContain("loop");
  await countAs(ctx, "model-c", "model-a");
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain("model-b → model-c → model-a → model-b");
  await countAs(ctx, "model-c", "model-c");
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain("model-c → model-c");
  await chooseRow(ctx, "Save");
  expect(documentAt(ctx, "laptop").writes).toEqual([]);
  await countAs(ctx, "model-c", "");
  await countAs(ctx, "model-b", "model-a");
  expect(rowOf(ctx, "model-b")).toContain("would loop");
});
step(
  "clearing {string} to {string} and mapping {string} to {string} in one save is accepted",
  async (ctx: SettingsWorld, cleared: string, _was: string, model: string, target: string) => {
    await countAs(ctx, cleared, "");
    expect(pageText(ctx)).not.toContain("loop");
    await chooseRow(ctx, "Save");
    await settle(ctx);
    expect(mappingsAt(ctx)).toEqual({ [model]: target });
    expect(documentAt(ctx, "laptop").writes).toHaveLength(1);
    expect(rowOf(ctx, model)).toBe(`${model} counts as ${target}`);
  },
);

step("the user is adding a price for a model", async (ctx: SettingsWorld) => {
  documentAt(ctx, "laptop");
  await openPrices(ctx);
  await chooseRow(ctx, "Add model");
});
step("the user enters no model ID", async (ctx: SettingsWorld) => {
  await fillField(ctx, "");
});
step("the user enters an output rate but no input rate", async (ctx: SettingsWorld) => {
  await fillField(ctx, MODEL);
  await setRate(ctx, "Output", "15");
  await chooseRow(ctx, "Save");
});
step("the user enters a negative output rate", async (ctx: SettingsWorld) => {
  await fillField(ctx, MODEL);
  await setRate(ctx, "Input", "3");
  await setRate(ctx, "Output", "-15");
});
step("nothing is saved", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(documentAt(ctx, "laptop").writes).toEqual([]);
  expect(priceAt(ctx, "laptop")).toBeUndefined();
});

step("{string} already has a custom price", (ctx: SettingsWorld, model: string) => {
  documentAt(ctx, "laptop").settings = { usagePriceOverrides: { [model]: PRICE } };
});
step("the user adds a new price for {string}", async (ctx: SettingsWorld, model: string) => {
  await addModel(ctx, model);
  // Its row, not a second one: the rates it has are there to edit.
  expect(sectionState(ctx).title).toBe(`model prices · ${model}`);
  expect(rowOf(ctx, "Input")).toBe("Input 3");
});
