import * as Schema from "effect/Schema";
import { describe, expect, it } from "vite-plus/test";

import { PreviousInstallImportResult } from "./previousInstall.ts";

const decode = Schema.decodeUnknownSync(PreviousInstallImportResult);

describe("PreviousInstallImportResult", () => {
  it("reads an older MC's answer, which names no unreadable records", () => {
    expect(decode({ imported: ["t1"], failed: [] }).unreadable).toBeUndefined();
  });

  it("reads the records an import could not", () => {
    const record = {
      threadId: "t1-sub",
      title: "Look",
      sequence: 9003,
      type: "message.sent",
      reason: "its payload is not an object",
      kept: false,
    };
    const unreadable = [{ id: "t1", leftOut: 21, kept: 0, records: [record] }];
    expect(decode({ imported: ["t1"], failed: [], unreadable }).unreadable).toEqual(unreadable);
  });
});
