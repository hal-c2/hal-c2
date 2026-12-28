// The runner fails a scenario whose step matches two definitions, but only when it runs that
// scenario: a step file added for one feature can break another's, or one still in the backlog.
import { expect, test } from "bun:test";

// Before anything builds a renderable.
import "./support/compactInspect.ts";
import { featureFiles, isSelected, loadSteps, readFeature, tagsOf } from "./scenarios.ts";
import { definitionsOf } from "./steps.ts";

test("no step of a terminal scenario is defined twice", async () => {
  await loadSteps();
  /** Each step text, with the first scenario that says it. */
  const said = new Map<string, string>();
  for (const uri of featureFiles(["**"])) {
    for (const pickle of readFeature(uri).pickles) {
      if (!isSelected(tagsOf(pickle))) continue;
      for (const { text } of pickle.steps) {
        if (!said.has(text)) said.set(text, `features/${uri}: ${pickle.name}`);
      }
    }
  }
  const defined = [...said].map(([text, scenario]) => ({
    text,
    scenario,
    by: definitionsOf(text),
  }));
  // Without the steps loaded, or the scenarios read, there would be nothing to find.
  expect(defined.filter(({ by }) => by.length === 1).length).toBeGreaterThan(1000);
  const twice = defined.filter(({ by }) => by.length > 1);
  expect(
    twice.map(({ text, scenario, by }) => `"${text}"\n  ${by.join("\n  ")}\n  in ${scenario}`),
  ).toEqual([]);
}, 60_000);
