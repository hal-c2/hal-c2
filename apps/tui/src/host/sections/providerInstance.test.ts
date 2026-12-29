import { expect, test } from "bun:test";

import { secretSettingOf } from "./providerInstance.ts";

const antigravity = (own: object) => ({
  providers: { antigravity: { apiKey: "slot" } },
  providerInstances: { antigravity: { driver: "antigravity", ...own }, work: {} },
});

test("Antigravity reads its old slot's key only until the instance has settings of its own", () => {
  const read = (own: object) =>
    secretSettingOf(antigravity(own), "antigravity", "antigravity", "apiKey");
  expect(read({ enabled: true })).toBe("slot");
  expect(read({ config: { gcpProject: "p" } })).toBeUndefined();
});

test("an instance the user made does not show the built-in's old slot as its own", () => {
  expect(secretSettingOf(antigravity({}), "work", "antigravity", "apiKey")).toBeUndefined();
});
