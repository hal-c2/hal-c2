import { describe, expect, it } from "bun:test";

import { createConversationFeature, filePaths, fileReferences } from "./conversation.ts";
import type { FeatureKit, FeatureWorkspace } from "./kit.ts";

describe("filePaths", () => {
  it("takes link targets and bare paths, in order, each once", () => {
    expect(
      filePaths("See [the guide](./docs/guide.md#install), then README.md and docs/guide.md."),
    ).toEqual(["docs/guide.md", "README.md"]);
  });

  it("leaves out URLs and paths that climb out of the project", () => {
    expect(filePaths("Read https://example.com/a.md and ../other/notes.md")).toEqual([]);
  });
});

describe("fileReferences", () => {
  it("takes links and paths with a line, and a link without one", () => {
    expect(
      fileReferences(
        "See [the plan](./notes/plan.md), [the cart](src/cart.ts#L42), [it](a.ts:3) and b.ts:7.",
      ),
    ).toEqual([
      { path: "notes/plan.md", line: null },
      { path: "src/cart.ts", line: 42 },
      { path: "a.ts", line: 3 },
      { path: "b.ts", line: 7 },
    ]);
  });

  it("leaves out URLs and bare paths without a line", () => {
    expect(fileReferences("Read [it](https://example.com/a.md) and README.md")).toEqual([]);
  });
});

describe("editing a file the conversation names as a page", () => {
  const offered = (workspace: FeatureWorkspace) => {
    const dispatched: Array<{ action: string; payload: unknown }> = [];
    const kit = {
      store: { getState: () => ({ detail: { messages: [{ text: "See [it](docs/guide.md)." }] } }) },
      workspace: () => workspace,
      citations: () => [],
      status: () => {},
      dispatch: (action: string, payload: unknown) => dispatched.push({ action, payload }) > 0,
    } as unknown as FeatureKit;
    const feature = createConversationFeature(kit);
    const ids = (feature.commands?.() ?? []).map((command) => command.id);
    feature.dispatch("reference.space", undefined);
    return { ids, dispatched };
  };

  it("is offered for this machine's project", () => {
    const { ids, dispatched } = offered({
      threadId: "t1",
      projectId: "p1",
      home: true,
      worktree: false,
      cwd: "/w",
    });
    expect(ids).toContain("reference.space");
    expect(dispatched).toEqual([
      { action: "space.openProjectFile", payload: { projectId: "p1", paths: ["docs/guide.md"] } },
    ]);
  });

  it("is not offered for another machine's, and never sends its id", () => {
    const remote = {
      threadId: "t1",
      projectId: "env2:p9",
      home: false,
      worktree: false,
      cwd: "/w",
    };
    const { ids, dispatched } = offered(remote);
    expect(ids).not.toContain("reference.space");
    expect(dispatched).toEqual([]);
  });
});

describe("quoting a reply", () => {
  /** A kit whose open thread can change while the server config is still being asked for. */
  const quoting = () => {
    const state = {
      detail: { id: "t1", messages: [{ id: "m1", role: "assistant", text: "One." }] },
    };
    const added: Array<{ threadId: string }> = [];
    const tracked: Array<Promise<unknown>> = [];
    let answer: (config: { environment: { environmentId: string } }) => void = () => {};
    const kit = {
      store: { getState: () => state },
      client: {
        getServerConfig: () =>
          new Promise((resolve) => {
            answer = resolve as typeof answer;
          }),
      },
      menu: (spec: {
        options: ReadonlyArray<{ value: string }>;
        onChoose: (value: string) => void;
      }) => spec.onChoose(spec.options[0]!.value),
      status: () => {},
      track: <T>(promise: Promise<T>) => {
        tracked.push(promise);
        return promise;
      },
      addCitation: (citation: { threadId: string }) => added.push(citation) > 0,
    } as unknown as FeatureKit;
    return {
      kit,
      state,
      added,
      answer: async () => {
        answer({ environment: { environmentId: "e1" } });
        await Promise.all(tracked);
      },
    };
  };

  it("adds the quote when the thread is still open", async () => {
    const { kit, added, answer } = quoting();
    createConversationFeature(kit).dispatch("reply.cite", undefined);
    await answer();
    expect(added.map((citation) => citation.threadId)).toEqual(["t1"]);
  });

  it("drops the quote when the user moved to another thread meanwhile", async () => {
    const { kit, state, added, answer } = quoting();
    createConversationFeature(kit).dispatch("reply.cite", undefined);
    state.detail = { id: "t2", messages: [] };
    await answer();
    expect(added).toEqual([]);
  });
});
