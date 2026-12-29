import { describe, expect, it } from "bun:test";

import { findLinkedFile } from "./linkedFile.ts";

const find = (path: string, paths: ReadonlyArray<string>, truncated = false) =>
  findLinkedFile({ searchFiles: async () => ({ paths, truncated }) }, "/w", path);

describe("the file a link that misses names", () => {
  it("is the only one whose path ends in it", async () => {
    expect(await find("src/a.ts", ["packages/core/src/a.ts", "src/a.tsx", "my-src/a.ts"])).toEqual({
      kind: "one",
      path: "packages/core/src/a.ts",
    });
    expect(await find("a.ts", ["x/a.ts", "y/a.ts"])).toEqual({ kind: "many" });
    expect(await find("a.ts", ["data.ts"])).toEqual({ kind: "none" });
  });

  it("is unknown when the search left out files that may end in it too", async () => {
    expect(await find("a.ts", ["x/a.ts", "x/data.ts"], true)).toEqual({ kind: "none" });
    expect(await find("a.ts", ["x/a.ts", "x/abc.txts"], true)).toMatchObject({ kind: "one" });
  });

  it("is not looked for when the path is whole or leaves the workspace", async () => {
    const asked: string[] = [];
    const client = {
      searchFiles: async (_cwd: string, query: string) => {
        asked.push(query);
        return { paths: [], truncated: false };
      },
    };
    for (const path of ["/etc/a.ts", "~/a.ts", "C:\\a.ts", "../a.ts", "x/../../a.ts"])
      expect(await findLinkedFile(client, "/w", path)).toEqual({ kind: "none" });
    expect(await findLinkedFile(client, "/w", "a".repeat(300))).toEqual({ kind: "none" });
    expect(asked).toEqual([]);
  });
});
