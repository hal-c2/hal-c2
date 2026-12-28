import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { secretKindName, secretProvidersOf } from "./secrets.ts";
import { changeSettings, errorText, isWebLink, type Machine, readSettings } from "./shared.ts";

// Settings → Providers: each provider instance this MC offers, and the form its
// plugin manifest declares for it (`instanceSettings` on the provider entry, the
// same fields the desktop and the phone build their forms from). The MC checks a
// save against that declaration; this page only reads it. A value is saved to
// `providerInstances.<id>.config`, as the other clients do. A secret field or a
// sensitive environment variable can instead read its value from a secret provider
// (the Secrets page), when the MC takes such references: the settings then keep
// only the provider and the reference, and the MC reads the value itself.

interface WireField {
  readonly key?: string;
  readonly label?: string;
  readonly description?: string;
  readonly placeholder?: string;
  readonly type?: string;
  readonly secret?: boolean;
  readonly hidden?: boolean;
  readonly order?: number;
  readonly clearWhenEmpty?: string;
  readonly default?: unknown;
  readonly options?: ReadonlyArray<{
    readonly value?: string;
    readonly label?: string;
    readonly disabled?: boolean;
  }>;
}

interface WireProvider {
  readonly instanceId: string;
  readonly driver: string;
  readonly displayName?: string;
  readonly enabled?: boolean;
  /** The runtime's reading of the provider: "warning" keeps a signed-in account signed in. */
  readonly status?: string;
  readonly auth?: {
    readonly status?: string;
    readonly type?: string;
    /** The plan the account is on, as the MC words it ("Claude Max Subscription"). */
    readonly label?: string;
    /** The signed-in account, apart from every text shown as is: shown only on request. */
    readonly email?: string;
  };
  readonly message?: string;
  /** The CLI the instance runs, and why each copy ahead of it was passed over. */
  readonly binary?: { readonly path: string; readonly skipped?: string };
  /** "unavailable" while the instance cannot run, as while it reads its secrets. */
  readonly availability?: string;
  readonly unavailableReason?: string;
  readonly instanceSettings?: ReadonlyArray<WireField>;
}

/** Where a secret value is read from: a secret provider's id and the reference in it. */
interface SecretReference {
  readonly provider: string;
  readonly reference: string;
}

/** A stored value that points at a secret provider, or null for any other value. */
export function secretReferenceOf(value: unknown): SecretReference | null {
  const json = object(value);
  return typeof json.provider === "string" && typeof json.reference === "string"
    ? { provider: json.provider, reference: json.reference }
    : null;
}

/** One of an instance's environment variables, as the settings hold it. */
interface EnvironmentVariable {
  readonly name: string;
  readonly value: string;
  /** A variable reading from a secret provider is sensitive whatever it says. */
  readonly sensitive: boolean;
  /** The MC holds a value it does not send. */
  readonly redacted: boolean;
  readonly secret: SecretReference | null;
}

export function environmentOf(instance: Record<string, unknown>): EnvironmentVariable[] {
  const list = Array.isArray(instance.environment) ? instance.environment : [];
  return list.flatMap((entry): EnvironmentVariable[] => {
    const json = object(entry);
    if (typeof json.name !== "string" || json.name === "") return [];
    const secret = secretReferenceOf(json.secret);
    return [
      {
        name: json.name,
        value: typeof json.value === "string" ? json.value : "",
        sensitive: secret !== null || json.sensitive === true,
        redacted: json.valueRedacted === true,
        secret,
      },
    ];
  });
}

/** One row of an instance's form. */
export interface ProviderField {
  readonly key: string;
  readonly label: string;
  readonly description: string;
  readonly kind: "text" | "secret" | "choice" | "boolean" | "number";
  readonly options: ReadonlyArray<{ readonly value: string; readonly label: string }>;
  /** A cleared value is saved as an empty string instead of being dropped. */
  readonly keepEmpty: boolean;
  /** What the MC reads while the field is unset, as text; "" when the manifest names none. */
  readonly fallback: string;
}

/**
 * The fields a provider entry's manifest declares, in the manifest's `order`
 * (declaration order within a tie). Hidden fields are saved, never shown.
 */
