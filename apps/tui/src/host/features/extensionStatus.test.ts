import { expect, it } from "bun:test";

import { createExtensionStatusFeature } from "./extensionStatus.ts";
import type { FeatureKit } from "./kit.ts";

it("shows four rows at most, counts the rest, and writes them only as they change", () => {
  const written: Array<ReadonlyArray<string>> = [];
  let detail: { extensionStatuses?: string[] } | null = null;
  const feature = createExtensionStatusFeature({
    state: { set: (_key: string, rows: ReadonlyArray<string>) => written.push(rows) },
    store: { getState: () => ({ detail }) },
  } as unknown as FeatureKit);
  const show = (...extensionStatuses: string[]) => {
    detail = { extensionStatuses };
    feature.sync!();
  };
  show("a", "b", "c", "d");
  show("a", "b", "c", "d");
  show("a", "b", "c", "d", "e", "f");
  detail = null;
  feature.sync!();
  expect(written).toEqual([[], ["a", "b", "c", "d"], ["a", "b", "c", "+3 more statuses"], []]);
});
