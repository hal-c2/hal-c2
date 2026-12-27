import { describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { fileProjectFilter, PROJECT_FILTER_FILE } from "./projectFilterSetting.ts";

describe("fileProjectFilter", () => {
  it("keeps each environment's projects, and reads anything else as no filter", () => {
    const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "project-filter-"));
    try {
      const path = NodePath.join(dir, "config", PROJECT_FILTER_FILE);
      expect(fileProjectFilter(path, "laptop").load()).toEqual([]);
      fileProjectFilter(path, "laptop").save(["docs", "infra"]);
      fileProjectFilter(path, "server").save(["shop"]);
      expect(fileProjectFilter(path, "laptop").load()).toEqual(["docs", "infra"]);
      expect(fileProjectFilter(path, "server").load()).toEqual(["shop"]);

      for (const text of ["not json", "null", '{"laptop":"docs"}', '{"laptop":[1]}']) {
        NodeFS.writeFileSync(path, text);
        expect(fileProjectFilter(path, "laptop").load()).toEqual([]);
      }
    } finally {
      NodeFS.rmSync(dir, { recursive: true, force: true });
    }
  });
});