export function manifestFields(provider: {
  readonly instanceSettings?: ReadonlyArray<WireField>;
}): ProviderField[] {
  return (provider.instanceSettings ?? [])
    .map((field, index) => ({ field, index }))
    .filter(({ field }) => field.hidden !== true && (field.key ?? "") !== "")
    .sort(
      (a, b) =>
        (a.field.order ?? 10_000 + a.index) - (b.field.order ?? 10_000 + b.index) ||
        a.index - b.index,
    )
    .map(({ field }) => ({
      key: field.key!,
      label: field.label || field.key!,
      description: field.description ?? "",
      kind:
        field.type === "secret" || field.secret === true
          ? "secret"
          : field.type === "choice"
            ? "choice"
            : field.type === "boolean"
              ? "boolean"
              : field.type === "number"
                ? "number"
                : "text",
      // A disabled option is one the MC refuses, so it is not offered.
      options: (field.options ?? [])
        .filter((option) => option.disabled !== true)
        .map((option) => ({
          value: option.value ?? "",
          label: option.label ?? option.value ?? "",
        })),
      keepEmpty: field.clearWhenEmpty === "persist",
      fallback: field.default === undefined || field.default === null ? "" : String(field.default),
    }));
}

type Json = Record<string, unknown>;
function object(value: unknown): Json {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Json)
    : {};
}

/** The instance with its Codex login source set: HAL-C2's ChatGPT account, or the CLI's own. */
function setupMode(instance: Json, mode: "managed" | "existing"): Json {
  return { ...instance, config: { ...object(instance.config), setupMode: mode } };
}

/** The instance as the MC reads it: its own entry, else a built-in's `providers.<driver>` slot. */
function instanceOf(settings: Json, id: string, driver: string): Json {
  const own = object(settings.providerInstances)[id];
  if (own !== undefined) return { ...object(own) };
  if (id !== driver) return { driver };
  const { enabled, ...config } = object(object(settings.providers)[driver]);
  return {
    driver,
    ...(enabled === undefined ? {} : { enabled }),
    ...(Object.keys(config).length > 0 ? { config } : {}),
  };
}

function withInstance(settings: Json, id: string, instance: Json): Json {
  const instances = { ...object(settings.providerInstances) };
  instances[id] = instance;
  return { ...settings, providerInstances: instances };
}

/** What typed text saves as: a boolean or number for such a field, else the trimmed text. */
export function fieldValue(field: ProviderField, text: string): unknown {
  const trimmed = text.trim();
  if (field.kind === "boolean" && /^(true|false)$/i.test(trimmed)) {
    return trimmed.toLowerCase() === "true";
  }
  if (field.kind === "number" && trimmed !== "" && Number.isFinite(Number(trimmed))) {
    return Number(trimmed);
  }
  return trimmed;
}

