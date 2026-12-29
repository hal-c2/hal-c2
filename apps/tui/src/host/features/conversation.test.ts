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

  it("reads the path a bracketed destination encodes", () => {
    expect(
      fileReferences("[a](<my notes/100%25 %231%3F a&amp;copy;.md#L7>), [b](<50% off.txt>)"),
    ).toEqual([
      { path: "my notes/100% #1? a&copy;.md", line: 7 },
      { path: "50% off.txt", line: null },
    ]);
  });

  it("takes the images on the MC's machine, one on a share included", () => {
    const text =
      "![](<C:/Users/ana/fox.png>) ![b](<file://host/share/b.png>) [c](<file://host/c.png>)";
    expect(fileReferences(text)).toEqual([
      { path: "C:/Users/ana/fox.png", line: null },
      { path: String.raw`\\host\share\b.png`, line: null },
    ]);
    // Neither is a file of the project's own.
    expect(filePaths(text)).toEqual([]);
  });

  it("leaves out URLs and bare paths without a line", () => {
    expect(fileReferences("Read [it](https://example.com/a.md) and README.md")).toEqual([]);
    expect(
      fileReferences("[a](<https://example.com/a.md#L1>) [b](<//host/a.md>) [c](<%2F/host/a.md>)"),
    ).toEqual([]);
  });
});

describe("editing a file the conversation names as a page", () => {
  const offered = (workspace: FeatureWorkspace) => {
    const dispatched: Array<{ action: string; payload: unknown }> = [];
    const kit = {
      store: { getState: () => ({ detail: { messages: [{ text: "See [it](docs/guide.md)." }] } }) },
      state: new Map([["userInput", {}]]),
      nowMs: () => 0,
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

describe("opening a file the conversation names", () => {
  const at = (minute: number) => `2026-09-23T10:0${minute}:00.000Z`;
  const entered = (minute: number, command: string) => ({
    createdAt: at(minute),
    payload: { itemType: "command_execution", data: { item: { command } } },
  });
  const cited = (minute: number, path: string) => ({
    createdAt: at(minute),
    text: `See [it](${path}).`,
  });

  /** The menu's rows, and what choosing each opens. */
  const menu = (detail: unknown) => {
    const rows: unknown[] = [];
    const kit = {
      store: { getState: () => ({ detail }) },
      state: new Map([["userInput", {}]]),
      nowMs: () => 0,
      workspace: () => ({ cwd: "/w" }),
      citations: () => [],
      dispatch: (_action: string, payload: unknown) => rows.push(payload) > 0,
      menu: (spec: {
        options: ReadonlyArray<{ value: string; label: string; description?: string }>;
        onChoose: (value: string) => void;
      }) => {
        for (const { value, label, description } of spec.options) {
          rows.push(description ? `${label} (${description})` : label);
          spec.onChoose(value);
        }
      },
    } as unknown as FeatureKit;
    createConversationFeature(kit).dispatch("reference.open", undefined);
    return rows;
  };

  it("tells the same name in two checkouts apart", () => {
    expect(
      menu({
        activities: [entered(1, "cd /srv/a && ls"), entered(3, "cd /srv/b && ls")],
        messages: [cited(2, "notes/plan.md"), cited(4, "notes/plan.md"), cited(5, "notes/plan.md")],
      }),
    ).toEqual([
      "notes/plan.md (Cited from /srv/b)",
      { path: "notes/plan.md", line: null, checkouts: ["/srv/b", "/srv/a"] },
      "notes/plan.md (Cited from /srv/a)",
      { path: "notes/plan.md", line: null, checkouts: ["/srv/a"] },
    ]);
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

describe("a thread link still looked for", () => {
  const CHANGES = "https://gitlab.com/acme/shop/-/merge_requests/7/diffs";
  /** A kit whose MC has not answered about the thread yet; `typed` is what the prompt is given. */
  const looking = async () => {
    const found = Promise.withResolvers<"open">();
    const tracked: Array<Promise<unknown>> = [];
    const done: string[] = [];
    let status = "";
    const say = (text: string) => void (status = text);
    let typed = "";
    const project = { id: "p1", repositoryIdentity: { canonicalKey: "gitlab.com/acme/shop" } };
    const state = {
      selection: { kind: "thread", id: "t1" },
      projectScopeIds: [],
      shell: { projects: [project], threads: [] },
    };
    const kit = {
      store: { getState: () => ({ ...state, status }) },
      state: { get: () => ({ kind: "thread" }) },
      client: { findThread: () => found.promise },
      workspace: () => ({ projectId: "p1", cwd: "/w" }),
      after: () => () => {},
      ask: (spec: { onSubmit: (text: string) => void }) => spec.onSubmit(typed),
      status: say,
      track: <T>(promise: Promise<T>) => (tracked.push(promise), promise),
      showDiff: () => void done.push("changes"),
      dispatch: (action: string) => action === "citation.cancel" || done.push(action) > 0,
    } as unknown as FeatureKit;
    const { dispatch } = createConversationFeature(kit);
    dispatch("link.open", { url: "hal-c2://thread/e1/t9" });
    expect(status).toContain("Looking");
    return {
      done,
      status: () => status,
      follow: (url: string) => dispatch("link.open", { url }),
      type: (url: string) => {
        typed = url;
        dispatch("threadLink.open", undefined);
      },
      answer: async () => {
        found.resolve("open");
        await Promise.all(tracked);
      },
    };
  };

  it("opens once its MC has answered", async () => {
    const { done, answer } = await looking();
    await answer();
    expect(done).toEqual(["thread.open"]);
  });

  it.each(["follow", "type"] as const)(
    "does not take the user from a merge request's changes they %s the link of meanwhile",
    async (how) => {
      const view = await looking();
      view[how](CHANGES);
      expect(view.status()).not.toContain("Looking");
      await view.answer();
      expect(view.done).toEqual(["changes"]);
    },
  );
});
