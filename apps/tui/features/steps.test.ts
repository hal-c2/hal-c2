// The runner fails a scenario whose step matches two definitions, but only when it runs that
// scenario: a step file added for one feature can break another's, or one still in the backlog.
import { describe, expect, it, test } from "bun:test";

// Before anything builds a renderable.
import "./support/compactInspect.ts";
import { featureFiles, isSelected, loadSteps, readFeature, tagsOf } from "./scenarios.ts";
import { definitionsOf, withCleanups } from "./steps.ts";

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

describe("a scenario's cleanups", () => {
  /** Runs a scenario with three cleanups, of which `failing` throw their own names. */
  const run = async (failing: ReadonlyArray<string>, body = async () => {}) => {
    const ran: string[] = [];
    const cleanup = (name: string) => async () => {
      ran.push(name);
      if (failing.includes(name)) throw new Error(name);
    };
    const outcome = await withCleanups(body, () => ["first", "second", "third"].map(cleanup)).then(
      () => "passed",
      (error: Error) => error.message,
    );
    return { ran, outcome };
  };

  it("all run, last first, whatever the others did, and the first error is reported", async () => {
    const ran = ["third", "second", "first"];
    expect(await run([])).toEqual({ ran, outcome: "passed" });
    expect(await run(["third"])).toEqual({ ran, outcome: "third" });
    expect(await run(["second", "first"])).toEqual({ ran, outcome: "second" });
  });

  it("do not hide the step that failed", async () => {
    const step = async () => {
      throw new Error("Then the total is 3");
    };
    expect(await run(["third"], step)).toEqual({
      ran: ["third", "second", "first"],
      outcome: "Then the total is 3",
    });
  });
});
