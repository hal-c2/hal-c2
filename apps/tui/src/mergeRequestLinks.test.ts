import { describe, expect, it } from "bun:test";

import { parseMergeRequestChangesLink } from "./mergeRequestLinks.ts";

const MR = "https://gitlab.example.com/Acme/web/shop/-/merge_requests/12";
const SHA = "aa".repeat(20);
const named = { host: "gitlab.example.com", repository: "Acme/web/shop", number: 12 };
const nothing = { commit: null, file: null, line: null };

describe("parseMergeRequestChangesLink", () => {
  it.each([
    [`${MR}/diffs`, nothing],
    [`${MR}/diffs#${SHA}_107_106`, { file: SHA, line: { at: "code", old: 107, new: 106 } }],
    [`${MR}/diffs#line_${SHA.slice(0, 9)}_A253`, { line: { at: "side", side: "new", line: 253 } }],
    [`${MR}/diffs#line_${SHA.slice(0, 9)}_253`, { line: { at: "side", side: "new", line: 253 } }],
    [`${MR}/diffs#line_${SHA.slice(0, 9)}_R7`, { line: { at: "side", side: "old", line: 7 } }],
    [`${MR}/diffs#diff-content-${SHA}`, { file: SHA, line: null }],
    [`${MR}/diffs#${SHA}`, { file: SHA, line: null }],
    [`${MR}/diffs?file=src%2Fa%20b.ts`, { file: "src/a b.ts" }],
    [`${MR}?commit_id=abcdef1`, { ...nothing, commit: "abcdef1" }],
    [
      `${MR}/diffs?commit_id=abcdef1&file=x#${SHA}_1_1`,
      { commit: "abcdef1", file: SHA, line: { at: "code", old: 1, new: 1 } },
    ],
  ])("reads %s", (url, rest) => {
    expect(parseMergeRequestChangesLink(url)).toMatchObject({ ...named, ...rest } as never);
  });

  it.each([
    MR,
    `${MR}#note_1`,
    `${MR}/diffs#note_1`,
    `${MR}/pipelines`,
    `${MR}/diffs?diff_id=3#${SHA}_1_1`,
    `${MR}/diffs?start_sha=${SHA}`,
    `${MR}/diffs?commit_id=--output=x`,
    MR.replace("/12", "/0/diffs"),
    MR.replace("https:", "ftp:") + "/diffs",
    "https://github.com/acme/shop/pull/12/files",
    "/acme/shop/-/merge_requests/12/diffs",
  ])("leaves %s alone", (url) => {
    expect(parseMergeRequestChangesLink(url)).toBeNull();
  });
});
