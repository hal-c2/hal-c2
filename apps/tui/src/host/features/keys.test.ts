// The keys the user saved on another client, through the real host and shell: what a press
// does, and what help, the hints, the palette and the reference call it.
import { afterEach, describe, expect, it } from "bun:test";

import type { SavedKeybindingRule } from "@hal-c2/contracts";

import { project, shell } from "../../../features/support/fakeClient.ts";
import { boot, pressKey, settle, useClient, type World } from "../../../features/support/world.ts";
import { KEYMAP_LAYERS } from "../../keymap.ts";

const worlds: World[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
});

const rule = (key: string, command: string, when?: string) =>
  ({ key, command, ...(when === undefined ? {} : { when }) }) as SavedKeybindingRule;

/** A value of the host's state without what follows its changes. */
const drawn = (value: unknown) => JSON.parse(JSON.stringify(value)) as unknown;

async function open(
  rules: ReadonlyArray<SavedKeybindingRule> = [],
  setUp: (ctx: World) => void = () => {},
) {
  const ctx: World = { tags: [], cleanups: [], kittyKeyboard: true, connectOnBoot: true };
  worlds.push(ctx);
  useClient(ctx);
  const mc = ctx.fake!.settings;
  mc.keybindingRules = rules;
  setUp(ctx);
  await boot(ctx);
  await settle(ctx);
  const state = <T>(key: string) => ctx.host!.state.get(key) as T;
  return {
    ctx,
    mc,
    state,
    /** The rules as they are on the MC now, told as it tells every client. */
    save: async (next: ReadonlyArray<SavedKeybindingRule>) => {
      mc.keybindingRules = next;
      mc.emitKeybindings();
      await settle(ctx);
    },
    /** The actions a press runs with the prompt focused. */
    press: async (key: string) => {
      ctx.dispatched!.length = 0;
      await pressKey(ctx, key);
      await settle(ctx);
      const ran = ctx.dispatched!.map((entry) => entry.action);
      if (state("mode") !== "compose") {
        await pressKey(ctx, "Esc");
        await settle(ctx);
      }
      expect(state<string>("mode")).toBe("compose");
      return ran;
    },
  };
}

describe("shortcuts saved on another client", () => {
  it("apply, change and go at once, and the built-in key comes back", async () => {
    const { press, save } = await open();
    expect(await press("Ctrl+N")).toContain("thread.new");
    await save([rule("ctrl+shift+y", "chat.new")]);
    expect(await press("Ctrl+Shift+Y")).toContain("thread.new");
    expect(await press("Ctrl+N")).not.toContain("thread.new");
    await save([rule("ctrl+shift+u", "chat.new")]);
    expect(await press("Ctrl+Shift+U")).toContain("thread.new");
    expect(await press("Ctrl+Shift+Y")).not.toContain("thread.new");
    await save([]);
    expect(await press("Ctrl+N")).toContain("thread.new");
    expect(await press("Ctrl+Shift+U")).not.toContain("thread.new");
  });

  it("leave nothing of the earlier ones when the MC tells other ones on a reconnection", async () => {
    const { save, state } = await open([
      rule("ctrl+shift+y", "chat.new"),
      rule("ctrl+shift+u", "terminal.toggle"),
    ]);
    const layers = () => state<{ layers: unknown }>("keybindings").layers;
    expect(layers()).not.toEqual(KEYMAP_LAYERS);
    const before = layers();
    await save([rule("ctrl+shift+y", "chat.new"), rule("ctrl+shift+u", "terminal.toggle")]);
    // The same again draws nothing anew.
    expect(layers()).toBe(before);
    await save([]);
    expect(layers()).toEqual(KEYMAP_LAYERS);
  });

  it("are the key that help, the hints, the palette and the reference show", async () => {
    const { ctx, state, save } = await open([rule("ctrl+shift+y", "chat.new")]);
    const shown = async () => {
      ctx.host!.dispatch("help.open");
      await settle(ctx);
      const help = state<{ options: Array<{ label: string; description: string }> }>("select")
        .options.filter((option) => option.description === "New thread")
        .map((option) => option.label);
      await pressKey(ctx, "Esc");
      ctx.host!.dispatch("palette.open");
      await settle(ctx);
      const palette = state<{ commands: Array<{ id: string; hint: string }> }>(
        "palette",
      ).commands.find((command) => command.id === "new")!.hint;
      await pressKey(ctx, "Esc");
      await settle(ctx);
      const { groups } = state<{
        groups: Array<{ title: string; bindings: Array<{ keys: string; description: string }> }>;
      }>("keybindings");
      const reference = groups.map((group) => [
        group.title,
        group.bindings.flatMap((each) => (each.description === "New thread" ? [each.keys] : [])),
      ]);
      return { help, palette, reference: reference.filter(([, keys]) => keys!.length > 0) };
    };
    expect(await shown()).toEqual({
      help: ["Ctrl+Shift+Y"],
      palette: "^⇧Y",
      reference: [
        ["Global", ["^⇧Y"]],
        ["Saved shortcuts", ["Ctrl+Shift+Y"]],
      ],
    });
    await save([]);
    expect(await shown()).toEqual({
      help: ["Ctrl+N"],
      palette: "^N",
      reference: [["Global", ["^N"]]],
    });
  });

  it("give way to the user's keymap.json", async () => {
    const { press } = await open([rule("ctrl+shift+y", "chat.new")], (ctx) => {
      const keymap = { "ctrl+shift+y": "palette.open" };
      ctx.qml = { keymap };
      ctx.hostOptions = { keymapOverrides: keymap };
    });
    expect(await press("Ctrl+Shift+Y")).toContain("palette.open");
    expect(await press("Ctrl+N")).toContain("thread.new");
  });
});

describe("a shortcut of a project action", () => {
  it("keeps its key beside a saved rule for the same one, in the project that has it", async () => {
    const { ctx, press, state, save } = await open([], (world) => {
      world.fake!.settings.resolvedKeybindings = [
        {
          command: "script.test.run",
          shortcut: {
            key: "y",
            ctrlKey: true,
            shiftKey: true,
            altKey: false,
            metaKey: false,
            modKey: false,
          },
        },
      ];
    });
    expect(drawn(state("projectActionKeys"))).toEqual({
      "ctrl+shift+y": "project.action.run.test",
    });
    // The open thread's project has no such action, so the key goes on to the saved rule.
    await save([rule("ctrl+shift+y", "chat.new")]);
    expect(await press("Ctrl+Shift+Y")).toContain("thread.new");
    const test = { id: "test", name: "Test", command: "bun test", icon: "test" };
    ctx.fake!.emitShell(shell(undefined, [{ ...project, scripts: [test] }] as never));
    await settle(ctx);
    ctx.dispatched!.length = 0;
    await pressKey(ctx, "Ctrl+Shift+Y");
    await settle(ctx);
    const ran = ctx.dispatched!.map((entry) => entry.action);
    expect(ran).toContain("project.action.run.test");
    expect(ran).not.toContain("thread.new");
    ctx.fake!.settings.resolvedKeybindings = [];
    await save([]);
    expect(drawn(state("projectActionKeys"))).toEqual({});
  });
});

it("a plugin's page has its keys", async () => {
  const { ctx } = await open();
  ctx.host!.state.set("mode", "pluginPage");
  await settle(ctx);
  ctx.dispatched!.length = 0;
  await pressKey(ctx, "Esc");
  expect(ctx.dispatched!.map((entry) => entry.action)).toContain("pluginTabs.leave");
});
