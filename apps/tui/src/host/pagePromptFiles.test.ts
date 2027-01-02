// What a Space page's prompt sends with an ask: files of this machine, uploaded to the machine
// the page is on, and threads.
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import { describe, expect, test } from "bun:test";
import { createPropertyMap } from "opentui-qml";

import { type ComposerPage, createComposer, type PagePrompt } from "./composerState.ts";
import { WAIT_FOR_UPLOADS } from "./uploads.ts";

const settle = async () => {
  for (let turn = 0; turn < 40; turn += 1) await Promise.resolve();
};
const thread = (id: string, title: string, fields: object = {}) => ({
  id,
  title,
  projectId: "p1",
  updatedAt: "2026-07-15T12:00:00.000Z",
  archivedAt: null,
  modelSelection: { instanceId: "codex", model: "gpt-5" },
  ...fields,
});

async function setup(machineId: string | null = null) {
  const uploading: Array<PromiseWithResolvers<string> & { place: string | null }> = [];
  const discarded: string[] = [];
  const statuses: string[] = [];
  const asked: PagePrompt[] = [];
  let refusal: string | null = null;
  // A test that wants the ask to be on its way for a while answers it itself.
  let answering: Promise<string | null> | null = null;
  let open: ComposerPage | null = {
    on: "page",
    key: "page:s1:p1",
    title: "Roadmap",
    writes: "writes a paragraph",
    machineId,
    agentActive: false,
    defaultProjectId: "p1",
    projects: () => [],
    kinds: [],
    chooseKind: () => null,
    submit: async (prompt) => {
      asked.push(prompt);
      return answering ?? refusal;
    },
    stop: () => {},
    leave: () => {},
  };
  const state = createPropertyMap();
  let mode = "pagePrompt";
  const composer = createComposer({
    client: {
      listModels: async () => [],
      getServerConfig: async () => ({ settings: DEFAULT_SERVER_SETTINGS, providers: [] }),
      searchEntries: async () => [],
      uploadFile: (place: string | null) => {
        const upload = { ...Promise.withResolvers<string>(), place };
        uploading.push(upload);
        return upload.promise;
      },
      discardUpload: async (_place: string | null, id: string) => void discarded.push(id),
    } as never,
    store: {
      getState: () => ({
        shell: {
          projects: [{ id: "p1", title: "shop", workspaceRoot: "/shop" }],
          threads: [thread("t1", "Work"), thread("t2", "Old work", { archivedAt: "2026" })],
        },
        selection: { kind: "thread", id: "t1" },
        detail: null,
      }),
      subscribe: () => () => {},
      setStatus: (text: string) => void statuses.push(text),
    } as never,
    state,
    mode: () => mode as never,
    setMode: (next) => {
      mode = next;
    },
    page: () => open,
    environmentId: () => "env1",
    chatWidth: () => 80,
    env: {},
    homeDir: "/home/test",
    runEditor: async () => {},
    readLocalImage: async () => new Uint8Array(),
    openLocalFile: async () => ({
      sizeBytes: 3,
      mimeType: "application/pdf",
      read: async () => new Uint8Array(3),
    }),
  });
  const prompt = () =>
    state.get("composer") as {
      text: string;
      attachments: ReadonlyArray<{ name: string }>;
      contexts: ReadonlyArray<{ label: string }>;
    };
  const attach = async () => {
    composer.dispatch("composer.attach", { path: "/home/test/notes.pdf" });
    await settle();
  };
  const send = async () => {
    composer.dispatch("composer.submit", {});
    await settle();
  };
  composer.dispatch("composer.text.set", { text: "@agent tidy this" });
  return {
    composer,
    state,
    uploading,
    discarded,
    statuses,
    asked,
    prompt,
    attach,
    send,
    refuse: (why: string | null) => {
      refusal = why;
    },
    answerLater: () => {
      const answer = Promise.withResolvers<string | null>();
      answering = answer.promise;
      return answer;
    },
    leave: () => {
      open = null;
    },
  };
}

