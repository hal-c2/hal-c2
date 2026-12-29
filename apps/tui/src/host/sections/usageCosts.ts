// What a cost is made of: the parts the MC sends with each bucket (`costParts`) added up
// over environments and models, and written so that they add up to the total beside them.
import type { UsageBucket } from "@hal-c2/contracts";
import { formatUsd } from "@hal-c2/shared/usageFormat";

const TOKEN_TYPES = [
  ["uncachedInputUsd", "Input"],
  ["cachedInputUsd", "Cached input"],
  ["cacheCreationUsd", "Cache writes"],
  ["outputUsd", "Output"],
] as const;
const SPEEDS = [
  ["standard", "Standard speed"],
  ["fast", "Fast"],
  ["ultrafast", "Ultrafast"],
] as const;
/** The part of a cost known only as a total. */
export const NOT_SPLIT = "Not split";

export interface CostPart {
  readonly label: string;
  readonly usd: number;
}

export interface CostSplit {
  readonly byType: readonly CostPart[];
  /** Empty when nothing ran faster than standard. */
  readonly bySpeed: readonly CostPart[];
}

/**
 * The cost of `buckets` by token type and by speed, or null when none of it is split. Either
 * list holds the whole cost: a bucket an older MC sent without parts, or whose parts are not
 * its cost, counts as not split, and its parts are never estimated.
 */
export function splitCost(buckets: readonly UsageBucket[]): CostSplit | null {
  const types = TOKEN_TYPES.map(() => 0);
  const speeds = SPEEDS.map(() => 0);
  let unsplit = 0;
  for (const { costUsd, costParts } of buckets) {
    const cells = SPEEDS.map(([speed]) =>
      TOKEN_TYPES.map(([type]) => costParts?.[speed]?.[type] ?? 0),
    );
    const known = cells.flat().reduce((all, usd) => all + usd, 0);
    const rest = costUsd - known;
    // Sums of the same amounts in another order differ in their last digits.
    const same = Math.max(1, costUsd) * 1e-6;
    if (rest < -same) {
      unsplit += costUsd;
      continue;
    }
    if (rest > same) unsplit += rest;
    cells.forEach((row, speed) =>
      row.forEach((usd, type) => {
        types[type]! += usd;
        speeds[speed]! += usd;
      }),
    );
  }
  if (!types.some((usd) => usd > 0)) return null;
  const listed = (names: ReadonlyArray<readonly [string, string]>, amounts: readonly number[]) =>
    [
      ...names.map(([, label], at): CostPart => ({ label, usd: amounts[at]! })),
      { label: NOT_SPLIT, usd: unsplit },
    ].filter(({ usd }) => usd > 0);
  const faster = speeds[1]! + speeds[2]! > 0;
  return { byType: listed(TOKEN_TYPES, types), bySpeed: faster ? listed(SPEEDS, speeds) : [] };
}

/**
 * Each part of `total` in dollars and cents, so that the amounts add up to `total` as it is
 * written: the cents rounding leaves over go to the parts that lost the most to it.
 */
export function partTexts(total: number, parts: readonly CostPart[]): string[] {
  const written = Math.round(Number(formatUsd(total).replace(/[^\d.]/g, "")) * 100);
  const cents = parts.map(({ usd }) => Math.floor(usd * 100));
  const lost = (at: number) => parts[at]!.usd * 100 - cents[at]!;
  const left = Math.max(0, written - cents.reduce((all, each) => all + each, 0));
  const most = [...parts.keys()].toSorted((a, b) => lost(b) - lost(a));
  for (const at of most.slice(0, left)) cents[at]! += 1;
  return cents.map((each) => (each === 0 ? "less than $0.01" : formatUsd(each / 100)));
}
