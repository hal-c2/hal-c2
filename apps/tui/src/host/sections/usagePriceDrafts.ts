// The arithmetic of the model price editor (`usagePrices.ts`): what an environment's
// settings price a model at, and those settings with the staged changes applied.

type Settings = Readonly<Record<string, unknown>>;

/** The rates of a model, US dollars per million tokens. An empty cache rate uses the input rate. */
export const PRICE_FIELDS = [
  { key: "inputCostPerMillionTokens", label: "Input", short: "in", optional: false },
  { key: "outputCostPerMillionTokens", label: "Output", short: "out", optional: false },
  {
    key: "cacheReadCostPerMillionTokens",
    label: "Cache read",
    short: "cache read",
    optional: true,
  },
  {
    key: "cacheWriteCostPerMillionTokens",
    label: "Cache write",
    short: "cache write",
    optional: true,
  },
] as const;
export type PriceField = (typeof PRICE_FIELDS)[number];

/** A model's staged change: back to automatic pricing, or the rates typed (null empties one). */
export type PriceDraft = "reset" | ReadonlyMap<PriceField["key"], number | null>;

/** The staged mappings by model: the model it is to count as, or null for itself again. */
export type MappingDrafts = ReadonlyMap<string, string | null>;

/** Why a price cannot be saved to an environment, in words for the user. */
export class PriceRefused extends Error {}

const record = (value: unknown): Settings =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Settings) : {};

/** The custom prices of an environment, by model id. */
export const pricesOf = (settings: Settings): Map<string, Settings> =>
  new Map(
    Object.entries(record(settings.usagePriceOverrides)).map(([model, price]) => [
      model,
      record(price),
    ]),
  );

export const rateOf = (price: Settings, field: PriceField): number | null => {
  const rate = price[field.key];
  return typeof rate === "number" ? rate : null;
};

/** A typed rate; null when it is not one the settings take (a finite number, zero or more). */
export function parseRate(text: string): number | null {
  if (!/^(\d+(\.\d*)?|\.\d+)(e[+-]?\d+)?$/i.test(text)) return null;
  const rate = Number(text);
  return Number.isFinite(rate) ? rate : null;
}

/** The mappings of an environment as they are set: each model with the one it counts as. */
export function mappingsOf(settings: Settings): Map<string, string> {
  const targets = new Map<string, string>();
  for (const [from, to] of Object.entries(record(settings.usageModelAliases)))
    if (typeof to === "string" && from.trim() !== "" && to.trim() !== "")
      targets.set(from.trim(), to.trim());
  return targets;
}

const withMappings = (settings: Settings, drafts: MappingDrafts): Map<string, string> => {
  const targets = mappingsOf(settings);
  for (const [model, target] of drafts)
    if (target === null) targets.delete(model);
    else targets.set(model, target);
  return targets;
};

/**
 * The mappings `model`'s would lead around in once every staged one is in the settings
 * ("a → b → a"), or null when it leads to a model that counts as itself. The MC ignores a
 * mapping that loops, so one is never saved.
 */
export function mappingLoop(
  settings: Settings,
  drafts: MappingDrafts,
  model: string,
): string | null {
  const targets = withMappings(settings, drafts);
  const chain = [model];
  for (let next = targets.get(model); next !== undefined; next = targets.get(next)) {
    const looped = chain.includes(next);
    chain.push(next);
    if (looped) return chain.join(" → ");
  }
  return null;
}

/**
 * The model `model`'s usage is counted and priced as (`usageModelAliases`), or null when it
 * is its own. As the MC reads them: mappings chain, and one leading into a loop counts for
 * nothing.
 */
export function mappedTo(settings: Settings, model: string): string | null {
  const targets = mappingsOf(settings);
  const seen = new Set([model]);
  let last = targets.get(model);
  if (last === undefined) return null;
  for (let next = targets.get(last); next !== undefined; next = targets.get(last)) {
    if (seen.has(last)) return null;
    seen.add(last);
    last = next;
  }
  return seen.has(last) ? null : last;
}

/**
 * An environment's settings with the staged changes in them, or null when it holds them all
 * already. Only the staged rates are replaced: every other rate and model stays what this
 * environment has. Throws {@link PriceRefused} when a price cannot be saved to `place`.
 */
export function applyPriceDrafts(
  settings: Settings,
  drafts: ReadonlyMap<string, PriceDraft>,
  place: string,
  mappings: MappingDrafts = new Map(),
): Record<string, unknown> | null {
  const before = mappingsOf(settings);
  const targets = withMappings(settings, mappings);
  for (const [model, target] of mappings) {
    const loop = target === null ? null : mappingLoop(settings, mappings, model);
    if (loop !== null)
      throw new PriceRefused(
        `${model} would loop on ${place}: ${loop}. Count one of them as itself first.`,
      );
  }
  const remapped = [...mappings].some(([model, target]) => (before.get(model) ?? null) !== target);
  const { usageModelAliases: aliases, ...others } = settings;
  const counted = remapped ? Object.fromEntries(targets) : aliases;
  const next: Settings =
    counted === undefined || (remapped && targets.size === 0)
      ? others
      : { ...others, usageModelAliases: counted };
  const prices = new Map<string, unknown>(Object.entries(record(settings.usagePriceOverrides)));
  let changed = remapped;
  for (const [model, draft] of drafts) {
    if (draft === "reset") {
      changed = prices.delete(model) || changed;
      continue;
    }
    const target = mappedTo(next, model);
    if (target !== null)
      throw new PriceRefused(
        `${place} still maps ${model} to ${target}. Remove ${place} from the environments the price applies to, or clear its mapping first.`,
      );
    const price: Record<string, unknown> = { ...record(prices.get(model)) };
    for (const [key, rate] of draft) {
      if (rate === (price[key] ?? null)) continue;
      changed = true;
      if (rate === null) delete price[key];
      else price[key] = rate;
    }
    for (const field of PRICE_FIELDS)
      if (!field.optional && rateOf(price, field) === null)
        throw new PriceRefused(`${field.label} is required on ${place}.`);
    prices.set(model, price);
  }
  if (!changed) return null;
  const { usagePriceOverrides: _replaced, ...rest } = next;
  return prices.size === 0 ? rest : { ...rest, usagePriceOverrides: Object.fromEntries(prices) };
}
