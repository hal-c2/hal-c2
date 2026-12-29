import type { AgentSetup } from "../agentSetup.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import type { WelcomeStore } from "../welcomeSetting.ts";
import type { RecentImport } from "./agentImport.ts";
import { type Json, object } from "./providerInstance.ts";
import { providerUpdates } from "./providerUpdates.ts";
import { registryAgents } from "./registryAgents.ts";
import { effectiveScopes } from "./secrets.ts";
import { errorText, LOCAL } from "./shared.ts";
import {
  type AgentProvider,
  agentsOf,
  builtIn,
  type FoundAgent,
  oneLine,
  signInCommand,
} from "./welcomeAgents.ts";

// The Welcome page: the agents on the MC's machine with the one thing each needs, and the
// import of the projects they worked on. It opens by itself on a new installation (`host.ts`
// decides that) and from Settings and the palette after. Everything it does is done by the
// parts the settings pages use: their updates, their import, their Providers page.

export interface WelcomeOptions {
  readonly store: WelcomeStore;
  readonly setup: AgentSetup;
  readonly recent: RecentImport;
  /** Leaves the page for the conversation. */
  readonly leave: () => void;
  /** Opens another settings page, which comes back to this one. */
  readonly visit: (payload: { readonly id: string; readonly instanceId?: string }) => void;
}

/** What the page needs to know of the MC's machine. */
interface Facts {
  readonly label: string;
  readonly cwd: string | null;
  readonly windows: boolean;
  readonly settings: Json;
}

const text = (value: unknown): string | null =>
  typeof value === "string" && value !== "" ? value : null;

