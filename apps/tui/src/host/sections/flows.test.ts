import type { PluginSettingField } from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import { fieldText, parseFieldText } from "./flows.ts";

describe("a node setting typed on one line", () => {
  const longText: PluginSettingField = { key: "body", label: "Body", type: "longText" };

  it.each(["two\nlines", "a literal \\n stays", "trailing slash \\", "C:\\new\\nope\nreal"])(
    "reads back the long text it showed: %j",
    (value) => {
      expect(parseFieldText(longText, fieldText(longText, value))).toEqual({ value });
    },
  );

  const list: PluginSettingField = { key: "channels", label: "Channels", type: "list" };

  it("shows an ordinary list with commas between its entries", () => {
    expect(fieldText(list, ["bugs", "support"])).toBe("bugs, support");
    expect(parseFieldText(list, "bugs, support,")).toEqual({ value: ["bugs", "support"] });
  });

  it.each([
    [["a,b", "c"]],
    [[" padded ", ""]],
    [["[draft]", "c"]],
    [["two\nlines"]],
    [["bugs", "[draft]"]],
    [[]],
  ])("reads back the list it showed: %j", (value) => {
    expect(parseFieldText(list, fieldText(list, value))).toEqual({ value });
  });

  it.each(['["a,b"], d', "[1]", "["])("refuses a bracketed list it cannot read: %j", (text) => {
    expect(parseFieldText(list, text)).toHaveProperty("problem");
  });

  it("refuses JSON it cannot read", () => {
    expect(parseFieldText({ key: "body", label: "Body", type: "object" }, "{")).toEqual({
      problem: "Body takes JSON.",
    });
  });
});
