import { describe, expect, it } from "bun:test";

import { refusalExplanation } from "./refusalExplanation.ts";

const told = { message: "The disk is full.", explanation: "The disk is full.\n\nSQLite said so." };

describe("refusalExplanation", () => {
  it("finds what the MC sent beside the message, however the error is wrapped", () => {
    const refused = Object.assign(new Error(told.message), { detail: { _tag: "E", ...told } });
    expect(refusalExplanation(refused)).toEqual(told);
    expect(refusalExplanation(new Error("send failed", { cause: refused }))).toEqual(told);
    expect(refusalExplanation(Object.assign(new Error(told.message), told))).toEqual(told);
  });

  it("says nothing of an error the MC did not explain", () => {
    const circular = new Error("no such thread") as Error & { cause?: unknown };
    circular.cause = circular;
    expect(refusalExplanation(circular)).toBeNull();
    expect(refusalExplanation(Object.assign(new Error("x"), { detail: null }))).toBeNull();
    expect(refusalExplanation({ message: "x", explanation: "" })).toBeNull();
    expect(refusalExplanation("the disk is full")).toBeNull();
  });
});
