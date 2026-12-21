import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import {
  CODE_REVIEW,
  type CodeReviewFacts,
  NO_FACTS,
  sandboxWarnings,
  trustedWarnings,
  withoutPrompt,
} from "./codeReviewSettings.ts";
import { environmentOf, errorText, type Machine, plural, tickets } from "./shared.ts";

// The plugins the MCs run (`plugins.list`), as the plugins page's second half: each
// machine's plugins with what they are and why one did not load, and a page per plugin
// to turn it on (after its permissions are shown), off, restart, check that its code
// compiles, and change its declared settings. Plain objects, as the MC sent them: the
// page reads what it shows and the MC checks the rest.

interface McPlugin {
  readonly id: string;
  readonly name?: string;
  readonly version?: string | null;
  readonly description?: string | null;
  readonly author?: { readonly name?: string } | string | null;
  readonly screenshots?: ReadonlyArray<{ readonly caption?: string; readonly path: string }>;
  readonly status: string;
  readonly error?: string | null;
  readonly reloadError?: string | null;
  readonly lastError?: string | null;
  readonly runsCode?: boolean;
  readonly sandboxError?: string | null;
  readonly settingsSchema?: ReadonlyArray<SettingField>;
  readonly settings?: Readonly<Record<string, unknown>>;
  readonly permissions?: ReadonlyArray<{
    readonly id: string;
    readonly label: string;
    readonly reason?: string;
    readonly granted: boolean;
  }>;
  readonly compileCheck?: { readonly ok: boolean; readonly error?: string | null } | null;
}

interface SettingField {
  readonly key: string;
  readonly label: string;
  readonly type: string;
  readonly description?: string;
  readonly default?: unknown;
  readonly options?: ReadonlyArray<{
    readonly value: string;
    readonly label: string;
    readonly disabled?: boolean;
  }>;
}

interface Group {
  readonly machine: Machine;
  plugins: ReadonlyArray<McPlugin>;
  error: string | null;
}

const JSON_KINDS = new Set(["list", "object"]);

/** An MC that does not serve plugins says so; that is no page's problem. */
const notServed = (message: string) => /unsupported|not served/i.test(message);

const authorName = (plugin: McPlugin): string | null => {
  const author = plugin.author;
  if (author === null || author === undefined) return null;
  return typeof author === "string" ? author : (author.name ?? null);
};

/** What a plugin that is not running says about itself, as the MC's other clients do. */
export function statusLine(plugin: McPlugin): string | null {
  const reason = plugin.error ?? plugin.reloadError ?? plugin.lastError ?? null;
  const because = (lead: string) => (reason ? `${lead}: ${reason}` : lead);
  switch (plugin.status) {
    case "failed":
    case "error":
      return because("Failed");
    case "incompatible":
      return because("Not made for this MC");
    case "awaitingConsent":
      return "Waiting for its permissions";
    default:
      return null;
  }
}

/** The compile check's result in words, for a plugin the MC is not running. */
const compileLine = (plugin: McPlugin): string | null => {
  const check = plugin.compileCheck;
  if (check === null || check === undefined) return null;
  return check.ok
    ? "Its code compiles."
    : `Its code does not compile: ${check.error ?? "see the MC"}`;
};

const display = (field: SettingField, value: unknown): string => {
  if (value === undefined || value === null || value === "") return "not set";
  if (field.type === "secret") return "●●●●●●";
  if (field.type === "boolean") return value === true ? "on" : "off";
  if (field.type === "choice") {
    return field.options?.find((option) => option.value === value)?.label ?? String(value);
  }
  return typeof value === "string" ? value : JSON.stringify(value);
};

/**
 * The MC plugins half of the plugins page. The page owner calls `open` and `close`
 * with its own, asks `items()` for what to append under the client's plugins, and
 * `detail()` for a plugin's page when one is open.
 */
