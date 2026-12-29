// tui/keymap.feature: help for what has focus, the leader layer, keymap.json
// overrides (checked the way the entry checks them) and rebinding from the client.
import { expect } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  chordLabel,
  describeAction,
  KEYBINDING_GROUPS,
  KEYMAP_LAYERS,
  LEADER_ACTIONS,
  type KeyBindingGroup,
} from "../../../src/keymap.ts";
import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { readUserConfig, resetKeymapFile, saveKeymapRebind } from "../../../src/host/userConfig.ts";
import { objectRows } from "../design.ts";
import { actionNamed } from "../keyNames.ts";
import { configDir, writeFile, type PluginWorld } from "../pluginWorld.ts";
import { boot, findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { composer, openOnThread, type ComposerWorld } from "./composer.steps.ts";
import { thread } from "../fakeClient.ts";
import type { ThreadWorld } from "../threadWorld.ts";
import { waitingThread } from "./keymap.steps.ts";

interface KeysWorld extends ComposerWorld, PluginWorld {
  keymapConflicts?: string[];
  savedKeymap?: Array<[action: string, chord: string]>;
  modeBeforeHelp?: string;
}

const hostAction = (name: string): string => {
  const action = actionNamed(name);
  if (!action) throw new Error(`no host action for "${name}"`);
  return action;
};

const mode = (ctx: World) => ctx.host!.state.get("mode") as string;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const status = (ctx: World) => ctx.host!.state.get("status") as { text: string; kind: string };
const sawAction = (ctx: World, action: string) =>
  ctx.dispatched!.some((entry) => entry.action === action);

/**
 * Boot on a thread the way the entry does with a keymap.json in the config
 * directory: read it (which checks it), hand the warnings to the host and the
 * bindings to the QML engine.
 */
async function startWithKeymap(
  ctx: KeysWorld,
  detail?: OrchestrationThread,
  { restart = false } = {},
): Promise<void> {
  // A restart reads what the client itself left in the file.
  if (!restart) {
    writeFile(ctx, "config/keymap.json", JSON.stringify(ctx.keymapFile ?? {}, null, 2));
  }
  const warnings: string[] = [];
  const config = readUserConfig({
    configDir: configDir(ctx),
    warn: (message) => warnings.push(message),
  });
  ctx.keymapConflicts = warnings;
  const planned = ctx.prepare;
  ctx.prepare = () => {
    planned?.();
    ctx.qml = { ...ctx.qml, ...(config.keymap ? { keymap: config.keymap } : {}) };
    ctx.hostOptions = {
      ...ctx.hostOptions,
      startupWarnings: warnings,
      keymapOverrides: config.keymap,
      features: {
        ...ctx.hostOptions?.features,
        saveKeymap: (action, chord) => saveKeymapRebind(configDir(ctx), action, chord),
        resetKeymap: () => resetKeymapFile(configDir(ctx)),
      },
    };
  };
  await openOnThread(ctx, detail);
  await settle(ctx);
}

// --- Help ---------------------------------------------------------------------

step("the user asks for help", async (ctx: KeysWorld) => {
  await boot(ctx);
  ctx.modeBeforeHelp = mode(ctx);
  await pressKey(ctx, "F1");
  await settle(ctx);
});

step("an overlay lists the chords that work in the terminal drawer", async (ctx: KeysWorld) => {
  expect(ctx.modeBeforeHelp).toBe("terminal");
  expect(select(ctx).open).toBe(true);
  const chords = Object.keys(KEYMAP_LAYERS.terminal);
  expect(select(ctx).options.map((option) => option.label)).toEqual(chords.map(chordLabel));
  // Each chord says what it does there, not just the action's name.
  const toggle = select(ctx).options.find((option) => option.label === "Ctrl+E");
  expect(toggle?.description).toBe("Show / hide the terminal");
  const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
  expect(rows).toContain("keys · terminal");
  expect(rows).toContain("Ctrl+E");
  // The prompt's chords are not the drawer's.
  expect(select(ctx).options.map((option) => option.label)).not.toContain("Ctrl+N");
});

step("closing it returns focus to the terminal drawer", async (ctx: KeysWorld) => {
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(select(ctx).open).toBe(false);
  expect(mode(ctx)).toBe("terminal");
  expect((ctx.host!.state.get("terminal") as { focused: boolean }).focused).toBe(true);
});

// --- Leader -------------------------------------------------------------------

step("the user presses the leader key", async (ctx: KeysWorld) => {
  if (!ctx.app) await openOnThread(ctx);
  ctx.dispatched!.length = 0;
  await pressKey(ctx, "Ctrl+X");
  await settle(ctx);
});

step("the client shows the chords that can follow it", async (ctx: World) => {
  expect(mode(ctx)).toBe("leader");
  expect(select(ctx).options.map((option) => option.label)).toEqual(
    LEADER_ACTIONS.map((entry) => `${entry.key}  ${entry.title}`),
  );
  // The overlay windows its rows around the highlight, so every chord is checked drawn
  // once the highlight reaches it, walking the list from the top. The walk's own key
  // dispatches are not part of what the scenario records.
  const recorded = ctx.dispatched!.length;
  for (const [index, entry] of LEADER_ACTIONS.entries()) {
    while (select(ctx).index < index) await pressKey(ctx, "Down");
    await settle(ctx);
    const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
    expect(rows).toContain(`${entry.key}  ${entry.title}`);
  }
  while (select(ctx).index > 0) await pressKey(ctx, "Up");
  ctx.dispatched!.length = recorded;
});

step("pressing {string} cancels the leader without acting", async (ctx: World, key: string) => {
  const before = ctx.host!.state.get("page");
  await pressKey(ctx, key);
  await settle(ctx);
  expect(mode(ctx)).toBe("compose");
  expect(select(ctx).open).toBe(false);
  // ^X is the approval's cancel first; with no approval waiting the host declines
  // that and the key opens the leader.
  expect(ctx.dispatched!.map((entry) => entry.action)).toEqual([
    "approval.cancel",
    "leader.open",
    "leader.cancel",
  ]);
  expect(ctx.host!.state.get("page")).toEqual(before);
  // The same key after the leader does act: the layer was live, Esc left it.
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "n");
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).not.toBeNull();
});

