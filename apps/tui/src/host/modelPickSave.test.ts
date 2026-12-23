// A model pick on a thread whose MC keeps selection revisions is saved when it is made
// (`thread.model-selection.set` against the revision it was picked on). These tests hold
// each save's answer back, as a slow link (LAN, Tailscale) does, so a second pick or a
// send is made while the first save is on its way.
import { describe, expect, it } from "bun:test";

import {
  DEFAULT_SERVER_SETTINGS,
  ProviderInstanceId,
  type ModelSelection,
  type OrchestrationThread,
} from "@hal-c2/contracts";

import { fakeClient, PROVIDERS, thread, withSelection } from "../../features/support/fakeClient.ts";
import { createHost } from "./host.ts";

const NOW = "2026-07-14T00:00:00.000Z";

/** The thread with the agent's question waiting for an answer. */
const asking = (): OrchestrationThread =>
  ({
    ...thread(),
    activities: [
      {
        id: "q-activity",
        tone: "info",
        kind: "user-input.requested",
        summary: "user-input.requested",
        payload: {
          requestId: "r1",
          questions: [
            {
              id: "q1",
              header: "Database",
              question: "Which driver?",
              options: [
                { label: "Postgres", description: "pg" },
                { label: "SQLite", description: "sqlite" },
              ],
              multiSelect: false,
            },
          ],
        },
        turnId: null,
        sequence: 1,
        createdAt: "2026-07-13T00:00:01.000Z",
      },
    ],
  }) as unknown as OrchestrationThread;

/** Lets every answered promise run its handlers. */
const tick = async () => {
  for (let round = 0; round < 10; round++) await new Promise((resolve) => setImmediate(resolve));
};

/** A save the fake MC has been asked for and not yet answered. */
interface HeldSave {
  readonly selection: ModelSelection;
  readonly base: number | undefined;
  /**
   * Answers as the MC does: refuses a stale base, else moves the thread on one revision;
   * or fails as a dropped link does. `asOf` is the thread the MC judged the save on, when
   * its answer is slow to arrive.
   */
  readonly answer: (outcome?: "answered" | "failed", asOf?: OrchestrationThread) => Promise<void>;
}

/** A message the fake MC has been asked to take and not yet answered. */
interface HeldSend {
  readonly answer: () => Promise<void>;
}

/** A mode change the fake MC has been asked for and not yet answered. */
interface HeldMode {
  /** Moves the thread on one revision and says so, or fails as a dropped link does. */
  readonly answer: (outcome?: "moved" | "failed") => Promise<void>;
}

