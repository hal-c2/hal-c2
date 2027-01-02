import type { ProviderAuthState } from "@hal-c2/contracts";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { managedRuntimes } from "./managedRuntimes.ts";
import { providerEntries, referenceText, secretSourceRows } from "./providerEntries.ts";
import { providerUpdates } from "./providerUpdates.ts";
import {
  hasInstance,
  instanceOf,
  type Json,
  object,
  secretReferenceOf,
  secretSettingOf,
  withInstance,
  withoutInstance,
  withoutSetting,
} from "./providerInstance.ts";
import { effectiveScopes } from "./secrets.ts";
import { changeSettings, errorText, isWebLink, LOCAL, plural, readSettings } from "./shared.ts";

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
  readonly installed?: boolean;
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
  /** Whether the MC can install the instance's runtime itself. */
  readonly setup?: { readonly canInstall?: boolean };
  /** "unavailable" while the instance cannot run, as while it reads its secrets. */
  readonly availability?: string;
  readonly unavailableReason?: string;
  readonly instanceSettings?: ReadonlyArray<WireField>;
  readonly models?: ReadonlyArray<{ readonly slug?: string; readonly isCustom?: boolean }>;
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

/** The instance with its Codex login source set: HAL-C2's ChatGPT account, or the CLI's own. */
function setupMode(instance: Json, mode: "managed" | "existing"): Json {
  return { ...instance, config: { ...object(instance.config), setupMode: mode } };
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
  /** The page was opened on that instance from another page: Escape goes back there. */
  let visiting = false;
  let generation = 0;
  // Whether the MC takes secret references (`capabilities.secretReferences`).
  let secretRefs = false;
  /** The open instance's field whose secret's source is being chosen. */
  let picker: string | null = null;
  let stopFollowing: (() => void) | null = null;
  let saves: Promise<void> = Promise.resolve();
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
    entries.close();
  };

  /**
   * What a sign-in to `account` tells the user: the link to open, else the MC's own words.
   * A terminal opens the addresses it shows, so one that is no web address is not shown.
   */
  const signInText = (
    account: "OpenAI" | "Cursor" | "Google",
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
              flow = flowOf(state);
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

  /** The sign-in this client runs, from its start to its end; null for none, or another client's. */
  const flowOf = ({ flowId, phase, interaction }: ProviderAuthState): typeof flow =>
    flowId && (phase === "starting" || phase === "waiting" || phase === "verifying")
      ? {
          id: flowId,
          // Only while the browser is out does it take the address it ended on.
          paste:
            phase === "waiting" &&
            interaction?.type === "browser" &&
            interaction.acceptsCallback === true,
        }
      : null;

  /** Signs in to Cursor or Antigravity: the sign-in's own stream tells how it goes, a rejected account in the MC's words. */
  const connect = (provider: WireProvider, account: "Cursor" | "Google") => {
    stopSignIn?.();
    const at = visit;
    const mine = ++attempt;
    const current = () => visit === at && attempt === mine;
    stopSignIn =
      client.subscribeProviderAuth?.(provider.instanceId, (state) => {
        if (!current()) return;
        signIn = signInText(account, state) ?? signIn;
        flow = flowOf(state);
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

  /** False once the MC has said this session may not update providers. */
  let mayUpdate = true;
  /** The updates of every machine's providers, under the list of this one's. */
  const updates = providerUpdates(host, () => mayUpdate);
  /** The runtimes this MC installs itself; followed for as long as the page is open. */
  const runtimes = managedRuntimes(host, () => mayUpdate);
  /** Counts the reads of the machines: only the latest one asked says which to cover. */
  let covering = 0;
  const coverMachines = () => {
    const asked = ++covering;
    return host.track(
      host.machines().then((machines) => {
        if (asked !== covering || !host.isOpen()) return;
        updates.cover(machines);
        host.refresh();
      }),
    );
  };
  /** Not tracked: a slow MC can take minutes to say (`readSession`), and checks an update itself. */
  const readScopes = () => {
    mayUpdate = true;
    client.getSessionScopes?.().then(
      (scopes) => {
        mayUpdate = scopes === null || effectiveScopes(scopes).has("providers:manage");
        host.refresh();
      },
      () => {},
    );
  };
  /** Has every machine check its providers again, for their versions too. */
  const checkAll = () => {
    host.status("Checking every machine's providers…");
    void host.track(
      updates.read({ check: true }).then((failed) => {
        if (failed === 0) host.status("Checked every machine's providers.", "success");
        else host.status(`${plural(failed, "machine")} could not check its providers.`, "error");
      }),
    );
  };
  /** The list's own actions, and what can be updated on which machine. */
  const updateRows = (): SectionItem[] => {
    const summary = updates.summary();
    return [
      { kind: "blank" },
      {
        kind: "row",
        id: "refresh-all",
        label: "Refresh",
        value: "check every machine's providers again",
        run: checkAll,
      },
      ...(summary === null
        ? []
        : [
            {
              kind: "row" as const,
              id: "update-all",
              label: "Update all",
              value: summary,
              tone: "accent" as const,
              run: updates.updateAll,
            },
          ]),
      { kind: "blank" },
      { kind: "heading", text: "Updates" },
      ...updates.rows(),
    ];
  };

  /** How often the MC has pushed the entries: a read asked before a push is older than it. */
  let pushes = 0;
  const load = () => {
    const asked = ++generation;
    const pushed = pushes;
    loading = true;
    return host.track(
      Promise.all([client.getServerConfig(), readSettings(client, LOCAL)]).then(
        ([config, document]) => {
          if (asked !== generation) return;
          if (pushed === pushes) {
            providers = [...((config.providers as unknown as WireProvider[] | undefined) ?? [])];
            updates.told(providers);
            runtimes.cover(providers);
          }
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

  /**
   * Saves one change to the settings, behind the ones before it, and shows what they hold
   * then. It is saved whether or not reading them back works, so that is not waited for.
   */
  const write = (change: (settings: Json) => Json): Promise<void> => {
    const saved = saves
      .then(() => changeSettings(client, LOCAL, change))
      .then((written) => {
        settings = written;
        void load();
      });
    saves = saved.catch(() => {});
    return saved;
  };
  const changeInstance = (
    provider: Pick<WireProvider, "instanceId" | "driver">,
    change: (instance: Json) => Json,
  ) =>
    write((current) =>
      withInstance(
        current,
        provider.instanceId,
        change(instanceOf(current, provider.instanceId, provider.driver)),
      ),
    );

  const edit = (provider: WireProvider, change: (instance: Json) => Json) => {
    void host.track(
      changeInstance(provider, change).catch((cause) => {
        host.status(`Could not save ${provider.instanceId}: ${errorText(cause)}`, "error");
      }),
    );
  };

  const entries = providerEntries({
    host,
    change: changeInstance,
    instance: (owner) => instanceOf(settings, owner.instanceId, owner.driver),
    settings: () => settings,
    secretRefs: () => secretRefs,
  });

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

  /**
   * Saves a secret the user typed. The page never shows what it holds, so an empty entry is
   * no change to it: `removeSecretRow` clears one.
   */
  const saveSecret = (provider: WireProvider, field: ProviderField, text: string) => {
    if (fieldValue(field, text) === "") host.status(`${field.label} was not changed.`);
    else {
      picker = null;
      save(provider, field, text);
    }
  };

  /** The row that forgets a secret setting, once the user agrees; none while it is not set. */
  const removeSecretRow = (provider: WireProvider, field: ProviderField): SectionItem[] => {
    const { instanceId, driver } = provider;
    if (secretSettingOf(settings, instanceId, driver, field.key) === undefined) return [];
    const remove = () => {
      picker = null;
      host.refresh();
      host.select(`field-${field.key}`);
      void host.track(
        write((current) => withoutSetting(current, instanceId, driver, field.key)).catch((cause) =>
          host.status(`Could not remove ${field.label}: ${errorText(cause)}`, "error"),
        ),
      );
    };
    return [
      {
        kind: "row",
        id: `remove-field-${field.key}`,
        label: `Remove ${field.label}`,
        value: "",
        run: () => host.confirm(`Remove ${field.label}? Its saved value is forgotten.`, remove),
      },
    ];
  };

  const fieldRow = (provider: WireProvider, field: ProviderField, config: Json): SectionItem => {
    const stored =
      field.kind === "secret"
        ? secretSettingOf(settings, provider.instanceId, provider.driver, field.key)
        : config[field.key];
    const secret = field.kind === "secret" ? secretReferenceOf(stored) : null;
    const text =
      stored === undefined || stored === null || typeof stored === "object" ? "" : String(stored);
    // A choice shows its option's label, and while unset the default the MC reads.
    const chosen = field.kind === "choice" && text === "" ? field.fallback : text;
    const option = field.options.find((candidate) => candidate.value === chosen);
    const shown =
      secret !== null
        ? referenceText(settings, secret)
        : field.kind === "secret"
          ? text === ""
            ? "not set"
            : "set"
          : (option?.label ?? (text === "" ? "not set" : text));
    const run = () => {
      if (field.kind === "secret" && secretRefs) {
        picker = field.key;
        host.refresh();
        host.select(secret === null ? "source-typed" : `source-${secret.provider}`);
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
          (typed) => (field.kind === "secret" ? saveSecret : save)(provider, field, typed),
        );
      }
    };
    return { kind: "row", id: `field-${field.key}`, label: field.label, value: shown, run };
  };

  /** Where the secret of the field `picker` names comes from: typed in, or a secret provider. */
  const pickerPage = (provider: WireProvider, field: ProviderField): SectionItem[] => [
    ...secretSourceRows(host, settings, {
      name: field.label,
      current: secretReferenceOf(
        secretSettingOf(settings, provider.instanceId, provider.driver, field.key),
      ),
      typed: (text) => saveSecret(provider, field, text),
      reference: (secret) => {
        picker = null;
        edit(provider, (current) => ({
          ...current,
          config: { ...object(current.config), [field.key]: secret },
        }));
      },
    }),
    ...removeSecretRow(provider, field),
  ];

  /**
   * Removes what the settings hold of an instance, once the user agrees: a built-in is back
   * at its defaults, a custom one is gone.
   */
  const remove = (provider: WireProvider) => {
    const { instanceId, driver } = provider;
    const builtIn = instanceId === driver;
    const name = provider.displayName ?? instanceId;
    // The MC runs only Codex and Claude without being told to (`HalC2.Acp.enabled?/1`).
    const turnsOff =
      builtIn && provider.enabled !== false && driver !== "codex" && driver !== "claudeAgent"
        ? ` ${name} is off by default, so it will be turned off.`
        : "";
    host.confirm(
      `${builtIn ? `Reset ${name} to its defaults?` : `Delete ${name}?`} Its saved settings, including any custom binary path, will be removed.${turnsOff}`,
      () => {
        const config = object(instanceOf(settings, instanceId, driver).config);
        const agentId = typeof config.agentId === "string" ? config.agentId.trim() : "";
        const failed = (cause: unknown) =>
          host.status(
            `Could not ${builtIn ? "reset" : "delete"} ${name}: ${errorText(cause)}`,
            "error",
          );
        void host.track(
          write((current) => withoutInstance(current, instanceId, driver)).then(() => {
            entries.forget(provider);
            if (builtIn || driver !== "acpRegistry" || agentId === "") return;
            // The MC decides from its own settings whether another instance still runs the agent.
            return client.mcCall("server.uninstallAcpRegistryManagedBinary", { agentId }).then(
              () => {},
              (cause) =>
                host.status(
                  `Provider deleted, but managed files remain: ${errorText(cause)}`,
                  "warning",
                ),
            );
          }, failed),
        );
      },
    );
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

  /** The way to finish a browser sign-in whose last page could not reach the MC, while one waits. */
  const pasteRow = (provider: WireProvider): SectionItem[] =>
    flow?.paste
      ? [
          {
            kind: "row",
            id: "paste-callback",
            label: "Paste the final address",
            value: "when its page did not load",
            run: () =>
              host.ask({ label: "Final address", placeholder: "http://localhost:…" }, (typed) =>
                pasteCallback(provider, typed),
              ),
          },
        ]
      : [];

  /** Gives up the running sign-in; its stream says it is over. */
  const cancelSignIn = (provider: WireProvider, flowId: string) =>
    void host.track(
      client.mcCall("provider.auth.cancel", { instanceId: provider.instanceId, flowId }).then(
        () => {},
        (cause) => host.status(`Could not cancel: ${errorText(cause)}`, "error"),
      ),
    );

  const signOut = (provider: WireProvider) => {
    const at = visit;
    const name = provider.displayName ?? provider.instanceId;
    host.confirm(`Sign out of ${name}? Its sessions stop. Threads are kept.`, () => {
      void host.track(
        client.mcCall("provider.auth.logout", { instanceId: provider.instanceId }).then(
          () => {
            if (visit === at) signIn = null;
            host.status(`Signed out of ${name}.`, "success");
            load();
          },
          (cause) => host.status(`Could not sign out of ${name}: ${errorText(cause)}`, "error"),
        ),
      );
    });
  };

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
    if (!signedIn) rows.push(...pasteRow(provider));
    if (signIn !== null) rows.push({ kind: "note", text: signIn.message, tone: signIn.tone });
    return rows;
  };

  /** Antigravity's account: a Google sign-in, or for an instance with an API key a connection. */
  const antigravityAccountRows = (provider: WireProvider): SectionItem[] => {
    if (provider.enabled === false || provider.installed === false) return [];
    const { status, type, label } = provider.auth ?? {};
    const usesKey = type === "gemini-api-key" || type === "agent-platform";
    const signedIn = status === "authenticated";
    const row = (id: string, label: string, value: string, run: () => void): SectionItem => ({
      kind: "row",
      id,
      label,
      value,
      run,
    });
    const running = flow;
    return [
      signedIn
        ? row("sign-out", "Sign out", "", () => signOut(provider))
        : running
          ? row("cancel-sign-in", usesKey ? "Cancel" : "Cancel the sign-in", "", () =>
              cancelSignIn(provider, running.id),
            )
          : row(
              "connect-antigravity",
              usesKey ? "Connect" : "Sign in to Antigravity",
              usesKey ? `with ${label ?? "its API key"}` : "",
              () => connect(provider, "Google"),
            ),
      ...(signedIn ? [] : pasteRow(provider)),
      ...(signIn === null
        ? []
        : [{ kind: "note" as const, text: signIn.message, tone: signIn.tone }]),
    ];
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
    open: (payload) => {
      leaveProvider();
      const asked = object(payload).instanceId;
      openId = typeof asked === "string" ? asked : null;
      visiting = openId !== null && object(payload).returnTo !== undefined;
      stopFollowing?.();
      // Availability changes as the MC reads secrets, and the settings as other clients
      // save theirs: follow both while the page is open.
      const stopProviders = client.subscribeProviders?.((next) => {
        pushes += 1;
        providers = [...(next as unknown as WireProvider[])];
        updates.told(providers);
        runtimes.cover(providers);
      });
      const stopSettings = client.subscribeServerSettings?.(() => void load());
      stopFollowing = () => {
        stopProviders?.();
        stopSettings?.();
      };
      updates.open();
      readScopes();
      void coverMachines();
      void load();
    },
    machinesChanged: () => void coverMachines(),
    close: () => {
      leaveProvider();
      updates.close();
      runtimes.close();
      stopFollowing?.();
      stopFollowing = null;
      generation += 1;
    },
    back: () => {
      if (picker !== null) {
        const key = `field-${picker}`;
        picker = null;
        host.refresh();
        host.select(key);
        return true;
      }
      if (entries.back()) return true;
      if (openId === null || visiting) return false;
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
          items.push(...runtimes.failure(entry, 2));
        }
        // Under the list, never before it: the page selects its first row when it opens.
        if (!loading || providers.length > 0) items.push(...updateRows());
        return { title: "providers", items };
      }
      const instance = instanceOf(settings, provider.instanceId, provider.driver);
      const config = object(instance.config);
      const fields = manifestFields(provider);
      const picked = fields.find((field) => field.key === picker);
      const inner = picked ? pickerPage(provider, picked) : entries.page(provider);
      if (inner !== null) return { title: "providers", items: [...items, ...inner] };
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
            run: () => connect(provider, "Cursor"),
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
      items.push(...runtimes.rows(provider), ...runtimes.failure(provider));
      if (provider.driver === "codex") items.push(...codexAccountRows(provider, config));
      if (provider.driver === "antigravity") items.push(...antigravityAccountRows(provider));
      if (fields.length === 0) {
        items.push({ kind: "note", text: "This provider declares no settings." });
      }
      for (const field of fields) {
        items.push(fieldRow(provider, field, config));
        if (field.description !== "") {
          items.push({ kind: "note", indent: 2, text: field.description, tone: "dim" });
        }
        // Where secrets can be read from a secret provider, the field's own page has this row.
        if (field.kind === "secret" && !secretRefs) {
          items.push(...removeSecretRow(provider, field));
        }
      }
      items.push(...entries.rows(provider));
      const builtIn = provider.instanceId === provider.driver;
      if (!builtIn || hasInstance(settings, provider.instanceId)) {
        items.push(
          { kind: "blank" },
          {
            kind: "row",
            id: "remove-instance",
            label: builtIn ? "Reset to defaults" : "Delete this instance",
            value: "",
            run: () => remove(provider),
          },
        );
      }
      return { title: "providers", items };
    },
  };
}
