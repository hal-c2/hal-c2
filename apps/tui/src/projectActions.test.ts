import { expect, test } from "bun:test";
import type { ProjectScript } from "@hal-c2/contracts";

import { actionTimes, projectActionFromFile, withSettleAction } from "./projectActions.ts";

test("an action imported from hal-c2.json keeps what it does as its thread settles", () => {
  const tidy = projectActionFromFile("tidy", {
    name: "Tidy",
    command: "bun tidy",
    runOnSettle: true,
    stopOnSettle: true,
  });
  expect(tidy).toMatchObject({ id: "tidy", runOnSettle: true, stopOnSettle: true });

  const plain = projectActionFromFile("dev", {
    name: "Dev",
    command: "bun dev",
    runOnSettle: false,
  });
  expect(plain).not.toHaveProperty("runOnSettle");
  expect(plain).not.toHaveProperty("stopOnSettle");
});

test("one action at most runs when a thread settles, and the others keep the rest of theirs", () => {
  const action = (id: string, marks: object = {}) =>
    ({ id, name: id, command: id, icon: "play", runOnWorktreeCreate: false, ...marks }) as never;
  const scripts: ProjectScript[] = [
    action("dev", { stopOnSettle: true }),
    action("teardown", { runOnSettle: true, stopOnSettle: true, previewUrl: "http://localhost" }),
    action("stop-db", { runOnWorktreeCreate: true }),
  ];
  const taken = withSettleAction(scripts, "stop-db", true);
  expect(taken).toEqual([
    scripts[0]!,
    { ...scripts[1]!, runOnSettle: false },
    { ...scripts[2]!, runOnSettle: true },
  ]);
  expect(taken.map(actionTimes)).toEqual([
    " · stops when its thread settles",
    " · stops when its thread settles",
    " · setup script · runs when a thread settles",
  ]);
  // Taking it from one that did not have it leaves the one that does.
  expect(withSettleAction(taken, "dev", false).filter((entry) => entry.runOnSettle)).toEqual([
    taken[2]!,
  ]);
});
