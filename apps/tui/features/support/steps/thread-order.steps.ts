// The order the user puts active threads in by hand (threads/pinning-and-order.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { addThread, change, flush, threadNamed, ui } from "../environment.ts";
import { fromMenu, listedTitles, runCommand } from "../threadUi.ts";
import type { World } from "../world.ts";

step(
  "a connected environment with the active threads {string}, {string} and {string}",
  (ctx: World, ...titles: string[]) => {
    for (const title of titles) addThread(ctx, title);
  },
);

// The order is kept by the environment, so it may well have been set on another device.
step(
  "the user placed {string} between {string} and {string} in Active",
  async (ctx: World, placed: string, before: string, after: string) => {
    await ui(ctx);
    change(ctx, () => {
      [before, placed, after].forEach((title, index) => {
        threadNamed(ctx, title).activeOrderKey = `a${index}`;
      });
    });
    await flush(ctx);
    expect(listedTitles(ctx)).toEqual([before, placed, after]);
  },
);

step("the user settles {string} and undoes the settle", async (ctx: World, title: string) => {
  await fromMenu(ctx, title, "Settle thread");
  expect(threadNamed(ctx, title)).toMatchObject({
    settledOverride: "settled",
    activeOrderKey: null,
  });
  await runCommand(ctx, `Undo settle: ${title}`);
});

step(
  "{string} is back between {string} and {string}",
  (ctx: World, placed: string, before: string, after: string) => {
    expect(threadNamed(ctx, placed).settledOverride).toBe("active");
    expect(listedTitles(ctx)).toEqual([before, placed, after]);
  },
);
