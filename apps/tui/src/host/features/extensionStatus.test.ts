import { expect, it } from "bun:test";

import { rectOf, regionRows } from "../../../features/support/design.ts";
import { withCleanups } from "../../../features/steps.ts";
import {
  addItem,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../../../features/support/turnWorld.ts";
import { resize, snapshot } from "../../../features/support/world.ts";
import { createExtensionStatusFeature } from "./extensionStatus.ts";
import type { FeatureKit } from "./kit.ts";

it("writes the statuses only as they change", () => {
  const written: Array<ReadonlyArray<string>> = [];
  let detail: { extensionStatuses?: string[] } | null = null;
  const feature = createExtensionStatusFeature({
    state: { set: (_key: string, rows: ReadonlyArray<string>) => written.push(rows) },
    store: { getState: () => ({ detail }) },
  } as unknown as FeatureKit);
  detail = { extensionStatuses: ["a", "b"] };
  feature.sync!();
  feature.sync!();
  detail = null;
  feature.sync!();
  expect(written).toEqual([[], ["a", "b"], []]);
});

/** A thread whose extensions show `count` statuses, in a terminal of this size. */
async function shows(
  columns: number,
  rows: number,
  count: number,
  check: (ctx: TurnWorld) => Promise<void>,
) {
  const ctx = { cleanups: [], columns, rows } as unknown as TurnWorld;
  const draw = async () => {
    await startRun(ctx, 5);
    await addItem(ctx, "assistant_message", { text: "Hello there." });
    (await turns(ctx)).providerSessions = [
      {
        id: "provider-session:pi:t1",
        driver: "pi",
        providerInstanceId: "pi",
        status: "ready",
        extensionStatuses: Array.from({ length: count }, (_, at) => ({
          key: `${at}`,
          text: `Status ${at + 1} of a long run that goes on`,
        })),
      },
    ];
    await sync(ctx);
    await check(ctx);
  };
  await withCleanups(draw, () => ctx.cleanups);
}

/** The pane's rows inside its border, which has to be whole, and the prompt's under it. */
async function pane(ctx: TurnWorld): Promise<string[]> {
  // What fits is known once a frame has laid the pane out; the next one draws it.
  await snapshot(ctx);
  await snapshot(ctx);
  const rect = rectOf(ctx, "conversationPane");
  const [top, ...rows] = await regionRows(ctx, rect);
  const bottom = rows.pop();
  expect(top).toMatch(/^╭─+╮$/);
  expect(bottom).toMatch(/^╰─+╯$/);
  const prompt = await regionRows(ctx, rectOf(ctx, "composer"));
  expect(prompt.join("")).not.toContain("Status");
  for (const row of rows) expect(row).toMatch(/^│.*│$/);
  // One cell in from the timeline, whose width it has.
  for (const row of rows.filter((each) => each.includes("Status"))) expect(row).toMatch(/^│ {2}S/);
  return rows.map((row) => row.slice(1, -1).trim());
}

it("says the first of four and counts the rest in the one row of a 40x12 terminal", () =>
  shows(40, 12, 4, async (ctx) => {
    const [title, status, ...rest] = await pane(ctx);
    expect(title).toStartWith("Thread one");
    expect(status).toMatch(/^Status 1 .*· \+3 more$/);
    expect(rest).toEqual([]);
  }));

it("leaves the conversation a row where there are more, and takes four at most", () =>
  shows(80, 24, 6, async (ctx) => {
    const four = [1, 2, 3].map((n) => `Status ${n} of a long run that goes on`);
    const tall = await pane(ctx);
    expect(tall.slice(-4)).toEqual([...four, "+3 more statuses"]);
    expect(tall.join("\n")).toContain("Hello there.");
    await resize(ctx, 80, 14);
    const [, conversation, ...short] = await pane(ctx);
    expect(conversation).not.toContain("Status");
    expect(short).toEqual([four[0]!, "+5 more statuses"]);
  }));

it("shows all four of four in a normal terminal", () =>
  shows(80, 24, 4, async (ctx) => {
    const rows = await pane(ctx);
    expect(rows.filter((row) => row.startsWith("Status"))).toHaveLength(4);
    expect(rows.join("\n")).not.toContain("more");
  }));
