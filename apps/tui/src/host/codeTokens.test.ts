import { describe, expect, test } from "bun:test";

import { scanCode, scansFiletype } from "./codeTokens.ts";

const scopes = (text: string) =>
  scanCode(text, "qml").map(([start, end, scope]) => `${scope}:${text.slice(start, end)}`);

describe("scanCode", () => {
  test("reads QML, with block comments and a member that is not a keyword", () => {
    expect(scopes("import QtQuick\n/* a */ Item { x: self.import }")).toEqual([
      "keyword:import",
      "type:QtQuick",
      "comment:/* a */",
      "type:Item",
    ]);
  });

  test("reads QML strings, numbers, calls and a backtick string over lines", () => {
    expect(scopes('Text { text: "a"; y: 4; onX: f() }\nx: `a\nb`')).toEqual([
      "type:Text",
      'string:"a"',
      "number:4",
      "function:f",
      "string:`a\nb`",
    ]);
  });

  test("an unterminated string or comment runs to the end", () => {
    expect(scopes('x: "abc')).toEqual(['string:"abc']);
    expect(scopes("/* abc")).toEqual(["comment:/* abc"]);
  });

  test("names the language it reads", () => {
    expect(scansFiletype("qml")).toBe(true);
    expect(scansFiletype("python") || scansFiletype("typescript")).toBe(false);
  });
});
