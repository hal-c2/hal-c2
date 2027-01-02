import type { SavedKeybindingRule } from "@hal-c2/contracts";
import {
  chordLabel,
  describeAction,
  hasOverrides,
  KEYMAP_LAYERS,
  KEYMAP_PARITY,
  type KeymapLayer,
  LEADER_ACTIONS,
  liveGroups,
  mergedLayer,
  normalizeChord,
  rebindFile,
  retiredKeys,
} from "../../keymap.ts";
import { projectActionKeymap } from "../../projectActions.ts";
import { liveKeys } from "../../savedKeys.ts";
import type { TuiMode } from "../layoutState.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";

/**
 * The keys themselves: help for what has focus (F1), the leader layer (the leader key)
 * and rebinding a chord from the client, or resetting every one. Owns the published `keybindings`
 * layers, which ShellKeymap binds, so a rebind is live at once, and so is a shortcut the user
 * saves on another client. The order of who has the last word is savedKeys.ts's.
 */
export function createKeysFeature(
  kit: FeatureKit,
  options: {
    /** Persist a rebind to the user's keymap.json. */
    readonly saveKeymap?: ((action: string, chord: string) => void) | undefined;
    /** Set the user's keymap.json aside; answers where it went. */
    readonly resetKeymap?: (() => string | null) | undefined;
    /** Whether the terminal sends every key with its modifiers, and word of a change. */
    readonly tellsKeysApart?: (() => boolean) | undefined;
    readonly onKeyReporting?: ((changed: () => void) => () => void) | undefined;
  },
): Feature {
  // What the engine was started with: it keeps these, whatever the file says later.
  const atStart = { ...kit.keymapOverrides };
  // The home MC's: the rules belong to its cluster, whose machines share them.
  let rules: ReadonlyArray<SavedKeybindingRule> = [];
  let projectKeys: KeymapLayer = {};
  let layers: Record<string, KeymapLayer> = {};
  /** Works the keys out anew from all they come from, so nothing of an earlier rule stays. */
  const publish = () => {
    const live = liveKeys({
      held: atStart,
      file: kit.keymapOverrides,
      rules,
      projectKeys,
      tellsKeysApart: options.tellsKeysApart?.() ?? true,
    });
    layers = live.layers;
    kit.state.set("projectActionKeys", projectKeys);
    kit.state.set("keybindings", {
      layers,
      groups: [
        ...liveGroups(layers, kit.keymapOverrides),
        ...(live.bindings.length > 0
          ? [{ title: "Saved shortcuts", bindings: live.bindings, inFull: true }]
          : []),
      ],
      parity: KEYMAP_PARITY,
      // Moved away or reset since the start.
      retired: retiredKeys(atStart, layers, kit.keymapOverrides),
    });
  };

  /** The chords live in `mode`: its layer, over the global one everywhere but the terminal. */
  const chordsFor = (mode: TuiMode): Array<[string, string]> => {
    const own = mergedLayer(layers[mode] ?? {}, kit.keymapOverrides);
    const global = mode === "terminal" ? [] : mergedLayer(layers.global ?? {}, kit.keymapOverrides);
    const seen = new Set(own.map(([chord]) => chord));
    return [...own, ...global.filter(([chord]) => !seen.has(chord))];
  };

  const openHelp = () => {
    const mode = kit.mode();
    kit.menu({
      title: `keys · ${mode}`,
      options: chordsFor(mode).map(([chord, action]) => ({
        label: chordLabel(chord),
        description: describeAction(action, mode),
        value: chord,
      })),
      onChoose: () => {},
      returnMode: mode,
    });
  };

  /** The open leader menu's title, which is also what closes it. */
  let leaderTitle = "";
  const openLeader = () => {
    const returnMode = kit.mode();
    leaderTitle = kit.keyName("leader.open") ?? "leader";
    const then = mergedLayer(layers.leader ?? {}, kit.keymapOverrides);
    kit.menu({
      title: leaderTitle,
      options: LEADER_ACTIONS.flatMap((entry) => {
        const chord = then.find(([, action]) => action === `leader.run.${entry.key}`)?.[0];
        if (chord === undefined) return [];
        const key = chord.length === 1 ? chord : chordLabel(chord);
        return [{ label: `${key}  ${entry.title}`, value: entry.key }];
      }),
      onChoose: (key) => runLeader(key),
      mode: "leader",
      returnMode,
    });
  };
  const runLeader = (key: string) => {
    const entry = LEADER_ACTIONS.find((candidate) => candidate.key === key);
    kit.closeMenu(leaderTitle);
    if (entry) kit.dispatch(entry.action);
  };

  /** Every action the prompt's chords run, or ran before the file took its key. */
  const rebindable = () => {
    const actions = new Map<string, string>();
    for (const [, action] of [
      ...chordsFor("compose"),
      ...Object.entries(KEYMAP_LAYERS.global),
      ...Object.entries(KEYMAP_LAYERS.compose),
    ]) {
      if (!actions.has(action)) actions.set(action, describeAction(action, "compose"));
    }
    return [...actions].map(([action, title]) => ({ action, title }));
  };
  const chordsOf = (action: string) =>
    chordsFor("compose")
      .filter(([, bound]) => bound === action)
      .map(([chord]) => chordLabel(chord))
      .join(", ");

  const askChord = (action: string, title: string) =>
    kit.ask({
      label: `key for ${title}`,
      placeholder: "A chord, like Ctrl+T",
      returnMode: kit.mode() === "ask" ? "compose" : kit.mode(),
      onSubmit: (text) => rebind(action, title, text),
    });

  const rebind = (action: string, title: string, text: string) => {
    const chord = normalizeChord(text);
    if (chord === null) {
      kit.status(`"${text}" is not a key chord.`, "warning");
      return;
    }
    const owner = chordsFor("compose").find(
      ([bound, boundAction]) =>
        boundAction !== action && bound.split(",").some((part) => part.trim() === chord),
    );
    if (owner) {
      kit.status(
        `${chordLabel(chord)} is already ${describeAction(owner[1], "compose")}.`,
        "warning",
      );
      return;
    }
    replaceOverrides(rebindFile(kit.keymapOverrides, action, chord));
    publish();
    options.saveKeymap?.(action, chord);
    kit.status(`${title} → ${chordLabel(chord)}`, "success");
  };

  const replaceOverrides = (file: Record<string, unknown>) => {
    for (const key of Object.keys(kit.keymapOverrides)) delete kit.keymapOverrides[key];
    Object.assign(kit.keymapOverrides, file);
  };

  const askReset = () => {
    if (!hasOverrides(kit.keymapOverrides)) {
      kit.status("Every key is the default already.");
      return;
    }
    kit.menu({
      title: "reset every key?",
      options: [
        { label: "Keep my keys", value: "keep" },
        { label: "Reset to the defaults", value: "reset" },
      ],
      onChoose: (choice) => {
        if (choice === "reset") reset();
      },
      returnMode: kit.mode(),
    });
  };

  const reset = () => {
    let aside: string | null | undefined;
    try {
      aside = options.resetKeymap?.();
    } catch (error) {
      kit.status(`The keys were not reset: ${errorText(error)}`, "error");
      return;
    }
    replaceOverrides({});
    publish();
    kit.status(
      `Every key is the default again.${aside ? ` Yours are kept in ${aside}.` : ""}`,
      "success",
    );
  };

  const RESET = "keymap.reset";
  const openRebind = () => {
    const returnMode = kit.mode();
    kit.menu({
      title: "rebind",
      options: [
        ...rebindable().map((entry) => ({
          label: entry.title,
          description: chordsOf(entry.action) || "unbound",
          value: entry.action,
        })),
        ...(hasOverrides(kit.keymapOverrides)
          ? [{ label: "Reset every key…", description: "back to the defaults", value: RESET }]
          : []),
      ],
      onChoose: (action) =>
        action === RESET
          ? askReset()
          : askChord(
              action,
              rebindable().find((entry) => entry.action === action)?.title ?? action,
            ),
      returnMode,
    });
  };

  publish();
  const stopRules = kit.client.subscribeKeybindings?.((config) => {
    const next = config.keybindingRules ?? [];
    const nextProjectKeys = projectActionKeymap(config.keybindings);
    // Each reconnection tells them again; only a change draws the keys anew.
    if (Bun.deepEquals([rules, projectKeys], [next, nextProjectKeys])) return;
    rules = next;
    projectKeys = nextProjectKeys;
    publish();
  });
  const stopReporting = options.onKeyReporting?.(publish);
  return {
    dispose: () => {
      stopRules?.();
      stopReporting?.();
    },
    commands: () => [
      {
        id: "help.open",
        title: "Keys for what has focus",
        keyOf: "help.open",
        action: "help.open",
      },
      {
        id: "keymap.rebind",
        title: "Rebind a key…",
        keywords: "keybinding shortcut chord keymap",
        action: "keymap.rebind.open",
      },
      {
        id: RESET,
        title: "Reset every key to the defaults…",
        keywords: "keybinding shortcut chord keymap",
        action: RESET,
      },
    ],
    dispatch: (action, payload) => {
      const leader = /^leader\.run\.(.+)$/.exec(action);
      if (leader) {
        runLeader(leader[1]!);
        return true;
      }
      switch (action) {
        case "help.open":
          openHelp();
          return true;
        case "leader.open":
          openLeader();
          return true;
        case "leader.cancel":
          kit.closeMenu(leaderTitle);
          return true;
        case "keymap.rebind.open":
          openRebind();
          return true;
        case RESET:
          askReset();
          return true;
        case "keymap.rebind": {
          const target = payloadField(payload, "action");
          const chord = payloadField(payload, "chord");
          if (typeof target !== "string" || typeof chord !== "string") return true;
          rebind(
            target,
            rebindable().find((entry) => entry.action === target)?.title ?? target,
            chord,
          );
          return true;
        }
        default:
          return false;
      }
    },
  };
}
