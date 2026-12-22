import * as Schema from "effect/Schema";

import { NonNegativeInt, TrimmedNonEmptyString } from "./baseSchemas.ts";

/**
 * Plugin packages and the MC's plugin methods.
 *
 * A package is a directory, `<id>/plugin.json` beside an optional `mc/` (Elixir
 * source the MC compiles), optional QML files the MC serves to its clients, and
 * assets. It can live outside this repository: the manifest below is the whole
 * contract between a package and HAL-C2, and `pluginManifestJsonSchema` is the same
 * contract as a JSON Schema for editors and other languages.
 */

/** The plugin API this contract describes; the MC refuses other versions. */
export const PLUGIN_API_VERSION = 1;

// Authors write the manifest by hand, so its strings are taken as written (no
// trimming transform) and its checks survive into the JSON Schema.
const NonEmpty = Schema.String.check(Schema.isNonEmpty());

// Ids go into tab, topic and cache keys, so they hold no delimiter.
const Slug = NonEmpty.check(Schema.isPattern(/^[a-z][a-z0-9-]*$/));

const PluginId = Slug.annotate({
  description:
    "Lowercase letters, digits and dashes, starting with a letter. The package's directory name.",
});

/** A path inside the package, such as `ui/ReviewsPage.qml`; never absolute, never `..`. */
const PackagePath = NonEmpty.check(
  Schema.isPattern(/^(?!\/)(?!.*(?:^|\/)\.\.(?:\/|$))[\w./-]+$/),
).annotate({ description: "A relative path inside the package." });

/**
 * What a plugin may ask the MC for. Granting one lets the plugin call that part of
 * the host API (`HalC2.Plugins.Host`); calls outside what was granted are refused.
 * An MC part is Elixir running inside the MC, so this gates the host API rather
 * than sandboxing the code: the consent says so.
 */
export const PluginPermissionId = Schema.Literals([
  "projects:read",
  "pullRequests:read",
  "pullRequests:write",
  "issues:read",
  "issues:write",
  "slack:read",
  "slack:write",
  "threads:read",
  "threads:create",
  "threads:organize",
  "agentTools",
  "turns:observe",
  "runs:shape",
  "threads:steer",
  "threads:notice",
  "textGeneration",
  "providers:configure",
  "push:deliver",
  "browserProfiles:writeCookies",
  "observability:export",
  "diagnostics:read",
  "globalShortcuts",
  "drafts:attach",
]);
export type PluginPermissionId = typeof PluginPermissionId.Type;

export const PluginPermissionRequest = Schema.Struct({
  id: PluginPermissionId,
  reason: NonEmpty.annotate({ description: "Why the plugin needs it, shown at consent." }),
});
export type PluginPermissionRequest = typeof PluginPermissionRequest.Type;

const SettingBase = {
  key: NonEmpty,
  label: NonEmpty,
  description: Schema.optionalKey(Schema.String),
  /**
   * The setting changes what the MC runs or where a trust boundary lies (a program, an
   * address credentials go to, who is trusted): a session without `terminal:operate`
   * cannot change it.
   */
  exec: Schema.optionalKey(Schema.Boolean),
} as const;

/**
 * The form hints a provider's instance settings carry on top of a plugin setting.
 * Only the MC's provider instance check and the clients' Providers form read them,
 * so ordinary plugin settings do not offer them.
 */
const InstanceSettingBase = {
  ...SettingBase,
  /** Shown in the empty field. */
  placeholder: Schema.optionalKey(Schema.String),
  /** An emptied field drops the key (`omit`, the default) or saves `""` (`persist`). */
  clearWhenEmpty: Schema.optionalKey(Schema.Literals(["omit", "persist"])),
  /**
   * Kept in settings and validated, but no form shows it. A `list` or `object`
   * field must be hidden: the Providers form has no editor for either.
   */
  hidden: Schema.optionalKey(Schema.Boolean),
  /** Position in the form; fields without one keep their declared order after it. */
  order: Schema.optionalKey(Schema.Int),
  /**
   * A text value must match this regular expression (the MC checks it on save). An
   * emptied `persist` field saves `""` whatever the pattern.
   */
  pattern: Schema.optionalKey(NonEmpty),
} as const;

const PluginSettingOption = Schema.Struct({
  value: NonEmpty,
  label: NonEmpty,
  disabled: Schema.optionalKey(Schema.Boolean),
});

