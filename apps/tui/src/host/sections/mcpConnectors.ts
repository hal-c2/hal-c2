import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import {
  changeSettings,
  environmentOf,
  errorText,
  type Machine,
  plural,
  readSettings,
} from "./shared.ts";

// Settings → MCP connectors, as the desktop's page (`McpConnectorsSettings.qml`): the MCP
// servers the user configured once on a machine (`mcpConnectors` in its settings), and,
// read only, the servers each project's own .mcp.json adds (`mcpConnectors.projectConfigs`).

interface Entry {
  readonly name: string;
  readonly value?: string;
  readonly sensitive?: boolean;
  readonly valueRedacted?: boolean;
}

interface Connector {
  readonly id: string;
  readonly name: string;
  readonly enabled?: boolean;
  readonly transport?: "stdio" | "http";
  readonly command?: string;
  readonly args?: ReadonlyArray<string>;
  readonly env?: ReadonlyArray<Entry>;
  readonly url?: string;
  readonly headers?: ReadonlyArray<Entry>;
}

interface ProjectServer {
  readonly name: string;
  readonly transport?: string;
  readonly command?: string | null;
  readonly args?: ReadonlyArray<string>;
  readonly url?: string | null;
  readonly overriddenBy?: string | null;
}

interface ProjectConfig {
  readonly projectId: string;
  readonly projectTitle: string;
  readonly source: string;
  readonly state?: string;
  readonly errors?: ReadonlyArray<string>;
  readonly servers?: ReadonlyArray<ProjectServer>;
}

type Kind = "env" | "headers";

const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

/** Why `name` cannot name a connector (`hal-c2` is HAL-C2's own server); null when it can. */
export function nameProblem(name: string, others: ReadonlyArray<string> = []): string | null {
  if (!NAME.test(name) || name === "hal-c2") {
    return "Give it a name (not “hal-c2”): letters, digits, dots, dashes and underscores.";
  }
  return others.includes(name) ? `There is a connector named ${name} already.` : null;
}

/** Whether a connector has what its transport needs to run. */
export function complete(connector: Connector): boolean {
  if (nameProblem(connector.name.trim()) !== null) return false;
  return connector.transport === "http"
    ? /^https?:\/\//.test((connector.url ?? "").trim())
    : (connector.command ?? "").trim().length > 0;
}

