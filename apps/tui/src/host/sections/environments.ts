import type { TuiConnectionPhase } from "../../connection.ts";
import type { Environments, EnvironmentRoute, KnownEnvironment } from "../../environments.ts";
import { machineGlyph } from "../../icons.ts";
import {
  EnvironmentError,
  type EnvironmentProblem,
  type McTarget,
  type PairingInput,
} from "../../mcDiscovery.ts";
import { printable } from "../../controlCharacters.ts";
import { firstRanked, mcpAddress, mcpCommand } from "../../mcpAddress.ts";
import type {
  SectionHost,
  SectionItem,
  SectionTone,
  SettingsSection,
} from "../settingsSections.ts";
import type { switchable } from "../clusterState.ts";
import { errorText, tickets } from "./shared.ts";

// Settings → Environments: the MCs this terminal client can connect to. Enter
// switches to one, and the rows under the list pair with another. Opening the
// page asks each environment once whether it answers; nothing asks again while
// it is open. A switch signs in to the new environment before the old one is
// left, so a failed one changes nothing.
//
// Below them, the other machines of this MC's cluster, each switched off and on
// for the whole cluster by its MC, which keeps the choice. One that is off is
// not asked anything here either, though this client is paired with it.

const ROUTES: Readonly<Record<EnvironmentRoute, string>> = {
  thisMachine: "This machine",
  link: "Remote link",
  ssh: "SSH",
};

const PROBLEMS: Readonly<Partial<Record<EnvironmentProblem, string>>> = {
  unreachable: "offline",
  untrusted: "not trusted",
  incompatible: "another version",
  revoked: "access revoked",
  unpaired: "not paired",
  mismatched: "another environment",
};

const PHASES: Readonly<Record<TuiConnectionPhase, string>> = {
  connecting: "connecting",
  connected: "connected",
  reconnecting: "reconnecting",
};

/** What the one question asked of an environment came to: the address it was reached at, or why not. */
type Check = "checking" | { readonly at: string } | { readonly error: unknown };

const OFF = { text: "switched off", tone: "dim" } as const;

const checkText = (check: Check): { readonly text: string; readonly tone: SectionTone } => {
  if (check === "checking") return { text: "checking…", tone: "dim" };
  if ("at" in check) return { text: "reachable", tone: "text" };
  const problem = check.error instanceof EnvironmentError ? check.error.problem : null;
  return {
    text: (problem && PROBLEMS[problem]) ?? "cannot connect",
    tone: problem === "unreachable" ? "dim" : "warning",
  };
};

