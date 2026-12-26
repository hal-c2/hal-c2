// The QML files of the plugins' parts, as each machine served them (`plugins.file`).
//
// What a machine says of its files (its plugin's version and revision) only decides when they
// are fetched. What came is known by the SHA-256 made of it here, so nothing one machine says
// can make its file pass for another's.
import * as NodeCrypto from "node:crypto";

import type { PluginEntry } from "@hal-c2/contracts";

import type { Machine } from "./sections/shared.ts";

/** What a machine served for a file, or why nothing came. */
export type Served =
  | { readonly text: string; readonly digest: string }
  | { readonly error: string };

/** A part's file on one machine. */
export interface PluginFile {
  readonly machine: Machine;
  readonly plugin: PluginEntry;
  readonly path: string;
}

/** `plugins.file`'s answer. */
export interface WireFile {
  readonly content: string;
  readonly encoding?: string;
  readonly revision?: string | null;
}

interface Kept {
  /** The version and revision it was fetched for: another one is fetched anew. */
  readonly want: string;
  /** The newest fetch: an answer to an earlier one is not taken. */
  readonly ask: number;
  /** Whether the machine has not sent its list since the newest fetch. */
  asked: boolean;
  /** Null until something came; what came before stays while the same is fetched again. */
  served: Served | null;
}

export const digestOf = (served: Served | null): string | null =>
  served && "digest" in served ? served.digest : null;

const wantOf = (plugin: PluginEntry) =>
  JSON.stringify([plugin.version ?? null, plugin.revision ?? null]);
const keyOf = ({ machine, plugin, path }: PluginFile) =>
  JSON.stringify([machine.id, plugin.id, path]);

function read(file: WireFile): Served {
  const bytes = Buffer.from(file.content, file.encoding === "base64" ? "base64" : "utf8");
  return {
    text: bytes.toString("utf8"),
    digest: NodeCrypto.createHash("sha256").update(bytes).digest("hex"),
  };
}

export function createPluginSources(options: {
  readonly fetch: (file: PluginFile) => Promise<WireFile>;
  /** What a machine serves for a file is known, or no longer what it was. */
  readonly changed: () => void;
}) {
  const files = new Map<string, Kept>();
  let asks = 0;

  const take = (key: string, ask: number, served: Served) => {
    const file = files.get(key);
    if (file?.ask !== ask) return;
    const before = file.served;
    file.served = served;
    if (JSON.stringify(before) !== JSON.stringify(served)) options.changed();
  };

  return {
    /** What the machine serves for the file; null while that is not known. */
    of: (file: PluginFile): Served | null => {
      const kept = files.get(keyOf(file));
      return kept?.want === wantOf(file.plugin) ? kept.served : null;
    },
    /** Fetch the file unless it was since the machine last sent its list. */
    ensure: (file: PluginFile) => {
      const key = keyOf(file);
      const want = wantOf(file.plugin);
      const before = files.get(key);
      const same = before?.want === want;
      if (same && before.asked) return;
      const ask = (asks += 1);
      files.set(key, { want, ask, asked: true, served: same ? before.served : null });
      const { revision } = file.plugin;
      void options.fetch(file).then(
        (came) => {
          // Another package answered: the list that names it brings its files.
          if (revision && came.revision && came.revision !== revision) return;
          let served: Served;
          try {
            served = read(came);
          } catch {
            served = { error: `${file.path} did not come whole` };
          }
          take(key, ask, served);
        },
        (error) =>
          take(key, ask, { error: error instanceof Error ? error.message : String(error) }),
      );
    },
    /**
     * The machine sent its list: it changed, or the machine is back, so its files may have
     * changed under the same revision. Each is fetched again when next wanted.
     */
    listed: (machineId: string) => {
      for (const [key, file] of files) {
        if ((JSON.parse(key) as string[])[0] === machineId) file.asked = false;
      }
    },
    /** Let go of every file but these. */
    keep: (named: ReadonlyArray<PluginFile>) => {
      const keys = new Set(named.map(keyOf));
      for (const key of files.keys()) if (!keys.has(key)) files.delete(key);
    },
  };
}