// A choice's default has to be one of its options that is not turned off.
const choiceDefaultIsOffered = (field: {
  readonly default?: string;
  readonly options: ReadonlyArray<{ readonly value: string; readonly disabled?: boolean }>;
}) =>
  field.default === undefined ||
  field.options.some((option) => option.value === field.default && !option.disabled) || {
    path: ["default"],
    issue: "must be one of the options that is not turned off",
  };

// A choice field over a set of common fields; its check needs the concrete
// fields, so each kind of setting builds its own.
const choiceField = <Base extends typeof SettingBase>(base: Base) =>
  Schema.Struct({
    ...base,
    type: Schema.Literal("choice"),
    options: Schema.Array(PluginSettingOption),
    default: Schema.optionalKey(Schema.String),
  });

// The setting field kinds over a set of common fields: plugin settings, or a
// provider's instance settings with their form hints.
const settingField = <Base extends typeof SettingBase, Choice extends Schema.Top>(
  base: Base,
  choice: Choice,
) =>
  Schema.Union([
    Schema.Struct({
      ...base,
      type: Schema.Literal("text"),
      default: Schema.optionalKey(Schema.String),
    }),
    Schema.Struct({
      ...base,
      type: Schema.Literal("longText"),
      default: Schema.optionalKey(Schema.String),
    }),
    Schema.Struct({ ...base, type: Schema.Literal("secret") }),
    Schema.Struct({
      ...base,
      type: Schema.Literal("boolean"),
      default: Schema.optionalKey(Schema.Boolean),
    }),
    Schema.Struct({
      ...base,
      type: Schema.Literal("number"),
      default: Schema.optionalKey(Schema.Finite),
    }),
    choice,
    Schema.Struct({
      ...base,
      type: Schema.Literal("list"),
      default: Schema.optionalKey(Schema.Array(Schema.String)),
    }),
    Schema.Struct({
      ...base,
      type: Schema.Literal("object"),
      default: Schema.optionalKey(Schema.Unknown),
    }),
  ]);

/** One field of a plugin's settings; the MC checks saved values against its type. */
export const PluginSettingField = settingField(
  SettingBase,
  choiceField(SettingBase).check(Schema.makeFilter(choiceDefaultIsOffered)),
);
export type PluginSettingField = typeof PluginSettingField.Type;

/** One setting of a provider's instances: a plugin setting with its form hints. */
export const PluginProviderInstanceSetting = settingField(
  InstanceSettingBase,
  choiceField(InstanceSettingBase).check(Schema.makeFilter(choiceDefaultIsOffered)),
).check(
  Schema.makeFilter(
    (field) =>
      (field.type !== "list" && field.type !== "object") ||
      field.hidden === true || {
        path: ["hidden"],
        issue: "must be true for a list or object: the Providers form cannot edit one",
      },
  ),
);
export type PluginProviderInstanceSetting = typeof PluginProviderInstanceSetting.Type;

/** A page the user switches to with the shell's tabs. */
export const PluginPage = Schema.Struct({
  id: Slug.annotate({
    description:
      "Lowercase letters, digits and dashes, starting with a letter. Unique among the plugin's pages.",
  }),
  title: NonEmpty,
  icon: Schema.optionalKey(NonEmpty),
  qml: PackagePath,
});
export type PluginPage = typeof PluginPage.Type;

/**
 * How a kind of thread the plugin starts looks: `rowMark` beside its row in the
 * thread list, `header` above its conversation. Each is a QML component given
 * `thread` (`{id, title, plugin}`) and `plugin` (its PluginContext).
 */
export const PluginThreadKind = Schema.Struct({
  kind: NonEmpty,
  label: NonEmpty,
  rowMark: Schema.optionalKey(PackagePath),
  header: Schema.optionalKey(PackagePath),
});
export type PluginThreadKind = typeof PluginThreadKind.Type;

/**
 * Content for one of the shell's named slots (`statusbar`, `sidebar.sections`,
 * `sidebar.footer`, `composer.actions`, `thread.sidePanel`, `window.overlays`).
 * A part in `thread.sidePanel` shows in a thread's side panel and is given
 * `slotData` `{threadKey, threadId}` naming the thread it is shown for. A part in
 * `window.overlays` fills the whole window, over the layout and under the
 * menus and dialogs, where the others take a place in a row.
 */
export const PluginSlotContribution = Schema.Struct({
  slot: NonEmpty,
  qml: PackagePath,
  order: Schema.optionalKey(Schema.Int),
});
export type PluginSlotContribution = typeof PluginSlotContribution.Type;