export function environmentsSection(
  host: SectionHost,
  options: {
    readonly environments: Environments;
    readonly phase: () => TuiConnectionPhase;
    /** Why this environment cannot be left now, or null: leaving would lose something. */
    readonly blocked: () => string | null;
    /** The other machines of the cluster that can be switched off, as last read. */
    readonly machines: () => ReturnType<typeof switchable>;
    readonly switchMachine: (id: string, on: boolean) => void;
  },
): SettingsSection {
  const { environments } = options;
  const requests = tickets<"page" | "list" | "switch" | "copy">();
  let known: ReadonlyArray<KnownEnvironment> = [];
  /** By key, and by the environment's id once it is known. */
  const checks = new Map<string, Check>();
  /** The questions of this opening of the page, by key. */
  const checking = new Map<string, Promise<void>>();
  /** The environment whose MCP address was copied last, and how to add it to an agent. */
  let copied: { readonly key: string; readonly command: string } | null = null;
  /** What came of the last switch or pairing, under the row it was about (null: under the list). */
  let failure: { readonly key: string | null; readonly text: string } | null = null;
  /** The switch or pairing under way, as the user reads it. */
  let going: string | null = null;

  const list = async (): Promise<void> => {
    const holds = requests.next("list");
    const listed = await environments.list();
    if (!holds()) return;
    known = listed;
    host.refresh();
  };

  /** Its MC is a machine of the cluster the user switched off: the client leaves it alone. */
  const isOff = (key: string) => options.machines().some(({ id, off }) => off && id === key);

  /** Asks an environment whether it answers, once while the page is open. */
  const ask = (environment: KnownEnvironment, holds: () => boolean): Promise<void> => {
    const { key, current } = environment;
    if (isOff(key)) checking.delete(key);
    if (current || isOff(key) || checking.has(key)) return Promise.resolve();
    const asked = check(environment, holds);
    checking.set(key, asked);
    return asked;
  };

  const check = async ({ key }: KnownEnvironment, holds: () => boolean) => {
    checks.set(key, "checking");
    let outcome: Check;
    let target: McTarget | null = null;
    try {
      target = await environments.reach(key);
      outcome = { at: target.origin };
    } catch (error) {
      outcome = { error };
    }
    if (!holds()) return;
    checks.set(key, outcome);
    // It may be listed under its id, or as part of another entry, from now on.
    if (target) checks.set(target.environmentId, outcome);
    await list();
  };

  /**
   * Signs in with `reach`, then connects there. The newest request wins, and
   * closing the page drops it (a pairing already accepted stays saved).
   */
  const go = (
    say: { readonly going: string; readonly failed: string },
    key: string | null,
    reach: () => Promise<McTarget>,
  ) => {
    const blocked = options.blocked();
    if (blocked !== null) {
      host.status(blocked, "error");
      return;
    }
    const holds = requests.next("switch");
    failure = null;
    going = say.going;
    host.status(`${going}…`, "busy");
    host.refresh();
    void host.track(
      reach().then(
        (target) => {
          if (!holds()) return undefined;
          going = null;
          // The user may have started something meanwhile. What was paired is listed all the same.
          const reason = options.blocked();
          if (reason === null) {
            environments.open(target);
            return undefined;
          }
          checks.set(target.environmentId, { at: target.origin });
          host.status(reason, "error");
          return list();
        },
        (error: unknown) => {
          if (!holds()) return undefined;
          going = null;
          failure = { key, text: errorText(error) };
          if (key !== null) checks.set(key, { error });
          const here = known.find((environment) => environment.current)?.label;
          host.status(`${say.failed}${here ? `; still on ${here}` : ""}.`, "error");
          return list();
        },
      ),
    );
  };

  const askAll = () => {
    const holds = requests.held("page");
    return Promise.all(known.map((environment) => ask(environment, holds)));
  };

  const activate = ({ key, label, current }: KnownEnvironment) => {
    if (current) host.status(`Already on ${label}.`);
    else if (isOff(key)) host.status(`${label} is switched off. Switch it on first.`, "warning");
    else
      go({ going: `Connecting to ${label}`, failed: `Could not connect to ${label}` }, key, () =>
        environments.reach(key),
      );
  };

  /** Pairs with the input; `to` is the environment the user is adding an address to. */
  const pair = (input: PairingInput, to?: KnownEnvironment) =>
    go({ going: "Pairing", failed: "Could not pair" }, null, () =>
      environments.pair(input, to?.key),
    );

  const askLink = (to?: KnownEnvironment) =>
    host.ask(
      { label: "Pairing link", placeholder: "paste the link the environment shows" },
      (pairingUrl) => {
        if (pairingUrl !== "") pair({ pairingUrl }, to);
      },
    );

  const remove = ({ key, label }: KnownEnvironment) =>
    host.confirm(
      `Remove ${label}? This terminal client forgets it. Coming back needs a new pairing link.`,
      () => {
        environments.remove(key);
        checks.delete(key);
        failure = null;
        void host.track(list());
      },
    );

  /** Copies the address this client reaches an environment at, as one its agents can use. */
  const copyMcpAddress = async ({ key, label, origin, origins, current }: KnownEnvironment) => {
    const holds = requests.next("copy");
    if (checks.get(key) === "checking") host.status(`Finding how ${label} is reached…`, "busy");
    await checking.get(key);
    if (!holds()) return;
    const check = checks.get(key);
    const reached = current
      ? options.phase() === "connected" && origin
      : typeof check === "object" && "at" in check && check.at;
    const at = reached || firstRanked(origins);
    copied = { key, command: mcpCommand(label, at) };
    host.refresh();
    if (host.copyToClipboard(mcpAddress(at))) host.status(`Copied ${mcpAddress(at)}.`, "success");
    else host.status("This terminal cannot copy; the address is on the page.", "warning");
  };

  const copyCommand = (command: string) =>
    host.copyToClipboard(command)
      ? host.status("Command copied.", "success")
      : host.status("This terminal cannot copy; the command is on the page.", "warning");

  const mcpRows = (environment: KnownEnvironment): SectionItem[] => {
    const { key, label } = environment;
    const command = copied?.key === key ? copied.command : null;
    return [
      {
        kind: "row",
        id: `environment-mcp-${key}`,
        label: `Copy the MCP address of ${label}`,
        run: () => void host.track(copyMcpAddress(environment)),
      },
      ...(command === null
        ? []
        : [
            {
              kind: "note",
              text: `To add it to Claude Code, with a credential of that MC: ${command}`,
              tone: "dim",
              indent: 2,
            } as const,
            {
              kind: "row",
              id: `environment-mcp-command-${key}`,
              label: "  Copy this command",
              run: () => copyCommand(command),
            } as const,
          ]),
    ];
  };

  const rowsFor = (environment: KnownEnvironment): SectionItem[] => {
    const { key, label } = environment;
    const { text, tone } = environment.current
      ? {
          text: PHASES[options.phase()],
          tone: options.phase() === "connected" ? ("success" as const) : ("warning" as const),
        }
      : isOff(key)
        ? OFF
        : checkText(checks.get(key) ?? "checking");
    return [
      {
        kind: "row",
        id: `environment-${key}`,
        label: `${machineGlyph(environment.machine)} ${label}`,
        value: `${text} · ${ROUTES[environment.route]} · ${environment.origin}`,
        tone,
        run: () => activate(environment),
      },
      ...(failure?.key === key
        ? [{ kind: "note", text: failure.text, tone: "error", indent: 2 } as const]
        : []),
      ...environment.learned.map(
        ({ origin, kind }) =>
          ({
            kind: "note",
            text: `Also at ${origin} (${kind === "lan" ? "local network" : "tailnet"}, found automatically)`,
            tone: "dim",
            indent: 2,
          }) as const,
      ),
      ...(environment.extendable
        ? [
            {
              kind: "row",
              id: `environment-address-${key}`,
              label: `  Add an address for ${label}`,
              run: () => askLink(environment),
            } as const,
          ]
        : []),
      ...(environment.removable
        ? [
            {
              kind: "row",
              id: `environment-remove-${key}`,
              label: `  Remove ${label}`,
              tone: "warning",
              run: () => remove(environment),
            } as const,
          ]
        : []),
    ];
  };

  const machineRows = (): SectionItem[] =>
    options.machines().map(({ id, label, connected, off }) => ({
      kind: "row",
      id: `environment-switch-${id}`,
      label: printable(label),
      value: off
        ? `${OFF.text} · Enter switches it on`
        : `${connected ? "connected" : "offline"} · Enter switches it off`,
      tone: off || !connected ? "dim" : "success",
      run: () => options.switchMachine(id, off),
    }));

  const adding: ReadonlyArray<SectionItem> = [
    { kind: "heading", text: "Add an environment" },
    {
      kind: "row",
      id: "environment-pair-link",
      label: "Pair with a pairing link",
      run: () => askLink(),
    },
    {
      kind: "row",
      id: "environment-pair-host",
      label: "Pair with a host and code",
      run: () =>
        host.ask({ label: "Host", placeholder: "192.168.1.20:3780" }, (address) => {
          if (address === "") return;
          host.ask({ label: "Pairing code" }, (pairingCode) => {
            if (pairingCode !== "") pair({ host: address, pairingCode });
          });
        }),
    },
  ];

  return {
    id: "environments",
    commands: () => [
      {
        id: "section.environments",
        title: "Environments",
        keywords:
          "switch environment machine server connect pair pairing link host code remote ssh mcp address",
        action: "section.open",
        payload: { id: "environments" },
      },
    ],
    open: () => {
      requests.voidAll();
      failure = null;
      going = null;
      checks.clear();
      checking.clear();
      copied = null;
      void host.track(list().then(askAll));
    },
    // One switched back on is asked what one that was on already answered.
    clusterChanged: () => {
      void host.track(askAll());
      host.refresh();
    },
    close: () => {
      if (going !== null) host.status("Stopped connecting.");
      going = null;
      requests.voidAll();
    },
    page: () => ({
      title: "environments",
      items: [
        { kind: "heading", text: "Environments" },
        // Nothing to choose until the list is read, so the page opens on its first environment.
        ...(known.length === 0
          ? []
          : [
              ...known.flatMap(rowsFor),
              { kind: "blank" } as const,
              ...(machineRows().length === 0
                ? []
                : [
                    { kind: "heading", text: "Machines of this cluster" } as const,
                    ...machineRows(),
                    { kind: "blank" } as const,
                  ]),
              ...adding,
            ]),
        ...(failure !== null && failure.key === null
          ? [{ kind: "note", text: failure.text, tone: "error" } as const]
          : []),
        ...(going === null ? [] : [{ kind: "note", text: `${going}…`, tone: "accent" } as const]),
        ...(known.length === 0
          ? []
          : [
              { kind: "blank" } as const,
              { kind: "heading", text: "Agents outside HAL-C2" } as const,
              ...known.flatMap(mcpRows),
            ]),
      ],
    }),
  };
}
