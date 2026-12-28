import type { OrchestrationV2HeavyUse } from "@hal-c2/contracts";

import { formatBytes } from "./host/sections/shared.ts";

// What a thread's agent, with everything it started, uses a lot of, in words. The MC says
// it in numbers (`heavyUse`), and leaves out what is not heavy.

/** Memory first: it is what takes a machine down. */
const RESOURCES = [
  { key: "memory", name: "memory", amount: formatBytes, unit: "" },
  { key: "cpu", name: "CPU", amount: (cores: number) => String(+cores.toFixed(1)), unit: " cores" },
  { key: "processes", name: "processes", amount: String, unit: " processes" },
] as const satisfies ReadonlyArray<{
  readonly key: keyof OrchestrationV2HeavyUse;
  readonly name: string;
  readonly amount: (value: number) => string;
  readonly unit: string;
}>;

const andList = (names: ReadonlyArray<string>): string =>
  names.length < 2 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`;

/** "a lot of memory and CPU"; null when nothing is heavy, as from an older MC. */
export function heavyUseWords(use: OrchestrationV2HeavyUse | null | undefined): string | null {
  const names = RESOURCES.filter(({ key }) => use?.[key] !== undefined).map(({ name }) => name);
  return names.length === 0 ? null : `a lot of ${andList(names)}`;
}

/** "12.4 GB of 16.0 GB, 7.5 of 8 cores": each heavy resource, in the order of the words. */
export function heavyUseAmounts(use: OrchestrationV2HeavyUse): string {
  return RESOURCES.flatMap(({ key, amount, unit }) => {
    const measured = use[key];
    return measured ? [`${amount(measured.used)} of ${amount(measured.total)}${unit}`] : [];
  }).join(", ");
}
