import { expect, test } from "bun:test";

import { pullRequestAt } from "./pullRequestAddress.ts";

test("each host's address names its host, repository and number", () => {
  const named = (address: string) => {
    const found = pullRequestAt(address);
    return found && [found.host, found.repository, found.number, found.url];
  };
  expect(named(" https://github.com/acme/shop/pull/42/files?w=1#r9 ")).toEqual([
    "github.com",
    "acme/shop",
    42,
    "https://github.com/acme/shop/pull/42",
  ]);
  expect(named("https://git.example.org/team/web/shop/-/merge_requests/7/")).toEqual([
    "git.example.org",
    "team/web/shop",
    7,
    "https://git.example.org/team/web/shop/-/merge_requests/7",
  ]);
  expect(named("https://codeberg.org/acme/shop/pulls/3")?.[2]).toBe(3);
  expect(named("https://bitbucket.org/acme/shop/pull-requests/5/diff")?.[2]).toBe(5);
  // An escape stays as it is written: the MC has the one spelling of a repository.
  expect(named("https://dev.azure.com/org/My%20Shop/_git/a%2Fb/pullrequest/9")?.[1]).toBe(
    "org/My%20Shop/_git/a%2Fb",
  );
});

test("an account in the address is left out, and nothing else counts as a pull request", () => {
  expect(pullRequestAt("https://me:secret@github.com/acme/shop/pull/42")?.url).toBe(
    "https://github.com/acme/shop/pull/42",
  );
  for (const address of [
    "",
    "acme/shop#42",
    "javascript:alert(1)//acme/shop/pull/42",
    "file:///acme/shop/pull/42",
    "https://github.com/acme/shop/issues/42",
    "https://github.com/shop/pull/42",
    "https://github.com/acme/shop/pull/0",
    "https://github.com/acme/shop/pull/42x",
    "https://github.com/acme/shop/pull/9999999999",
  ]) {
    expect(pullRequestAt(address)).toBeNull();
  }
});