// --- keymap.json --------------------------------------------------------------

// "a keymap file that binds/sets …" are keymaps.steps.ts's; they take an action's name too.

step(
  "a keymap file that binds {string} and {string} to the same chord",
  (ctx: KeysWorld, first: string, second: string) => {
    // Two spellings of one chord: JSON keeps both keys, the engine would keep the last.
    ctx.keymapFile = { "ctrl+t": hostAction(first), "Ctrl+T": hostAction(second) };
  },
);

step("the user starts the terminal client with that keymap file", startWithKeymap);

step("{string} starts a new thread", async (ctx: World, key: string) => {
  expect(ctx.host!.state.get("newThread")).toBeNull();
  await pressKey(ctx, key);
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).not.toBeNull();
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).toBeNull();
});

// A chord; an action's name is files-projects.steps.ts's.
step(/^"([^"]*\+[^"]*)" no longer does$/, async (ctx: World, key: string) => {
  ctx.dispatched!.length = 0;
  await pressKey(ctx, key);
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).toBeNull();
  expect(sawAction(ctx, "thread.new")).toBe(false);
});

step("{string} is passed through to the focused input", async (ctx: World, key: string) => {
  ctx.dispatched!.length = 0;
  await pressKey(ctx, key);
  await settle(ctx);
  // No chord took it: the filter did not open and the prompt still has the keys.
  expect(sawAction(ctx, "sidebar.filter.focus")).toBe(false);
  expect(mode(ctx)).toBe("compose");
  expect(findObject(ctx, "composerInput").get("focus")).toBe(true);
  await typeText(ctx, "x");
  await settle(ctx);
  expect(composer(ctx).text.endsWith("x")).toBe(true);
});

step("the client reports the conflict", async (ctx: KeysWorld) => {
  expect(ctx.keymapConflicts).toEqual([
    'keymap.json binds Ctrl+T to "thread.new" and "palette.open"; neither is applied',
  ]);
  const problems = ctx.host!.state.get("problems") as {
    items: Array<{ level: string; message: string; where: string | null }>;
  };
  expect(problems.items).toContainEqual({
    level: "warning",
    message: ctx.keymapConflicts![0]!,
    where: null,
  });
  // On screen too, not only in the log: the status line points at settings, which lists it.
  expect(status(ctx)).toEqual({
    kind: "error",
    text: "1 problem at startup: see Settings (^K)",
  });
  ctx.host!.dispatch("settings.open");
  const screen = (await settle(ctx)).replace(/\s+/g, " ");
  expect(screen).toContain("Problems");
  expect(screen).toContain("keymap.json binds Ctrl+T");
  ctx.host!.dispatch("settings.close");
  await settle(ctx);
});

