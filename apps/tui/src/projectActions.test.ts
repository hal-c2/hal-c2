import { expect, test } from "bun:test";
import { projectActionFromFile } from "./projectActions.ts";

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
