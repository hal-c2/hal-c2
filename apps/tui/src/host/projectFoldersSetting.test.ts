import { describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { fileProjectFolders, PROJECT_FOLDERS_FILE } from "./projectFoldersSetting.ts";

describe("fileProjectFolders", () => {
  it("is off until turned on, and keeps the order, and the closed folders of each environment", () => {
    const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "project-folders-"));
    try {
      const path = NodePath.join(dir, "config", PROJECT_FOLDERS_FILE);
      const laptop = fileProjectFolders(path, "laptop");
      const server = fileProjectFolders(path, "server");
      const order = "manual";
      expect(laptop.load()).toEqual({ on: false, order, closed: [] });
      laptop.save({ on: true, order: "created_at", closed: ["docs"] });
      expect(server.load()).toEqual({ on: true, order: "created_at", closed: [] });
      server.save({ on: false, order: "updated_at", closed: ["shop"] });
      expect(laptop.load()).toEqual({ on: false, order: "updated_at", closed: ["docs"] });
      expect(server.load()).toEqual({ on: false, order: "updated_at", closed: ["shop"] });

      for (const text of ["not json", "null", '{"on":"yes","order":"size"}', '{"closed":[1]}']) {
        NodeFS.writeFileSync(path, text);
        expect(laptop.load()).toEqual({ on: false, order, closed: [] });
      }
      // As the client before the order kept it.
      NodeFS.writeFileSync(path, '{"on":true,"closed":{"laptop":["docs",1]}}');
      expect(laptop.load()).toEqual({ on: true, order, closed: ["docs"] });
    } finally {
      NodeFS.rmSync(dir, { recursive: true, force: true });
    }
  });
});