/**
 * A flow the plugin ships: `path` holds the flow as JSON (`{nodes, edges}` in the
 * shape of `flowNode`/`flowEdge`, with ids the author keeps across versions, which is
 * what lets a user's changes survive an update). Enabling the plugin makes it the flow
 * `plugin:<pluginId>:<id>`.
 */
export const PluginFlowContribution = Schema.Struct({
  id: Slug.annotate({
    description:
      "Lowercase letters, digits and dashes, starting with a letter. Unique among the plugin's flows.",
  }),
  name: NonEmpty,
  path: PackagePath,
  description: Schema.optionalKey(Schema.String),
  /** The flow's `keepTriggerValues` when it is first made; absent keeps them. */
  keepTriggerValues: Schema.optionalKey(Schema.Boolean),
});
export type PluginFlowContribution = typeof PluginFlowContribution.Type;

/**
 * A node type the plugin's MC code provides (its module's `node_types/0`), listed so
 * the consent and the node palette can name it before any code runs. Flows use it as
 * `<pluginId>.<type>`; `permissions` are the plugin's own that the node uses.
 *
 * A `pure` node type is instead the `module` in the package's `pure/` directory, with
 * the same `spec/0` and `run/3`, run in a sandbox with no network, home folder,
 * environment or programs. It takes no permissions.
 */
export const PluginNodeTypeContribution = Schema.Struct({
  type: NonEmpty.check(Schema.isPattern(/^[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)*$/)).annotate({
    description: "camelCase words joined by dots, such as resolveTitle or github.sync.",
  }),
  label: NonEmpty,
  description: Schema.optionalKey(Schema.String),
  permissions: Schema.optionalKey(Schema.Array(PluginPermissionId)),
  pure: Schema.optionalKey(Schema.Boolean),
  module: Schema.optionalKey(
    NonEmpty.check(Schema.isPattern(/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*$/)).annotate({
      description: "The Elixir module in pure/ that runs a pure node type, such as AwsBudget.Plan.",
    }),
  ),
});
export type PluginNodeTypeContribution = typeof PluginNodeTypeContribution.Type;

/**
 * A shortcut the plugin asks the client to hold while the plugin runs, even
 * while another app is in front (the `globalShortcuts` permission). `id` is
 * what the client reports when the keys are pressed, to the plugin's MC part
 * as a `plugins.call` of method `shortcut` (input `{id}`) and to its UI parts
 * on the `shortcut` topic; a client with a native handler for the action (a
 * capture it can take itself) runs that instead and reports it the same way.
 * Which keys are held is the plugin's own settings (for Snap Shot, its
 * `shortcut` setting); a client that cannot hold them says why in the
 * plugin's settings page rather than silently holding nothing.
 */
export const PluginGlobalShortcut = Schema.Struct({
  id: Slug.annotate({
    description:
      "Lowercase letters, digits and dashes, starting with a letter. Unique among the plugin's shortcuts.",
  }),
  label: NonEmpty,
  /** The plugin-defined action name the client dispatches, such as `capture`. */
  action: NonEmpty,
});
export type PluginGlobalShortcut = typeof PluginGlobalShortcut.Type;

/**
 * What a running plugin adds to its environment's clients. Each part is one
 * self-contained QML file: clients fetch only the files named here, so a part
 * cannot import the package's other files.
 */
export const PluginContributions = Schema.Struct({
  pages: Schema.optionalKey(
    Schema.Array(PluginPage).check(
      Schema.makeFilter((pages) => {
        const at = pages.findIndex(
          (page, i) => pages.findIndex((other) => other.id === page.id) < i,
        );
        return at < 0 || { path: [at, "id"], issue: "must differ from the other pages' ids" };
      }),
    ),
  ),
  threadKinds: Schema.optionalKey(Schema.Array(PluginThreadKind)),
  slots: Schema.optionalKey(Schema.Array(PluginSlotContribution)),
  /** The plugin's own settings page; without it clients build one from `settings`. */
  settingsPage: Schema.optionalKey(PackagePath),
  flows: Schema.optionalKey(Schema.Array(PluginFlowContribution)),
  nodeTypes: Schema.optionalKey(Schema.Array(PluginNodeTypeContribution)),
  /** Shortcuts the client holds for the plugin while it runs (`globalShortcuts`). */
  globalShortcuts: Schema.optionalKey(
    Schema.Array(PluginGlobalShortcut).check(
      Schema.makeFilter((shortcuts) => {
        const at = shortcuts.findIndex(
          (shortcut, i) => shortcuts.findIndex((other) => other.id === shortcut.id) < i,
        );
        return at < 0 || { path: [at, "id"], issue: "must differ from the other shortcuts' ids" };
      }),
    ),
  ),
  /**
   * The plugin may attach what its action produced (an image, a file) to the
   * draft the user is writing, or start one in the current project when none
   * is open (the `drafts:attach` permission). The attachment arrives as an
   * ordinary composer attachment the user can remove before sending; nothing
   * is sent for them.
   */
  attachToDraft: Schema.optionalKey(Schema.Boolean),
});
export type PluginContributions = typeof PluginContributions.Type;

