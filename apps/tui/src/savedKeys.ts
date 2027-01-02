import {
  STATIC_KEYBINDING_COMMANDS,
  THREAD_JUMP_KEYBINDING_COMMANDS,
  type KeybindingShortcut,
  type KeybindingWhenNode,
  type SavedKeybindingRule,
} from "@hal-c2/contracts";
import {
  DEFAULT_KEYBINDINGS,
  parseKeybindingShortcut,
  parseKeybindingWhenExpression,
} from "@hal-c2/shared/keybindings";
import {
  boundInFile,
  boundInLayers,
  chordLabel,
  CLEAR_GOAL,
  describeAction,
  type KeyBinding,
  KEYMAP_LAYERS,
  type KeymapLayer,
  movedInFile,
  reboundLayers,
  RESUME_GOAL,
  SEND_AND_START_NEW,
  splitChords,
  withAddedKeys,
} from "./keymap.ts";
import { oneLine, plainLines } from "./format.ts";

// The shortcuts the user saved for every client (the MC's keybinding rules) as the
// terminal's own keys. The order of who has the last word on a key: the user's keymap.json,
// then these rules, then the built-in keys (KEYMAP_LAYERS). The desktop's defaults are not
// the user's: the MC leaves them out of its rules, and those an older release wrote into the
// user's file (`isDesktopDefault`) are passed over here.

type StaticCommand = (typeof STATIC_KEYBINDING_COMMANDS)[number];
type JumpCommand = (typeof THREAD_JUMP_KEYBINDING_COMMANDS)[number];

/** The commands the terminal client has by the same name. */
const own = <Name extends string>(names: ReadonlyArray<Name>) =>
  Object.fromEntries(names.map((name) => [name, name])) as { [Named in Name]: Named };

/** What each command does in the terminal client; null for one it does not have. */
export const COMMAND_ACTIONS: Record<StaticCommand, string | null> = {
  ...own<JumpCommand>(THREAD_JUMP_KEYBINDING_COMMANDS),
  "sidebar.toggle": "sidebar.toggle",
  "navigation.back": null,
  "navigation.forward": null,
  "tabs.next": "tabs.next",
  "tabs.previous": "tabs.previous",
  "terminal.toggle": "terminal.toggle",
  "terminal.split": null,
  "terminal.splitVertical": null,
  "terminal.new": "terminal.new",
  "terminal.close": "terminal.close",
  "rightPanel.toggle": "rightPanel.toggle",
  "threadPanel.toggle": null,
  "rightPanel.toggleMaximized": null,
  "rightPanel.close": "rightPanel.close",
  "pullRequest.copyNumber": null,
  "diff.toggle": "diff.all",
  "preview.toggle": null,
  "preview.refresh": null,
  "preview.focusUrl": null,
  "preview.zoomIn": null,
  "preview.zoomOut": null,
  "preview.resetZoom": null,
  "commandPalette.toggle": "palette.open",
  "filePicker.toggle": "files.open",
  "projectSearch.toggle": null,
  "theme.select": "theme.pick",
  "appearance.cycle": null,
  "themeEditor.toggle": null,
  "shellLayout.back": null,
  "composer.stash": "composer.stash",
  "composer.sendAlternate": null,
  "composer.sendBackground": SEND_AND_START_NEW,
  "composer.host": null,
  "composer.effort": "composer.effortPicker.toggle",
  "composer.increaseEffort": "composer.increaseEffort",
  "composer.decreaseEffort": "composer.decreaseEffort",
  "composer.mode": "composer.runtimePicker.toggle",
  "composer.workspace": "composer.workspacePicker.toggle",
  "composer.previousWorktree": null,
  "composer.branch": "composer.branchPicker.toggle",
  "chat.new": "thread.new",
  "chat.newLocal": null,
  "editor.openFavorite": null,
  "space.open": "space.open",
  "space.agent.focus": "space.prompt",
  "space.search.focus": "space.search",
  "space.links.open": "space.links",
  "space.history.open": "space.history",
  "flows.open": "flows.open",
  "stage.moveTab": null,
  "stage.toggleFocus": null,
  "stage.nextPane": null,
  "stage.dismiss": null,
  "stage.layout.single": null,
  "stage.layout.columns": null,
  "stage.layout.rows": null,
  "stage.layout.grid": null,
  "modelPicker.toggle": "composer.modelPicker.toggle",
  "modelPicker.previousProvider": null,
  "modelPicker.nextProvider": null,
  "modelPicker.jump.1": null,
  "modelPicker.jump.2": null,
  "modelPicker.jump.3": null,
  "modelPicker.jump.4": null,
  "modelPicker.jump.5": null,
  "modelPicker.jump.6": null,
  "modelPicker.jump.7": null,
  "modelPicker.jump.8": null,
  "modelPicker.jump.9": null,
  "thread.stop": "composer.interrupt",
  "thread.forceStop": "composer.forceStop",
  "thread.resume": "composer.run.resume",
  "thread.steerQueuedMessage": "composer.queue.sendNow",
  "thread.editQueuedMessage": "composer.queue.edit",
  "thread.previous": "thread.previous",
  "thread.next": "thread.next",
  "thread.copyReference": "thread.copyReference",
  "thread.find": "thread.find.open",
  "thread.settle": "thread.settle",
  "thread.pin": null,
  "thread.undo": "thread.settle.undo",
};