export function mcPlugins(host: SectionHost) {
  let groups: Group[] = [];
  // Every reply acts only on what the page asked about: the newest list, the plugin page
  // still open, the prompt as it was, the newest read of code-review's facts.
  const asks = tickets<"list" | "page" | "prompt" | "facts">();
  let opened: { readonly machineId: string; readonly id: string } | null = null;
  // Settings the user changed on the open plugin's page, not saved yet: what the field
  // holds (a JSON field's text as typed, so one that does not parse stays editable).
  let draft: Record<string, unknown> = {};
  let refusal: string | null = null;
  // What the code-review plugin's `settings` call answers beyond its schema.
  let facts: CodeReviewFacts = NO_FACTS;
  let unwatch: (() => void) | null = null;
  const unwatchFacts = () => {
    asks.next("facts");
    facts = NO_FACTS;
    unwatch?.();
    unwatch = null;
  };

  const call = <T>(machine: Machine, method: string, payload: unknown) =>
    host.client.mcCall<T>(method, payload, environmentOf(machine));

  /** Read the code-review plugin's providers, sandbox machines and warnings. */
  const loadFacts = (target: Group) => {
    unwatchFacts();
    const still = asks.held("facts");
    // A look the plugin makes while the page is open can find a login another account holds.
    // Once the topic has said, it is newer than the settings call's answer.
    let heard = false;
    unwatch = host.client.subscribePluginTopic(
      CODE_REVIEW,
      "reviews",
      (value) => {
        if (!still()) return;
        const warnings = (value as Partial<CodeReviewFacts> | null)?.trustedWarnings;
        if (!warnings) return;
        heard = true;
        facts = { ...facts, trustedWarnings: warnings };
        host.refresh();
      },
      environmentOf(target.machine),
    );
    void host.track(
      call<Partial<CodeReviewFacts>>(target.machine, "plugins.call", {
        id: CODE_REVIEW,
        method: "settings",
        input: {},
      }).then(
        (result) => {
          if (!still()) return;
          facts = {
            providers: result?.providers ?? [],
            sandboxMachines: result?.sandboxMachines ?? {},
            trustedWarnings: heard
              ? facts.trustedWarnings
              : (result?.trustedWarnings ?? facts.trustedWarnings),
          };
          host.refresh();
        },
        () => undefined,
      ),
    );
  };

  const load = () => {
    const still = asks.next("list");
    void host.track(
      host
        .machines()
        .then((machines) =>
          Promise.all(
            machines
              .filter((machine) => machine.online)
              .map(async (machine): Promise<Group> => {
                try {
                  const result = await call<{ plugins: ReadonlyArray<McPlugin> }>(
                    machine,
                    "plugins.list",
                    {},
                  );
                  return { machine, plugins: result.plugins ?? [], error: null };
                } catch (error) {
                  const message = errorText(error);
                  return { machine, plugins: [], error: notServed(message) ? null : message };
                }
              }),
          ),
        )
        .then((next) => {
          if (!still()) return;
          groups = next;
          syncFacts();
          host.refresh();
        }),
    );
  };

  const group = (machineId: string) => groups.find((known) => known.machine.id === machineId);
  const current = (): { group: Group; plugin: McPlugin } | null => {
    if (opened === null) return null;
    const found = group(opened.machineId);
    const plugin = found?.plugins.find((known) => known.id === opened!.id);
    return found && plugin ? { group: found, plugin } : null;
  };

  /** Follow code-review's facts while its page is open and it runs (turned on, restarted). */
  const syncFacts = () => {
    const found = current();
    const wanted = found?.plugin.id === CODE_REVIEW && found.plugin.status === "running";
    if (wanted && unwatch === null) loadFacts(found.group);
    else if (!wanted && unwatch !== null) unwatchFacts();
  };

  /** Run an MC plugin method on a machine, then read the plugins again. */
  const act = (
    target: Group,
    method: string,
    payload: unknown,
    done: (result: any) => string | null,
  ) => {
    void host.track(
      call<any>(target.machine, method, payload).then(
        (result) => {
          const message = done(result);
          if (message !== null) host.status(message, "success");
          load();
        },
        (error: unknown) => {
          refusal = errorText(error);
          host.status(refusal, "error");
          host.refresh();
        },
      ),
    );
  };

  const turnOn = (target: Group, plugin: McPlugin) => {
    const asked = (plugin.permissions ?? []).filter((permission) => !permission.granted);
    const enable = () =>
      act(
        target,
        "plugins.enable",
        { id: plugin.id, acceptPermissions: (plugin.permissions ?? []).map((p) => p.id) },
        () => `${plugin.id} turned on.`,
      );
    if (asked.length === 0) {
      enable();
      return;
    }
    const wanted = asked
      .map((permission) =>
        permission.reason ? `${permission.label} (${permission.reason})` : permission.label,
      )
      .join("; ");
    host.confirm(
      `${plugin.id} asks for ${plural(asked.length, "permission")}: ${wanted}. Allow them and turn it on?`,
      enable,
      () => host.status(`${plugin.id} stays turned off.`, "info"),
    );
  };

  const fieldValue = (plugin: McPlugin, field: SettingField) => {
    if (field.key in draft) return draft[field.key];
    const saved = plugin.settings?.[field.key];
    return saved !== undefined ? saved : field.default;
  };

  /** A JSON field's draft text does not parse. */
  const unparsed = (field: SettingField): boolean => {
    const value = draft[field.key];
    if (!JSON_KINDS.has(field.type) || typeof value !== "string") return false;
    try {
      JSON.parse(value);
      return false;
    } catch {
      return true;
    }
  };

  const edit = (field: SettingField, plugin: McPlugin) => {
    const value = fieldValue(plugin, field);
    const change = (next: unknown) => {
      if (field.key === "prompt") asks.next("prompt");
      draft = { ...draft, [field.key]: next };
      host.refresh();
    };
    if (field.type === "boolean") return change(value !== true);
    if (field.type === "choice") {
      const options = (field.options ?? []).filter((option) => !option.disabled);
      const at = options.findIndex((option) => option.value === value);
      const next = options[(at + 1) % Math.max(options.length, 1)];
      if (next) change(next.value);
      return;
    }
    const json = JSON_KINDS.has(field.type);
    const shown =
      field.type === "secret" || value === undefined || value === null
        ? ""
        : typeof value === "string"
          ? value
          : json || typeof value === "number"
            ? JSON.stringify(value)
            : String(value);
    host.ask(
      {
        label: field.label,
        value: shown,
        placeholder: json ? "JSON" : (field.description ?? ""),
        trim: field.type !== "longText",
      },
      (text) => {
        if (field.type === "number") {
          const number = Number(text);
          if (text.trim() === "" || !Number.isFinite(number)) {
            host.status(`${field.label} is not a number.`, "warning");
            return;
          }
          change(number);
        } else change(text);
      },
    );
  };

  const save = (target: Group, plugin: McPlugin) => {
    const settings: Record<string, unknown> = { ...plugin.settings };
    for (const [key, value] of Object.entries(draft)) {
      const field = plugin.settingsSchema?.find((known) => known.key === key);
      settings[key] = field && JSON_KINDS.has(field.type) ? JSON.parse(String(value)) : value;
    }
    refusal = null;
    const still = asks.held("page");
    act(target, "plugins.saveSettings", { id: plugin.id, settings }, () => {
      if (still()) draft = {};
      return `${plugin.id} settings saved.`;
    });
  };

  const installFromAddress = (target: Group) =>
    host.ask({ label: "plugin zip address", placeholder: "https://…/plugin.zip" }, (address) => {
      if (address === "") return;
      let where = address;
      try {
        where = new URL(address).host;
      } catch {
        // The MC says what is wrong with it.
      }
      host.confirm(
        `This plugin is not signed: nothing says who made what ${where} serves, and a plugin can run code inside the MC. Install it on ${target.machine.label}?`,
        () =>
          act(
            target,
            "plugins.install",
            { url: address, acceptUnsigned: true },
            (result) => `${result?.plugin?.id ?? "The plugin"} installed, turned off.`,
          ),
        () => host.status("Nothing was installed.", "info"),
      );
    });

  const installFromZip = (target: Group) =>
    host.ask({ label: "plugin zip file", placeholder: "/path/to/plugin.zip" }, (path) => {
      if (path === "") return;
      void host.track(
        (async () => {
          try {
            const bytes = new Uint8Array(NodeFS.readFileSync(path));
            const upload = await call<{ attachmentId: string; relativeUrl: string }>(
              target.machine,
              "attachments.createUploadUrl",
              {
                name: NodePath.basename(path),
                mimeType: "application/zip",
                sizeBytes: bytes.length,
                type: "file",
              },
            );
            await host.client.uploadToMc(upload.relativeUrl, bytes, "application/zip");
            const result = await call<{ plugin?: McPlugin }>(target.machine, "plugins.install", {
              attachmentId: upload.attachmentId,
            });
            host.status(`${result.plugin?.id ?? "The plugin"} installed, turned off.`, "success");
            load();
          } catch (error) {
            host.status(
              `Could not install ${NodePath.basename(path)}: ${errorText(error)}`,
              "error",
            );
          }
        })(),
      );
    });

  const noteRows = (plugin: McPlugin, indent = 0): SectionItem[] => {
    const items: SectionItem[] = [];
    const status = statusLine(plugin);
    if (status) items.push({ kind: "note", text: status, tone: "error", indent });
    if (plugin.sandboxError) {
      items.push({
        kind: "note",
        text: `Its nodes cannot run: ${plugin.sandboxError}`,
        tone: "warning",
        indent,
      });
    }
    const compiled = plugin.status === "disabled" ? compileLine(plugin) : null;
    if (compiled) {
      items.push({
        kind: "note",
        text: compiled,
        tone: plugin.compileCheck?.ok ? "success" : "error",
        indent,
      });
    }
    return items;
  };

  return {
    open: () => {
      opened = null;
      groups = [];
      load();
    },
    close: () => {
      asks.voidAll();
      opened = null;
      draft = {};
      unwatchFacts();
    },
    /** A machine came, went or changed: list each one's plugins again. */
    machinesChanged: load,
    /** The plugins page's own Esc: from a plugin's page back to the list. */
    back: (): boolean => {
      if (opened === null) return false;
      asks.next("page");
      opened = null;
      draft = {};
      refusal = null;
      unwatchFacts();
      host.refresh();
      return true;
    },

    /** What the list shows under the client's own plugins. */
    items: (): SectionItem[] => {
      const items: SectionItem[] = [];
      for (const target of groups) {
        items.push({ kind: "blank" });
        items.push({ kind: "heading", text: `Plugins on ${target.machine.label}` });
        if (target.error !== null) {
          items.push({ kind: "note", tone: "error", text: target.error });
        }
        for (const plugin of target.plugins) {
          const author = authorName(plugin);
          items.push({
            kind: "row",
            id: `mc-${target.machine.id}-${plugin.id}`,
            label: plugin.id,
            value: [plugin.status, plugin.version ? `v${plugin.version}` : null]
              .concat(author ? [`by ${author}`] : [])
              .filter(Boolean)
              .join(" · "),
            run: () => {
              asks.next("page");
              opened = { machineId: target.machine.id, id: plugin.id };
              draft = {};
              refusal = null;
              unwatchFacts();
              syncFacts();
              host.refresh();
            },
          });
          const shots = plugin.screenshots ?? [];
          for (const text of [
            plugin.description ?? null,
            shots.length > 0
              ? `${plural(shots.length, "screenshot")}: ${shots.map((s) => s.caption ?? s.path).join(", ")}`
              : null,
          ]) {
            if (text) items.push({ kind: "note", text, tone: "dim", indent: 2 });
          }
          items.push(...noteRows(plugin, 2));
        }
        items.push({
          kind: "row",
          id: `look-${target.machine.id}`,
          label: "Look for plugins…",
          value: "in this MC's plugins folder",
          run: () => act(target, "plugins.rescan", {}, () => null),
        });
        items.push({
          kind: "row",
          id: `install-url-${target.machine.id}`,
          label: "Install a plugin from an address…",
          run: () => installFromAddress(target),
        });
        items.push({
          kind: "row",
          id: `install-zip-${target.machine.id}`,
          label: "Install a plugin from a zip file…",
          run: () => installFromZip(target),
        });
      }
      return items;
    },

    /** A plugin's own page: what it is, what it can be told to do, and its settings. */
    detail: (): { title: string; items: SectionItem[] } | null => {
      if (opened === null) return null;
      const found = current();
      if (found === null) {
        return { title: opened.id, items: [{ kind: "note", text: "That plugin is gone." }] };
      }
      const { group: target, plugin } = found;
      const items: SectionItem[] = [];
      const row = (id: string, label: string, run: () => void) =>
        items.push({ kind: "row", id, label, run });
      items.push({
        kind: "heading",
        text: `${plugin.name ?? plugin.id} on ${target.machine.label}`,
      });
      if (plugin.description) items.push({ kind: "note", text: plugin.description });
      items.push({
        kind: "note",
        text: [plugin.version ? `Version ${plugin.version}` : null, authorName(plugin)]
          .filter(Boolean)
          .join(" · "),
        tone: "dim",
      });
      const status = noteRows(plugin);
      items.push(
        ...(statusLine(plugin) === null
          ? [
              {
                kind: "note",
                text: plugin.status === "running" ? "Running" : "Turned off",
              } as const,
            ]
          : []),
        ...status,
      );
      items.push({ kind: "blank" });
      if (plugin.status === "running") {
        row("turn-off", "Turn off", () =>
          act(target, "plugins.disable", { id: plugin.id }, () => `${plugin.id} turned off.`),
        );
      } else if (plugin.status === "disabled" || plugin.status === "awaitingConsent") {
        row("turn-on", "Turn on", () => turnOn(target, plugin));
      }
      // A plugin that crashed can be started again; one that never loaded needs its package fixed.
      if (plugin.status === "failed") {
        row("restart", "Restart", () =>
          act(target, "plugins.restart", { id: plugin.id }, () => `${plugin.id} restarted.`),
        );
      }
      if (plugin.status === "disabled" && plugin.runsCode !== false) {
        row("compile", "Check that its code compiles", () =>
          act(target, "plugins.compile", { id: plugin.id }, () => null),
        );
      }
      const fields = plugin.settingsSchema ?? [];
      if (fields.length > 0 && plugin.status !== "error" && plugin.status !== "incompatible") {
        items.push({ kind: "blank" });
        items.push({ kind: "heading", text: "Settings" });
        let valid = true;
        for (const field of fields) {
          const value = fieldValue(plugin, field);
          const bad = unparsed(field);
          valid &&= !bad;
          items.push({
            kind: "row",
            id: `setting-${field.key}`,
            label: field.label,
            value: bad ? String(value) : display(field, value),
            run: () => edit(field, plugin),
          });
          if (field.description) {
            items.push({ kind: "note", text: field.description, tone: "dim", indent: 2 });
          }
          // A choice shows one value; Enter steps through the ones that can be chosen, so
          // the others (a host that is coming later) are named here, as the other clients offer them.
          const offered = field.type === "choice" ? (field.options ?? []) : [];
          if (offered.some((option) => option.disabled)) {
            items.push({
              kind: "note",
              text: `Offered: ${offered.map((option) => option.label).join(", ")}`,
              tone: "dim",
              indent: 2,
            });
          }
          if (bad) {
            items.push({
              kind: "note",
              text: `${field.label} is not valid JSON.`,
              tone: "error",
              indent: 2,
            });
          }
        }
        if (plugin.id === CODE_REVIEW) {
          const values = Object.fromEntries(
            fields.map((field) => [field.key, fieldValue(plugin, field)]),
          );
          items.push(...sandboxWarnings(values, facts), ...trustedWarnings(facts));
          const prompt = fields.find((field) => field.key === "prompt");
          if (prompt && values.prompt !== null && values.prompt !== undefined) {
            // Only the prompt goes back to its default; other unsaved edits stay unsaved.
            // The save carries the prompt alone: the MC keeps the other settings as they are.
            row("reset-prompt", "Reset the review prompt", () => {
              refusal = null;
              const page = asks.held("page");
              const typed = asks.held("prompt");
              act(
                target,
                "plugins.saveSettings",
                { id: plugin.id, settings: { prompt: null } },
                () => {
                  if (page() && typed()) draft = withoutPrompt(draft);
                  return "Review prompt reset.";
                },
              );
            });
          }
        }
        if (refusal !== null) items.push({ kind: "note", text: refusal, tone: "error" });
        if (valid && Object.keys(draft).length > 0) {
          row("save", "Save settings", () => save(target, plugin));
        }
      } else if (refusal !== null) {
        items.push({ kind: "note", text: refusal, tone: "error" });
      }
      return { title: plugin.id, items };
    },
  };
}
