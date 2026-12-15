import type { ProviderAuthState } from "@hal-c2/contracts";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

// Settings → Providers: each provider instance this MC offers, and the form its
// plugin manifest declares for it (`instanceSettings` on the provider entry, the
// same fields the desktop and the phone build their forms from). The MC checks a
// save against that declaration; this page only reads it. A value is saved to
// `providerInstances.<id>.config`, as the other clients do.
//
// A Codex instance also has its account here: a ChatGPT account HAL-C2 signs it
// in with (the instance's `setupMode` is "managed", `HalC2.Codex.ChatGpt`), or
// the Codex CLI's own login. The account's email stays hidden until asked for.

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
  readonly instanceSettings?: ReadonlyArray<WireField>;
  readonly auth?: { readonly status?: string; readonly email?: string };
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
    }));
}

type Json = Record<string, unknown>;
const object = (value: unknown): Json =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? (value as Json) : {};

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
  scopes: null,
};

export function providersSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let providers: WireProvider[] = [];
  let settings: Json = {};
  let loading = true;
  let error: string | null = null;
  let openId: string | null = null;
  let generation = 0;
  // The open Codex instance's sign-in, followed while its page is open and HAL-C2 signs it in.
  let auth: ProviderAuthState | null = null;
  let authOf: string | null = null;
  let stopAuth: (() => void) | null = null;
  let emailShown = false;

  const unfollow = () => {
    stopAuth?.();
    stopAuth = null;
    authOf = null;
    auth = null;
  };
  /** Follow the open instance's sign-in when HAL-C2 signs it in, and only then. */
  const follow = () => {
    const provider = providers.find((known) => known.instanceId === openId);
    const wanted = provider !== undefined && managed(provider) ? provider.instanceId : null;
    if (wanted === authOf) return;
    unfollow();
    if (wanted === null) return;
    authOf = wanted;
    let phase: string | null = null;
    stopAuth = client.subscribeProviderAuth(
      wanted,
      (state) => {
        if (authOf !== wanted) return;
        auth = state;
        // A sign-in that ended changed the account the provider list reports.
        const ended = state.phase !== phase && (phase === "waiting" || phase === "verifying");
        phase = state.phase;
        if (ended) load();
        host.refresh();
      },
      (message) => {
        if (authOf !== wanted) return;
        host.status(`Could not follow ${wanted}'s sign-in: ${message}`, "error");
      },
    );
  };

  /** HAL-C2 signs this Codex in with a ChatGPT account (`setupMode` "managed"). */
  const managed = (provider: WireProvider) =>
    provider.driver === "codex" &&
    object(instanceOf(settings, provider.instanceId, provider.driver).config).setupMode ===
      "managed";

  const load = () => {
    const asked = ++generation;
    loading = true;
    void host.track(
      Promise.all([client.getServerConfig(), readSettings(client, LOCAL)]).then(
        ([config, document]) => {
          if (asked !== generation) return;
          providers = [...((config.providers as unknown as WireProvider[] | undefined) ?? [])];
          settings = document.settings;
          error = null;
          loading = false;
          follow();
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

  const fieldRow = (provider: WireProvider, field: ProviderField, config: Json): SectionItem => {
    const stored = config[field.key];
    const text = stored === undefined || stored === null ? "" : String(stored);
    const shown =
      field.kind === "secret" ? (text === "" ? "not set" : "set") : text === "" ? "not set" : text;
    const run = () => {
      if (field.kind === "choice" && field.options.length > 0) {
        const at = field.options.findIndex((option) => option.value === text);
        save(provider, field, field.options[(at + 1) % field.options.length]!.value);
      } else {
        host.ask(
          {
            label: field.label,
            value: field.kind === "secret" ? "" : text,
            placeholder: field.description,
          },
          (typed) => save(provider, field, typed),
        );
      }
    };
    return { kind: "row", id: `field-${field.key}`, label: field.label, value: shown, run };
  };

  /** Set the instance's `setupMode`, then `then` once the MC has it. */
  const setupMode = (provider: WireProvider, mode: "managed" | "existing", then = () => {}) =>
    host.track(
      changeSettings(client, LOCAL, (current) => {
        const instance = instanceOf(current as Json, provider.instanceId, provider.driver);
        const config = { ...object(instance.config), setupMode: mode };
        return withInstance(current as Json, provider.instanceId, { ...instance, config });
      }).then(
        () => {
          load();
          then();
        },
        (cause) =>
          host.status(`Could not save ${provider.instanceId}: ${errorText(cause)}`, "error"),
      ),
    );

  /** Start a ChatGPT sign-in: HAL-C2 signs the instance in from now on. */
  const connect = (provider: WireProvider) => {
    const start = () =>
      void host.track(
        client
          .mcCall<ProviderAuthState>("provider.auth.start", {
            instanceId: provider.instanceId,
            methodId: "chatgpt",
          })
          .then(
            (state) => {
              if (openId !== provider.instanceId) return;
              auth = state;
              host.refresh();
            },
            (cause) => host.status(`Could not connect ChatGPT: ${errorText(cause)}`, "error"),
          ),
      );
    if (managed(provider)) start();
    // The MC signs in only an instance it manages: say so first, then follow it.
    else
      void setupMode(provider, "managed", () => {
        settings = withInstance(settings, provider.instanceId, {
          ...instanceOf(settings, provider.instanceId, provider.driver),
          config: {
            ...object(instanceOf(settings, provider.instanceId, provider.driver).config),
            setupMode: "managed",
          },
        });
        follow();
        start();
      });
  };

  /** The account rows of a Codex instance's page. */
  const accountItems = (provider: WireProvider): SectionItem[] => {
    const items: SectionItem[] = [{ kind: "heading", text: "Account" }];
    if (!managed(provider)) {
      items.push({
        kind: "row",
        id: "chatgpt-connect",
        label: "Connect ChatGPT",
        value: "uses the Codex CLI's own login now",
        run: () => connect(provider),
      });
      return items;
    }
    const signedIn = provider.auth?.status === "authenticated";
    const email =
      auth?.methods?.find((method) => method.id === "chatgpt")?.accountEmail ??
      provider.auth?.email ??
      null;
    items.push({
      kind: "row",
      id: "chatgpt-account",
      label: "ChatGPT",
      value: signedIn ? "signed in through HAL-C2" : "signed out",
      tone: signedIn ? "text" : "warning",
    });
    if (email !== null) {
      items.push({
        kind: "row",
        id: "chatgpt-email",
        label: "Email",
        value: emailShown ? email : "hidden · Enter shows it",
        tone: emailShown ? "text" : "dim",
        run: () => {
          emailShown = !emailShown;
          host.refresh();
        },
      });
    }
    const flow = auth?.flowId ?? null;
    const link =
      auth?.interaction?.type === "browser"
        ? auth.interaction.url
        : (auth?.authorizationUrl ?? null);
    if (auth && flow !== null && (auth.phase === "waiting" || auth.phase === "starting")) {
      if (link) {
        items.push({ kind: "note", text: "Sign in with OpenAI in a browser:" });
        items.push({ kind: "note", text: link, tone: "accent", indent: 2 });
        items.push({
          kind: "row",
          id: "chatgpt-copy-link",
          label: "Copy the sign-in link",
          run: () => {
            const copied = host.copyToClipboard(link);
            host.status(
              copied ? "Sign-in link copied." : "Could not copy the link.",
              copied ? "success" : "error",
            );
          },
        });
      }
      items.push({
        kind: "row",
        id: "chatgpt-cancel",
        label: "Cancel the sign-in",
        run: () =>
          void host.track(
            client
              .mcCall("provider.auth.cancel", { instanceId: provider.instanceId, flowId: flow })
              .catch((cause) => host.status(`Could not cancel: ${errorText(cause)}`, "error")),
          ),
      });
    } else if (auth?.phase === "verifying") {
      items.push({ kind: "note", text: "Checking the account…", tone: "dim" });
    } else {
      if (auth?.message && (auth.phase === "succeeded" || auth.phase === "failed")) {
        items.push({
          kind: "note",
          text: auth.message,
          tone: auth.phase === "failed" ? "error" : "success",
        });
      }
      if (signedIn) {
        items.push({
          kind: "row",
          id: "chatgpt-disconnect",
          label: "Disconnect ChatGPT",
          run: () =>
            host.confirm(
              "Sign Codex out of this ChatGPT account?",
              () =>
                void host.track(
                  client
                    .mcCall("provider.auth.logout", { instanceId: provider.instanceId })
                    .then(load, (cause) =>
                      host.status(`Could not disconnect: ${errorText(cause)}`, "error"),
                    ),
                ),
            ),
        });
      } else {
        items.push({
          kind: "row",
          id: "chatgpt-connect",
          label: email === null ? "Connect ChatGPT" : "Reconnect ChatGPT",
          run: () => connect(provider),
        });
        items.push({
          kind: "row",
          id: "codex-cli-login",
          label: "Use the Codex CLI's own login",
          run: () => {
            unfollow();
            void setupMode(provider, "existing", () =>
              host.status(
                `${provider.displayName ?? provider.instanceId} uses the Codex CLI's own login.`,
                "success",
              ),
            );
          },
        });
      }
    }
    return items;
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
      openId = null;
      load();
    },
    close: () => {
      generation += 1;
      openId = null;
      unfollow();
    },
    back: () => {
      if (openId === null) return false;
      openId = null;
      unfollow();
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
            value: entry.enabled === false ? "off" : "on",
            tone: entry.enabled === false ? "dim" : "text",
            run: () => {
              openId = entry.instanceId;
              emailShown = false;
              follow();
              host.refresh();
              host.select("enabled");
            },
          });
        }
        return { title: "providers", items };
      }
      const instance = instanceOf(settings, provider.instanceId, provider.driver);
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
      if (fields.length === 0) {
        items.push({ kind: "note", text: "This provider declares no settings." });
      }
      for (const field of fields) {
        items.push(fieldRow(provider, field, config));
        if (field.description !== "") {
          items.push({ kind: "note", indent: 2, text: field.description, tone: "dim" });
        }
      }
      if (provider.driver === "codex") items.push({ kind: "blank" }, ...accountItems(provider));
      return { title: "providers", items };
    },
  };
}