const isCommand = (command: string): command is StaticCommand =>
  Object.hasOwn(COMMAND_ACTIONS, command);

/**
 * The action `command` runs here: the table's, or the client's own when a built-in key runs
 * it by that name (`thread.new`, which a rule may be saved with). Null when it has none.
 */
export const actionOfCommand = (command: string): string | null =>
  isCommand(command) ? COMMAND_ACTIONS[command] : boundInLayers(command) ? command : null;

/** Of the open thread's own: nothing to act on in a new thread's prompt. */
const OF_THE_THREAD = new Set([
  "composer.interrupt",
  "composer.forceStop",
  "composer.run.resume",
  CLEAR_GOAL,
  RESUME_GOAL,
  "composer.queue.sendNow",
  "composer.queue.edit",
  "thread.copyReference",
  "thread.find.open",
  "thread.settle",
  "diff.all",
]);

/** Do nothing without a running turn, so `turnRunning` asks nothing more of them. */
const OF_A_RUNNING_TURN = new Set(["composer.interrupt", "composer.forceStop"]);

const PROMPTS = new Set(["compose", "newThread", "pagePrompt"]);
/** The modes in which a field takes what is typed. */
const TYPING = new Set([
  ...PROMPTS,
  "filter",
  "find",
  "ask",
  "rename",
  "join",
  "commit",
  "project",
  "fileEdit",
  "sectionInput",
  "command",
  "select",
  "userInput",
]);
/** Where an action no built-in key runs gets its key, beside the prompts. */
const PANES = ["panel", "agents", "files", "diff"];
const NOT_THE_TERMINAL = Object.keys(KEYMAP_LAYERS).filter(
  (mode) => !["terminal", "global", "promptList"].includes(mode),
);

/** Whether a condition holds in `mode`; undefined when the client cannot tell. */
type Judged = boolean | undefined;

const CONDITIONS: Record<string, (mode: string, action: string) => Judged> = {
  true: () => true,
  false: () => false,
  isDesktop: () => false,
  previewFocus: () => false,
  terminalFocus: (mode) => mode === "terminal",
  composerFocus: (mode) => PROMPTS.has(mode),
  // The desktop's panel of files holds its diff too.
  filesFocus: (mode) => mode === "files" || mode === "diff",
  // A picker has a field only when it can be searched.
  editableFocus: (mode) => (mode === "select" ? undefined : TYPING.has(mode)),
  modelPickerOpen: (mode) => (mode === "select" ? undefined : false),
  draftThreadRoute: (mode) =>
    mode === "newThread" ? true : mode === "compose" ? false : undefined,
  turnRunning: (_mode, action) => (OF_A_RUNNING_TURN.has(action) ? true : undefined),
};

export function judge(node: KeybindingWhenNode, mode: string, action: string): Judged {
  switch (node.type) {
    case "identifier":
      return Object.hasOwn(CONDITIONS, node.name)
        ? CONDITIONS[node.name]!(mode, action)
        : undefined;
    case "not": {
      const inner = judge(node.node, mode, action);
      return inner === undefined ? undefined : !inner;
    }
    case "and": {
      const sides = [judge(node.left, mode, action), judge(node.right, mode, action)];
      return sides.includes(false) ? false : sides.includes(undefined) ? undefined : true;
    }
    case "or": {
      const sides = [judge(node.left, mode, action), judge(node.right, mode, action)];
      return sides.includes(true) ? true : sides.includes(undefined) ? undefined : false;
    }
  }
}