step("both actions keep their default chords", async (ctx: World) => {
  ctx.dispatched!.length = 0;
  await pressKey(ctx, "Ctrl+T");
  await settle(ctx);
  expect(ctx.dispatched!.map((entry) => entry.action)).toEqual([]);
  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  expect(mode(ctx)).toBe("command");
  await pressKey(ctx, "Esc");
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).not.toBeNull();
});

// --- Rebinding from settings ----------------------------------------------------

step("the user rebinds {string} from settings", async (ctx: KeysWorld, name: string) => {
  const saved: Array<[string, string]> = (ctx.savedKeymap = []);
  ctx.prepare = () => {
    ctx.hostOptions = {
      ...ctx.hostOptions,
      features: {
        ...ctx.hostOptions?.features,
        saveKeymap: (action, chord) => saved.push([action, chord]),
      },
    };
  };
  await openOnThread(ctx);
  ctx.host!.dispatch("settings.open");
  await settle(ctx);
  expect(mode(ctx)).toBe("settings");
  await pressKey(ctx, "r");
  await settle(ctx);
  expect(select(ctx).title).toBe("rebind");
  const index = select(ctx).options.findIndex(
    (option) => option.label === "Show / hide the terminal",
  );
  expect(hostAction(name)).toBe("terminal.toggle");
  expect(index).toBeGreaterThanOrEqual(0);
  expect(select(ctx).options[index]!.description).toBe("Ctrl+E");
  for (let i = select(ctx).index; i < index; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(mode(ctx)).toBe("ask");
  await typeText(ctx, "Ctrl+T");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the new chord takes effect immediately", async (ctx: KeysWorld) => {
  expect(status(ctx)).toEqual({ kind: "success", text: "Show / hide the terminal → Ctrl+T" });
  expect(ctx.savedKeymap).toEqual([["terminal.toggle", "ctrl+t"]]);
  // Back in settings; leave it and use the chord at the prompt.
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(mode(ctx)).toBe("compose");
  const drawer = () => (ctx.host!.state.get("layout") as { drawer: { open: boolean } }).drawer;
  expect(drawer().open).toBe(false);
  await pressKey(ctx, "Ctrl+E");
  await settle(ctx);
  expect(drawer().open).toBe(false);
  await pressKey(ctx, "Ctrl+T");
  await settle(ctx);
  expect(drawer().open).toBe(true);
  // The drawer took the keys; the same chord closes it there too.
  await pressKey(ctx, "Ctrl+T");
  await settle(ctx);
  expect(drawer().open).toBe(false);
});

step("a chord already in use is refused with the action that owns it", async (ctx: KeysWorld) => {
  ctx.host!.dispatch("keymap.rebind.open");
  await settle(ctx);
  const index = select(ctx).options.findIndex(
    (option) => option.label === "Show / hide the terminal",
  );
  for (let i = select(ctx).index; i < index; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await typeText(ctx, "Ctrl+K");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(status(ctx)).toEqual({ kind: "warning", text: "Ctrl+K is already Command palette." });
  expect(ctx.savedKeymap).toHaveLength(1);
  // Ctrl+K still opens the palette, Ctrl+T still toggles the terminal.
  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  expect(mode(ctx)).toBe("command");
});

step(
  /^the user starts the terminal client with that keymap file on a thread with (a proposed plan|a request for approval|a question the user set aside)$/,
  async (ctx: KeysWorld, waiting: string) => {
    await startWithKeymap(ctx, waitingThread(waiting));
    // Setting a question aside is Esc on its form.
    if (waiting === "a question the user set aside") await pressKey(ctx, "Esc");
    await settle(ctx);
  },
);

step("the user rebinds {string} to {string} in the client", async (ctx: World, name, chord) => {
  await settle(ctx);
  ctx.host!.dispatch("keymap.rebind", { action: hostAction(name), chord });
  await settle(ctx);
});

step("the client's screen reads {string}", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(await snapshot(ctx)).toContain(text);
});

step("the client shows the hint {string}", async (ctx: World, hint: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("statusRow") as { hint: string }).hint).toContain(hint);
});

step("the client shows no hint for {string}", async (ctx: World, hint: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("statusRow") as { hint: string }).hint).not.toContain(hint);
});

step("the help lists {string} for {string}", async (ctx: World, chord, description) => {
  await settle(ctx);
  const row = select(ctx).options.find((option) => option.label === chord);
  expect(row?.description).toBe(description);
});

