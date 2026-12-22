import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

// Settings → Connections → Secrets: the vaults this machine's provider settings can read
// a value from (`secretProviders` in its settings, keyed by an id made from the label).
// The MC checks each one before saving it; this page lists them, adds 1Password ones, and
// edits or removes them when the session may. The Providers page points a sensitive
// variable or credential field at one (`providers.ts`).

type Json = Record<string, unknown>;
const object = (value: unknown): Json =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Json) : {};

const LOCAL: Machine = {
  id: "local",
  label: "This machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

/** One secret provider as the settings hold it. */
export interface SecretProviderEntry {
  readonly id: string;
  readonly kind: string;
  readonly label: string;
  /** The 1Password account; "" when the entry names none (or the MC kept its config back). */
  readonly account: string;
}

/** What each kind is called on screen. */
export const secretKindName = (kind: string): string =>
  kind === "one_password" ? "1Password" : kind;

/** The secret providers a settings document holds, by label. */
export function secretProvidersOf(settings: Json): SecretProviderEntry[] {
  return Object.entries(object(settings.secretProviders))
    .map(([id, value]) => {
      const entry = object(value);
      const account = object(entry.config).account;
      return {
        id,
        kind: typeof entry.kind === "string" ? entry.kind : "",
        label: typeof entry.label === "string" && entry.label !== "" ? entry.label : id,
        account: typeof account === "string" ? account : "",
      };
    })
    .sort((a, b) => a.label.localeCompare(b.label) || a.id.localeCompare(b.id));
}

/** The id a new provider is kept under: its label, lowercased, in the characters an id may hold. */
export function secretProviderId(label: string): string {
  return label
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9_-]/g, "-")
    .replace(/^[-_]+/, "");
}

// Each scope split from a legacy one, by the legacy one: a grant naming only legacy
// scopes holds the scopes split from them too (`HalC2.Auth.Scopes`).
const SPLIT_FROM: Readonly<Record<string, ReadonlyArray<string>>> = {
  "orchestration:read": ["filesystem:read", "diagnostics:read"],
  "orchestration:operate": [
    "settings:write",
    "providers:manage",
    "environment:maintain",
    "source-control:write",
    "filesystem:write",
    "preview:operate",
  ],
  "terminal:operate": ["terminal:read"],
};
const SPLIT = new Set(Object.values(SPLIT_FROM).flat());

/** What a grant may do: an exact one what it names, a legacy one its scopes and theirs. */
export function effectiveScopes(scopes: ReadonlyArray<string>): Set<string> {
  const held = new Set(scopes);
  if (scopes.some((scope) => SPLIT.has(scope))) return held;
  for (const scope of scopes) for (const child of SPLIT_FROM[scope] ?? []) held.add(child);
  return held;
}

/** The MC changes secret providers only for a session that may change settings and use the terminal. */
const SECRET_WRITE_SCOPES = ["settings:write", "terminal:operate"];

/**
 * Why this session may only read the secret providers, or null when it may change them
 * (or its scopes are not known, which leaves it to the MC).
 */
export function secretsWriteReason(
  scopes: ReadonlyArray<string> | null | undefined,
): string | null {
  if (scopes === null || scopes === undefined) return null;
  const held = effectiveScopes(scopes);
  const missing = SECRET_WRITE_SCOPES.filter((scope) => !held.has(scope));
  if (missing.length === 0) return null;
  return `Read only: changing secret providers needs a session that may change this machine's settings and use its terminal (${missing.join(", ")}).`;
}

