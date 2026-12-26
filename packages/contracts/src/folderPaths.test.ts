import { describe, expect, it } from "bun:test";
import * as Schema from "effect/Schema";

import * as Contracts from "./index.ts";
import { FilesystemBrowseInput } from "./filesystem.ts";
import { ProjectReadFileInput } from "./project.ts";

/** Every field that carries a folder of a machine, whichever schema it is in. */
const FOLDER_FIELDS = new Set([
  "cwd",
  "destinationPath",
  "expectedWorkspaceRoot",
  "expectedWorktreePath",
  "fullPath",
  "metadataPath",
  "normalizedCwd",
  "parentPath",
  "partialPath",
  "projectCwd",
  "projectRoot",
  "resolvedWorkspaceRoot",
  "rootPath",
  "sessionCwd",
  "workspaceRoot",
  "worktreePath",
]);

type Folder = { readonly at: string; readonly schema: Schema.Codec<unknown, unknown> };

/** The folder fields of every schema the package exports, nested ones too. */
function folderFields(): ReadonlyArray<Folder> {
  const seen = new Set<unknown>();
  const found: Folder[] = [];
  const walk = (at: string, schema: any): void => {
    if (!Schema.isSchema(schema) || seen.has(schema)) return;
    seen.add(schema);
    const { fields, members, schema: inner, value } = schema as any;
    for (const [name, field] of Object.entries(fields ?? {})) {
      if (FOLDER_FIELDS.has(name)) found.push({ at: `${at}.${name}`, schema: field as any });
      walk(`${at}.${name}`, field);
    }
    for (const member of Array.isArray(members) ? members : []) walk(at, member);
    walk(at, inner);
    walk(at, value);
  };
  for (const [name, schema] of Object.entries(Contracts)) walk(name, schema);
  return found;
}

const refusal = (schema: Schema.Codec<unknown, unknown>, value: unknown) => {
  try {
    Schema.decodeUnknownSync(schema)(value);
  } catch (error) {
    return String(error);
  }
  return undefined;
};

describe("folders", () => {
  const folders = folderFields();

  it("are found in the schemas", () => {
    const places = folders.map((folder) => folder.at);
    for (const place of ["ProjectReadFileInput.cwd", "FilesystemBrowseInput.partialPath"]) {
      expect(places).toContain(place);
    }
    expect(new Set(places.map((place) => place.split(".").at(-1)))).toEqual(FOLDER_FIELDS);
  });

  it("keep the spaces their names begin and end with, both ways", () => {
    for (const { at, schema } of folders) {
      for (const folder of ["/work/notes ", " notes", "/work/notes\u00a0"]) {
        expect([at, Schema.decodeUnknownSync(schema)(folder)]).toEqual([at, folder]);
        expect([at, Schema.encodeUnknownSync(schema)(folder)]).toEqual([at, folder]);
      }
    }
  });

  it("are refused when empty or only spaces, in the same words", () => {
    const words = "Expected a value with a length of at least 1";
    for (const folder of ["", " ", " \n\t"]) {
      const read = refusal(ProjectReadFileInput, { cwd: folder, relativePath: "a.txt" });
      const browse = refusal(FilesystemBrowseInput, { partialPath: folder });
      expect(read).toContain(words);
      expect(browse).toContain(words);
    }
    // Some answers and errors carry any string; what refuses no folder refuses a blank one too.
    const blank = folders.filter(
      ({ schema }) => refusal(schema, "") !== undefined && refusal(schema, "  ") === undefined,
    );
    expect(blank.map((folder) => folder.at)).toEqual([]);
  });
});
