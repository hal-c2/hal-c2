import * as Schema from "effect/Schema";
import { TrimmedNonEmptyString } from "./baseSchemas.ts";

/**
 * The manifest version this HAL-C2 understands. A template package whose
 * `schemaVersion` is newer is listed with an error rather than failing the
 * catalog or running half-understood instructions.
 */
export const TEMPLATE_SCHEMA_VERSION = 1;

/**
 * A slug usable as a template directory name and identifier: lowercase
 * letters, digits and dashes, starting with a letter.
 */
const Slug = Schema.String.check(Schema.isPattern(/^[a-z][a-z0-9-]*$/), Schema.isMaxLength(64));

/**
 * A file path inside a template package: relative, forward slashes, never
 * leaving the package directory (`..` or leading `/`).
 */
const PackagePath = Schema.String.check(
  Schema.isPattern(/^(?!\/)(?!.*(?:^|\/)\.\.(?:\/|$))[\w./-]+$/),
  Schema.isMaxLength(240),
);

const NonEmpty = Schema.String.check(Schema.isMinLength(1));

export const TemplateCategory = Schema.Literals([
  "starter",
  "desktop",
  "web",
  "plugin",
  "business",
  "communications",
  "other",
]);
export type TemplateCategory = typeof TemplateCategory.Type;

export const TemplateAuthor = Schema.Union([
  NonEmpty,
  Schema.Struct({
    name: NonEmpty,
    url: Schema.optionalKey(NonEmpty),
  }),
]);
export type TemplateAuthor = typeof TemplateAuthor.Type;

export const TemplateScreenshot = Schema.Struct({
  path: PackagePath,
  caption: Schema.optionalKey(Schema.String),
});
export type TemplateScreenshot = typeof TemplateScreenshot.Type;

/** High-level stack metadata shown in the catalog and injected into agent guidance. */
export const TemplateStack = Schema.Struct({
  summary: NonEmpty,
  runtime: Schema.optionalKey(NonEmpty),
  framework: Schema.optionalKey(NonEmpty),
  ui: Schema.optionalKey(NonEmpty),
  libraries: Schema.optionalKey(Schema.Array(NonEmpty)),
});
export type TemplateStack = typeof TemplateStack.Type;

/**
 * Declarative mise environment configuration. If the template does not ship
 * `files/mise.toml`, the scaffolder generates one from these fields.
 */
export const TemplateMiseConfig = Schema.Struct({
  tools: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  tasks: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  skills: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  setupCommands: Schema.optionalKey(Schema.Array(NonEmpty)),
});
export type TemplateMiseConfig = typeof TemplateMiseConfig.Type;

/** Template-level guidance combined with the user's build prompt. */
export const TemplateInstructions = Schema.Struct({
  system: Schema.optionalKey(Schema.String),
  agentsMd: Schema.optionalKey(Schema.String),
  promptPlaceholder: Schema.optionalKey(Schema.String),
  promptHint: Schema.optionalKey(Schema.String),
  examplePrompts: Schema.optionalKey(Schema.Array(NonEmpty)),
});
export type TemplateInstructions = typeof TemplateInstructions.Type;

const OptionBase = {
  key: Slug,
  label: NonEmpty,
  description: Schema.optionalKey(Schema.String),
} as const;

export const TemplateOptionChoice = Schema.Struct({
  value: NonEmpty,
  label: NonEmpty,
  description: Schema.optionalKey(Schema.String),
  instructions: Schema.optionalKey(Schema.String),
  miseTools: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  skills: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
});
export type TemplateOptionChoice = typeof TemplateOptionChoice.Type;

const choiceDefaultValid = (field: {
  readonly default?: string | undefined;
  readonly choices: ReadonlyArray<TemplateOptionChoice>;
}) =>
  field.default === undefined ||
  field.choices.some((choice) => choice.value === field.default) || {
    path: ["default"],
    issue: "must match one of the option's choices",
  };

/** One configurable option declared by a template manifest. */
export const TemplateOption = Schema.Union([
  Schema.Struct({
    ...OptionBase,
    type: Schema.Literal("boolean"),
    default: Schema.optionalKey(Schema.Boolean),
    instructions: Schema.optionalKey(Schema.String),
    instructionsWhenFalse: Schema.optionalKey(Schema.String),
    miseTools: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
    skills: Schema.optionalKey(Schema.Record(Schema.String, NonEmpty)),
  }),
  Schema.Struct({
    ...OptionBase,
    type: Schema.Literal("text"),
    default: Schema.optionalKey(Schema.String),
    placeholder: Schema.optionalKey(Schema.String),
    instructions: Schema.optionalKey(Schema.String),
  }),
  Schema.Struct({
    ...OptionBase,
    type: Schema.Literal("choice"),
    choices: Schema.Array(TemplateOptionChoice).check(Schema.isMinLength(1)),
    default: Schema.optionalKey(NonEmpty),
  }).check(Schema.makeFilter(choiceDefaultValid)),
]);
export type TemplateOption = typeof TemplateOption.Type;

/** What a template package's `template.json` holds. */
export const TemplateManifest = Schema.Struct({
  schemaVersion: Schema.Literal(TEMPLATE_SCHEMA_VERSION),
  id: Slug,
  name: NonEmpty,
  version: NonEmpty,
  description: NonEmpty,
  category: Schema.optionalKey(TemplateCategory),
  tags: Schema.optionalKey(Schema.Array(NonEmpty)),
  author: Schema.optionalKey(TemplateAuthor),
  homepage: Schema.optionalKey(NonEmpty),
  license: Schema.optionalKey(NonEmpty),
  icon: Schema.optionalKey(PackagePath),
  screenshots: Schema.optionalKey(Schema.Array(TemplateScreenshot)),
  stack: TemplateStack,
  mise: Schema.optionalKey(TemplateMiseConfig),
  instructions: Schema.optionalKey(TemplateInstructions),
  options: Schema.optionalKey(Schema.Array(TemplateOption)),
  filesDir: Schema.optionalKey(PackagePath),
});
export type TemplateManifest = typeof TemplateManifest.Type;

