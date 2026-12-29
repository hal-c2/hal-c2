import { describe, expect, it } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { fakeClient, project, shell, thread } from "../../../features/support/fakeClient.ts";
import { message, questionRequest } from "../../../features/support/threadWorld.ts";
import type { Environments, KnownEnvironment } from "../../environments.ts";
import { EnvironmentError, type McTarget, type PairingInput } from "../../mcDiscovery.ts";
import { createHost, type HostOptions } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

const environment = (key: string, more: Partial<KnownEnvironment> = {}): KnownEnvironment => ({
  key,
  label: key,
  origin: `https://${key}`,
  route: "link",
  machine: undefined,
  current: false,
  removable: true,
  extendable: false,
  learned: [],
  origins: [`https://${key}`],
  ...more,
});
const target = (key: string) => ({ environmentId: key, label: key }) as McTarget;
const HERE = environment("desk", { route: "thisMachine", current: true, removable: false });

/** A host whose environments answer only when the test says so. */
function boot(
  others: string[] = ["beast", "attic"],
  options: Partial<HostOptions> = {},
  client: Parameters<typeof fakeClient>[0] = {},
) {
  const fake = fakeClient(client);
  const known = [HERE, ...others.map((key) => environment(key))];
  const asked: Array<{
    what: string | PairingInput;
    answer: (target: McTarget) => void;
    refuse: (error: Error) => void;
  }> = [];
  const opened: string[] = [];
  const ask = (what: string | PairingInput) =>
    new Promise<McTarget>((answer, refuse) => asked.push({ what, answer, refuse }));
  const environments: Environments = {
    list: async () => [...known],
    reach: ask,
    pair: ask,
    remove: (key) => {
      known.splice(
        known.findIndex((one) => one.key === key),
        1,
      );
    },
    open: ({ environmentId }) => void opened.push(environmentId),
  };
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    environments,
    ...options,
  });
  fake.connect();
  const get = (key: string) => host.state.get(key) as any;
  const settle = async () => {
    for (let turn = 0; turn < 20; turn += 1) await Promise.resolve();
  };
  return {
    ...fake,
    host,
    known,
    asked,
    opened,
    get,
    settle,
    page: () => (get("settingsSection") as TuiSettingsSectionState).lines.join("\n"),
    /** Opens the page and settles its checks: every other environment answers. */
    open: async () => {
      host.dispatch("settings.environments");
      await settle();
      for (const { what, answer } of asked.splice(0)) answer(target(String(what)));
      await settle();
    },
    choose: async (id: string) => {
      host.dispatch("section.activate", { id });
      await settle();
    },
    fill: async (text: string) => {
      host.dispatch("section.input.submit", { text });
      await settle();
    },
  };
}