/**
 * What a provider plugin declares about the driver it serves: the settings an
 * instance of it needs are ordinary plugin setting fields (`secret` renders as a
 * password, `choice` as a select), and the MC checks a saved instance's `config`
 * against them. Bundled providers (Codex, Claude, Grok) declare the same shape
 * from their Elixir manifests.
 */
export const PluginProviderContribution = Schema.Struct({
  /** The driver kind instances name: letters, digits, `_` and `-`, starting with a letter. */
  driver: NonEmpty.check(Schema.isMaxLength(64), Schema.isPattern(/^[a-zA-Z][a-zA-Z0-9_-]*$/)),
  name: Schema.optionalKey(NonEmpty),
  capabilities: Schema.optionalKey(Schema.Array(NonEmpty)),
  /** Whether a new instance starts on; a driver that is opt-in says `false`. */
  defaultEnabled: Schema.optionalKey(Schema.Boolean),
  instanceSettings: Schema.optionalKey(Schema.Array(PluginProviderInstanceSetting)),
});
export type PluginProviderContribution = typeof PluginProviderContribution.Type;

/**
 * What a bundled plugin (`HalC2.Plugins.Bundled` packages) takes over from the
 * core feature it replaces, applied once on the first MC start that has it.
 * `fromSettingsKeys` are top-level settings keys whose being set means the user
 * used the feature; `fromStoreMeta` are prefixes of keys in the MC store's meta
 * table that mean the same, for a feature that kept no settings (push
 * registrations, say) — those keys are the feature's data and stay where they
 * are. `moveSettings` maps an old top-level key to one of the plugin's own
 * settings keys; `grantPermissions` are granted then without a consent prompt,
 * exactly what the core feature already exercised. Every old settings key named
 * here leaves the settings document. An old key may name a setting nested in a
 * map, written with dots (`observability.otlpTracesUrl`): the value at that
 * path moves and leaves, with a map it empties. Only a bundled package's
 * migration runs: a package installed by hand cannot take settings over.
 */
export const PluginMigration = Schema.Struct({
  fromSettingsKeys: Schema.optionalKey(Schema.Array(NonEmpty)),
  fromStoreMeta: Schema.optionalKey(Schema.Array(NonEmpty)),
  moveSettings: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  grantPermissions: Schema.optionalKey(Schema.Array(PluginPermissionId)),
});
export type PluginMigration = typeof PluginMigration.Type;

export const PluginAuthor = Schema.Struct({
  name: NonEmpty,
  url: Schema.optionalKey(NonEmpty),
});

export const PluginScreenshot = Schema.Struct({
  path: PackagePath,
  caption: Schema.optionalKey(Schema.String),
});