function boot(
  start: OrchestrationThread = thread(),
  providers = PROVIDERS,
  { holdSends = false } = {},
) {
  const fake = fakeClient({
    detail: start,
    providers: providers as never,
    getServerConfig: async () => ({ settings: DEFAULT_SERVER_SETTINGS, providers }) as never,
  });
  const held: HeldSave[] = [];
  const heldModes: HeldMode[] = [];
  const heldSends: HeldSend[] = [];
  /** The thread as the MC holds it, which the client may not have heard yet. */
  let mc = start;
  fake.override("setInteractionMode", (_threadId, interactionMode) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    heldModes.push({
      answer: async (outcome = "moved") => {
        if (outcome === "failed") reject(new Error("connection lost"));
        else {
          mc = withSelection(mc, { interactionMode } as Partial<OrchestrationThread>);
          resolve(mc.selectionRevision);
        }
        await tick();
      },
    });
    return promise;
  });
  // The MC refuses a message whose base the thread has moved past; one whose pick is not
  // what the thread runs moves it on, and says to which revision.
  const takeMessage = (selection: ModelSelection | undefined, base: number | undefined) => {
    if (base !== undefined && base !== mc.selectionRevision) {
      const message = "This thread changed elsewhere. Check it and send again.";
      throw Object.assign(new Error(message), {
        cause: {
          message,
          detail: {
            code: "selection-stale",
            selectionRevision: mc.selectionRevision,
            modelSelection: mc.modelSelection,
          },
        },
      });
    }
    if (!selection || Bun.deepEquals(selection, mc.modelSelection)) return undefined;
    mc = withSelection(mc, { modelSelection: selection } as Partial<OrchestrationThread>);
    return mc.selectionRevision;
  };
  fake.override("sendReply", (_detail, _text, _images, selection, _contexts, base) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    const answer = async () => {
      try {
        resolve(takeMessage(selection, base));
      } catch (error) {
        reject(error);
      }
      await tick();
    };
    if (holdSends) heldSends.push({ answer });
    else void answer();
    return promise;
  });
  fake.override("setThreadModel", (_threadId, selection, base) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    held.push({
      selection,
      base,
      answer: async (outcome = "answered", asOf = mc) => {
        if (outcome === "failed") reject(new Error("connection lost"));
        else if (base !== undefined && base !== asOf.selectionRevision) {
          const message = "This thread changed elsewhere. Check it and send again.";
          reject(
            Object.assign(new Error(message), {
              cause: {
                message,
                detail: {
                  code: "selection-stale",
                  selectionRevision: asOf.selectionRevision,
                  modelSelection: asOf.modelSelection,
                },
              },
            }),
          );
        } else {
          mc = withSelection(mc, { modelSelection: selection } as Partial<OrchestrationThread>);
          // The reply beats the thread's update, which the test sends when it wants.
          resolve(mc.selectionRevision);
        }
        await tick();
      },
    });
    return promise;
  });
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => NOW,
  });
  fake.connect();
  const composer = () =>
    host.state.get("composer") as { selectedModel: string | null; effort: string | null };
  const status = () => host.state.get("status") as { kind: string; text: string };
  const pick = async (model: string) => {
    host.dispatch("composer.model.select", { instanceId: "codex", model });
    await tick();
  };
  const send = async () => {
    host.dispatch("composer.text.set", { text: "go" });
    host.dispatch("composer.submit");
    await tick();
  };
  const sends = () => fake.calls.filter((call) => call.method === "sendReply");
  const pickEffort = async (value: string) => {
    host.dispatch("composer.option.set", { id: "reasoningEffort", value });
    await tick();
  };
  return {
    ...fake,
    host,
    held,
    heldModes,
    heldSends,
    composer,
    status,
    pick,
    pickEffort,
    send,
    sends,
    /** The MC's thread reaches the client. */
    deliver: async () => {
      fake.emitThread(mc);
      await tick();
    },
    /** The thread as the MC holds it now. */
    mcThread: () => mc,
    /** Another client changes the thread on the MC; this client has not heard yet. */
    elsewhere: (modelSelection: ModelSelection) => {
      mc = withSelection(mc, { modelSelection } as Partial<OrchestrationThread>);
    },
  };
}