describe("the environments page", () => {
  it("asks each other environment once when it opens, and not again while it is open", async () => {
    const t = boot();
    t.host.dispatch("settings.environments");
    await t.settle();
    expect(t.asked.map(({ what }) => what)).toEqual(["beast", "attic"]);
    expect(t.page()).toMatch(/desk\s+connected · This machine/);
    expect(t.page()).toMatch(/beast\s+checking… · Remote link/);
    t.asked[0]!.answer(target("beast"));
    t.asked[1]!.refuse(new EnvironmentError("unreachable", "No answer."));
    await t.settle();
    expect(t.page()).toMatch(/beast\s+reachable · /);
    expect(t.page()).toMatch(/attic\s+offline · /);
    t.emitConnection("reconnecting");
    await t.settle();
    expect(t.page()).toMatch(/desk\s+reconnecting · /);
    expect(t.asked).toHaveLength(2);
    t.host.destroy();
  });

  it("opens on the environment in use", async () => {
    const t = boot();
    await t.open();
    expect(t.get("settingsSection").selectedId).toBe("environment-desk");
    t.host.destroy();
  });

  it("switches only once the environment signed the client in", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    expect(t.opened).toEqual([]);
    expect(t.get("status").text).toBe("Connecting to beast…");
    t.asked[0]!.answer(target("beast"));
    await t.settle();
    expect(t.opened).toEqual(["beast"]);
    t.host.destroy();
  });

  it("follows the last choice when a switch is still under way", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    await t.choose("environment-attic");
    const [first, second] = t.asked;
    second!.answer(target("attic"));
    first!.answer(target("beast"));
    await t.settle();
    expect(t.opened).toEqual(["attic"]);
    t.host.destroy();
  });

  it("does not report the failure of a switch the user replaced", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    await t.choose("environment-attic");
    t.asked[0]!.refuse(new EnvironmentError("unreachable", "beast is gone"));
    await t.settle();
    expect(t.get("status").text).toBe("Connecting to attic…");
    expect(t.page()).not.toContain("beast is gone");
    t.host.destroy();
  });

  it("drops an answer that comes after the page closed", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    t.host.dispatch("section.close");
    expect(t.get("status").text).toBe("Stopped connecting.");
    t.asked[0]!.answer(target("beast"));
    await t.settle();
    expect(t.opened).toEqual([]);
    t.host.destroy();
  });

  it("drops an answer that comes after the host was left", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    t.host.destroy();
    t.asked[0]!.answer(target("beast"));
    await t.settle();
    expect(t.opened).toEqual([]);
  });

  it("stays where it is, with the reason, when a switch fails", async () => {
    const t = boot();
    await t.open();
    await t.choose("environment-beast");
    t.asked[0]!.refuse(new EnvironmentError("revoked", "beast revoked this client's access."));
    await t.settle();
    expect(t.opened).toEqual([]);
    expect(t.get("status")).toEqual({
      kind: "error",
      text: "Could not connect to beast; still on desk.",
    });
    expect(t.page()).toMatch(/beast\s+access revoked/);
    expect(t.page()).toContain("beast revoked this client's access.");
    t.host.destroy();
  });

  it("does not leave while a commit message is being written", async () => {
    const t = boot();
    await t.open();
    t.host.state.set("git", { ...t.get("git"), commitPrompt: { text: "" } } as never);
    await t.choose("environment-beast");
    expect(t.asked).toEqual([]);
    expect(t.get("status").text).toContain("Finish or cancel the commit");
    t.host.destroy();
  });

  it("pairs with what was typed and publishes none of it", async () => {
    const t = boot([]);
    await t.open();
    await t.choose("environment-pair-link");
    expect(t.get("mode")).toBe("sectionInput");
    await t.fill("https://beast/pair#token=SECRET");
    expect(t.asked[0]!.what).toEqual({ pairingUrl: "https://beast/pair#token=SECRET" });
    const published = () =>
      JSON.stringify(["settingsSection", "status", "statusLog", "composer"].map(t.get));
    expect(published()).not.toContain("SECRET");
    t.asked[0]!.refuse(new EnvironmentError("spent", "That link was used. Ask for a new one."));
    await t.settle();
    expect(published()).not.toContain("SECRET");
    expect(t.get("status").text).toBe("Could not pair; still on desk.");
    expect(t.page()).toContain("That link was used. Ask for a new one.");

    await t.choose("environment-pair-host");
    await t.fill("beast:3780");
    expect(t.get("settingsSection").input.label).toBe("Pairing code");
    await t.fill("K7QX");
    expect(t.asked[1]!.what).toEqual({ host: "beast:3780", pairingCode: "K7QX" });
    t.asked[1]!.answer(target("beast"));
    await t.settle();
    expect(t.opened).toEqual(["beast"]);
    t.host.destroy();
  });

  it("removes a saved environment after asking, and never the one in use", async () => {
    const t = boot(["beast"]);
    await t.open();
    expect(t.page()).not.toContain("Remove desk");
    await t.choose("environment-remove-beast");
    expect(t.get("mode")).toBe("sectionConfirm");
    t.host.dispatch("section.confirm.no");
    await t.settle();
    expect(t.page()).toContain("beast");
    await t.choose("environment-remove-beast");
    t.host.dispatch("section.confirm.yes");
    await t.settle();
    expect(t.page()).not.toContain("beast");
    t.host.destroy();
  });

  it("copies the MCP address once it is known how the environment is reached", async () => {
    const copied: string[] = [];
    const t = boot(["beast"], { copyToClipboard: (text) => copied.push(text) > 0 });
    t.host.dispatch("settings.environments");
    await t.settle();
    await t.choose("environment-mcp-beast");
    expect(copied).toEqual([]);
    expect(t.get("status").text).toBe("Finding how beast is reached…");
    t.asked[0]!.answer({ ...target("beast"), origin: "http://10.0.0.5:3773" });
    await t.settle();
    expect(copied).toEqual(["http://10.0.0.5:3773/mcp"]);
    // The one in use is on the address of its connection.
    await t.choose("environment-mcp-desk");
    expect(copied[1]).toBe("https://desk/mcp");
    expect(t.page().match(/Copy this command/g)).toHaveLength(1);
    t.host.destroy();
  });

  it("copies nothing for a page that closed, and says when the terminal cannot copy", async () => {
    const copied: string[] = [];
    const t = boot(["beast"], { copyToClipboard: (text) => copied.push(text) < 0 });
    t.host.dispatch("settings.environments");
    await t.settle();
    await t.choose("environment-mcp-beast");
    t.host.dispatch("settings.environments");
    await t.settle();
    for (const { answer } of t.asked) answer(target("beast"));
    await t.settle();
    expect(copied).toEqual([]);
    await t.choose("environment-mcp-beast");
    expect(t.get("status").text).toContain("cannot copy");
    expect(t.page()).toContain("claude mcp add");
    t.host.destroy();
  });

  it("is not offered without environments to choose from", () => {
    const t = boot([], { environments: undefined as never });
    expect(t.host.dispatch("settings.environments")).toBe(false);
    t.host.destroy();
  });
});

