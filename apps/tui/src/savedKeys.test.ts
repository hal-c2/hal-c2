import { describe, expect, it } from "bun:test";

import { STATIC_KEYBINDING_COMMANDS, type SavedKeybindingRule } from "@hal-c2/contracts";
import { DEFAULT_KEYBINDINGS } from "@hal-c2/shared/keybindings";

import { boundInLayers, describeAction, effectiveChord, KEYMAP_LAYERS } from "./keymap.ts";
import { projectActionKeymap } from "./projectActions.ts";
import { COMMAND_ACTIONS, liveKeys, sendable } from "./savedKeys.ts";

type Rule = [key: string, command: string, when?: string];

function live(
  rules: ReadonlyArray<Rule>,
  options: {
    file?: Record<string, unknown>;
    held?: Record<string, unknown>;
    projectKeys?: Record<string, string>;
    tellsKeysApart?: boolean;
  } = {},
) {
  const { file = {} } = options;
  const saved = liveKeys({
    rules: rules.map(([key, command, when]): SavedKeybindingRule => ({
      key: key as never,
      command,
      ...(when === undefined ? {} : { when: when as never }),
    })),
    file,
    held: options.held ?? file,
    projectKeys: options.projectKeys ?? {},
    tellsKeysApart: options.tellsKeysApart ?? true,
  });
  return {
    ...saved,
    chord: (action: string, mode = "compose") => effectiveChord(saved.layers, file, mode, action),
    why: saved.bindings.map((binding) => binding.description.split(": unavailable, ")[1] ?? null),
  };
}

describe("the user's saved shortcuts", () => {
  it("leave the built-in keys as they are when there are none", () => {
    expect(live([]).layers).toEqual(KEYMAP_LAYERS);
    expect(live([]).bindings).toEqual([]);
  });

  it("are not the desktop's defaults, which an older release wrote into the user's file", () => {
    const defaults = DEFAULT_KEYBINDINGS.map((rule) => [rule.key, rule.command, rule.when] as Rule);
    const earlier: Rule[] = [
      ["mod+1", "thread.jump.1"],
      ["mod+1", "modelPicker.jump.1", "modelPickerOpen"],
    ];
    expect(live([...defaults, ...earlier]).layers).toEqual(KEYMAP_LAYERS);
    expect(live([...defaults, ...earlier]).bindings).toEqual([]);
    const keys = live([...defaults, ["ctrl+shift+n", "chat.new"], ...earlier]);
    expect(keys.chord("thread.new")).toBe("ctrl+shift+n");
    expect(keys.bindings).toHaveLength(1);
  });

  it("replace the built-in key of the same action, by either name", () => {
    for (const command of ["chat.new", "thread.new"]) {
      const keys = live([["ctrl+shift+n", command]]);
      expect(keys.chord("thread.new")).toBe("ctrl+shift+n");
      expect(keys.bindings).toEqual([
        { keys: "Ctrl+Shift+N", description: describeAction("thread.new", "compose") },
      ]);
    }
    expect(live([]).chord("thread.new")).toBe("ctrl+n");
  });

  it("read mod as Ctrl, and the last of two rules for a key", () => {
    const keys = live([
      ["mod+y", "chat.new"],
      ["ctrl+y", "commandPalette.toggle"],
    ]);
    expect(keys.chord("palette.open")).toBe("ctrl+y");
    expect(keys.chord("thread.new")).toBe("ctrl+n");
    expect(keys.why).toEqual(["a later shortcut has the key", null]);
  });

  it("know every command, and name only actions the client has words for", () => {
    expect(Object.keys(COMMAND_ACTIONS).toSorted()).toEqual(
      [...STATIC_KEYBINDING_COMMANDS].toSorted(),
    );
    for (const action of Object.values(COMMAND_ACTIONS)) {
      if (action === null) continue;
      expect(boundInLayers(action) || describeAction(action, "compose") !== action, action).toBe(
        true,
      );
    }
  });

  it("list a command the client does not have, one from a later release, and a key of no use", () => {
    const keys = live(
      [
        ["mod+shift+u", "preview.toggle"],
        ["mod+shift+y", "future.command"],
        ["cmd+shift+n", "chat.new"],
        ["ctrl+shift+n", "chat.new"],
      ],
      { tellsKeysApart: false },
    );
    expect(keys.why).toEqual([
      "the terminal client does not have it",
      "the terminal client does not have it",
      "a terminal never sends the Command key",
      "this terminal cannot tell the key from another",
    ]);
    expect(keys.layers).toEqual(live([]).layers);
  });

  it("follow a condition the client can judge, and list one it cannot", () => {
    const keys = live([
      ["ctrl+y", "chat.new", "composerFocus && !terminalFocus"],
      ["ctrl+shift+y", "terminal.new", "previewFocus"],
      ["alt+y", "commandPalette.toggle", "somethingNew"],
      ["alt+u", "commandPalette.toggle", "(("],
    ]);
    expect(keys.chord("thread.new")).toBe("ctrl+y");
    expect(keys.chord("palette.open")).toBe("ctrl+k");
    expect(keys.why).toEqual([
      null,
      'never "previewFocus" in the terminal client',
      'the terminal client cannot tell when "somethingNew"',
      "the condition cannot be read",
    ]);
  });

  it("never take typing, a way out, an answer or the shell's keys", () => {
    const before = live([]);
    const keys = live([
      ["n", "chat.new"],
      ["escape", "chat.new"],
      ["enter", "chat.new"],
      ["ctrl+c", "chat.new"],
      ["ctrl+y", "terminal.toggle"],
    ]);
    // A letter runs it only where nothing is typed.
    expect(keys.bindings[0]!.description).toContain("not everywhere: the key types");
    for (const mode of ["compose", "newThread", "global"])
      expect(Object.keys(keys.layers[mode]!)).not.toContain("n, n");
    expect(keys.chord("thread.new")).toBe("ctrl+n");
    expect(keys.why.slice(1, 4).every((why) => why !== null)).toBe(true);
    expect(keys.layers.terminal).toEqual(before.layers.terminal!);
    expect(keys.chord("terminal.toggle")).toBe("ctrl+y");
    for (const [mode, layer] of Object.entries(before.layers)) {
      for (const [chords, action] of Object.entries(layer)) {
        if (/^approval\./.test(action)) expect(keys.layers[mode]![chords]).toBe(action);
      }
    }
  });

  it("leave every mode its way out, whichever built-in key they name", () => {
    const wayOut = /\.(close|cancel|leave|back|blur|escape)$|^(quit|composer\.focus)$/;
    const chords = new Set(
      Object.values(KEYMAP_LAYERS).flatMap((layer) =>
        Object.keys(layer).flatMap((bound) => bound.split(",").map((chord) => chord.trim())),
      ),
    );
    for (const chord of chords) {
      const { layers } = live([[chord, "chat.new"]]);
      for (const [mode, layer] of Object.entries(KEYMAP_LAYERS)) {
        for (const action of Object.values<string>(layer).filter((each) => wayOut.test(each))) {
          expect(Object.values(layers[mode]!), `${action} in ${mode} after ${chord}`).toContain(
            action,
          );
        }
      }
    }
  });

  it("give way to keymap.json, by its chord and by its action", () => {
    const file = { "ctrl+y": "agents.toggle", rebound: { "palette.open": "ctrl+u" } };
    const keys = live(
      [
        ["ctrl+y", "chat.new"],
        ["ctrl+shift+p", "commandPalette.toggle"],
      ],
      { file },
    );
    expect(keys.why).toEqual(["keymap.json has the last word", "keymap.json has the last word"]);
    expect(keys.chord("palette.open")).toBe("ctrl+u");
    expect(keys.chord("agents.toggle")).toBeDefined();
    expect(live([["ctrl+y", "chat.new"]], { file: { "ctrl+y": null } }).chord("thread.new")).toBe(
      "ctrl+n",
    );
  });

  it("run a project's action first where one has the key", () => {
    const projectKeys = { "ctrl+y": "project.action.run.dev" };
    const keys = live(
      [
        ["ctrl+y", "script.dev.run"],
        ["ctrl+y", "chat.new"],
      ],
      { projectKeys },
    );
    const bound = Object.entries(keys.layers.compose!)
      .filter(([chords]) => chords.split(", ").includes("ctrl+y"))
      .map(([, action]) => action);
    expect(bound).toEqual(["project.action.run.dev", "thread.new"]);
    expect(keys.why).toEqual([null, null]);
  });

  it("show nothing but text of a rule from elsewhere", () => {
    const [listed] = live([["ctrl+y", "evil\u001b[31m\ncommand"]]).bindings;
    expect(`${listed!.keys}${listed!.description}`).not.toMatch(/[\u0000-\u001f\u007f]/);
  });
});