export const TemplateSource = Schema.Literals(["bundled", "user"]);
export type TemplateSource = typeof TemplateSource.Type;

export const TemplateStatus = Schema.Literals(["ready", "error", "incompatible"]);
export type TemplateStatus = typeof TemplateStatus.Type;

/** One entry returned by `templates.list`. */
export const TemplateEntry = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  version: Schema.NullOr(Schema.String),
  description: Schema.String,
  category: TemplateCategory,
  tags: Schema.Array(Schema.String),
  author: Schema.optionalKey(Schema.NullOr(TemplateAuthor)),
  homepage: Schema.optionalKey(Schema.NullOr(Schema.String)),
  license: Schema.optionalKey(Schema.NullOr(Schema.String)),
  icon: Schema.optionalKey(Schema.NullOr(Schema.String)),
  screenshots: Schema.optionalKey(Schema.Array(TemplateScreenshot)),
  stack: Schema.NullOr(TemplateStack),
  mise: Schema.optionalKey(Schema.NullOr(TemplateMiseConfig)),
  instructions: Schema.optionalKey(Schema.NullOr(TemplateInstructions)),
  options: Schema.Array(TemplateOption),
  source: TemplateSource,
  bundled: Schema.Boolean,
  status: TemplateStatus,
  error: Schema.NullOr(Schema.String),
  revision: Schema.NullOr(Schema.String),
  passedOver: Schema.optionalKey(
    Schema.NullOr(Schema.Struct({ version: Schema.NullOr(Schema.String), reason: Schema.String })),
  ),
  replacesBundled: Schema.optionalKey(Schema.NullOr(Schema.String)),
});
export type TemplateEntry = typeof TemplateEntry.Type;

/**
 * The MC's app-template methods, over the protocol 3 `rpc` frame. Like
 * `PLUGIN_METHODS`, they are served natively by the MC.
 */
export const TEMPLATE_METHODS = {
  list: "templates.list",
  file: "templates.file",
  rescan: "templates.rescan",
  install: "templates.install",
  uninstall: "templates.uninstall",
  createApp: "templates.createApp",
} as const;

export const TemplateListResult = Schema.Struct({
  templates: Schema.Array(TemplateEntry),
});
export type TemplateListResult = typeof TemplateListResult.Type;

export const TemplateFileInput = Schema.Struct({
  id: TrimmedNonEmptyString,
  path: PackagePath,
});
export type TemplateFileInput = typeof TemplateFileInput.Type;

export const TemplateFileResult = Schema.Struct({
  contentBase64: Schema.String,
  contentType: Schema.String,
});
export type TemplateFileResult = typeof TemplateFileResult.Type;

export const TemplateInstallInput = Schema.Union([
  Schema.Struct({ zipBase64: TrimmedNonEmptyString }),
  Schema.Struct({ attachmentId: TrimmedNonEmptyString }),
  Schema.Struct({
    url: TrimmedNonEmptyString,
    acceptUnsigned: Schema.optionalKey(Schema.Boolean),
  }),
]);
export type TemplateInstallInput = typeof TemplateInstallInput.Type;

export const TemplateInstallResult = Schema.Struct({
  template: TemplateEntry,
});
export type TemplateInstallResult = typeof TemplateInstallResult.Type;

export const TemplateUninstallInput = Schema.Struct({
  id: TrimmedNonEmptyString,
});
export type TemplateUninstallInput = typeof TemplateUninstallInput.Type;

export const TemplateUninstallResult = Schema.Struct({
  removed: Schema.Boolean,
  restoredBundled: Schema.optionalKey(Schema.Boolean),
});
export type TemplateUninstallResult = typeof TemplateUninstallResult.Type;

export const TemplateCreateAppInput = Schema.Struct({
  templateId: TrimmedNonEmptyString,
  name: TrimmedNonEmptyString,
  /** User's plain-language description of what app they want to build. */
  prompt: Schema.optionalKey(Schema.String),
  /** Optional parent or target folder; when omitted, MC creates under `<data>/projects/<slug>`. */
  directory: Schema.optionalKey(TrimmedNonEmptyString),
  /** Values for options declared in `manifest.options`. */
  options: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
  /** Whether to run `mise trust` / `mise install` / `mise skills sync` during creation. */
  runBootstrap: Schema.optionalKey(Schema.Boolean),
});
export type TemplateCreateAppInput = typeof TemplateCreateAppInput.Type;

export const TemplateBootstrapStepResult = Schema.Struct({
  command: Schema.String,
  status: Schema.Literals(["ok", "skipped", "failed"]),
  message: Schema.optionalKey(Schema.NullOr(Schema.String)),
});
export type TemplateBootstrapStepResult = typeof TemplateBootstrapStepResult.Type;

export const TemplateCreateAppResult = Schema.Struct({
  projectId: TrimmedNonEmptyString,
  workspaceRoot: TrimmedNonEmptyString,
  title: TrimmedNonEmptyString,
  templateId: TrimmedNonEmptyString,
  /** Composed prompt combining template instructions, chosen options, and user instructions. */
  initialPrompt: Schema.String,
  bootstrap: Schema.Array(TemplateBootstrapStepResult),
  commitError: Schema.optionalKey(Schema.String),
});
export type TemplateCreateAppResult = typeof TemplateCreateAppResult.Type;