const LOCAL: Machine = {
  id: "local",
  label: "This machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

/** What the list says about an instance: on or off, whether it is signed in, and a warning. */
/** Why an instance cannot run now, under its row. */
function unavailableNote(provider: WireProvider, indent: number): SectionItem {
  return {
    kind: "note",
    text: `Unavailable: ${provider.unavailableReason ?? "the MC cannot run it now."}`,
    tone: "warning",
    indent,
  };
}

function stateText(provider: WireProvider): string {
  if (provider.enabled === false) return "off";
  if (provider.availability === "unavailable") return "on · unavailable";
  const signedIn = provider.auth?.status === "authenticated" ? " · signed in" : "";
  return `on${signedIn}${provider.status === "warning" ? " · ⚠ warning" : ""}`;
}

export function providersSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let providers: WireProvider[] = [];
  let settings: Json = {};
  let loading = true;
  let error: string | null = null;
  let openId: string | null = null;
  let generation = 0;
  // Whether the MC takes secret references (`capabilities.secretReferences`).
  let secretRefs = false;
  // The open instance's value whose source is being chosen: a variable or a field.
  let picker: { readonly kind: "variable" | "field"; readonly key: string } | null = null;
  let stopProviders: (() => void) | null = null;
  // The page's own: the account email is hidden until asked for, and a sign-in
  // started here reports into `signIn` until the page leaves the provider.
  let revealed = false;
  let signIn: { readonly message: string; readonly tone: "dim" | "warning" } | null = null;
  let stopSignIn: (() => void) | null = null;
  // The running sign-in's id, and whether it takes a pasted address, from its stream.
  let flow: { readonly id: string; readonly paste: boolean } | null = null;
  // Counts Connect presses, so only the latest one's stream may report.
  let attempt = 0;
  // The sign-in the latest Connect started: its id once the MC names it (its stream or the
  // start's reply, even after the page left), whether it is over, and the start in flight.
  let started: { id: string | null; over: boolean; settled: Promise<void> } | null = null;
  // Counts leaves, so a sign-in whose save lands after the page left does not start.
  let visit = 0;
  const leaveProvider = () => {
    visit += 1;
    stopSignIn?.();
    stopSignIn = null;
    flow = null;
    started = null;
    revealed = false;
    signIn = null;
    picker = null;
  };

  /**
   * What a sign-in to `account` tells the user: the link to open, else the MC's own words.
   * A terminal opens the addresses it shows, so one that is no web address is not shown.
   */
  const signInText = (
    account: "OpenAI" | "Cursor",
    state: {
      readonly phase?: string;
      readonly message?: string | null;
      readonly authorizationUrl?: string | null;
    },
  ) => {
    const link = state.authorizationUrl ?? null;
    if (state.phase === "waiting" && link) {
      if (!isWebLink(link)) {
        return {
          message: `The sign-in address for ${account} is not a web address (HTTP or HTTPS), so it is not shown. Do not sign in with it.`,
          tone: "warning" as const,
        };
      }
      return { message: `Open ${link} to sign in with ${account}.`, tone: "dim" as const };
    }
    if (!state.message) return null;
    return {
      message: state.message,
      tone: state.phase === "failed" ? ("warning" as const) : ("dim" as const),
    };
  };

  /**
   * Connects a ChatGPT account to a Codex instance: the instance becomes HAL-C2's to sign
   * in (`setupMode`), then the sign-in starts. Its state, and what using Codex then counts
   * against, arrive on the sign-in's own stream.
   */
  const connectChatGpt = (provider: WireProvider) => {
    stopSignIn?.();
    stopSignIn = null;
    flow = null;
    const at = visit;
    const mine = ++attempt;
    const current = () => visit === at && attempt === mine;
    const record = { id: null as string | null, over: false, settled: Promise.resolve() };
    started = record;
    record.settled = host.track(
      changeSettings(client, LOCAL, (current) =>
        withInstance(
          current as Json,
          provider.instanceId,
          setupMode(instanceOf(current as Json, provider.instanceId, provider.driver), "managed"),
        ),
      )
        .then(() => {
          if (!current()) return;
          stopSignIn =
            client.subscribeProviderAuth?.(provider.instanceId, (state) => {
              if (!current()) return;
              record.id = state.flowId ?? record.id;
              record.over = ["succeeded", "failed", "cancelled"].includes(state.phase ?? "");
              signIn = signInText("OpenAI", state) ?? signIn;
              flow =
                state.flowId &&
                (state.phase === "waiting" || state.phase === "verifying") &&
                state.interaction?.type === "browser"
                  ? { id: state.flowId, paste: state.interaction.acceptsCallback === true }
                  : null;
              // Signed in: the page shows the account, not Connect.
              if (state.phase === "succeeded") load();
              host.refresh();
            }) ?? null;
          return client.mcCall("provider.auth.start", { instanceId: provider.instanceId });
        })
        .then(
          // The sign-in's own stream tells how it goes; the reply only starts it.
          (reply) => {
            const named = (reply as { flowId?: string | null } | undefined)?.flowId;
            if (record.id === null && named) record.id = named;
            if (current()) load();
          },
          (cause) => {
            // A failure lands on the page it started on, not on one opened since.
            if (!current()) return;
            signIn = { message: errorText(cause), tone: "warning" };
            host.refresh();
          },
        ),
    );
  };

  /** Signs in to Cursor: the sign-in's own stream tells how it goes, a rejected account in the MC's words. */
  const connectCursor = (provider: WireProvider) => {
    stopSignIn?.();
    const at = visit;
    const mine = ++attempt;
    const current = () => visit === at && attempt === mine;
    stopSignIn =
      client.subscribeProviderAuth?.(provider.instanceId, (state) => {
        if (!current()) return;
        signIn = signInText("Cursor", state) ?? signIn;
        // Signed in or turned away: the page shows the account the MC kept, if any.
        if (state.phase === "succeeded" || state.phase === "failed") load();
        host.refresh();
      }) ?? null;
    void host.track(
      client.mcCall("provider.auth.start", { instanceId: provider.instanceId }).then(
        () => {},
        (cause) => {
          if (!current()) return;
          signIn = { message: errorText(cause), tone: "warning" };
          host.refresh();
        },
      ),
    );
  };

  /** Completes the running sign-in from the address the browser ended on, when it could not reach the MC. */
  const pasteCallback = (provider: WireProvider, callbackUrl: string) => {
    const running = flow;
    const at = visit;
    if (running === null || callbackUrl.trim() === "") return;
    void host.track(
      client
        .mcCall("provider.auth.complete", {
          instanceId: provider.instanceId,
          flowId: running.id,
          callbackUrl: callbackUrl.trim(),
        })
        .then(
          () => {},
          (cause) => {
            if (visit !== at) return;
            signIn = { message: errorText(cause), tone: "warning" };
            host.refresh();
          },
        ),
    );
  };

  /**
   * Falls back to the Codex CLI's own login: the page leaves the sign-in and the MC cancels
   * it first, so it cannot finish into the managed home after the switch. An instance that
   * signed in meanwhile keeps its account.
   */
  const useCodexCliLogin = (provider: WireProvider) => {
    const running = started;
    leaveProvider();
    // A sign-in still starting is waited for, so its id is known; one that cannot be
    // cancelled keeps the managed mode, and the user is told why.
    const cancelled: Promise<boolean> =
      running === null
        ? Promise.resolve(true)
        : running.settled.then(() =>
            running.id === null || running.over
              ? true
              : client
                  .mcCall("provider.auth.cancel", {
                    instanceId: provider.instanceId,
                    flowId: running.id,
                  })
                  .then(
                    () => true,
                    (cause) => {
                      host.status(
                        `Could not stop the ChatGPT sign-in: ${errorText(cause)}`,
                        "error",
                      );
                      return false;
                    },
                  ),
          );
    void host.track(
      cancelled
        .then((stopped) => (stopped ? client.getServerConfig() : null))
        .then((config) => {
          if (config === null) return;
          const now = (config.providers as unknown as WireProvider[] | undefined)?.find(
            (known) => known.instanceId === provider.instanceId,
          );
          if (now?.auth?.status === "authenticated") {
            load();
            return;
          }
          edit(provider, (instance) => setupMode(instance, "existing"));
        })
        .catch((cause) => {
          host.status(`Could not save ${provider.instanceId}: ${errorText(cause)}`, "error");
        }),
    );
  };

  const load = () => {
    const asked = ++generation;
    loading = true;
    void host.track(
      Promise.all([client.getServerConfig(), readSettings(client, LOCAL)]).then(
        ([config, document]) => {
          if (asked !== generation) return;
          providers = [...((config.providers as unknown as WireProvider[] | undefined) ?? [])];
          const environment = object((config as unknown as Json).environment);
          secretRefs = object(environment.capabilities).secretReferences === true;
          settings = document.settings;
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

  const edit = (provider: WireProvider, change: (instance: Json) => Json) => {
    void host.track(
      changeSettings(client, LOCAL, (current) =>
        withInstance(
          current as Json,
          provider.instanceId,
          change(instanceOf(current as Json, provider.instanceId, provider.driver)),
        ),
      ).then(load, (cause) => {
        host.status(`Could not save ${provider.instanceId}: ${errorText(cause)}`, "error");
      }),
    );
  };

  const save = (provider: WireProvider, field: ProviderField, text: string) =>
    edit(provider, (instance) => {
      const config = { ...object(instance.config) };
      const value = fieldValue(field, text);
      // Only text can be kept empty: the MC takes a boolean or number field
      // as JSON of that type, so clearing one removes it.
      const keepEmpty = field.keepEmpty && field.kind !== "boolean" && field.kind !== "number";
      if (value === "" && !keepEmpty) delete config[field.key];
      else config[field.key] = value;
      const { config: _old, ...rest } = instance;
      return Object.keys(config).length > 0 ? { ...rest, config } : rest;
    });

  /** What a value read from a secret provider shows: the provider's name and the reference. */
  const referenceText = (secret: SecretReference) => {
    const from = secretProvidersOf(settings).find((known) => known.id === secret.provider);
    return `from ${from?.label ?? secret.provider} · ${secret.reference}`;
  };

  /** Opens the choice of where a secret value comes from: typed in, or a secret provider. */
  const choose = (kind: "variable" | "field", key: string, current: SecretReference | null) => {
    picker = { kind, key };
    host.refresh();
    host.select(current === null ? "source-typed" : `source-${current.provider}`);
  };

  const fieldRow = (provider: WireProvider, field: ProviderField, config: Json): SectionItem => {
    const stored = config[field.key];
    const secret = field.kind === "secret" ? secretReferenceOf(stored) : null;
    const text =
      stored === undefined || stored === null || typeof stored === "object" ? "" : String(stored);
    // A choice shows its option's label, and while unset the default the MC reads.
    const chosen = field.kind === "choice" && text === "" ? field.fallback : text;
    const option = field.options.find((candidate) => candidate.value === chosen);
    const shown =
      secret !== null
        ? referenceText(secret)
        : field.kind === "secret"
          ? text === ""
            ? "not set"
            : "set"
          : (option?.label ?? (text === "" ? "not set" : text));
    const run = () => {
      if (field.kind === "secret" && secretRefs) {
        choose("field", field.key, secret);
      } else if (field.kind === "choice" && field.options.length > 0) {
        const at = field.options.findIndex((candidate) => candidate.value === chosen);
        save(provider, field, field.options[(at + 1) % field.options.length]!.value);
      } else {
        host.ask(
          {
            label: field.label,
            value: field.kind === "secret" ? "" : text,
            placeholder: field.description,
            secret: field.kind === "secret",
          },
          (typed) => save(provider, field, typed),
        );
      }
    };
    return { kind: "row", id: `field-${field.key}`, label: field.label, value: shown, run };
  };

  /** Saves one environment variable in place, leaving the others as the MC sent them. */
  const saveVariable = (provider: WireProvider, name: string, next: Json) =>
    edit(provider, (instance) => ({
      ...instance,
      environment: (Array.isArray(instance.environment) ? instance.environment : []).map(
        (entry: unknown) => (object(entry).name === name ? next : entry),
      ),
    }));

  const variableRow = (provider: WireProvider, variable: EnvironmentVariable): SectionItem => ({
    kind: "row",
    id: `env-${variable.name}`,
    label: variable.name,
    value:
      variable.secret !== null
        ? referenceText(variable.secret)
        : variable.sensitive
          ? variable.redacted || variable.value !== ""
            ? "set"
            : "not set"
          : variable.value === ""
            ? "empty"
            : variable.value,
    run: () => {
      if (variable.sensitive && secretRefs) {
        choose("variable", variable.name, variable.secret);
        return;
      }
      host.ask(
        {
          label: variable.name,
          value: variable.sensitive ? "" : variable.value,
          trim: false,
          secret: variable.sensitive,
        },
        (typed) =>
          saveVariable(provider, variable.name, {
            name: variable.name,
            value: typed,
            sensitive: variable.sensitive,
          }),
      );
    },
  });

  /** Where the value `picker` names comes from: typed in, or read from a secret provider. */
  const pickerPage = (
    provider: WireProvider,
    open: { readonly kind: "variable" | "field"; readonly key: string },
    instance: Json,
  ): SectionItem[] => {
    const variable =
      open.kind === "variable"
        ? environmentOf(instance).find((known) => known.name === open.key)
        : undefined;
    const field =
      open.kind === "field"
        ? manifestFields(provider).find((known) => known.key === open.key)
        : undefined;
    const current =
      variable?.secret ?? (field ? secretReferenceOf(object(instance.config)[field.key]) : null);
    const name = variable?.name ?? field?.label ?? open.key;
    // A typed value replaces the reference; the MC keeps a sensitive one to itself.
    const saveTyped = (typed: string) => {
      picker = null;
      if (field) save(provider, field, typed);
      else saveVariable(provider, open.key, { name: open.key, value: typed, sensitive: true });
    };
    const saveReference = (secret: SecretReference) => {
      picker = null;
      if (field) {
        edit(provider, (current) => ({
          ...current,
          config: { ...object(current.config), [field.key]: secret },
        }));
      } else {
        // The settings keep only the provider and the reference: the value stored before is dropped.
        saveVariable(provider, open.key, {
          name: open.key,
          value: "",
          sensitive: true,
          secret,
        });
      }
    };
    const items: SectionItem[] = [
      { kind: "heading", text: `${name}: where its value comes from` },
      {
        kind: "row",
        id: "source-typed",
        label: "Type a value",
        value: current === null ? "current" : "",
        run: () => host.ask({ label: name, value: "", trim: false, secret: true }, saveTyped),
      },
    ];
    const sources = secretProvidersOf(settings);
    for (const source of sources) {
      const mine = current?.provider === source.id;
      items.push({
        kind: "row",
        id: `source-${source.id}`,
        label: `Read from ${source.label}`,
        value: `${secretKindName(source.kind)}${mine ? ` · current: ${current!.reference}` : ""}`,
        run: () =>
          host.ask(
            {
              label: `Reference in ${source.label}`,
              value: mine ? current!.reference : "",
              placeholder: "op://vault/item/field",
            },
            (reference) => {
              if (reference !== "") saveReference({ provider: source.id, reference });
            },
          ),
      });
    }
    if (sources.length === 0) {
      items.push({
        kind: "note",
        text: host.keyName("palette.open")
          ? `No secret providers yet: add one on the Secrets page (${host.keyName("palette.open")}, "Secrets").`
          : "No secret providers yet: add one on the Secrets page.",
        tone: "dim",
      });
    }
    return items;
  };

  /** Starts the instance afresh; the MC reads its secrets again only when asked to here. */
  const refresh = (provider: WireProvider) =>
    void host.track(
      client
        .mcCall("server.refreshProviders", {
          instanceId: provider.instanceId,
          ...(secretRefs ? { reloadSecrets: true } : {}),
        })
        .then(
          () => {
            host.status(`Refreshed ${provider.displayName ?? provider.instanceId}.`, "success");
            load();
          },
          (cause) => {
            host.status(`Could not refresh ${provider.instanceId}: ${errorText(cause)}`, "error");
          },
        ),
    );

  /**
   * Codex's ChatGPT account: the email (hidden until asked for), connecting one through
   * HAL-C2, and, for a connected account that is signed out, falling back to the Codex
   * CLI's own login.
   */
  const codexAccountRows = (provider: WireProvider, config: Json): SectionItem[] => {
    const rows: SectionItem[] = [];
    const auth = provider.auth;
    const signedIn = auth?.status === "authenticated";
    if (signedIn && auth?.type === "chatgpt" && auth.email) {
      const email = auth.email;
      rows.push({
        kind: "row",
        id: "account-email",
        label: "Account",
        value: revealed ? email : "hidden · Enter shows it",
        run: () => {
          revealed = !revealed;
          host.refresh();
        },
      });
    }
    const managed = config.setupMode === "managed";
    if (!signedIn) {
      rows.push({
        kind: "row",
        id: "connect-chatgpt",
        label: "Connect ChatGPT",
        value: "",
        run: () => connectChatGpt(provider),
      });
    }
    if (managed && !signedIn) {
      rows.push({
        kind: "row",
        id: "use-codex-cli",
        label: "Use the Codex CLI's login",
        value: "",
        run: () => useCodexCliLogin(provider),
      });
    }
    if (flow?.paste && !signedIn) {
      rows.push({
        kind: "row",
        id: "paste-callback",
        label: "Paste the final address",
        value: "when its page did not load",
        run: () =>
          host.ask({ label: "Final address", placeholder: "http://localhost:…" }, (typed) =>
            pasteCallback(provider, typed),
          ),
      });
    }
    if (signIn !== null) rows.push({ kind: "note", text: signIn.message, tone: signIn.tone });
    return rows;
  };

  return {
    id: "providers",
    commands: () => [
      {
        id: "section.providers",
        title: "Providers",
        keywords: "provider codex claude cursor grok opencode agents binary path settings",
        action: "section.open",
        payload: { id: "providers" },
      },
    ],
    open: () => {
      leaveProvider();
      openId = null;
      stopProviders?.();
      // Availability changes as the MC reads secrets: follow it while the page is open.
      stopProviders =
        client.subscribeProviders?.((next) => {
          providers = [...(next as unknown as WireProvider[])];
          host.refresh();
        }) ?? null;
      load();
    },
    close: () => {
      leaveProvider();
      stopProviders?.();
      stopProviders = null;
      generation += 1;
    },
    back: () => {
      if (picker !== null) {
        const key = picker.kind === "variable" ? `env-${picker.key}` : `field-${picker.key}`;
        picker = null;
        host.refresh();
        host.select(key);
        return true;
      }
      if (openId === null) return false;
      leaveProvider();
      openId = null;
      host.refresh();
      return true;
    },
    page: () => {
      const items: SectionItem[] = [];
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      const provider = providers.find((known) => known.instanceId === openId);
      if (provider === undefined) {
        if (loading) items.push({ kind: "note", text: "Reading providers…" });
        else if (providers.length === 0) items.push({ kind: "note", text: "No providers." });
        for (const entry of providers) {
          items.push({
            kind: "row",
            id: `provider-${entry.instanceId}`,
            label: entry.displayName ?? entry.instanceId,
            value: stateText(entry),
            tone:
              entry.enabled === false
                ? "dim"
                : entry.status === "warning" || entry.availability === "unavailable"
                  ? "warning"
                  : "text",
            run: () => {
              leaveProvider();
              openId = entry.instanceId;
              host.refresh();
              host.select("enabled");
            },
          });
          if (entry.enabled !== false && entry.availability === "unavailable") {
            items.push(unavailableNote(entry, 2));
          }
        }
        return { title: "providers", items };
      }
      const instance = instanceOf(settings, provider.instanceId, provider.driver);
      if (picker !== null) {
        return { title: "providers", items: [...items, ...pickerPage(provider, picker, instance)] };
      }
      const config = object(instance.config);
      const fields = manifestFields(provider);
      items.push({ kind: "heading", text: provider.displayName ?? provider.instanceId });
      items.push({
        kind: "row",
        id: "enabled",
        label: "Enabled",
        value: provider.enabled === false ? "off" : "on",
        run: () =>
          edit(provider, (current) => ({ ...current, enabled: provider.enabled === false })),
      });
      if (provider.availability === "unavailable") items.push(unavailableNote(provider, 0));
      if ((provider.status === "warning" || provider.status === "error") && provider.message) {
        items.push({ kind: "note", text: provider.message, tone: "warning" });
      }
      if (provider.binary) {
        items.push({ kind: "note", text: `Runs ${provider.binary.path}`, tone: "dim" });
        if (provider.binary.skipped) items.push({ kind: "note", text: provider.binary.skipped });
      }
      if (provider.auth?.status === "authenticated" && provider.auth.label) {
        items.push({ kind: "note", text: `Plan: ${provider.auth.label}` });
      }
      if (provider.driver === "cursor") {
        if (provider.auth?.status !== "authenticated") {
          items.push({
            kind: "row",
            id: "connect-cursor",
            label: "Sign in to Cursor",
            value: "",
            run: () => connectCursor(provider),
          });
        }
        if (signIn !== null) items.push({ kind: "note", text: signIn.message, tone: signIn.tone });
      }
      items.push({
        kind: "row",
        id: "refresh",
        label: "Refresh",
        value: secretRefs ? "start it afresh, reading its secrets again" : "start it afresh",
        run: () => refresh(provider),
      });
      if (provider.driver === "codex") items.push(...codexAccountRows(provider, config));
      if (fields.length === 0) {
        items.push({ kind: "note", text: "This provider declares no settings." });
      }
      for (const field of fields) {
        items.push(fieldRow(provider, field, config));
        if (field.description !== "") {
          items.push({ kind: "note", indent: 2, text: field.description, tone: "dim" });
        }
      }
      const variables = environmentOf(instance);
      if (variables.length > 0) {
        items.push({ kind: "blank" });
        items.push({ kind: "heading", text: "Environment" });
        for (const variable of variables) items.push(variableRow(provider, variable));
      }
      return { title: "providers", items };
    },
  };
}