/** `plugin.json`, the root of a package. */
export const PluginManifest = Schema.Struct({
  $schema: Schema.optionalKey(Schema.String),
  id: PluginId,
  name: NonEmpty,
  version: NonEmpty,
  apiVersion: Schema.Int,
  description: NonEmpty,
  author: Schema.optionalKey(PluginAuthor),
  homepage: Schema.optionalKey(NonEmpty),
  license: Schema.optionalKey(NonEmpty),
  icon: Schema.optionalKey(PackagePath),
  screenshots: Schema.optionalKey(Schema.Array(PluginScreenshot)),
  permissions: Schema.optionalKey(Schema.Array(PluginPermissionRequest)),
  settings: Schema.optionalKey(Schema.Array(PluginSettingField)),
  /**
   * `plugins.call` methods that, like an `exec` setting, change what the MC runs or where
   * a trust boundary lies: a session without `terminal:operate` cannot call them.
   */
  execCalls: Schema.optionalKey(Schema.Array(NonEmpty)),
  /** The provider this package serves, when it is a provider adapter. */
  provider: Schema.optionalKey(PluginProviderContribution),
  contributes: Schema.optionalKey(PluginContributions),
  /**
   * The plugin's threads never leave the machine they were started on: what it keeps
   * around them (a sandbox, a credential, a checkout) does not travel. They are refused
   * a move and an export whether the plugin runs or not, and once it is removed too:
   * each such thread is marked `stays` when it starts.
   */
  threadsStay: Schema.optionalKey(Schema.Boolean),
  /**
   * The plugin is on until the user turns it off, as a core feature that was
   * on by default stays on. Bundled packages only: the MC honours this only
   * for a package id that ships with it (a replacement of one keeps the
   * default), so a package the user adds cannot turn itself on. Taken once,
   * before the user has chosen: a saved choice wins. Permissions are not
   * granted by this; one that asks for some waits for the user (or its
   * migration's grant).
   */
  defaultEnabled: Schema.optionalKey(Schema.Boolean),
  /** What the plugin takes over from the core feature it replaces. Bundled packages only. */
  migration: Schema.optionalKey(PluginMigration),
});
export type PluginManifest = typeof PluginManifest.Type;

/** The manifest as a standalone JSON Schema; published as `packages/contracts/plugin.schema.json`. */
export const pluginManifestJsonSchema = (() => {
  const document = Schema.toJsonSchemaDocument(PluginManifest, { onExcessProperty: "error" });
  return {
    $schema: "https://json-schema.org/draft/2020-12/schema",
    title: "HAL-C2 plugin manifest",
    ...document.schema,
    ...(Object.keys(document.definitions).length > 0 ? { $defs: document.definitions } : {}),
  };
})();

export const PluginStatus = Schema.Literals([
  "running",
  "disabled",
  "failed",
  "error",
  "incompatible",
  "awaitingConsent",
]);
export type PluginStatus = typeof PluginStatus.Type;

/** One thing the compiler said about a package's `mc/` code; `file` is relative to it. */
export const PluginCompileDiagnostic = Schema.Struct({
  file: Schema.NullOr(Schema.String),
  line: Schema.NullOr(Schema.Int),
  message: Schema.String,
  severity: Schema.Literals(["error", "warning", "information", "hint"]),
});
export type PluginCompileDiagnostic = typeof PluginCompileDiagnostic.Type;

/**
 * What `plugins.compile` found compiling a package's `mc/` code without enabling it:
 * `error` is the first error, located, for a one-line summary.
 */
export const PluginCompileCheck = Schema.Struct({
  ok: Schema.Boolean,
  error: Schema.NullOr(Schema.String),
  diagnostics: Schema.Array(PluginCompileDiagnostic),
  checkedAt: Schema.String,
});
export type PluginCompileCheck = typeof PluginCompileCheck.Type;

