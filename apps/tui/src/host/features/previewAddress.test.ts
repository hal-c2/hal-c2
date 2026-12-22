import { expect, test } from "bun:test";

import { previewAddressProblem } from "./previewAddress.ts";

test("an unsupported scheme says only http and https open", () => {
  expect(previewAddressProblem("ftp://example.com")).toBe(
    "That address cannot be opened: only http and https pages open in a browser tab.",
  );
});

test("an unparseable address is not blamed on its scheme", () => {
  const message = previewAddressProblem("http://");
  expect(message).toContain("not a valid address");
  expect(message).not.toContain("only http and https");
});

test("a blank address asks for one", () => {
  expect(previewAddressProblem("   ")).toBe("Type an address to open in a browser tab.");
});

test("a valid address has no problem", () => {
  expect(previewAddressProblem("localhost:5173")).toBeUndefined();
});