/** Arguments on one line, each kept whole: one that is empty or holds a space, quote or backslash is quoted. */
export const joinArgs = (args: ReadonlyArray<string> = []): string =>
  args
    .map((arg) => (/^[^\s"'\\]+$/.test(arg) ? arg : `"${arg.replace(/[\\"]/g, (m) => `\\${m}`)}"`))
    .join(" ");

/** Read a line of arguments back the way a shell would. */
export function splitArgs(text: string): string[] {
  const args: string[] = [];
  let current: string | null = null;
  let quote = "";
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]!;
    if (quote !== "") {
      if (ch === quote) quote = "";
      else if (ch === "\\" && quote === '"' && i + 1 < text.length) current += text[++i]!;
      else current += ch;
    } else if (/\s/.test(ch)) {
      if (current !== null) args.push(current);
      current = null;
    } else if (ch === '"' || ch === "'") {
      quote = ch;
      current = current ?? "";
    } else if (ch === "\\" && i + 1 < text.length) {
      current = (current ?? "") + text[++i]!;
    } else {
      current = (current ?? "") + ch;
    }
  }
  if (current !== null) args.push(current);
  return args;
}

const list = (value: unknown): Connector[] => (Array.isArray(value) ? (value as Connector[]) : []);

const target = (server: ProjectServer): string =>
  server.transport === "http"
    ? (server.url ?? "")
    : [server.command ?? "", ...(server.args ?? [])].join(" ");

/** A secret is shown as set, never by its value. */
const entryValue = (entry: Entry): string =>
  entry.sensitive
    ? entry.valueRedacted
      ? "Secret · set"
      : "Secret · not set"
    : (entry.value ?? "");

export function mcpConnectorsSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  let connectors: Connector[] | null = null;
  let projects: ProjectConfig[] = [];
  let projectError: string | null = null;
  let error: string | null = null;
  // The connector whose page is open, by id; null is the list.
  let openId: string | null = null;
  let generation = 0;

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  const load = () => {
    const asked = ++generation;
    void host.track(
      host
        .machines()
        .then(async (next) => {
          if (asked !== generation) return null;
          machines = next;
          const on = machine();
          if (!on) return null;
          const document = await readSettings(client, on);
          const configs = await client
            .mcCall<{ projects?: ProjectConfig[] }>(
              "mcpConnectors.projectConfigs",
              {},
              environmentOf(on),
            )
            .then(
              (reply) => ({ projects: reply.projects ?? [], failure: null }),
              (cause: unknown) => ({ projects: [] as ProjectConfig[], failure: errorText(cause) }),
            );
          return { document, configs };
        })
        .then(
          (read) => {
            if (asked !== generation || read === null) return;
            connectors = list(read.document.settings.mcpConnectors);
            projects = read.configs.projects;
            projectError = read.configs.failure;
            error = null;
            host.refresh();
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            error = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  /**
   * Change the stored list: read the machine's settings, apply `change` to its connectors
   * and write them back. A redacted secret goes back as read, which keeps what the MC stores.
   */
  const write = (change: (current: Connector[]) => Connector[], saved: string) => {
    const on = machine();
    if (!on) return;
    void host.track(
      changeSettings(client, on, (settings) => ({
        ...settings,
        mcpConnectors: change(list(settings.mcpConnectors)),
      })).then(
        () => {
          host.status(`${saved} saved.`, "success");
          load();
        },
        (cause: unknown) => {
          host.status(`Could not save ${saved.toLowerCase()}: ${errorText(cause)}`, "error");
          load();
        },
      ),
    );
  };

  const patch = (id: string, changes: Partial<Connector>, saved: string) =>
    write((current) => current.map((c) => (c.id === id ? { ...c, ...changes } : c)), saved);

  const patchEntries = (
    id: string,
    kind: Kind,
    change: (entries: ReadonlyArray<Entry>) => Entry[],
    saved: string,
  ) =>
    write(
      (current) => current.map((c) => (c.id === id ? { ...c, [kind]: change(c[kind] ?? []) } : c)),
      saved,
    );

  const refuse = (text: string) => host.status(text, "error");

  const add = () =>
    host.ask({ label: "Connector name, e.g. github" }, (typedName) => {
      const problem = nameProblem(
        typedName,
        (connectors ?? []).map((c) => c.name.trim()),
      );
      if (problem) return refuse(problem);
      host.ask(
        { label: "Command to run, or an http(s) address for an HTTP server" },
        (typedTarget) => {
          const http = /^https?:\/\//.test(typedTarget);
          if (typedTarget === "") return refuse("Give it a command or an http(s) address.");
          const connector: Connector = {
            id: `mcp-${Date.now().toString(36)}-${(connectors ?? []).length}`,
            name: typedName,
            enabled: true,
            transport: http ? "http" : "stdio",
            ...(http
              ? { url: typedTarget, headers: [] }
              : { command: typedTarget, args: [], env: [] }),
          };
          write((current) => [...current, connector], `Connector ${typedName}`);
          openId = connector.id;
        },
      );
    });

  const entryRows = (connector: Connector, kind: Kind): SectionItem[] => {
    const noun = kind === "env" ? "variable" : "header";
    const items: SectionItem[] = [];
    for (const entry of connector[kind] ?? []) {
      const key = `${kind}:${entry.name}`;
      items.push({
        kind: "row",
        id: key,
        label: `${kind === "env" ? "Variable" : "Header"} ${entry.name}`,
        value: entryValue(entry),
        tone: "accent",
        clip: true,
        run: () =>
          host.ask(
            {
              label: `${entry.name}${entry.sensitive ? " (new secret value)" : ""}`,
              value: entry.sensitive ? "" : (entry.value ?? ""),
              trim: false,
              secret: entry.sensitive === true,
            },
            (typed) =>
              patchEntries(
                connector.id,
                kind,
                (all) =>
                  all.map((e) => {
                    if (e.name !== entry.name) return e;
                    // A secret's new value replaces the stored one; left blank, the stored one stays.
                    if (e.sensitive && typed === "") return e;
                    const { valueRedacted: _gone, ...rest } = e;
                    return { ...rest, value: typed };
                  }),
                `${entry.name}`,
              ),
          ),
      });
      items.push({
        kind: "row",
        id: `${key}:secret`,
        label: `${entry.name} is a secret`,
        value: entry.sensitive ? "On" : "Off",
        tone: "accent",
        run: () =>
          patchEntries(
            connector.id,
            kind,
            (all) =>
              all.map((e) => {
                if (e.name !== entry.name) return e;
                if (e.sensitive) {
                  // Back to plain: the stored secret is forgotten and the value typed again.
                  const { sensitive: _s, valueRedacted: _r, ...rest } = e;
                  return { ...rest, value: "" };
                }
                return { ...e, sensitive: true };
              }),
            `${entry.name}`,
          ),
      });
      items.push({
        kind: "row",
        id: `${key}:remove`,
        label: `Remove ${noun} ${entry.name}`,
        run: () =>
          host.confirm(`Remove the ${noun} ${entry.name}?`, () =>
            patchEntries(
              connector.id,
              kind,
              (all) => all.filter((e) => e.name !== entry.name),
              `Removing ${entry.name}`,
            ),
          ),
      });
    }
    items.push({
      kind: "row",
      id: `${kind}:add`,
      label: `Add ${noun}`,
      run: () =>
        host.ask({ label: `${noun === "variable" ? "Variable" : "Header"} name` }, (name) => {
          if (name === "") return refuse("Give it a name.");
          if ((connector[kind] ?? []).some((e) => e.name === name)) {
            return refuse(`There is a ${noun} ${name} already.`);
          }
          patchEntries(
            connector.id,
            kind,
            (all) => [...all, { name, value: "" }],
            `Adding ${name}`,
          );
        }),
    });
    return items;
  };

  const detail = (connector: Connector): SectionItem[] => {
    const http = connector.transport === "http";
    const items: SectionItem[] = [
      {
        kind: "row",
        id: "enabled",
        label: "Enabled",
        value: connector.enabled !== false ? "On" : "Off",
        tone: "accent",
        run: () =>
          patch(
            connector.id,
            { enabled: connector.enabled === false },
            `Connector ${connector.name}`,
          ),
      },
      {
        kind: "row",
        id: "name",
        label: "Name",
        value: connector.name,
        tone: "accent",
        run: () =>
          host.ask({ label: "Connector name", value: connector.name }, (typed) => {
            const problem = nameProblem(
              typed,
              (connectors ?? []).filter((c) => c.id !== connector.id).map((c) => c.name.trim()),
            );
            if (problem) return refuse(problem);
            patch(connector.id, { name: typed }, `Connector ${typed}`);
          }),
      },
    ];
    if (http) {
      items.push({
        kind: "row",
        id: "url",
        label: "URL",
        value: connector.url ?? "",
        tone: "accent",
        clip: true,
        run: () =>
          host.ask({ label: "URL", value: connector.url ?? "" }, (typed) =>
            /^https?:\/\//.test(typed)
              ? patch(connector.id, { url: typed }, "URL")
              : refuse("The URL must start with http:// or https://."),
          ),
      });
    } else {
      items.push(
        {
          kind: "row",
          id: "command",
          label: "Command",
          value: connector.command ?? "",
          tone: "accent",
          clip: true,
          run: () =>
            host.ask({ label: "Command", value: connector.command ?? "" }, (typed) =>
              typed === ""
                ? refuse("Give it a command.")
                : patch(connector.id, { command: typed }, "Command"),
            ),
        },
        {
          kind: "row",
          id: "args",
          label: "Arguments",
          value: joinArgs(connector.args) || "none",
          tone: "accent",
          clip: true,
          run: () =>
            host.ask(
              {
                label: "Arguments, space separated; quote one with spaces",
                value: joinArgs(connector.args),
              },
              (typed) => patch(connector.id, { args: splitArgs(typed) }, "Arguments"),
            ),
        },
      );
    }
    items.push(...entryRows(connector, http ? "headers" : "env"));
    items.push({
      kind: "row",
      id: "remove",
      label: "Remove connector",
      tone: "error",
      run: () =>
        host.confirm(`Remove the connector ${connector.name}?`, () => {
          openId = null;
          write(
            (current) => current.filter((c) => c.id !== connector.id),
            `Removing ${connector.name}`,
          );
        }),
    });
    return items;
  };

  const projectRows = (): SectionItem[] => {
    const items: SectionItem[] = [
      { kind: "blank" },
      { kind: "heading", text: "From projects" },
      {
        kind: "note",
        text: "A trusted project's .mcp.json adds its servers to that project's agents. They are edited in the file, not here. Your own connector wins when the names match.",
      },
    ];
    if (projectError !== null) {
      items.push({
        kind: "note",
        text: `Could not read project servers: ${projectError}`,
        tone: "error",
      });
    } else if (projects.length === 0) {
      items.push({ kind: "note", text: "No project has a .mcp.json." });
    }
    for (const project of projects) {
      items.push({
        kind: "row",
        id: `project:${project.projectId}`,
        label: `${project.projectTitle} · ${project.source}`,
        tone: "accent",
      });
      if (project.state === "untrusted") {
        items.push({
          kind: "note",
          indent: 2,
          text: "Not loaded: this project is not trusted, so its agents get none of these servers. Trust the project in its settings to load them.",
        });
      }
      for (const message of project.errors ?? []) {
        items.push({ kind: "note", indent: 2, text: message, tone: "error" });
      }
      for (const server of project.servers ?? []) {
        items.push({
          kind: "row",
          id: `project:${project.projectId}:${server.name}`,
          label: server.name,
          value:
            server.overriddenBy === "connector"
              ? `${target(server)} (your connector ${server.name} is used instead)`
              : target(server),
        });
      }
    }
    return items;
  };

  return {
    id: "mcpConnectors",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.mcpConnectors",
        title: "MCP connectors",
        keywords: "mcp connectors servers tools secret token env http command project settings",
        action: "section.open",
        payload: { id: "mcpConnectors" },
      },
    ],
    open: () => {
      connectors = null;
      projects = [];
      projectError = null;
      error = null;
      machineId = null;
      openId = null;
      load();
    },
    close: () => {
      generation += 1;
    },
    back: () => {
      if (openId === null) return false;
      openId = null;
      host.refresh();
      return true;
    },
    page: () => {
      const items: SectionItem[] = [];
      const on = machine();
      if (machines.length > 1 && on) {
        items.push({
          kind: "row",
          id: "machine",
          label: "Machine",
          value: on.label,
          run: () => {
            machineId = machines[(machines.indexOf(on) + 1) % machines.length]!.id;
            connectors = null;
            projects = [];
            projectError = null;
            error = null;
            openId = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      if (connectors === null) {
        if (error === null) items.push({ kind: "note", text: "Reading the MCP connectors…" });
        return { title: "MCP connectors", items };
      }
      const open = connectors.find((c) => c.id === openId);
      if (open) {
        items.push({ kind: "heading", text: open.name });
        if (!complete(open)) {
          items.push({
            kind: "note",
            tone: "error",
            text: "Give it a name (not “hal-c2”) and a command or an http(s) address.",
          });
        }
        items.push(...detail(open));
        return { title: "MCP connectors", items };
      }
      items.push({
        kind: "note",
        text: "MCP servers configured once here are given to every new agent session, beside HAL-C2's own tools. Values marked Secret are kept by this machine and never shown again.",
      });
      if (connectors.length === 0) {
        items.push({
          kind: "note",
          text: "No connectors yet. Add one to give its tools to every agent.",
        });
      }
      for (const connector of connectors) {
        items.push({
          kind: "row",
          id: `connector:${connector.id}`,
          label: connector.name,
          value: `${connector.enabled !== false ? "On" : "Off"} · ${
            connector.transport === "http" ? (connector.url ?? "") : joinArgsLine(connector)
          }`,
          tone: "accent",
          clip: true,
          run: () => {
            openId = connector.id;
            host.refresh();
          },
        });
      }
      items.push({ kind: "row", id: "add", label: "Add connector", run: add });
      items.push({
        kind: "note",
        text: `${plural(connectors.length, "connector")}. Enter opens one to edit, turn off or remove.`,
      });
      items.push(...projectRows());
      return { title: "MCP connectors", items };
    },
  };
}

const joinArgsLine = (connector: Connector): string =>
  [connector.command ?? "", joinArgs(connector.args)].filter(Boolean).join(" ");
