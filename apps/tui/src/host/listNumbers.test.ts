import { describe, expect, it } from "bun:test";

import { listNumbers } from "./listNumbers.ts";

const read = (...items: ReadonlyArray<string>) => {
  const numbers = listNumbers();
  return items.map((item) => {
    if (item === "") return numbers.end();
    const marker = item.trimStart();
    return numbers.marker(item.length - marker.length, marker);
  });
};

describe("listNumbers", () => {
  it("counts from the first item's number, whatever the others say", () => {
    expect(read("1.", "1.", "1.")).toEqual(["1.", "2.", "3."]);
    expect(read("3.", "5.")).toEqual(["3.", "4."]);
    expect(read("0)", "0)")).toEqual(["0)", "1)"]);
  });

  it("counts a list under an item by itself, and goes on after it", () => {
    expect(read("1.", "   1.", "   1.", "1.", "   1.")).toEqual(["1.", "1.", "2.", "2.", "1."]);
    expect(read("1.", "  -", "  -", "1.")).toEqual(["1.", "-", "-", "2."]);
  });

  it("starts over at another mark and where the lists end", () => {
    expect(read("1.", "1.", "1)", "1)")).toEqual(["1.", "2.", "1)", "2)"]);
    expect(read("1.", "-", "1.")).toEqual(["1.", "-", "1."]);
    expect(read("1.", "1.", "", "1.")).toEqual(["1.", "2.", undefined, "1."]);
  });

  it("keeps an item one column off in its list", () => {
    expect(read(" 1.", "1.", " 1.")).toEqual(["1.", "2.", "3."]);
  });
});