const KEY_NAMES: Record<string, string> = {
  " ": "space",
  ",": "comma",
  "+": "plus",
  enter: "return",
  esc: "escape",
  arrowup: "up",
  arrowdown: "down",
  arrowleft: "left",
  arrowright: "right",
};

/** A shortcut as a Keymap chord ("ctrl+shift+n"): `mod` is Ctrl in a terminal. */
export function chordOf(shortcut: Omit<KeybindingShortcut, "metaKey">): string {
  const key = shortcut.key.toLowerCase();
  return [
    ...(shortcut.ctrlKey || shortcut.modKey ? ["ctrl"] : []),
    ...(shortcut.altKey ? ["alt"] : []),
    ...(shortcut.shiftKey ? ["shift"] : []),
    KEY_NAMES[key] ?? key,
  ].join("+");
}

const parts = (chord: string) => {
  const modifiers = chord.split("+");
  const key = modifiers.pop()!;
  const has = (name: string) => modifiers.includes(name);
  return { key, ctrl: has("ctrl"), alt: has("alt"), shift: has("shift") };
};

/** The keys a field takes for itself: anything without Ctrl or Alt that types, moves or edits. */
export function typesInAField(chord: string): boolean {
  const { key, ctrl, alt, shift } = parts(chord);
  if (ctrl || alt) return false;
  return !/^f\d+$/.test(key) && !/^page(up|down)$/.test(key) && !(shift && key === "tab");
}

// With Ctrl these are Tab, Enter, line feed, Backspace and Escape in a terminal.
const SAME_AS_ANOTHER_KEY = new Set(["i", "m", "j", "h", "["]);
// The only keys Ctrl changes beside the letters.
const HAS_A_CONTROL_CODE = new Set(["space", "\\", "]", "^", "_"]);

/**
 * True when a terminal tells the program of `chord`. One that speaks the kitty keyboard
 * protocol (`tellsKeysApart`) sends every key with all its modifiers.
 */
export function sendable(chord: string, tellsKeysApart: boolean): boolean {
  if (tellsKeysApart) return true;
  const { key, ctrl, shift } = parts(chord);
  if (key === "return") return !ctrl && !shift;
  if (!ctrl) return true;
  if (key === "tab" || key === "backspace") return false;
  // The arrows, the function keys and the like name their modifiers.
  if (key.length > 1 && !["space", "comma", "plus"].includes(key)) return true;
  if (shift || SAME_AS_ANOTHER_KEY.has(key)) return false;
  return /^[a-z]$/.test(key) || HAS_A_CONTROL_CODE.has(key);
}

/** Leaves a mode, or answers what one asks: its last key there is never given away. */
const WAY_OUT =
  /^(quit|composer\.focus|space\.focus|terminal\.toggle|terminal\.focus\.toggle)$|\.(close|cancel|leave|back|blur|escape|defer|done|submit|no|yes|confirm)$/;
/** Declined by the host when there is nothing to answer, and the key goes on to the next. */
const ANSWERS = /^(approval\.|userInput\.reopen$)/;
const NEVER_TAKEN = new Set(["escape", "return", "ctrl+c"]);

/** A saved rule as the keybinding reference lists it. */
export interface SavedKeys {
  readonly layers: Record<string, KeymapLayer>;
  readonly bindings: ReadonlyArray<KeyBinding>;
}

/** What became of a rule: `why` it runs nowhere, or runs, `except` where something keeps it. */
interface Listed {
  readonly chord: string | null;
  why: string | null;
  except: string | null;
}

const ruleId = (rule: { key: string; command: string; when?: string | undefined }) =>
  // Earlier defaults are today's without the `isDesktop`.
  JSON.stringify([rule.key, rule.command, (rule.when ?? "").replace(/(^| && )isDesktop$/, "")]);
const DESKTOP_DEFAULTS = new Set(DEFAULT_KEYBINDINGS.map(ruleId));

/** Whether a rule only says what the desktop does unasked, as a file moved from T3 Code does. */
const isDesktopDefault = (rule: SavedKeybindingRule) => DESKTOP_DEFAULTS.has(ruleId(rule));

const SCRIPT = /^script\.(.+)\.run$/;

/**
 * `layers` with the user's saved `rules` in place of the built-in keys of the same actions.
 * `file` is keymap.json, `projectKeys` the chords of project actions, which go first where
 * the open thread's project has the action. A rule that binds nowhere takes nothing away,
 * and is listed with why.
 */
