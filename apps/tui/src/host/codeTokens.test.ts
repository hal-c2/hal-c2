import { describe, expect, test } from "bun:test";

import { scanCode, scansFiletype } from "./codeTokens.ts";

const scopes = (text: string, filetype: string) =>
  scanCode(text, filetype).map(([start, end, scope]) => `${scope}:${text.slice(start, end)}`);

describe("scanCode", () => {
  test("reads Python", () => {
    expect(
      scopes('def f(x):\n    return "a" + 1  # note\n@cache\nclass A: pass', "python"),
    ).toEqual([
      "keyword:def",
      "function:f",
      "keyword:return",
      'string:"a"',
      "number:1",
      "comment:# note",
      "attribute:@cache",
      "keyword:class",
      "type:A",
      "keyword:pass",
    ]);
  });

  test("reads Elixir, with names ending in ? and triple-quoted strings", () => {
    expect(
      scopes('defmodule A do\n  @doc """\n  x\n  """\n  def ok?(a), do: nil\nend', "elixir"),
    ).toEqual([
      "keyword:defmodule",
      "type:A",
      "keyword:do",
      "attribute:@doc",
      'string:"""\n  x\n  """',
      "keyword:def",
      "function:ok?",
      "keyword:do",
      "boolean:nil",
      "keyword:end",
    ]);
  });

  test("reads QML, with block comments and a member that is not a keyword", () => {
    expect(scopes("import QtQuick\n/* a */ Item { x: self.import }", "qml")).toEqual([
      "keyword:import",
      "type:QtQuick",
      "comment:/* a */",
      "type:Item",
    ]);
  });

  test("an unterminated string or comment runs to the end", () => {
    expect(scopes('x = "abc', "python")).toEqual(['string:"abc']);
    expect(scopes("/* abc", "qml")).toEqual(["comment:/* abc"]);
  });

  test("names the languages it reads", () => {
    expect(scansFiletype("python") && scansFiletype("elixir") && scansFiletype("qml")).toBe(true);
    expect(scansFiletype("typescript")).toBe(false);
  });
});