describe("what the user has not sent", () => {
  it("is there again on return, and is not in the environment between", async () => {
    const first = boot();
    first.host.dispatch("composer.text.set", { text: "half a thought" });
    const kept = first.host.kept();
    first.host.destroy();

    const other = boot();
    expect(other.get("composer").text).toBe("");
    other.host.destroy();

    const back = boot([], { kept });
    expect(back.get("composer").text).toBe("half a thought");
    back.host.destroy();
  });

  it("includes a new thread that was being written", async () => {
    const first = boot();
    first.host.dispatch("thread.new", { projectId: project.id });
    first.host.dispatch("composer.text.set", { text: "a new idea" });
    expect(first.get("mode")).toBe("newThread");
    const kept = first.host.kept();
    first.host.destroy();

    const back = boot([], { kept });
    expect(back.get("mode")).toBe("newThread");
    expect(back.get("composer").text).toBe("a new idea");
    expect(back.get("newThread")).toMatchObject({ projectKey: `local:${project.id}` });
    back.emitShell(shell([thread() as never]));
    expect(back.get("composer").text).toBe("a new idea");
    back.host.destroy();
  });

  it("asks a new thread's machine again what it runs when the switch came before the answer", async () => {
    const elsewhere = shell(undefined, [{ ...project, machineId: "laptop" }] as never);
    let answer = (_config: never) => {};
    const client = {
      shellSnapshot: elsewhere,
      getServerConfig: (async (root?: string) =>
        root
          ? await new Promise((yes) => (answer = yes))
          : { settings: DEFAULT_SERVER_SETTINGS }) as never,
      listModels: (async () => [
        {
          instanceId: "codex",
          model: "gpt-5",
          label: "GPT-5",
          providerLabel: "Codex",
          capabilities: null,
        },
      ]) as never,
    };
    const first = boot([], {}, client);
    await first.settle();
    first.host.dispatch("thread.new", { projectId: project.id });
    first.host.dispatch("composer.text.set", { text: "a new idea" });
    first.host.dispatch("composer.modelPicker.toggle");
    await first.settle();
    first.host.dispatch("select.confirm");
    const kept = first.host.kept();
    expect(kept.composer.newDraft).toMatchObject({
      pickedModel: { model: "gpt-5" },
      providersThere: null,
    });
    first.host.destroy();

    answer = () => {};
    const back = boot([], { kept }, client);
    let sent = 0;
    back.override("createThread", async () => {
      sent += 1;
      return "t-new" as never;
    });
    await back.settle();
    back.host.dispatch("composer.submit");
    await back.settle();
    expect(back.get("status").text).toContain("Still asking");
    expect(sent).toBe(0);
    answer({ providers: [] } as never);
    await back.settle();
    back.host.dispatch("composer.submit");
    await back.settle();
    expect(sent).toBe(1);
    back.host.destroy();
  });

  /**
   * A first message on its way: `refuse` is the MC turning it down, `leave` a second
   * draft opened over it and closed.
   */
  const sending = async () => {
    const t = boot();
    let refuse = (_error: Error) => {};
    t.override("createThread", () => new Promise((_, no) => (refuse = no)));
    t.host.dispatch("thread.new", { projectId: project.id });
    t.host.dispatch("composer.text.set", { text: "a new idea" });
    t.host.dispatch("composer.submit");
    await t.settle();
    return {
      ...t,
      refuse: () => refuse(new Error("no room")),
      leave: () => {
        t.host.dispatch("thread.new", { projectId: project.id });
        t.host.dispatch("newThread.cancel");
        expect(t.get("mode")).toBe("compose");
      },
    };
  };

  it("holds the client here while a first message is sent, its draft closed too", async () => {
    const t = await sending();
    t.leave();
    await t.open();
    await t.choose("environment-beast");
    expect(t.opened).toEqual([]);
    expect(t.get("status").text).toContain("still being sent");
    t.host.destroy();
  });

  it("holds it here offline too, as the MC could not be asked about it again", async () => {
    const t = await sending();
    t.emitConnection("reconnecting");
    await t.open();
    await t.choose("environment-beast");
    expect(t.opened).toEqual([]);
    expect(t.get("status").text).toContain("still being sent");
    t.host.destroy();
  });

  for (const connection of ["connected", "reconnecting"] as const) {
    it(`holds the client here while an edited queued message is saved, ${connection}`, async () => {
      const queued = {
        ...message("queued-a", "user", "fix typo", 5),
        queued: { runId: "run-a", position: 1, held: false },
      };
      const t = boot(undefined, {}, { detail: { ...thread(), messages: [queued] } as never });
      let refuse = (_error: Error) => {};
      t.override("editQueued", () => new Promise((_, no) => (refuse = no)));
      t.host.dispatch("composer.queue.edit", { runId: "run-a" });
      t.host.dispatch("composer.text.set", { text: "fix all typos" });
      t.host.dispatch("composer.submit");
      await t.settle();
      if (connection !== "connected") t.emitConnection(connection);
      await t.open();
      await t.choose("environment-beast");
      expect(t.opened).toEqual([]);
      expect(t.get("status").text).toContain("still being sent");

      // Turned down, the edit is back in the prompt, and goes along with the drafts.
      refuse(new Error("no room"));
      await t.settle();
      expect(t.get("composer").text).toBe("fix all typos");
      await t.choose("environment-beast");
      t.asked[0]!.answer(target("beast"));
      await t.settle();
      expect(t.opened).toEqual(["beast"]);
      t.host.destroy();
    });
  }

  it("includes a first message that was turned down after its draft closed", async () => {
    const first = await sending();
    first.leave();
    first.refuse();
    await first.settle();
    const kept = first.host.kept();
    first.host.destroy();

    const back = boot([], { kept });
    expect(back.get("mode")).toBe("compose");
    back.host.dispatch("thread.new", { projectId: project.id });
    expect(back.get("composer").text).toBe("a new idea");
    back.host.destroy();
  });

  it("includes a first message on its way when the MC was lost, ready to send again", async () => {
    const first = await sending();
    first.emitConnection("reconnecting");
    const kept = first.host.kept();
    first.host.destroy();

    const back = boot([], { kept });
    let sent = 0;
    back.override("createThread", async () => {
      sent += 1;
      return "t-new" as never;
    });
    expect(back.get("composer").text).toBe("a new idea");
    back.host.dispatch("composer.submit");
    await back.settle();
    expect(sent).toBe(1);
    back.host.destroy();
  });

  it("includes the answers to a question that waits", async () => {
    const asking = {
      ...thread(),
      activities: [
        questionRequest(
          "req-1",
          [
            { id: "q1", question: "Which database?", options: ["Postgres", "SQLite"] },
            { id: "q2", question: "Which cache?", options: ["Redis", "None"] },
          ],
          1,
        ),
      ],
    } as never;
    const first = boot();
    first.emitThread(asking);
    first.host.dispatch("userInput.move", { delta: -1 });
    first.host.dispatch("userInput.submit");
    expect(first.get("userInput").question).toBe("Which cache?");
    const kept = first.host.kept();
    first.host.destroy();

    const back = boot([], { kept });
    back.emitThread(asking);
    expect(back.get("userInput").question).toBe("Which cache?");
    back.host.destroy();
  });
});