export function welcomeSection(host: SectionHost, options: WelcomeOptions): SettingsSection {
  const { client } = host;
  const { recent, setup, store } = options;
  let providers: ReadonlyArray<AgentProvider> | null = null;
  let facts: Facts | null = null;
  let error: string | null = null;
  /** Reads and pushes, so that an answer older than a push or a later read is dropped. */
  let reads = 0;
  let pushes = 0;
  /** What this session may do; null until the MC says, which leaves it to the MC. */
  let scopes: ReadonlySet<string> | null = null;
  let unfollow = () => {};
  let importing = false;
  let looked = false;
  /** The user opened or closed the list of agents to add; null: it opens when there is none. */
  let adding: boolean | null = null;
  /** The agents are being asked again, for this one or (null) for all. */
  let checking: { readonly driver: string | null } | null = null;
  /** The agent whose install the open question is about. */
  let asking: string | null = null;
  /** The row the user left the page by. */
  let leftBy: string | null = null;

  const may = (scope: string) => scopes === null || scopes.has(scope);
  const updates = providerUpdates(host, () => may("providers:manage"));

  const told = (next: unknown) => {
    providers = (next ?? []) as ReadonlyArray<AgentProvider>;
    updates.told(providers);
    if (asking !== null && !agentsOf(providers).missing.some(({ driver }) => driver === asking)) {
      const name = builtIn(asking)?.label;
      asking = null;
      host.dismiss();
      host.status(`${name} is on this machine now.`, "success");
    }
    host.refresh();
  };

  const read = () => {
    const mine = ++reads;
    const pushed = pushes;
    void host.track(
      client.getServerConfig().then(
        (config) => {
          if (mine !== reads) return;
          const said = config as unknown as Json;
          const environment = object(said.environment);
          facts = {
            label: oneLine(text(environment.label) ?? "this machine"),
            cwd: text(said.cwd),
            windows: object(environment.platform).os === "windows",
            settings: object(said.settings),
          };
          error = null;
          if (pushed === pushes) told(said.providers);
          host.refresh();
        },
        (cause) => {
          if (mine !== reads) return;
          error = errorText(cause);
          host.refresh();
        },
      ),
    );
  };

  /** Asks the MC to look at the agents again: after a sign-in or an install, or on request. */
  const check = (driver: string | null) => {
    const mine = { driver };
    checking = mine;
    host.refresh();
    const pushed = pushes;
    void host.track(
      client
        .mcCall<{ readonly providers?: unknown }>("server.refreshProviders", {})
        .then(
          (reply) => {
            if (pushed === pushes && host.isOpen()) told(reply.providers);
          },
          (cause) => {
            if (host.isOpen())
              host.status(`Could not check the agents: ${errorText(cause)}`, "error");
          },
        )
        .finally(() => {
          if (checking === mine) checking = null;
          host.refresh();
        }),
    );
  };

  /** Runs a command for an agent in the terminal, or hands it over where this session may not. */
  const runFor = (
    agent: { driver: string; instanceId?: string },
    title: string,
    command: string,
  ) => {
    if (facts?.cwd == null || !may("terminal:operate")) return handOver(command, "Run it there");
    setup.run({
      title,
      command,
      cwd: facts.cwd,
      windows: facts.windows,
      ...(agent.instanceId === undefined ? {} : { instanceId: agent.instanceId }),
      ended: () => {
        if (host.isOpen()) check(agent.driver);
      },
    });
  };
  const handOver = (what: string, how: string) => {
    const copied = host.copyToClipboard(what) ? "Copied " : "";
    host.status(`${copied}${what} · ${how}, then choose Check again.`);
  };

  const visit = (row: string, payload: Parameters<WelcomeOptions["visit"]>[0]) => {
    leftBy = row;
    options.visit(payload);
  };

  const row = (
    id: string,
    label: string,
    value: string,
    tone: "dim" | "accent" | "success" | "warning" | "error",
    run?: () => void,
  ): SectionItem => ({ kind: "row", id, label, value, tone, ...(run ? { run } : {}) });

  const foundRows = ({ provider, name, need }: FoundAgent): SectionItem[] => {
    const id = `agent-${provider.instanceId}`;
    const toProvider = () => visit(id, { id: "providers", instanceId: provider.instanceId });
    if (need === "checking" || checking?.driver === provider.driver) {
      return [row(id, name, "Checking…", "dim")];
    }
    if (need === "signIn") {
      const command = signInCommand(provider, facts?.settings ?? {}, facts?.windows === true);
      return [
        row(id, name, "Sign in", "accent", () =>
          command === null ? toProvider() : runFor(provider, `Sign in to ${name}`, command),
        ),
      ];
    }
    if (need === "disabled") return [row(id, name, "Off · Turn on", "dim", toProvider)];
    if (need === "attention") {
      const why = provider.unavailableReason ?? provider.message;
      return [
        row(id, name, "Needs attention", "warning", toProvider),
        ...(why ? [{ kind: "note" as const, text: oneLine(why), indent: 2 }] : []),
      ];
    }
    const update = updates
      .rows()
      .find(
        (each) =>
          each.kind === "row" && each.id === `provider-${LOCAL.id}\u0000${provider.instanceId}`,
      );
    return [
      update?.kind === "row" ? { ...update, id, label: name } : row(id, name, "Ready", "success"),
    ];
  };

  const missingRow = ({
    driver,
    label,
    install,
    site,
  }: NonNullable<ReturnType<typeof builtIn>>) => {
    const id = `missing-${driver}`;
    if (checking?.driver === driver) return row(id, label, "Checking…", "dim");
    if (install) {
      const command = facts?.windows ? install.windows : install.unix;
      return row(id, label, "Install", "accent", () => {
        asking = driver;
        host.confirm(
          `Install ${label} on ${facts?.label ?? "this machine"}? This runs:\n${command}`,
          () => {
            asking = null;
            runFor({ driver }, `Install ${label}`, command);
          },
          () => {
            asking = null;
          },
        );
      });
    }
    const entry = providers?.find((provider) => provider.driver === driver);
    if (entry) {
      return row(id, label, "Set up", "accent", () =>
        visit(id, { id: "providers", instanceId: entry.instanceId }),
      );
    }
    return site
      ? row(id, label, site, "accent", () => handOver(site, `Install ${label} from there`))
      : row(id, label, "Not found", "dim", () =>
          host.status(
            `Install ${label} on ${facts?.label ?? "this machine"}, then choose Check again.`,
          ),
        );
  };

  const registry = registryAgents(host, () => {
    read();
    check(null);
  });

  const start = () => {
    store.markDone();
    if (importing) recent.start();
    options.leave();
  };
  recent.follow(() => host.refresh());

  const agentItems = (): SectionItem[] => {
    if (error !== null) {
      return [
        { kind: "note", text: `Could not read the agents: ${oneLine(error)}`, tone: "error" },
        { kind: "row", id: "retry", label: "Try again", run: read },
      ];
    }
    if (providers === null || facts === null) {
      // A row, so that the selection starts here and goes on to the first agent.
      return [{ kind: "row", id: "checking", label: "Checking the agents…" }];
    }
    const { found, missing } = agentsOf(providers);
    const items = found.flatMap(foundRows);
    if (found.length === 0) items.push({ kind: "note", text: "No agent was found." });
    const open = adding ?? found.length === 0;
    items.push({
      kind: "row",
      id: "more",
      label: `${open ? "▾" : "▸"} Add more agents`,
      run: () => {
        adding = !open;
        host.refresh();
      },
    });
    if (open) {
      items.push(row("registry", "ACP Registry", "Search", "accent", registry.ask));
      items.push(...missing.map(missingRow));
    }
    items.push(
      checking?.driver === null
        ? row("check", "Check again", "Checking…", "dim")
        : { kind: "row", id: "check", label: "Check again", run: () => check(null) },
    );
    return items;
  };

  return {
    id: "welcome",
    commands: () => [
      {
        id: "section.welcome",
        title: "Welcome page",
        keywords: "welcome start first run agents install sign in import about settings",
        action: "section.open",
        payload: { id: "welcome" },
      },
    ],
    open: (payload) => {
      const returned = object(payload).returned === true;
      // Back from another page, what was here a moment ago stands until it is read again.
      if (!returned) {
        providers = null;
        importing = object(payload).first === true;
        looked = false;
        adding = null;
        leftBy = null;
      }
      if (importing && !looked) {
        looked = true;
        recent.look();
      }
      unfollow();
      const stopProviders = client.subscribeProviders?.((next) => {
        pushes += 1;
        told(next);
      });
      const stopSettings = client.subscribeServerSettings?.(read);
      unfollow = () => {
        stopProviders?.();
        stopSettings?.();
      };
      updates.open();
      updates.cover([LOCAL]);
      void client.getSessionScopes?.().then(
        (held) => {
          scopes = held === null ? null : effectiveScopes(held);
          host.refresh();
        },
        // Not known: the MC checks what is asked of it.
        () => {},
      );
      read();
      if (leftBy !== null) host.select(leftBy);
    },
    close: () => {
      unfollow();
      unfollow = () => {};
      reads += 1;
      checking = null;
      asking = null;
      registry.close();
      updates.close();
      setup.end();
    },
    back: () => {
      if (registry.close()) {
        host.refresh();
        host.select("registry");
        return true;
      }
      // Leaving the page is an answer to it: it does not come up by itself again.
      store.markDone();
      return false;
    },
    page: () => {
      const title = "Welcome to HAL-C2";
      if (registry.isOpen()) return { title, items: registry.page(facts?.settings ?? {}) };
      const ready =
        facts !== null && agentsOf(providers ?? []).found.some(({ need }) => need === "ready");
      const state = recent.state();
      const items: SectionItem[] = [
        {
          kind: "note",
          text: "HAL-C2 runs the coding agents you already use, side by side. Start with one that is ready.",
        },
        { kind: "heading", text: `Agents on ${facts?.label ?? "this machine"}` },
        ...agentItems(),
        { kind: "heading", text: "Your projects" },
        {
          kind: "row",
          id: "import",
          label: `[${importing ? "x" : " "}] Import recent projects`,
          run: () => {
            importing = !importing;
            if (importing && !looked) {
              looked = true;
              recent.look();
            }
            host.refresh();
          },
        },
        ...(state === null
          ? []
          : [{ kind: "note" as const, text: state.text, tone: state.tone, indent: 4 }]),
        {
          kind: "row",
          id: "review",
          label: "Review all",
          run: () => visit("review", { id: "agentImport" }),
        },
        { kind: "blank" },
        ready
          ? { kind: "row", id: "start", label: "Start", run: start }
          : row("start", "Start", "waits for one ready agent", "dim"),
        { kind: "row", id: "startWithout", label: "Start without an agent", run: start },
      ];
      return { title, items };
    },
  };
}