/** One plugin as `plugins.list` and the `plugins` shape give it. */
export const PluginEntry = Schema.Struct({
  id: TrimmedNonEmptyString,
  name: Schema.String,
  version: Schema.NullOr(Schema.String),
  /** The first of `kinds`, null for a package of UI parts only. */
  kind: Schema.NullOr(Schema.String),
  kinds: Schema.Array(Schema.String),
  apiVersion: Schema.NullOr(Schema.Int),
  source: Schema.Literals(["bundled", "file", "package"]),
  file: Schema.NullOr(Schema.String),
  description: Schema.NullOr(Schema.String),
  author: Schema.NullOr(PluginAuthor),
  homepage: Schema.NullOr(Schema.String),
  license: Schema.NullOr(Schema.String),
  icon: Schema.NullOr(PackagePath),
  screenshots: Schema.Array(PluginScreenshot),
  enabled: Schema.Boolean,
  status: PluginStatus,
  error: Schema.NullOr(Schema.String),
  reloadError: Schema.NullOr(Schema.String),
  lastError: Schema.NullOr(Schema.String),
  restarts: NonNegativeInt,
  /** Whether the plugin runs Elixir inside the MC, with the MC's own access. */
  runsCode: Schema.Boolean,
  /** Whether the plugin has pure code, which runs in a sandbox rather than in the MC. */
  sandboxed: Schema.optionalKey(Schema.Boolean),
  /**
   * Why a sandboxed plugin's sandbox cannot start on this machine (no bubblewrap, or
   * user namespaces refused), else null. Absent from an MC older than it.
   */
  sandboxError: Schema.optionalKey(Schema.NullOr(Schema.String)),
  settingsSchema: Schema.Array(Schema.Unknown),
  settings: Schema.Record(Schema.String, Schema.Unknown),
  /**
   * Moves on with every accepted `plugins.saveSettings`, and survives restarts: a
   * listing at or past a save's answer shows that save. Absent from an MC older than it.
   */
  settingsRevision: Schema.optionalKey(NonNegativeInt),
  permissions: Schema.Array(
    Schema.Struct({
      id: Schema.String,
      label: Schema.String,
      reason: Schema.optionalKey(Schema.String),
      granted: Schema.Boolean,
    }),
  ),
  /** What a refused host call last asked for, by permission. */
  denied: Schema.Array(Schema.String),
  contributes: PluginContributions,
  /**
   * For a provider adapter, what it serves and the settings its instances need, so
   * a client that has never heard of the driver can still build its form. Absent
   * from an MC older than manifest-declared provider settings.
   */
  provider: Schema.optionalKey(PluginProviderContribution),
  /** Changes whenever the package's files change; clients reload its UI parts. */
  revision: Schema.NullOr(Schema.String),
  /**
   * The last `plugins.compile` of the version listed, until it is enabled. Absent from
   * an MC older than the check, as one in a cluster can be mid-upgrade.
   */
  compileCheck: Schema.optionalKey(Schema.NullOr(PluginCompileCheck)),
  /**
   * The plugin ships with the MC (a bundled module or package, `source`
   * `"bundled"` unless a file or package of the user's replaces it): it can be
   * turned off, not removed. Absent from an MC older than bundled packages.
   */
  bundled: Schema.optionalKey(Schema.Boolean),
  /**
   * On a bundled package: a package of the same id in the MC's plugins directory
   * that does not run in its place, because its version is not newer. Absent from
   * an MC older than the version check.
   */
  passedOver: Schema.optionalKey(
    Schema.NullOr(Schema.Struct({ version: Schema.NullOr(Schema.String), reason: Schema.String })),
  ),
  /**
   * On a package of the user's: the version of the bundled package it runs in place
   * of. Absent from an MC older than the version check.
   */
  replacesBundled: Schema.optionalKey(Schema.NullOr(Schema.String)),
});
export type PluginEntry = typeof PluginEntry.Type;

/**
 * The MC's plugin methods, over the protocol 3 `rpc` frame. They are the MC's own
 * (the TypeScript server never served plugins), so they sit outside `WS_METHODS`.
 */
export const PLUGIN_METHODS = {
  list: "plugins.list",
  rescan: "plugins.rescan",
  enable: "plugins.enable",
  disable: "plugins.disable",
  restart: "plugins.restart",
  saveSettings: "plugins.saveSettings",
  call: "plugins.call",
  file: "plugins.file",
  /**
   * Compiles a package's `mc/` code (`PluginIdInput`) in a VM of its own, granting
   * and starting nothing, and answers a `PluginCompileCheck`.
   */
  compile: "plugins.compile",
  /**
   * Installs a package from a zip (`PluginInstallInput`), replacing the installed
   * version and keeping its settings; answers `PluginInstallResult`.
   */
  install: "plugins.install",
} as const;

export const PluginEnableInput = Schema.Struct({
  id: TrimmedNonEmptyString,
  /** The permissions the user accepted; enabling fails while one asked for is missing. */
  acceptPermissions: Schema.optional(Schema.Array(Schema.String)),
});

export const PluginIdInput = Schema.Struct({ id: TrimmedNonEmptyString });

/**
 * A zip of one package: an upload (`attachments.createUploadUrl` with type `file`),
 * or an address the MC downloads. An address is refused as `PluginUnsigned` until the
 * user accepts an unsigned plugin (`acceptUnsigned`).
 */
export const PluginInstallInput = Schema.Union([
  Schema.Struct({ attachmentId: TrimmedNonEmptyString }),
  Schema.Struct({ url: TrimmedNonEmptyString, acceptUnsigned: Schema.optionalKey(Schema.Boolean) }),
]);

/** The installed plugin, listed as `plugins.list` lists it. */
export const PluginInstallResult = Schema.Struct({ plugin: PluginEntry });