export function savedKeys(input: {
  readonly layers: Record<string, KeymapLayer>;
  readonly rules: ReadonlyArray<SavedKeybindingRule>;
  readonly file: Record<string, unknown>;
  readonly projectKeys: KeymapLayer;
  readonly tellsKeysApart: boolean;
}): SavedKeys {
  const { file, projectKeys } = input;
  const rules = input.rules.filter((rule) => !isDesktopDefault(rule));
  if (rules.length === 0) return { layers: input.layers, bindings: [] };
  const layers = Object.fromEntries(
    Object.entries(input.layers).map(([mode, layer]) => [mode, { ...layer }]),
  );
  /** The chords the rules gave each mode, by action. */
  const given = new Map<string, Map<string, string>>();
  const givenIn = (mode: string) => given.get(mode) ?? given.set(mode, new Map()).get(mode)!;

  /** The action a mode's built-in keys run on `chord`, answers aside. */
  const holderOf = (mode: string, chord: string) =>
    Object.entries(layers[mode]!).find(
      ([chords, action]) => !ANSWERS.test(action) && splitChords(chords).includes(chord),
    )?.[1];
  const chordsOf = (mode: string, action: string) =>
    Object.entries(layers[mode]!).flatMap(([chords, bound]) =>
      bound === action ? splitChords(chords) : [],
    );

  /** Why `chord` cannot run `action` in `mode`; null when it can. */
  const refusal = (mode: string, chord: string, action: string): string | null => {
    if (givenIn(mode).has(chord)) return "a later shortcut has the key";
    if (NEVER_TAKEN.has(chord)) return "the key always leaves, answers or quits";
    if (mode === "terminal" && !/^ctrl\+(alt\+)?shift\+/.test(chord))
      return "in the terminal the key is the shell's";
    const types = typesInAField(chord);
    if (types && (mode === "global" || TYPING.has(mode)))
      return "the key types where there is a field";
    const holder = holderOf(mode, chord);
    if (holder === undefined || holder === action) return null;
    const takesOver =
      !types &&
      (mode === "compose" ||
        mode === "newThread" ||
        mode === "global" ||
        Object.values(layers[mode]!).includes(action));
    if (!takesOver) return "the key has another use there";
    return WAY_OUT.test(holder) &&
      new Set(chordsOf(mode, holder).filter((held) => held !== chord)).size === 0
      ? "the key is the only way out"
      : null;
  };

  // The last rule for a key wins, as on the desktop.
  const listed = rules.map((rule): Listed => {
    const shortcut = parseKeybindingShortcut(rule.key);
    return {
      chord: shortcut === null || shortcut.metaKey ? null : chordOf(shortcut),
      why: null,
      except: null,
    };
  });
  for (let at = rules.length - 1; at >= 0; at -= 1) {
    const rule = rules[at]!;
    const entry = listed[at]!;
    const { chord } = entry;
    const script = SCRIPT.test(rule.command);
    const action = actionOfCommand(rule.command);
    if (action === null && !script) {
      entry.why = "the terminal client does not have it";
      continue;
    }
    if (chord === null) {
      entry.why =
        parseKeybindingShortcut(rule.key) === null
          ? "not a key"
          : "a terminal never sends the Command key";
      continue;
    }
    if (!sendable(chord, input.tellsKeysApart)) {
      entry.why = "this terminal cannot tell the key from another";
      continue;
    }
    if (action === null) {
      if (typesInAField(chord)) entry.why = "the key types where there is a field";
      continue;
    }
    if (boundInFile(file, chord) || movedInFile(file, action)) {
      entry.why = "keymap.json has the last word";
      continue;
    }
    const when = rule.when === undefined ? null : parseKeybindingWhenExpression(rule.when);
    if (rule.when !== undefined && when === null) {
      entry.why = "the condition cannot be read";
      continue;
    }
    let bound = false;
    let unknown = false;
    let why: string | null = null;
    for (const mode of homesOf(action)) {
      const at = mode === "global" ? NOT_THE_TERMINAL : [mode];
      const holds = at.map((place) => (when === null ? true : judge(when, place, action)));
      if (holds.some((held) => held !== true)) {
        if (!holds.includes(false)) unknown = true;
        continue;
      }
      const refused = refusal(mode, chord, action);
      why ??= refused;
      if (refused !== null) continue;
      givenIn(mode).set(chord, action);
      bound = true;
    }
    if (bound) entry.except = why;
    else
      entry.why =
        why ??
        (unknown
          ? `the terminal client cannot tell when "${rule.when}"`
          : `never "${rule.when}" in the terminal client`);
  }

  for (const [mode, chords] of given) {
    const actions = new Set(chords.values());
    const layer: Record<string, string> = {};
    for (const [bound, action] of Object.entries(layers[mode]!)) {
      if (ANSWERS.test(action)) {
        layer[bound] = action;
        continue;
      }
      if (actions.has(action)) continue;
      const left = splitChords(bound).filter((chord) => !chords.has(chord));
      if (left.length === splitChords(bound).length) layer[bound] = action;
      else if (left.length > 0) layer[left.join(", ")] = action;
    }
    // In the rules' own order, which the loop above went through backwards.
    for (const [chord, action] of [...chords].toReversed()) {
      const projectAction = mode === "compose" ? projectKeys[chord] : undefined;
      if (projectAction !== undefined) layer[spelled(layer, chord)] = projectAction;
      layer[spelled(layer, chord)] = action;
    }
    layers[mode] = layer;
  }

  /** Why a project action's `chord` does not run it: the prompt's own keys go first. */
  const heldFromProject = (chord: string, id: string): string | null => {
    if (!projectKeys[chord]?.endsWith(`.${id}`)) return "a later shortcut has the key";
    const first = Object.entries(layers.compose ?? {}).find(
      ([chords, action]) => !ANSWERS.test(action) && splitChords(chords).includes(chord),
    );
    return first === undefined || first[1] === projectKeys[chord]
      ? null
      : "the key has another use there";
  };
  return {
    layers,
    bindings: rules.map((rule, at): KeyBinding => {
      const { chord } = listed[at]!;
      const action = actionOfCommand(rule.command);
      const script = SCRIPT.exec(rule.command)?.[1];
      const why =
        listed[at]!.why ??
        (script === undefined || chord === null ? null : heldFromProject(chord, script));
      const does =
        script !== undefined
          ? `Run the project action "${script}"`
          : action === null
            ? rule.command
            : describeAction(action, homesOf(action)[0] ?? "compose");
      return {
        keys: safe(chord === null ? rule.key : chordLabel(chord)),
        description: safe(
          why !== null
            ? `${does}: unavailable, ${why}`
            : listed[at]!.except === null
              ? does
              : `${does} (not everywhere: ${listed[at]!.except})`,
        ),
      };
    }),
  };
}

