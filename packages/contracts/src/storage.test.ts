import * as Schema from "effect/Schema";
import { describe, expect, it } from "bun:test";

import { ThreadDirectoriesResult } from "./storage.ts";

const decode = Schema.decodeUnknownSync(ThreadDirectoriesResult);

describe("ThreadDirectoriesResult", () => {
  it("keeps a size that is not known yet apart from an empty directory", () => {
    const directory = { path: "/build/target", kind: "registered", threadId: "thread-1" };
    const { directories, totalBytes } = decode({
      directories: [directory, { ...directory, measuredAt: "2026-12-28T10:00:00Z", sizeBytes: 0 }],
      measuring: true,
    });
    expect(directories.map((entry) => entry.sizeBytes)).toEqual([undefined, 0]);
    expect(totalBytes).toBeUndefined();
  });

  it("reads a kind of directory a later server adds", () => {
    const directory = { path: "/build/cache", kind: "shared", threadId: "thread-1" };
    expect(decode({ directories: [directory], measuring: false }).directories[0]?.kind).toBe(
      "shared",
    );
  });
});
