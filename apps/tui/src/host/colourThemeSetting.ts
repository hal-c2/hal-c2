import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** The colour theme this device uses, and the environment's default it last applied. */
export interface ColourThemeRecord {
  /** A built-in theme's id or `environmentThemeKey`; null until one is chosen. */
  readonly pick: string | null;
  /** `defaultThemeGeneration` of the last default applied, so it is applied once. */
  readonly applied: string | null;
}

export interface ColourThemeStore {
  readonly load: () => ColourThemeRecord;
  readonly save: (record: ColourThemeRecord) => void;
}

export const COLOUR_THEME_FILE = "colour-theme.json";

const NOTHING: ColourThemeRecord = { pick: null, applied: null };

/** Kept only while the client runs (the default, and what tests use). */
export function memoryColourTheme(initial: ColourThemeRecord = NOTHING): ColourThemeStore {
  let current = initial;
  return {
    load: () => current,
    save: (record) => {
      current = record;
    },
  };
}

/**
 * Kept in a JSON file. What was applied is kept per environment: each machine's
 * `hal-c2 theme set` is its own act, so another MC neither replays nor swallows it.
 */
export function fileColourTheme(path: string, environmentId: string): ColourThemeStore {
  const read = (): { pick?: unknown; applied?: Record<string, unknown> } => {
    try {
      const value: unknown = JSON.parse(NodeFS.readFileSync(path, "utf8"));
      return typeof value === "object" && value !== null ? value : {};
    } catch {
      return {};
    }
  };
  const text = (value: unknown) => (typeof value === "string" ? value : null);
  const saved = read();
  // Held in memory too: a file that cannot be written still holds for this run.
  const memory = memoryColourTheme({
    pick: text(saved.pick),
    applied: text(saved.applied?.[environmentId]),
  });
  return {
    load: memory.load,
    save: (record) => {
      memory.save(record);
      try {
        const applied = { ...read().applied, [environmentId]: record.applied };
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        NodeFS.writeFileSync(path, `${JSON.stringify({ pick: record.pick, applied })}\n`);
      } catch {
        // The choice still holds for this run.
      }
    },
  };
}

/**
 * The default to apply (`hal-c2 theme set`), or null to leave the client alone:
 * none is set, this set was applied already, or the environment does not (yet)
 * publish the theme it names. The generation carries the set time, so setting
 * the same theme again still acts.
 */
export function defaultThemeToApply<Theme extends { readonly id: string }>(input: {
  readonly defaultTheme: string;
  readonly defaultThemeSetAt: string;
  readonly applied: string | null;
  readonly published: ReadonlyArray<Theme>;
}): { readonly theme: Theme; readonly generation: string } | null {
  const { defaultTheme, defaultThemeSetAt, applied, published } = input;
  const theme = published.find((entry) => entry.id === defaultTheme);
  if (!theme) return null;
  const generation = defaultThemeSetAt ? `${defaultTheme}@${defaultThemeSetAt}` : defaultTheme;
  return generation === applied ? null : { theme, generation };
}