describe("saving a model pick on a thread", () => {
  it("saves a pick made while the last is on its way against the revision that save made", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    // One save at a time: the second pick waits for the first's answer.
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([["gpt-5-codex", 0]]);

    await t.held[0]!.answer();
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([
      ["gpt-5-codex", 0],
      ["gpt-5-codex", 1],
    ]);
    expect(t.held[1]!.selection.options).toEqual([{ id: "reasoningEffort", value: "low" }]);
    await t.held[1]!.answer();
    expect(t.status().kind).not.toBe("warning");
    expect(t.composer()).toMatchObject({ selectedModel: "gpt-5-codex", effort: "low" });

    await t.deliver();
    expect(t.composer()).toMatchObject({ selectedModel: "gpt-5-codex", effort: "low" });
    t.host.destroy();
  });

  it("sends only the latest of several picks made while a save is on its way", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    await t.pick("gpt-5");
    await t.pick("gpt-5-codex");
    await t.held[0]!.answer();
    await t.held[1]!.answer();
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([
      ["gpt-5-codex", 0],
      ["gpt-5-codex", 1],
    ]);
    expect(t.status().kind).not.toBe("warning");
    t.host.destroy();
  });

  it("sends a message picked while its save is on its way against the revision the save made", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    t.host.dispatch("composer.text.set", { text: "go" });
    t.host.dispatch("composer.submit");
    await tick();
    expect(t.calls.filter((call) => call.method === "sendReply")).toHaveLength(0);

    await t.held[0]!.answer();
    const sent = t.calls.filter((call) => call.method === "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(sent[0]!.args[5]).toBe(1);
    t.host.destroy();
  });

  it("drops a pick the thread moved past elsewhere, and says so", async () => {
    const t = boot();
    t.elsewhere({
      instanceId: ProviderInstanceId.make("codex"),
      model: "gpt-5",
      options: [{ id: "reasoningEffort", value: "low" }],
    });
    await t.pick("gpt-5-codex");
    expect(t.composer().selectedModel).toBe("gpt-5-codex");
    await t.held[0]!.answer();

    expect(t.held).toHaveLength(1);
    expect(t.status()).toMatchObject({ kind: "warning" });
    expect(t.status().text).toContain("elsewhere");
    expect(t.composer().selectedModel).toBe("gpt-5");
    t.host.destroy();
  });

  it("keeps a pick whose save failed for another reason, and the send carries it", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    await t.held[0]!.answer("failed");
    expect(t.status()).toMatchObject({ kind: "error" });
    expect(t.status().text).toContain("model change failed");
    expect(t.composer().selectedModel).toBe("gpt-5-codex");

    t.host.dispatch("composer.text.set", { text: "go" });
    t.host.dispatch("composer.submit");
    await tick();
    const sent = t.calls.filter((call) => call.method === "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(sent[0]!.args[5]).toBe(0);
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });

  it("sends a message picked while a mode change is on its way against the revision it made", async () => {
    const t = boot();
    t.host.dispatch("composer.interactionMode.set", { mode: "plan" });
    await tick();
    await t.pick("gpt-5-codex");
    t.host.dispatch("composer.text.set", { text: "go" });
    t.host.dispatch("composer.submit");
    await tick();
    expect(t.held).toHaveLength(0);
    expect(t.calls.filter((call) => call.method === "sendReply")).toHaveLength(0);

    // The mode change moves the thread to 1; the pick is saved on it, moving it to 2.
    await t.heldModes[0]!.answer();
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([["gpt-5-codex", 1]]);
    expect(t.calls.filter((call) => call.method === "sendReply")).toHaveLength(0);
    await t.held[0]!.answer();

    const sent = t.calls.filter((call) => call.method === "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(sent[0]!.args[5]).toBe(2);
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });

  it("still sends a message once a mode change on its way fails", async () => {
    const t = boot();
    t.host.dispatch("composer.interactionMode.set", { mode: "plan" });
    await tick();
    await t.pick("gpt-5-codex");
    t.host.dispatch("composer.text.set", { text: "go" });
    t.host.dispatch("composer.submit");
    await tick();
    expect(t.calls.filter((call) => call.method === "sendReply")).toHaveLength(0);

    await t.heldModes[0]!.answer("failed");
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([["gpt-5-codex", 0]]);
    await t.held[0]!.answer();

    const sent = t.calls.filter((call) => call.method === "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(sent[0]!.args[5]).toBe(1);
    // The mode change that failed while the send waited still says so.
    expect(t.status().kind).toBe("error");
    expect(t.status().text).toStartWith("Reply sent. mode change failed:");
    t.host.destroy();
  });

  it("sends a message with the pick it was submitted with, and saves a later pick after it", async () => {
    const t = boot();
    t.host.dispatch("composer.interactionMode.set", { mode: "plan" });
    await tick();
    await t.pick("gpt-5-codex");
    t.host.dispatch("composer.text.set", { text: "go" });
    t.host.dispatch("composer.submit");
    await tick();
    // Picked while the message waits on the mode change: not saved under it.
    await t.pickEffort("low");
    expect(t.held).toHaveLength(0);
    expect(t.calls.filter((call) => call.method === "sendReply")).toHaveLength(0);

    // The mode change moves the thread to 1; the message goes with its own pick on it,
    // moving the thread to 2, and the later pick is saved on that.
    await t.heldModes[0]!.answer();
    const sent = t.calls.filter((call) => call.method === "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[3]).toMatchObject({ model: "gpt-5-codex" });
    expect(sent[0]!.args[3]).not.toMatchObject({
      options: [{ id: "reasoningEffort", value: "low" }],
    });
    expect(sent[0]!.args[5]).toBe(1);
    expect(t.held.map((save) => [save.selection.model, save.base])).toEqual([["gpt-5-codex", 2]]);
    expect(t.held[0]!.selection.options).toEqual([{ id: "reasoningEffort", value: "low" }]);
    await t.held[0]!.answer();
    expect(t.status().kind).not.toBe("warning");
    expect(t.composer()).toMatchObject({ selectedModel: "gpt-5-codex", effort: "low" });
    t.host.destroy();
  });

  it("answers the agent's question once a pick made just before is saved", async () => {
    const t = boot(asking());
    await t.pick("gpt-5-codex");
    t.host.dispatch("userInput.submit");
    await tick();
    expect(t.calls.filter((call) => call.method === "respondUserInput")).toHaveLength(0);

    await t.held[0]!.answer();
    const answered = t.calls.filter((call) => call.method === "respondUserInput");
    expect(answered).toHaveLength(1);
    expect(answered[0]!.args[1]).toBe("r1");
    expect(t.status()).toMatchObject({ kind: "success", text: "Answer sent." });
    t.host.destroy();
  });

  it("answers the question when the pick it waited on fails, and still says so", async () => {
    const t = boot(asking());
    await t.pick("gpt-5-codex");
    t.host.dispatch("userInput.submit");
    await tick();

    await t.held[0]!.answer("failed");
    expect(t.calls.filter((call) => call.method === "respondUserInput")).toHaveLength(1);
    expect(t.status().kind).toBe("error");
    expect(t.status().text).toContain("Answer sent.");
    expect(t.status().text).toContain("model change failed");
    t.host.destroy();
  });

  it("says a pick reaches a running Claude turn, and the next turn elsewhere", async () => {
    const claude = PROVIDERS.map((provider) =>
      provider.instanceId === "claude" ? { ...provider, driver: "claudeAgent" } : provider,
    ) as typeof PROVIDERS;
    const running = {
      ...thread(),
      session: { status: "running" },
      modelSelection: { instanceId: "claude", model: "opus" },
    } as unknown as OrchestrationThread;
    const t = boot(running, claude);
    t.host.dispatch("composer.model.select", { instanceId: "claude", model: "opus" });
    await tick();
    expect(t.status().text).toBe("Model → opus (now if Claude can switch live, else next turn)");
    // Another account cannot join the running turn.
    await t.pick("gpt-5-codex");
    expect(t.status().text).toBe("Model → gpt-5-codex (next turn)");
    t.host.destroy();
  });
});

const selection = (model: string, effort?: string): ModelSelection => ({
  instanceId: ProviderInstanceId.make("codex"),
  model,
  ...(effort ? { options: [{ id: "reasoningEffort", value: effort }] } : {}),
});

/** What the composer shows, as the MC would hold it. */
const shown = (t: ReturnType<typeof boot>) => t.composer().selectedModel;

// A refusal names what the thread runs. When that is what the user has picked by then,
// the pick stays, from the revision the refusal names, whichever command was refused.
describe("a refusal that names the newer pick", () => {
  /** Another client runs the thread on what this client's composer then holds. */
  const elsewhereRunsThePick = (t: ReturnType<typeof boot>) =>
    t.elsewhere(selection("gpt-5-codex", "low"));

  it("keeps a pick made before the other change showed, when an older save is refused", async () => {
    const t = boot();
    await t.pick("gpt-5");
    await t.pickEffort("low");
    // Picked on the row this client has, while the first save is on its way.
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    t.elsewhere(selection("gpt-5", "high"));
    await t.deliver();
    elsewhereRunsThePick(t);

    await t.held[0]!.answer();
    expect(shown(t)).toBe("gpt-5-codex");
    expect(t.status().kind).not.toBe("warning");
    // It goes on from the revision the refusal named, and the send carries it.
    await t.held[1]!.answer();
    expect(t.held[1]!.base).toBe(2);
    await t.send();
    expect(t.sends().map((call) => [call.args[3], call.args[5]])).toEqual([
      [selection("gpt-5-codex", "low"), 3],
    ]);
    t.host.destroy();
  });

  it("keeps a pick made after the other change showed, when its own save is refused", async () => {
    const t = boot();
    await t.pick("gpt-5");
    t.elsewhere(selection("gpt-5", "high"));
    await t.deliver();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    elsewhereRunsThePick(t);

    await t.held[0]!.answer();
    await t.held[1]!.answer();
    expect(t.held[1]!.base).toBe(2);
    expect(shown(t)).toBe("gpt-5-codex");
    expect(t.status().kind).not.toBe("warning");

    // The row catches up, and a later change made elsewhere still replaces the pick.
    await t.deliver();
    expect(shown(t)).toBe("gpt-5-codex");
    t.elsewhere(selection("gpt-5", "high"));
    await t.deliver();
    expect(shown(t)).toBe("gpt-5");
    t.host.destroy();
  });

  it("sends a waiting message against the revision a refused save named", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    await t.send();
    t.elsewhere(selection("gpt-5-codex", "low"));
    await t.held[0]!.answer();
    // The save of the effort pick, waiting behind the first, goes on the named revision.
    await t.held[1]?.answer();

    expect(t.sends().map((call) => [call.args[3], call.args[5]])).toEqual([
      [selection("gpt-5-codex", "low"), 2],
    ]);
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });

  it("keeps a newer pick when a send of the older one is refused", async () => {
    const t = boot(thread(), PROVIDERS, { holdSends: true });
    await t.pick("gpt-5");
    await t.pickEffort("high");
    await t.held[0]!.answer();
    await t.held[1]?.answer();
    await t.deliver();
    await t.send();
    t.elsewhere(selection("gpt-5", "low"));
    await t.deliver();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    t.elsewhere(selection("gpt-5-codex", "low"));

    await t.heldSends[0]!.answer();
    expect(shown(t)).toBe("gpt-5-codex");
    expect(t.status().text).toContain("Check it and send again.");
    await t.held.at(-1)!.answer();
    expect(shown(t)).toBe("gpt-5-codex");
    await t.send();
    await t.heldSends[1]!.answer();
    expect(t.sends()[1]!.args[3]).toMatchObject(selection("gpt-5-codex", "low"));
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });

  it("keeps the sent pick when the refused send names it, and sends it again", async () => {
    const t = boot(thread(), PROVIDERS, { holdSends: true });
    await t.pick("gpt-5-codex");
    await t.held[0]!.answer();
    await t.send();
    // Another client moves the thread away and back to the model being sent.
    t.elsewhere(selection("gpt-5", "high"));
    const picked = t.sends()[0]!.args[3] as ModelSelection;
    t.elsewhere(picked);

    await t.heldSends[0]!.answer();
    expect(shown(t)).toBe("gpt-5-codex");
    await t.send();
    await t.heldSends[1]!.answer();
    expect(t.sends()[1]!.args[3]).toEqual(picked);
    expect(t.sends()[1]!.args[5]).toBe(3);
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });

  it("leaves a pick made on a later row than the refusal names", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    t.elsewhere(selection("gpt-5-codex", "low"));
    const judged = t.mcThread();
    t.elsewhere(selection("gpt-5", "high"));
    await t.deliver();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");

    // The first save's answer arrives late, naming the revision before the newer pick's.
    await t.held[0]!.answer("answered", judged);
    expect(shown(t)).toBe("gpt-5-codex");
    expect(t.held[1]!.base).toBe(2);
    await t.held[1]!.answer();
    expect(t.status().kind).not.toBe("warning");
    expect(shown(t)).toBe("gpt-5-codex");
    t.host.destroy();
  });

  it("drops a pick the refusal names with other options, and says so", async () => {
    const t = boot();
    await t.pick("gpt-5-codex");
    await t.pickEffort("low");
    t.elsewhere(selection("gpt-5-codex", "high"));
    await t.held[0]!.answer();
    await t.held[1]!.answer();

    expect(t.status()).toMatchObject({ kind: "warning" });
    expect(t.status().text).toContain("Pick again.");
    t.host.destroy();
  });
});
