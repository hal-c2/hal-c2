import * as Schema from "effect/Schema";
import { describe, expect, it } from "bun:test";

import {
  buildHalC2ProjectFileJsonSchema,
  parseHalC2ProjectFile,
  HalC2ProjectFileFromJson,
} from "./halC2ProjectFile.ts";

const decodeJson = Schema.decodeUnknownSync(HalC2ProjectFileFromJson);

describe("buildHalC2ProjectFileJsonSchema", () => {
  it("emits a draft 2020-12 schema with the published $id", () => {
    const schema = buildHalC2ProjectFileJsonSchema();

    expect(schema.$schema).toBe("https://json-schema.org/draft/2020-12/schema");
    expect(schema.$id).toBe("https://hal-c2.example/schema/hal-c2.json");
    expect(schema.type).toBe("object");
    expect(schema.additionalProperties).toBe(false);
  });

  it("documents every supported field", () => {
    const schema = buildHalC2ProjectFileJsonSchema() as {
      properties: Record<
        string,
        {
          description?: string;
          items?: { properties: Record<string, unknown>; required: ReadonlyArray<string> };
        }
      >;
      required?: ReadonlyArray<string>;
    };

    expect(Object.keys(schema.properties).sort()).toEqual([
      "$schema",
      "defaultThreadEnvMode",
      "iconPath",
      "scripts",
      "spaces",
      "worktreeSubmodules",
    ]);
    expect(schema.required).toBeUndefined();
    expect(schema.properties.iconPath?.description).toContain("Workspace-relative path");
    expect(schema.properties.defaultThreadEnvMode?.description).toContain("new threads start");

    const script = schema.properties.scripts?.items;
    expect(script?.required).toEqual(["name", "command"]);
    expect(Object.keys(script?.properties ?? {}).sort()).toEqual([
      "async",
      "autoOpenPreview",
      "command",
      "icon",
      "name",
      "previewUrl",
      "runOnSettle",
      "runOnWorktreeCreate",
      "stopOnSettle",
    ]);
  });

  it("stays JSON-serializable", () => {
    const schema = buildHalC2ProjectFileJsonSchema();
    expect(JSON.parse(JSON.stringify(schema))).toEqual(schema);
  });
});

describe("HalC2ProjectFileFromJson", () => {
  it("decodes lenient JSONC with comments and trailing commas", () => {
    const decoded = decodeJson(`{
      // team scripts
      "iconPath": "assets/logo.svg",
      "scripts": [
        { "name": "Dev", "command": "pnpm dev", },
      ],
    }`);

    expect(decoded.iconPath).toBe("assets/logo.svg");
    expect(decoded.scripts?.[0]).toEqual({ name: "Dev", command: "pnpm dev" });
  });

  it("fails on malformed JSON", () => {
    expect(() => decodeJson("{ not json")).toThrow();
  });
});

describe("parseHalC2ProjectFile", () => {
  it("returns the decoded file for valid contents", () => {
    expect(parseHalC2ProjectFile('{ "defaultThreadEnvMode": "worktree" }')).toEqual({
      defaultThreadEnvMode: "worktree",
    });
  });

  it("returns null for malformed or invalid contents", () => {
    expect(parseHalC2ProjectFile("{ not json")).toBeNull();
    expect(parseHalC2ProjectFile('{ "defaultThreadEnvMode": "spaceship" }')).toBeNull();
  });

  it("keeps the spaces section", () => {
    const spaces = { files: [{ path: "docs/**/*.md", kind: "page" }] };
    expect(parseHalC2ProjectFile(JSON.stringify({ spaces }))).toEqual({ spaces });
  });

  it("leaves out a spaces section that does not match, and keeps the rest", () => {
    const contents = JSON.stringify({
      scripts: [{ name: "Test", command: "mix test" }],
      spaces: { files: [{ path: "*.md", kind: "poster" }] },
    });
    expect(parseHalC2ProjectFile(contents)).toEqual({
      scripts: [{ name: "Test", command: "mix test" }],
    });
  });
});
