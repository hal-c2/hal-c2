import { printable } from "../../controlCharacters.ts";
import { type Json, object } from "./providerInstance.ts";

// Which coding agents the MC's machine has, the one thing each needs now, and the commands
// that get one or sign it in. The Welcome page (`welcome.ts`) shows it; nothing here asks,
// starts or probes anything.

/** What the page reads of a provider entry. */
export interface AgentProvider {
  readonly instanceId: string;
  readonly driver: string;
  readonly displayName?: string;
  readonly enabled?: boolean;
  readonly installed?: boolean;
  readonly status?: string;
  readonly availability?: string;
  readonly unavailableReason?: string;
  readonly auth?: { readonly status?: string };
  readonly message?: string;
  readonly binary?: { readonly path?: string };
  readonly setup?: { readonly canInstall?: boolean };
}

export type AgentNeed = "checking" | "disabled" | "install" | "attention" | "signIn" | "ready";

/** From the least usable to the most: of an agent's instances the page shows the best one. */
const NEEDS: ReadonlyArray<AgentNeed> = [
  "checking",
  "disabled",
  "install",
  "attention",
  "signIn",
  "ready",
];

interface BuiltInAgent {
  readonly driver: string;
  readonly label: string;
  /** Its program, and the words after it that sign in; null: it signs in on the Providers page. */
  readonly login: { readonly program: string; readonly words: string } | null;
  /** The command that installs it, where one does. */
  readonly install?: { readonly unix: string; readonly windows: string };
  /** Where its makers say how to install it. */
  readonly site?: string;
}

const npmPi = "npm install -g @earendil-works/pi-coding-agent";

/** The agents HAL-C2 knows, A to Z: the MC has no entry for most that are not installed. */
export const BUILT_IN_AGENTS: ReadonlyArray<BuiltInAgent> = [
  { driver: "antigravity", label: "Antigravity", login: null },
  {
    driver: "claudeAgent",
    label: "Claude",
    login: { program: "claude", words: " auth login" },
    install: {
      unix: "curl -fsSL https://claude.ai/install.sh | bash",
      windows: "irm https://claude.ai/install.ps1 | iex",
    },
  },
  {
    driver: "codex",
    label: "Codex",
    login: { program: "codex", words: " login" },
    install: {
      unix: "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
      windows: "irm https://chatgpt.com/codex/install.ps1 | iex",
    },
  },
  { driver: "cursor", label: "Cursor", login: null, site: "https://cursor.com/cli" },
  {
    driver: "grok",
    label: "Grok",
    login: { program: "grok", words: " login" },
    site: "https://x.ai/cli",
  },
  { driver: "muse", label: "Muse Code", login: { program: "muse", words: " login" } },
  {
    driver: "opencode",
    label: "OpenCode",
    login: { program: "opencode", words: " auth login" },
    site: "https://opencode.ai",
  },
  {
    driver: "pi",
    label: "Pi",
    // Pi signs in from its own screen.
    login: { program: "pi", words: "" },
    install: { unix: npmPi, windows: npmPi },
  },
];

export const builtIn = (driver: string): BuiltInAgent | undefined =>
  BUILT_IN_AGENTS.find((agent) => agent.driver === driver);

export function needOf(provider: AgentProvider): AgentNeed {
  if (provider.enabled === false || provider.status === "disabled") return "disabled";
  // The MC words an entry it has not looked at yet this way.
  if (provider.status !== "ready" && provider.message?.startsWith("Checking ")) return "checking";
  // An entry that cannot run now says why; it is not an agent to go and get.
  if (provider.availability === "unavailable") return "attention";
  if (provider.installed === false) return "install";
  if (provider.auth?.status === "unauthenticated") return "signIn";
  return provider.status === "ready" ? "ready" : "attention";
}

export interface FoundAgent {
  readonly provider: AgentProvider;
  readonly name: string;
  readonly need: Exclude<AgentNeed, "install">;
}

/** Words from a machine or an agent, as a row or a question shows them. */
export const oneLine = (text: string): string => printable(text).replace(/\s+/g, " ").trim();

const nameOf = (provider: AgentProvider) =>
  oneLine(provider.displayName ?? builtIn(provider.driver)?.label ?? provider.instanceId);

/**
 * The agents on the machine and the ones that are not, both A to Z. A built-in agent is listed
 * once, as its most usable instance; those added from the registry or a plugin each on their own.
 */
export function agentsOf(providers: ReadonlyArray<AgentProvider>): {
  readonly found: ReadonlyArray<FoundAgent>;
  readonly missing: ReadonlyArray<BuiltInAgent>;
} {
  const best = new Map<string, AgentProvider>();
  for (const provider of providers) {
    const key = builtIn(provider.driver) ? provider.driver : `instance ${provider.instanceId}`;
    const other = best.get(key);
    if (other && NEEDS.indexOf(needOf(other)) >= NEEDS.indexOf(needOf(provider))) continue;
    best.set(key, provider);
  }
  const found = [...best.values()].flatMap((provider): FoundAgent[] => {
    const need = needOf(provider);
    if (need !== "install") return [{ provider, name: nameOf(provider), need }];
    // Nothing else lists one that is no agent of ours.
    return builtIn(provider.driver)
      ? []
      : [{ provider, name: nameOf(provider), need: "attention" }];
  });
  return {
    found: found.sort((a, b) => a.name.localeCompare(b.name)),
    missing: BUILT_IN_AGENTS.filter(
      ({ driver }) => !found.some(({ provider }) => provider.driver === driver),
    ),
  };
}

/** A path as the machine's shell takes it, in quotes only where it needs them. */
function quoted(path: string, windows: boolean): string {
  if ((windows ? /^[\w./:\\-]+$/ : /^[\w./:-]+$/).test(path)) return path;
  if (windows) return `& '${path.replaceAll("'", "''")}'`;
  const inQuotes = (text: string) => `'${text.replaceAll("'", `'"'"'`)}'`;
  // The shell finds the home folder only outside them.
  if (/^~\/[\w./:-]+$/.test(path)) return path;
  return path.startsWith("~/") ? `~/${inQuotes(path.slice(2))}` : inQuotes(path);
}

/** The program an instance runs: the copy the MC found, else the path set for it, else its name. */
function programOf(provider: AgentProvider, settings: Json, plain: string): string {
  const own = object(object(object(settings.providerInstances)[provider.instanceId]).config);
  const slot = object(object(settings.providers)[provider.driver]);
  const paths = [provider.binary?.path, own.binaryPath, slot.binaryPath];
  return (
    paths.find(
      (path): path is string =>
        // One with a control character in it would type more than a path.
        typeof path === "string" && path.trim() !== "" && !/[\p{Cc}\p{Cf}]/u.test(path),
    ) ?? plain
  );
}

/** The command that signs the agent in, or null when it does so on the Providers page. */
export function signInCommand(
  provider: AgentProvider,
  settings: Json,
  windows: boolean,
): string | null {
  const login = builtIn(provider.driver)?.login;
  if (!login) return null;
  return `${quoted(programOf(provider, settings, login.program), windows)}${login.words}`;
}
