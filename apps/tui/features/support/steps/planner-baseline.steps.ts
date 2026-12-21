// The planner task panel's baseline line: a task that ends before its baseline says how
// many days early (`slipText` in sections/plannerView.ts). The MC counts the `slip`.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { pageText } from "../settingsWorld.ts";
import { add } from "./planner.steps.ts";

step(
  "the plan has {string} ending {int} days before its baseline",
  (ctx: Parameters<typeof add>[0], title: string, days: number) => add(ctx, title, { slip: -days }),
);
step("its panel says it ends {int} days before its baseline", (ctx, days: number) => {
  expect(pageText(ctx)).toContain(`Ends ${days} days before its baseline`);
});