// --- Rebinding through keymap.json and a restart ---------------------------------

const commandNamed = (name: string): string => actionNamed(name) ?? name;

step("the user's keymap file is empty", (ctx: KeysWorld) => {
  ctx.keymapFile = {};
});

step(
  "the user gives {string} the key {string} from the client's rebind list",
  async (ctx: KeysWorld, name: string, chord: string) => {
    await settle(ctx);
    ctx.host!.dispatch("keymap.rebind.open");
    await settle(ctx);
    const titles = new Set([name, describeAction(commandNamed(name), "compose")]);
    const index = select(ctx).options.findIndex((option) => titles.has(option.label));
    expect(index).toBeGreaterThanOrEqual(0);
    for (let i = select(ctx).index; i < index; i += 1) await pressKey(ctx, "Down");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    await typeText(ctx, chord);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(status(ctx).kind).toBe("success");
  },
);

step("the user restarts the terminal client", async (ctx: KeysWorld) => {
  await ctx.app!.destroy();
  ctx.host!.destroy();
  delete ctx.app;
  delete ctx.host;
  delete ctx.qml?.keymap;
  delete ctx.prepare;
  await startWithKeymap(ctx, undefined, { restart: true });
  // The thread on screen, for later steps that change it.
  (ctx as ThreadWorld).thread = thread();
});

async function pressed(ctx: World, key: string): Promise<boolean> {
  ctx.dispatched!.length = 0;
  await pressKey(ctx, key);
  await settle(ctx);
  return true;
}

step("{string} focuses the thread filter", async (ctx: World, key: string) => {
  await pressed(ctx, key);
  expect(sawAction(ctx, "sidebar.filter.focus")).toBe(true);
});

step(
  "only {string} of {string} and {string} asks for more effort",
  async (ctx: World, live: string, first: string, second: string) => {
    for (const key of [first, second]) {
      await pressed(ctx, key);
      expect([key, sawAction(ctx, "composer.increaseEffort")]).toEqual([key, key === live]);
    }
  },
);

const interactionMode = (ctx: World) =>
  (ctx.host!.state.get("composer") as { interactionMode: string }).interactionMode;

step("{string} does not switch plan mode", async (ctx: World, key: string) => {
  const before = interactionMode(ctx);
  await pressed(ctx, key);
  expect(interactionMode(ctx)).toBe(before);
});

step("{string} switches plan mode", async (ctx: World, key: string) => {
  const before = interactionMode(ctx);
  await pressed(ctx, key);
  expect(interactionMode(ctx)).not.toBe(before);
});

const referenceEntry = (ctx: World, starts: string) => {
  const { groups } = ctx.host!.state.get("keybindings") as {
    groups: ReadonlyArray<KeyBindingGroup>;
  };
  const entry = groups
    .flatMap((group) => group.bindings)
    .find((binding) => binding.description.startsWith(starts));
  expect(entry).toBeDefined();
  return entry!;
};

step(
  "the keybinding reference lists {string} for going back a question",
  (ctx: World, key: string) => {
    expect(referenceEntry(ctx, "Question: next / previous").keys).toContain(key);
  },
);

step("{string} goes back a question", async (ctx: World, key: string) => {
  const question = () => (ctx.host!.state.get("userInput") as { question: string }).question;
  await settle(ctx);
  const first = question();
  await pressKey(ctx, "Tab");
  await settle(ctx);
  expect(question()).not.toBe(first);
  await pressKey(ctx, key);
  await settle(ctx);
  expect(question()).toBe(first);
});

step("the reference's leader line reads {string}", (ctx: World, text: string) => {
  expect(referenceEntry(ctx, "Leader:").description).toContain(text);
});

step("the reference's leader line does not read {string}", (ctx: World, text: string) => {
  expect(referenceEntry(ctx, "Leader:").description).not.toContain(text);
});

step("the open settings list {string} for the terminal", async (ctx: World, key: string) => {
  await settle(ctx);
  expect(mode(ctx)).toBe("settings");
  expect(JSON.stringify(ctx.host!.state.get("settings"))).toContain(key);
});

step("the keybinding reference is open in settings", async (ctx: World) => {
  await settle(ctx);
  ctx.host!.dispatch("settings.open");
  await settle(ctx);
  expect(mode(ctx)).toBe("settings");
  expect(JSON.stringify(ctx.host!.state.get("settings"))).not.toContain("^T");
});