describe("a key keymap.json gained or lost since the start", () => {
  it("is bound or given back without the engine reading the file again", () => {
    const held = { "ctrl+y": "agents.toggle" };
    const added = live([], { file: { ...held, "alt+y": "sidebar.toggle" }, held });
    expect(added.layers.compose!["alt+y"]).toBe("sidebar.toggle");
    const removed = live([["ctrl+y", "chat.new"]], { file: {}, held });
    expect(removed.chord("thread.new")).toBe("ctrl+y");
  });

  it("unbinds a chord however often the layer spells it", () => {
    const { layers } = live([], { file: { "ctrl+n": null }, held: { "ctrl+n": "agents.toggle" } });
    expect(Object.keys(layers.compose!).some((chords) => chords.includes("ctrl+n"))).toBe(false);
  });
});

describe("sendable", () => {
  it("tells the chords a plain terminal sends from those it cannot", () => {
    const plain = (chord: string) => sendable(chord, false);
    for (const chord of ["ctrl+n", "alt+n", "ctrl+up", "f5", "ctrl+space", "shift+tab"])
      expect(plain(chord), chord).toBe(true);
    for (const chord of ["ctrl+shift+n", "ctrl+i", "ctrl+m", "ctrl+comma", "ctrl+1", "ctrl+return"])
      expect(plain(chord), chord).toBe(false);
    expect(sendable("ctrl+shift+n", true)).toBe(true);
  });
});

describe("projectActionKeymap", () => {
  const rule = (shortcut: object, whenAst?: object) =>
    projectActionKeymap([
      {
        command: "script.dev.run",
        shortcut: {
          key: "d",
          ctrlKey: false,
          shiftKey: false,
          altKey: false,
          modKey: false,
          ...shortcut,
        },
        ...(whenAst === undefined ? {} : { whenAst: whenAst as never }),
      },
    ]);
  it("leaves out keys that type, the Command key and conditions that do not hold", () => {
    expect(rule({ modKey: true })).toEqual({ "ctrl+d": "project.action.run.dev" });
    expect(rule({})).toEqual({});
    expect(rule({ metaKey: true })).toEqual({});
    const terminal = { type: "identifier", name: "terminalFocus" };
    expect(rule({ modKey: true }, terminal)).toEqual({});
    expect(rule({ modKey: true }, { type: "not", node: terminal })).toEqual({
      "ctrl+d": "project.action.run.dev",
    });
  });
});
