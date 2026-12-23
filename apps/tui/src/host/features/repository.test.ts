import { describe, expect, it } from "bun:test";

import type { FeatureKit } from "./kit.ts";
import { createRepositoryFeature } from "./repository.ts";

type Menu = { options: Array<{ label: string; value: string }>; onChoose: (value: string) => void };

const HEAD = "a".repeat(40);

/** Opens the actions of pull request 42, which the MC reports with `permissions`. */
async function openActions(permissions: Record<string, unknown>) {
  const menus: Menu[] = [];
  const statuses: string[] = [];
  const ran: unknown[] = [];
  const pending: Array<Promise<unknown>> = [];
  const entry = {
    projectId: "p1",
    host: "github.com",
    repository: "acme/shop",
    number: 42,
    title: "Add tax",
    headBranch: "tax",
    baseBranch: "main",
    isDraft: false,
  };
  const kit = {
    client: {
      listPullRequests: async () => ({ entries: [entry], errors: [], providers: [] }),
      pullRequestDetail: async () => ({
        title: "Add tax",
        state: "open",
        isDraft: false,
        headSha: HEAD,
        workflowApprovalsRequired: 2,
        capabilities: {
          actions: ["close", "approve-workflows"],
          labels: false,
          reviewers: { request: permissions.requestReviewers === true, listCandidates: true },
        },
        mergeCapabilities: {},
        viewerPermissions: permissions,
      }),
      runPullRequestAction: async (input: unknown) => void ran.push(input),
      reviewerCandidates: async () => ({
        candidates: [
          { id: "core", login: "core", name: null, kind: "user", isRequested: false },
          { id: "core", login: "core", name: null, kind: "team", isRequested: false },
        ],
        truncated: false,
      }),
      requestReviewers: async (input: unknown) => void ran.push(input),
    },
    store: { getState: () => ({ vcsStatus: null }) },
    workspace: () => ({ projectId: "p1", cwd: "/repo" }),
    menu: (spec: Menu) => menus.push(spec),
    status: (text: string) => statuses.push(text),
    track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
  } as unknown as FeatureKit;
  const settle = async () => {
    while (pending.length > 0) await pending.shift();
  };
  createRepositoryFeature(kit).dispatch("repo.pullRequestActions", null);
  await settle();
  menus.at(-1)!.onChoose("42");
  await settle();
  return { menus, statuses, ran, settle };
}

describe("pull request actions", () => {
  it("approves workflows for the commit the user was shown, and names it for nothing else", async () => {
    const { menus, ran, settle } = await openActions({ actions: ["close", "approve-workflows"] });
    menus.at(-1)!.onChoose("approve-workflows");
    menus.at(-1)!.onChoose("close");
    await settle();
    expect(ran).toMatchObject([
      { number: 42, action: "approve-workflows", expectedHeadSha: HEAD },
      { number: 42, action: "close" },
    ]);
    expect(ran[1]).not.toHaveProperty("expectedHeadSha");
  });

  it("asks the team chosen, not the person of the same name", async () => {
    const { menus, ran, settle } = await openActions({
      actions: ["close"],
      requestReviewers: true,
    });
    const ask = menus.at(-1)!.options.find((option) => option.label.includes("reviewers"));
    menus.at(-1)!.onChoose(ask!.value);
    await settle();
    menus.at(-1)!.onChoose(menus.at(-1)!.options[1]!.value);
    await settle();
    expect(ran).toMatchObject([{ reviewers: [{ id: "core", kind: "team" }], requested: true }]);
  });

  it("says why an action is missing when the host did not report the permission", async () => {
    const notice = "GitHub did not report which access you have on this repository.";
    const some = await openActions({ actions: ["close"], notice });
    expect(some.menus.at(-1)!.options.map((option) => option.value)).toEqual(["close"]);
    expect(some.statuses.at(-1)).toContain(notice);

    // With nothing left to offer, the empty answer says it too.
    const none = await openActions({ actions: [], notice });
    expect(none.menus).toHaveLength(1);
    expect(none.statuses.at(-1)).toContain(notice);
  });
});