// --- Resetting every key (plugins/keymaps.feature) --------------------------------

/** What each key runs at the prompt, and in the thread list, once the user pressed it. */
async function runsOf(ctx: World, keys: ReadonlyArray<string>, inList = false) {
  const runs: Record<string, string | undefined> = {};
  // Back at the prompt with nothing open, whatever the key before opened.
  const toPrompt = async () => {
    for (let i = 0; i < 3 && mode(ctx) !== "compose"; i += 1) {
      // The drawer passes Esc on to its shell, so close it instead.
      if (mode(ctx) === "terminal") {
        ctx.host!.dispatch("terminal.toggle");
        await settle(ctx);
      } else await pressKey(ctx, "Esc");
    }
    expect(mode(ctx)).toBe("compose");
  };
  for (const key of keys) {
    await toPrompt();
    if (inList) {
      ctx.host!.dispatch("sidebar.list.focus");
      await settle(ctx);
      expect(mode(ctx)).toBe("list");
    }
    await pressed(ctx, key);
    runs[key] = ctx.dispatched![0]?.action;
  }
  await toPrompt();
  return runs;
}

const PROMPT_KEYS = ["Ctrl+K", "Ctrl+N", "Ctrl+T", "Ctrl+E", "Ctrl+O"];
const LIST_KEYS = ["j", "x"];
const DEFAULT_RUNS = {
  "Ctrl+K": "palette.open",
  "Ctrl+N": "thread.new",
  "Ctrl+T": undefined,
  "Ctrl+E": "terminal.toggle",
  "Ctrl+O": KEYMAP_LAYERS.compose["ctrl+o" as never] as string | undefined,
};

step("the user has several keybinding overrides", async (ctx: KeysWorld) => {
  // Every kind there is: a key added, one taken away, one given another action, a
  // command moved from the client, and the thread list's own section.
  ctx.keymapFile = {
    "ctrl+t": "thread.new",
    "ctrl+k": null,
    "ctrl+n": "palette.open",
    rebound: { "terminal.toggle": "ctrl+o" },
    list: { j: null, x: "next" },
  };
  await startWithKeymap(ctx);
  expect(await runsOf(ctx, PROMPT_KEYS)).toEqual({
    "Ctrl+K": undefined,
    "Ctrl+N": "palette.open",
    "Ctrl+T": "thread.new",
    "Ctrl+E": undefined,
    "Ctrl+O": "terminal.toggle",
  });
  expect(await runsOf(ctx, LIST_KEYS, true)).toEqual({ j: undefined, x: "sidebar.list.next" });
});

step("the user resets keybindings to the defaults", async (ctx: KeysWorld) => {
  // From settings: r lists the keys, and the last line of that list resets them.
  ctx.host!.dispatch("settings.open");
  await settle(ctx);
  await pressKey(ctx, "r");
  await settle(ctx);
  expect(select(ctx).options.at(-1)!.label).toBe("Reset every key…");
  while (select(ctx).index < select(ctx).options.length - 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  // It asks first, and keeping them is what Enter does unless the user moves.
  expect(select(ctx).options.map((option) => option.label)).toEqual([
    "Keep my keys",
    "Reset to the defaults",
  ]);
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("only the built-in bindings apply", async (ctx: KeysWorld) => {
  expect(status(ctx)).toEqual({
    kind: "success",
    text: "Every key is the default again. Yours are kept in keymap.json.bak.",
  });
  const builtIn = async () => {
    expect(await runsOf(ctx, PROMPT_KEYS)).toEqual(DEFAULT_RUNS);
    expect(await runsOf(ctx, LIST_KEYS, true)).toEqual({ j: "sidebar.list.next", x: undefined });
    // What the reference lists is the built-in keymap, key for key.
    const { groups } = ctx.host!.state.get("keybindings") as { groups: KeyBindingGroup[] };
    expect(groups.map(({ bindings }) => bindings.map(({ keys }) => keys))).toEqual(
      KEYBINDING_GROUPS.map(({ bindings }) => bindings.map(({ keys }) => keys)),
    );
  };
  await builtIn();
  // And after a restart, which reads the file again.
  await ctx.app!.destroy();
  ctx.host!.destroy();
  delete ctx.app;
  delete ctx.host;
  delete ctx.qml?.keymap;
  delete ctx.prepare;
  await startWithKeymap(ctx, undefined, { restart: true });
  await builtIn();
});
