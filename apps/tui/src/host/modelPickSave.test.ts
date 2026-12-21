// A model pick on a thread whose MC keeps selection revisions is saved when it is made
// (`thread.model-selection.set` against the revision it was picked on). These tests hold
// each save's answer back, as a slow link (LAN, Tailscale) does, so a second pick or a
// send is made while the first save is on its way.
import { describe, expect, it } from "bun:test";

import {
  ProviderInstanceId,
  type ModelSelection,
  type OrchestrationThread,
} from "@hal-c2/contracts";

import { fakeClient, PROVIDERS, thread, withSelection } from "../../features/support/fakeClient.ts";
import { createHost } from "./host.ts";

const NOW = "2026-07-14T00:00:00.000Z";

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
   * or fails as a dropped link does.
   */
  readonly answer: (outcome?: "answered" | "failed") => Promise<void>;
}

/** A mode change the fake MC has been asked for and not yet answered. */
interface HeldMode {
  /** Moves the thread on one revision and says so, or fails as a dropped link does. */
  readonly answer: (outcome?: "moved" | "failed") => Promise<void>;
}

function boot() {
  const fake = fakeClient({ detail: thread(), providers: PROVIDERS as never });
  const held: HeldSave[] = [];
  const heldModes: HeldMode[] = [];
  /** The thread as the MC holds it, which the client may not have heard yet. */
  let mc = thread();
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
  // The MC refuses a message whose base the thread has moved past.
  fake.override("sendReply", async (_detail, _text, _images, _selection, _contexts, base) => {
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
  });
  fake.override("setThreadModel", (_threadId, selection, base) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    held.push({
      selection,
      base,
      answer: async (outcome = "answered") => {
        if (outcome === "failed") reject(new Error("connection lost"));
        else if (base !== undefined && base !== mc.selectionRevision) {
          const message = "This thread changed elsewhere. Check it and send again.";
          reject(
            Object.assign(new Error(message), {
              cause: {
                message,
                detail: {
                  code: "selection-stale",
                  selectionRevision: mc.selectionRevision,
                  modelSelection: mc.modelSelection,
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
  const pickEffort = async (value: string) => {
    host.dispatch("composer.option.set", { id: "reasoningEffort", value });
    await tick();
  };
  return {
    ...fake,
    host,
    held,
    heldModes,
    composer,
    status,
    pick,
    pickEffort,
    /** The MC's thread reaches the client. */
    deliver: async () => {
      fake.emitThread(mc);
      await tick();
    },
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
    expect(t.status()).toMatchObject({ kind: "success", text: "Reply sent." });
    t.host.destroy();
  });
});
