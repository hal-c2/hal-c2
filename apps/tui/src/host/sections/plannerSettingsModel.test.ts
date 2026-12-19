import { describe, expect, test } from "bun:test";
import {
  COUNT_REFUSAL,
  countOf,
  plannerSettings,
  type Actions,
  type SettingsPort,
  type SettingsRead,
} from "./plannerSettingsModel.ts";

const deferred = <T>() => {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((a, b) => {
    resolve = a;
    reject = b;
  });
  return { promise, resolve, reject };
};
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

const PLUGIN: Actions = {
  reschedule: {
    label: "Reschedule",
    scope: "item",
    kind: "action",
    apply: "propose",
    prompt: "plugin prompt",
  },
  feedback: {
    label: "Give feedback",
    scope: "item",
    kind: "action",
    apply: "propose",
    prompt: "feedback",
  },
};
const stored = (actions: Actions): SettingsRead => ({
  settings: { concurrency: "2" },
  actions,
  defaultActions: PLUGIN,
});

/** A port whose answers the test releases itself, so the order is the test's. */
function world(start: Actions = PLUGIN) {
  const reads: Array<ReturnType<typeof deferred<SettingsRead>>> = [];
  const actionSaves: Array<{ input: unknown; answer: ReturnType<typeof deferred<unknown>> }> = [];
  const port: SettingsPort = {
    readSettings: () => {
      const answer = deferred<SettingsRead>();
      reads.push(answer);
      return answer.promise;
    },
    saveActions: (input) => {
      const answer = deferred<unknown>();
      actionSaves.push({ input, answer });
      return answer.promise;
    },
    saveSettings: async () => ({}),
  };
  const model = plannerSettings(port);
  return {
    model,
    reads,
    actionSaves,
    async open() {
      const loading = model.load();
      reads[0]!.resolve(stored(start));
      await loading;
    },
    /** Answers the next save of actions and lets the read-back it starts begin. */
    async answerSave() {
      actionSaves.at(-1)!.answer.resolve({});
      await tick();
    },
    readBack(actions: Actions) {
      reads.at(-1)!.resolve(stored(actions));
      return tick();
    },
  };
}
const prompt = (model: ReturnType<typeof plannerSettings>, id: string) =>
  model.values.actions?.[id]?.prompt;