describe("a file in a page's prompt", () => {
  test("is waited for, sent once, and never discarded once the MC took the ask", async () => {
    const t = await setup();
    await t.attach();
    expect(t.uploading.map(({ place }) => place)).toEqual(["env1"]);
    await t.send();
    expect(t.asked).toEqual([]);
    expect(t.statuses.at(-1)).toBe(WAIT_FOR_UPLOADS);
    expect(t.prompt()).toMatchObject({ text: "@agent tidy this" });
    t.uploading[0]!.resolve("pending-1");
    await settle();
    await t.send();
    expect(t.asked).toMatchObject([
      { text: "@agent tidy this", attachments: [{ type: "file", id: "pending-1" }] },
    ]);
    expect(t.prompt().text).toBe("");
    expect(t.prompt().attachments).toHaveLength(0);
    expect(t.discarded).toEqual([]);
  });

  test("taken off while its ask is on its way stays there until the MC answers", async () => {
    const ways = { removed: "composer.attachment.remove", "Esc pressed": "composer.escape" };
    for (const [way, action] of Object.entries(ways)) {
      for (const refused of [null, "An agent is already working on this page."]) {
        const t = await setup();
        await t.attach();
        t.uploading[0]!.resolve("pending-1");
        await settle();
        const answer = t.answerLater();
        await t.send();
        t.composer.dispatch(action, {});
        await settle();
        expect(t.prompt().attachments).toHaveLength(0);
        expect([way, t.discarded]).toEqual([way, []]);
        answer.resolve(refused);
        await settle();
        // Taken with the ask, or nobody's: only then does the MC let go of it.
        expect([way, t.discarded]).toEqual([way, refused === null ? [] : ["pending-1"]]);
      }
    }
  });

  test("goes to the machine the page is on", async () => {
    const t = await setup("env2");
    await t.attach();
    expect(t.uploading.map(({ place }) => place)).toEqual(["env2"]);
    // Leaving the page moves nothing: the draft is still that page's.
    t.leave();
    t.composer.relayout();
    await settle();
    expect(t.uploading).toHaveLength(1);
    expect(t.discarded).toEqual([]);
  });

  test("the MC does not take is said, and the words stay", async () => {
    const t = await setup();
    await t.attach();
    t.uploading[0]!.reject(new Error("it is larger than 50 MB."));
    await settle();
    await t.send();
    expect(t.asked).toEqual([]);
    expect(t.statuses.at(-1)).toBe(WAIT_FOR_UPLOADS);
    expect(t.prompt().text).toBe("@agent tidy this");
    expect(t.prompt().attachments[0]).toMatchObject({ name: "notes.pdf", failed: true });
  });

  test("stays with the words when the ask is refused, and goes with the next", async () => {
    const t = await setup();
    await t.attach();
    t.uploading[0]!.resolve("pending-1");
    await settle();
    t.refuse("An agent is already working on this page.");
    await t.send();
    expect(t.prompt().text).toBe("@agent tidy this");
    expect(t.prompt().attachments).toHaveLength(1);
    t.refuse(null);
    await t.send();
    expect(t.asked.map(({ attachments }) => attachments.length)).toEqual([1, 1]);
    expect(t.uploading).toHaveLength(1);
    expect(t.discarded).toEqual([]);
  });
});

describe("a thread in a page's prompt", () => {
  /** Types "@", then picks the thread from the menu. */
  const mention = async (t: Awaited<ReturnType<typeof setup>>) => {
    for (const text of ["@agent tidy this ", "@agent tidy this @"])
      t.composer.dispatch("composer.text.set", { text });
    await settle();
    t.composer.dispatch("select.query.set", { query: "work" });
    await settle();
    const menu = t.state.get("select") as { options: ReadonlyArray<{ label: string }> };
    // The thread behind the page can be named, one that is archived cannot.
    expect(menu.options.map(({ label }) => label)).toEqual(["Work"]);
    t.composer.dispatch("select.confirm", {});
    await settle();
  };

  test("goes as a record the agent can follow, named in the text", async () => {
    const t = await setup();
    await mention(t);
    expect(t.prompt().contexts).toHaveLength(1);
    await t.send();
    const [ask] = t.asked;
    expect(ask).toMatchObject({
      mentions: true,
      context: { records: [{ kind: "thread", threadId: "t1", environmentId: "env1" }] },
    });
    expect(ask!.text).toBe("@agent tidy this\n\n[Work](hal-c2-context://v1/thread/thread_t1)");
    expect(t.prompt().contexts).toHaveLength(0);
  });

  test("on a page of another machine is its link: that MC has no such thread to read", async () => {
    const t = await setup("env2");
    await mention(t);
    await t.send();
    expect(t.asked[0]).toMatchObject({ mentions: true, context: undefined });
    expect(t.asked[0]!.text).toEndWith("[Work](hal-c2://thread/env1/t1)");
  });
});
