import {
  boundPairs,
  chordLabel,
  describeAction,
  KEYMAP_LAYERS,
  KEYMAP_PARITY,
  LEADER_ACTIONS,
  liveGroups,
  mergedLayer,
  moveKey,
  normalizeChord,
  rebindFile,
  reboundLayers,
} from "../../keymap.ts";
import type { TuiMode } from "../layoutState.ts";
import { payloadField, type Feature, type FeatureKit } from "./kit.ts";

/**
 * The keys themselves: help for what has focus (F1), the leader layer (the leader key)
 * and rebinding a chord from the client. Owns the published `keybindings`
 * layers, which ShellKeymap binds, so a rebind is live at once.
 */
export function createKeysFeature(
  kit: FeatureKit,
  options: {
    /** Persist a rebind to the user's keymap.json. */
    readonly saveKeymap?: ((action: string, chord: string) => void) | undefined;
  },
): Feature {
  // What the engine was started with: it keeps these, whatever the file says later.
  const atStart = { ...kit.keymapOverrides };
  let layers = reboundLayers(kit.keymapOverrides);
  /** The "chord action" pairs the engine still holds that have since been moved away. */
  const retired = () => {
    const kept = new Set([
      ...boundPairs(kit.keymapOverrides),
      ...Object.values(layers).flatMap((layer) => boundPairs(layer)),
    ]);
    return boundPairs(atStart).filter((pair) => !kept.has(pair));
  };
  const publish = () =>
    kit.state.set("keybindings", {
      layers,
      groups: liveGroups(layers, kit.keymapOverrides),
      parity: KEYMAP_PARITY,
      retired: retired(),
    });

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
    // An override the engine started with on this chord would drop or take a
    // binding spelled the same way; a repeated chord is one it does not know.
    const taken = chord in atStart && !boundPairs(atStart).includes(`${chord} ${action}`);
    const file = rebindFile(kit.keymapOverrides, action, chord);
    for (const key of Object.keys(kit.keymapOverrides)) delete kit.keymapOverrides[key];
    Object.assign(kit.keymapOverrides, file);
    layers = moveKey(layers, action, taken ? `${chord}, ${chord}` : chord);
    publish();
    options.saveKeymap?.(action, chord);
    kit.status(`${title} → ${chordLabel(chord)}`, "success");
  };

  const openRebind = () => {
    const returnMode = kit.mode();
    kit.menu({
      title: "rebind",
      options: rebindable().map((entry) => ({
        label: entry.title,
        description: chordsOf(entry.action) || "unbound",
        value: entry.action,
      })),
      onChoose: (action) =>
        askChord(action, rebindable().find((entry) => entry.action === action)?.title ?? action),
      returnMode,
    });
  };

  publish();
  return {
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
