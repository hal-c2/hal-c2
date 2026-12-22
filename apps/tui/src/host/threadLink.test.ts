import { describe, expect, test } from "bun:test";

import { createThreadActions } from "./threadActions.ts";

// Only what "Copy thread link" reads: the thread list, the status line, the clipboard.
const setup = (environmentId: string | null) => {
  const copied: string[] = [];
  const statuses: string[] = [];
  const store = {
    getState: () => ({ shell: { threads: [{ id: "t2" }], projects: [] }, selection: null }),
    setStatus: (text: string) => statuses.push(text),
  };
  const actions = createThreadActions({
    store,
    state: { set: () => {} },
    copyToClipboard: (text: string) => (copied.push(text), true),
    environmentId: () => environmentId,
  } as never);
  return { actions, copied, statuses };
};

describe("Copy thread link", () => {
  test("copies the link the desktop's reader opens, by environment and id", () => {
    const { actions, copied, statuses } = setup("env-1");
    expect(actions.dispatch("thread.copy", { key: "local:t2", what: "link" })).toBe(true);
    expect(copied).toEqual(["hal-c2://thread/env-1/t2"]);
    expect(statuses).toEqual(["Link copied."]);
  });

  test("copies nothing until the environment's id is known", () => {
    const { actions, copied, statuses } = setup(null);
    actions.dispatch("thread.copy", { key: "local:t2", what: "link" });
    expect(copied).toEqual([]);
    expect(statuses).toEqual(["The environment is not known yet."]);
  });
});