export const PluginSaveSettingsInput = Schema.Struct({
  id: TrimmedNonEmptyString,
  settings: Schema.Record(Schema.String, Schema.Unknown),
  /** Saves only the keys nothing is saved for yet: a take-over of older settings. */
  fillMissing: Schema.optionalKey(Schema.Boolean),
});

/** Asks a running plugin's MC part (`HalC2.Plugins.Extension.call/3`). */
export const PluginCallInput = Schema.Struct({
  id: TrimmedNonEmptyString,
  method: TrimmedNonEmptyString,
  input: Schema.optional(Schema.Unknown),
});

export const PluginFileInput = Schema.Struct({ id: TrimmedNonEmptyString, path: PackagePath });

export const PluginFileResult = Schema.Struct({
  path: PackagePath,
  encoding: Schema.Literals(["utf8", "base64"]),
  content: Schema.String,
  revision: Schema.String,
});
export type PluginFileResult = typeof PluginFileResult.Type;

export const PluginsListResult = Schema.Struct({ plugins: Schema.Array(PluginEntry) });

/**
 * Speech backends are a plugin kind (`HalC2.Plugins.SpeechBackend`): the
 * composer asks an environment for "a speech backend" and sends a finished
 * recording to the one the user chose on that device. Any plugin can provide
 * one; with none running, `speech.backends` is empty and the composer offers
 * no dictation to that environment. Like the plugin methods above, these are
 * the MC's own and sit outside `WS_METHODS`.
 */
export const SPEECH_METHODS = {
  backends: "speech.backends",
  transcribe: "speech.transcribe",
} as const;

/** One running speech backend, as `speech.backends` lists it. */
export const SpeechBackendEntry = Schema.Struct({
  id: TrimmedNonEmptyString,
  /** BCP 47 tags the backend names; empty when it names none. */
  languages: Schema.Array(Schema.String),
  streaming: Schema.Boolean,
  maxSeconds: Schema.optionalKey(Schema.Finite),
});
export type SpeechBackendEntry = typeof SpeechBackendEntry.Type;

export const SpeechBackendsResult = Schema.Struct({ backends: Schema.Array(SpeechBackendEntry) });

/** A finished recording for `speech.transcribe`: the audio itself, base64. */
export const SpeechTranscribeInput = Schema.Struct({
  backend: TrimmedNonEmptyString,
  audio: Schema.String,
  format: Schema.String,
  language: Schema.optionalKey(Schema.String),
});

export const SpeechTranscribeResult = Schema.Struct({
  text: Schema.String,
  language: Schema.optionalKey(Schema.String),
});
export type SpeechTranscribeResult = typeof SpeechTranscribeResult.Type;

export const PluginError = Schema.Struct({
  _tag: Schema.Literals([
    "PluginNotFound",
    "PluginUnavailable",
    "PluginNotRunning",
    "PluginSettingsInvalid",
    "PluginConsentRequired",
    "PluginCallFailed",
    "PluginFileNotFound",
    "PluginInstallError",
    "PluginUnsigned",
  ]),
  message: Schema.String,
  /** Why a plugin refused a call, when it names one a client can act on (`PluginCallFailed`). */
  reason: Schema.optionalKey(Schema.String),
});

/**
 * Subscription shapes, named by environment: `{type: "plugins"}` pushes
 * `{t: "plugins", plugins}` at once and on every change; `{type: "plugin", id, topic}`
 * pushes `{t: "plugin", topic, value}` with what the plugin last published on
 * `topic` (null before it has), at once and on every publish.
 */
export const PluginsShape = Schema.Struct({
  type: Schema.Literal("plugins"),
  environment: TrimmedNonEmptyString,
});
export const PluginTopicShape = Schema.Struct({
  type: Schema.Literal("plugin"),
  environment: TrimmedNonEmptyString,
  id: TrimmedNonEmptyString,
  topic: TrimmedNonEmptyString,
});

/** What a thread a plugin started carries (`OrchestrationV2AppThread.plugin`). */
export const ThreadPluginMark = Schema.Struct({
  id: TrimmedNonEmptyString,
  kind: TrimmedNonEmptyString,
  /** False keeps the thread out of the thread list; it still opens by id. */
  listed: Schema.Boolean,
  /**
   * True when the plugin's manifest has `threadsStay` (a fork copies it): the thread is
   * refused a move and an export, and is offered no destination.
   */
  stays: Schema.optionalKey(Schema.Boolean),
});
export type ThreadPluginMark = typeof ThreadPluginMark.Type;