describe("planner settings save and read-back", () => {
  test("changing a prompt and resetting another saves the first as changed and the second as the plugin's", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "prompt", "mine");
    w.model.setAction("feedback", "prompt", "edited");
    w.model.resetPrompt("feedback");
    void w.model.save();
    expect(w.actionSaves[0]!.input).toEqual({
      actions: {
        reschedule: { prompt: "mine" },
        feedback: { ...PLUGIN.feedback, builtin: true, overrides: [] },
      },
      reset: ["feedback"],
    });
  });

  test("a label save keeps the prompt the canvas changed since the settings were read", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "label", "Move it");
    void w.model.save();
    // Only the label is sent, so the canvas's prompt is not overwritten.
    expect(w.actionSaves[0]!.input).toEqual({
      actions: { reschedule: { label: "Move it" } },
      reset: [],
    });
    await w.answerSave();
    await w.readBack({
      ...PLUGIN,
      reschedule: { ...PLUGIN.reschedule!, label: "Move it", prompt: "canvas" },
    });
    expect(w.model.values.actions?.reschedule).toMatchObject({
      label: "Move it",
      prompt: "canvas",
    });
    expect(w.model.dirty).toBe(false);
  });

  test("a label changed again while its save is read back saves again keeping the canvas prompt", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "label", "Move it");
    void w.model.save();
    await w.answerSave();
    w.model.setAction("reschedule", "label", "Move it later");
    await w.readBack({
      ...PLUGIN,
      reschedule: { ...PLUGIN.reschedule!, label: "Move it", prompt: "canvas" },
    });
    expect(w.model.values.actions?.reschedule).toMatchObject({
      label: "Move it later",
      prompt: "canvas",
    });
    void w.model.save();
    expect(w.actionSaves[1]!.input).toEqual({
      actions: { reschedule: { label: "Move it later" } },
      reset: [],
    });
  });

  test("a reset made while the save is answered is kept for the next save", async () => {
    const w = world();
    await w.open();
    w.model.resetPrompt("reschedule");
    w.model.setAction("reschedule", "prompt", "mine");
    void w.model.save();
    expect(w.actionSaves[0]!.input).toMatchObject({ reset: ["reschedule"] });
    w.model.resetPrompt("reschedule");
    await w.answerSave();
    await w.readBack({ ...PLUGIN, reschedule: { ...PLUGIN.reschedule!, prompt: "mine" } });
    expect(w.model.resets).toEqual(["reschedule"]);
    void w.model.save();
    expect(w.actionSaves[1]!.input).toMatchObject({ reset: ["reschedule"] });
  });

  test("a change made while the save is read back stays, left to save", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "prompt", "first");
    void w.model.save();
    await w.answerSave();
    w.model.setAction("reschedule", "prompt", "second");
    await w.readBack({ ...PLUGIN, reschedule: { ...PLUGIN.reschedule!, prompt: "first" } });
    expect(prompt(w.model, "reschedule")).toBe("second");
    expect(w.model.dirty).toBe(true);
  });

  test("a save asked for before the last is read back waits, and the undone prompt is left to save", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "prompt", "first");
    void w.model.save();
    await w.answerSave();
    w.model.setAction("reschedule", "prompt", "plugin prompt");
    await w.model.save();
    expect(w.actionSaves).toHaveLength(1);
    await w.readBack({ ...PLUGIN, reschedule: { ...PLUGIN.reschedule!, prompt: "first" } });
    expect(prompt(w.model, "reschedule")).toBe("plugin prompt");
    expect(w.model.dirty).toBe(true);
  });

  test("a save whose read-back fails is what the next save starts from", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "prompt", "first");
    void w.model.save();
    await w.answerSave();
    w.model.setAction("reschedule", "prompt", "plugin prompt");
    w.reads.at(-1)!.reject(new Error("offline"));
    await tick();
    expect(w.model.problem).toBe("offline");
    expect(prompt(w.model, "reschedule")).toBe("plugin prompt");
    expect(w.model.dirty).toBe(true);
    void w.model.save();
    expect(w.actionSaves[1]!.input).toEqual({
      actions: { reschedule: { prompt: "plugin prompt" } },
      reset: [],
    });
  });

  test("a refused save of actions keeps the resets it sent", async () => {
    const w = world();
    await w.open();
    w.model.resetPrompt("reschedule");
    void w.model.save();
    w.actionSaves[0]!.answer.reject(new Error("no"));
    await tick();
    expect(w.model.refusal).toBe("no");
    expect(w.model.resets).toEqual(["reschedule"]);
    expect(w.model.saving).toBe(false);
  });

  test("a read answered after a later one began is dropped", async () => {
    const w = world();
    const first = w.model.load();
    const second = w.model.load();
    w.reads[1]!.resolve(
      stored({ ...PLUGIN, reschedule: { ...PLUGIN.reschedule!, prompt: "new" } }),
    );
    await second;
    w.reads[0]!.resolve(stored(PLUGIN));
    await first;
    expect(prompt(w.model, "reschedule")).toBe("new");
  });
});

describe("planner settings counts", () => {
  test("a count is a whole number of at least 1", () => {
    expect(countOf("0")).toBeNull();
    expect(countOf("")).toBeNull();
    expect(countOf("1.5")).toBeNull();
    expect(countOf(" 3 ")).toBe(3);
  });

  test("nothing is saved while a count reads what it cannot be", async () => {
    const w = world();
    await w.open();
    w.model.setAction("reschedule", "prompt", "mine");
    w.model.set("concurrency", "");
    await w.model.save();
    expect(w.actionSaves).toHaveLength(0);
    expect(w.model.refusal).toBe(COUNT_REFUSAL);
  });
});

describe("the board's date fields", () => {
  test("a late answer for a board the user moved off is dropped", async () => {
    const asked: Array<{
      board: string;
      answer: ReturnType<typeof deferred<{ dateFields: string[] }>>;
    }> = [];
    const model = plannerSettings({
      readSettings: async () => ({ settings: { board: "acme/3" }, actions: {} }),
      saveActions: async () => ({}),
      saveSettings: async () => ({}),
      boardFields: (board) => {
        const answer = deferred<{ dateFields: string[] }>();
        asked.push({ board, answer });
        return answer.promise;
      },
    });
    await model.load();
    model.set("board", "acme/4");
    expect(asked.map((each) => each.board)).toEqual(["acme/3", "acme/4"]);
    asked[1]!.answer.resolve({ dateFields: ["Ends"] });
    await tick();
    asked[0]!.answer.resolve({ dateFields: ["Begins"] });
    await tick();
    expect(model.dateFields).toEqual(["Ends"]);
  });

  test("an unreadable board says why and leaves the fields to be typed", async () => {
    const model = plannerSettings({
      readSettings: async () => ({ settings: { board: "acme/9" }, actions: {} }),
      saveActions: async () => ({}),
      saveSettings: async () => ({}),
      boardFields: async () => {
        throw new Error("acme/9 was not found.");
      },
    });
    await model.load();
    await tick();
    expect(model.dateFields).toEqual([]);
    expect(model.dateFieldsProblem).toBe("acme/9 was not found.");
  });
});
