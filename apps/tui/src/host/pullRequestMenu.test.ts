import { expect, it } from "bun:test";
import type { PullRequestListEntry } from "@hal-c2/contracts";

import type { PullRequestListing } from "../featureClient.ts";
import type { PickRequest } from "./composerState.ts";
import { openPullRequestMenu, pullRequestOptions } from "./pullRequestMenu.ts";

const entry = (change: object) =>
  ({
    number: 12,
    title: "Add tax",
    host: "github.com",
    repository: "acme/shop",
    headBranch: "tax",
    url: "https://github.com/acme/shop/pull/12",
    updatedAt: "2026-07-13T10:00:00Z",
    ...change,
  }) as PullRequestListEntry;

it("names a GitLab merge request the way GitLab does", () => {
  expect(
    pullRequestOptions([
      entry({ host: "gitlab.com", url: "https://gitlab.com/acme/shop/-/merge_requests/12" }),
    ]),
  ).toEqual([
    {
      label: "!12 Add tax",
      description: "tax",
      value: "[!12](https://gitlab.com/acme/shop/-/merge_requests/12)",
    },
  ]);
});

async function emptyText(list: () => Promise<unknown>) {
  let text: string | undefined;
  let request!: PickRequest;
  const shown = Promise.withResolvers<void>();
  openPullRequestMenu({
    pick: (opened) => {
      request = opened;
      return (next) => {
        text = next.emptyText;
        shown.resolve();
      };
    },
    list: list as () => Promise<PullRequestListing>,
    onChoose: () => {},
  });
  await shown.promise;
  return { text, request };
}

it("says why nothing is listed, and leaves the field to prose", async () => {
  const none = await emptyText(async () => ({ entries: [], errors: [], providers: [] }));
  expect(none.text).toBe("No open pull requests.");
  const cannot = "Can't list pull requests right now.";
  expect((await emptyText(async () => ({ entries: [], errors: [{}] }))).text).toBe(cannot);
  expect((await emptyText(() => Promise.reject(new Error("offline")))).text).toBe(cannot);
  // "# Heading" and "##".
  expect([" ", "#", "tax"].map((typed) => none.request.leaves!(typed))).toEqual([
    true,
    true,
    false,
  ]);
});