/** A rule's own words come from other machines: one line, no control characters. */
const safe = (text: string) => oneLine(plainLines(text));

/**
 * The keys in effect: the built-in ones, under the user's saved `rules`, under keymap.json
 * as it is now (`file`). `held` is keymap.json as the engine was started with it, whose
 * top-level entries it keeps.
 */
export function liveKeys(
  input: Omit<Parameters<typeof savedKeys>[0], "layers"> & {
    readonly held: Record<string, unknown>;
  },
): SavedKeys {
  const { file, held } = input;
  const saved = savedKeys({ ...input, layers: reboundLayers(file, held) });
  return { ...saved, layers: withAddedKeys(saved.layers, file, held) };
}

/** The modes `action` gets a saved key in. */
function homesOf(action: string): ReadonlyArray<string> {
  const built = Object.entries<KeymapLayer>(KEYMAP_LAYERS)
    // The arrows walk threads there; the list names its actions in its own way.
    .filter(([mode, layer]) => mode !== "filter" && Object.values(layer).includes(action))
    .map(([mode]) => mode);
  if (built.length > 0 && !built.every((mode) => mode === "global" || mode === "leader"))
    return built;
  const prompts = OF_THE_THREAD.has(action) ? ["compose"] : ["compose", "newThread"];
  if (built.includes("global")) return ["global", ...prompts];
  return [...prompts, ...PANES, ...(action.startsWith("terminal.") ? ["terminal"] : [])];
}

/**
 * A spelling of `chord` that `layer` does not have, by repeating it: one key can then run a
 * second action when the first is declined, and an entry of keymap.json the engine still
 * holds, which names the chord once, never replaces a saved one.
 */
function spelled(layer: KeymapLayer, chord: string): string {
  let text = `${chord}, ${chord}`;
  while (Object.hasOwn(layer, text)) text += `, ${chord}`;
  return text;
}
