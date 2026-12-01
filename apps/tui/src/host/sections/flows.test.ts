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

  it("refuses JSON it cannot read", () => {
    expect(parseFieldText({ key: "body", label: "Body", type: "object" }, "{")).toEqual({
      problem: "Body takes JSON.",
    });
  });
});