export function secretsSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let providers: SecretProviderEntry[] = [];
  let label = "This machine";
  // False when the MC says it keeps no secret providers; null when it does not say.
  let supported: boolean | null = null;
  let readOnly: string | null = null;
  let loading = true;
  let error: string | null = null;
  let generation = 0;
  // Accounts shown on request, by provider id, until the page leaves.
  const revealed = new Set<string>();

  const load = () => {
    const asked = ++generation;
    loading = true;
    void host.track(
      Promise.all([
        client.getServerConfig(),
        readSettings(client, LOCAL),
        client.getSessionScopes?.().catch(() => null) ?? Promise.resolve(null),
      ]).then(
        ([config, document, scopes]) => {
          if (asked !== generation) return;
          const environment = object((config as unknown as Json).environment);
          const capabilities = environment.capabilities;
          label = typeof environment.label === "string" ? environment.label : "This machine";
          supported =
            capabilities === undefined || capabilities === null
              ? null
              : object(capabilities).secretProviderSettings === true;
          providers = secretProvidersOf(document.settings);
          readOnly = secretsWriteReason(scopes);
          error = null;
          loading = false;
          host.refresh();
        },
        (cause) => {
          if (asked !== generation) return;
          error = errorText(cause);
          loading = false;
          host.refresh();
        },
      ),
    );
  };

  const write = (what: string, change: (secretProviders: Json) => Json) =>
    void host.track(
      changeSettings(client, LOCAL, (current) => ({
        ...current,
        secretProviders: change({ ...object(current.secretProviders) }),
      })).then(load, (cause) => {
        host.status(`Could not ${what}: ${errorText(cause)}`, "error");
      }),
    );

  /** Asks for a provider's name, then its account, each prefilled with `from`. */
  const askProvider = (
    from: { readonly label: string; readonly account: string },
    done: (label: string, account: string) => void,
  ) =>
    host.ask({ label: "Name", value: from.label, placeholder: "Work" }, (typed) => {
      if (typed === "") return;
      host.ask(
        { label: "1Password account", value: from.account, placeholder: "team.1password.com" },
        (account) => {
          if (account !== "") done(typed, account);
        },
      );
    });

  const add = () =>
    askProvider({ label: "", account: "" }, (name, account) => {
      const id = secretProviderId(name);
      if (id === "" || providers.some((known) => known.id === id)) {
        host.status(`A secret provider named "${name}" is already set up.`, "error");
        return;
      }
      write(`add "${name}"`, (all) => ({
        ...all,
        [id]: { kind: "one_password", label: name, config: { account } },
      }));
    });

  const editProvider = (entry: SecretProviderEntry) =>
    askProvider(entry, (name, account) =>
      write(`save "${name}"`, (all) => {
        const current = object(all[entry.id]);
        return {
          ...all,
          [entry.id]: { ...current, label: name, config: { ...object(current.config), account } },
        };
      }),
    );

  const remove = (entry: SecretProviderEntry) =>
    host.confirm(`Remove the secret provider "${entry.label}"?`, () =>
      write(`remove "${entry.label}"`, (all) => {
        const { [entry.id]: _gone, ...rest } = all;
        return rest;
      }),
    );

  return {
    id: "secrets",
    commands: () => [
      {
        id: "section.secrets",
        title: "Secrets",
        keywords: "secret providers 1password vault op connections credentials references",
        action: "section.open",
        payload: { id: "secrets" },
      },
    ],
    open: () => {
      revealed.clear();
      load();
    },
    close: () => {
      revealed.clear();
      generation += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      items.push({ kind: "heading", text: `Secret providers on ${label}` });
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      if (loading) {
        items.push({ kind: "note", text: "Reading secret providers…" });
        return { title: "secrets", items };
      }
      if (supported === false) {
        items.push({
          kind: "note",
          text: `${label} does not keep secret providers. Update HAL-C2 on ${label} to set them up.`,
          tone: "warning",
        });
        return { title: "secrets", items };
      }
      if (readOnly !== null) items.push({ kind: "note", text: readOnly, tone: "dim" });
      if (providers.length === 0) items.push({ kind: "note", text: "No secret providers." });
      for (const entry of providers) {
        const kind = secretKindName(entry.kind);
        const account =
          entry.account === ""
            ? ""
            : revealed.has(entry.id)
              ? ` · ${entry.account}`
              : " · account hidden · Enter shows it";
        items.push({
          kind: "row",
          id: `secret-${entry.id}`,
          label: entry.label,
          value: `${kind}${account}`,
          ...(entry.account === ""
            ? {}
            : {
                run: () => {
                  if (revealed.has(entry.id)) revealed.delete(entry.id);
                  else revealed.add(entry.id);
                  host.refresh();
                },
              }),
        });
        if (readOnly === null) {
          items.push({
            kind: "row",
            id: `secret-edit-${entry.id}`,
            label: `  Edit ${entry.label}`,
            run: () => editProvider(entry),
          });
          items.push({
            kind: "row",
            id: `secret-remove-${entry.id}`,
            label: `  Remove ${entry.label}`,
            tone: "warning",
            run: () => remove(entry),
          });
        }
      }
      if (readOnly === null) {
        items.push({ kind: "blank" });
        items.push({ kind: "row", id: "secret-add", label: "Add a 1Password provider", run: add });
      }
      return { title: "secrets", items };
    },
  };
}
