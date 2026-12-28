import { readCustomModelEntries, toCustomModelSetting } from "@hal-c2/shared/model";

// One provider instance inside a settings document, and the changes the Providers page
// makes to it. Each change is applied to the document as the MC holds it when the save is
// written, and touches only what the user changed, so another client's edits stay.

export type Json = Record<string, unknown>;

export function object(value: unknown): Json {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Json)
    : {};
}

const list = (value: unknown): ReadonlyArray<unknown> => (Array.isArray(value) ? value : []);

/** The instance as the MC reads it: its own entry, else a built-in's `providers.<driver>` slot. */
export function instanceOf(settings: Json, id: string, driver: string): Json {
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

export function withInstance(settings: Json, id: string, instance: Json): Json {
  const instances = { ...object(settings.providerInstances) };
  instances[id] = instance;
  return { ...settings, providerInstances: instances };
}

/** Whether the settings hold anything of the instance, so there is something to remove. */
export const hasInstance = (settings: Json, id: string): boolean =>
  Object.hasOwn(object(settings.providerInstances), id) ||
  Object.hasOwn(object(settings.providers), id);

/** The settings without the instance: a custom one is gone, a built-in is at its defaults. */
export function withoutInstance(settings: Json, id: string, driver: string): Json {
  const { [id]: _instance, ...providerInstances } = object(settings.providerInstances);
  if (id !== driver) return { ...settings, providerInstances };
  const { [driver]: _slot, ...providers } = object(settings.providers);
  return { ...settings, providerInstances, providers };
}

/**
 * The settings without one of an instance's own settings. A built-in's goes from its
 * `providers.<driver>` slot too: the MC reads that one where the instance has none.
 */
export function withoutSetting(settings: Json, id: string, driver: string, key: string): Json {
  const without = (holder: unknown, name: string, change: (held: Json) => Json): Json => {
    const held = object(holder);
    return Object.hasOwn(held, name) ? { ...held, [name]: change(object(held[name])) } : held;
  };
  const drop = ({ [key]: _value, ...rest }: Json): Json => rest;
  const next = { ...settings };
  if (Object.hasOwn(object(settings.providerInstances), id)) {
    next.providerInstances = without(settings.providerInstances, id, (instance) => {
      const { config, ...rest } = instance;
      const kept = drop(object(config));
      return Object.keys(kept).length > 0 ? { ...rest, config: kept } : rest;
    });
  }
  if (id === driver && Object.hasOwn(object(settings.providers), driver)) {
    next.providers = without(settings.providers, driver, drop);
  }
  return next;
}

/** Where a secret value is read from: a secret provider's id and the reference in it. */
export interface SecretReference {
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

/**
 * An instance's secret setting as the MC reads it (`HalC2.Acp.setting/2`): its own, else, for
 * a built-in, the one in its `providers.<driver>` slot. Undefined while neither is set.
 */
export function secretSettingOf(
  settings: Json,
  id: string,
  driver: string,
  key: string,
): string | SecretReference | undefined {
  const { config } = instanceOf(settings, id, driver);
  const set = (value: unknown) =>
    typeof value === "string" && value.trim() !== ""
      ? value
      : (secretReferenceOf(value) ?? undefined);
  const own = set(object(config)[key]);
  // Antigravity reads the slot only while the built-in has no `config` of its own.
  if (own !== undefined || id !== driver || (driver === "antigravity" && config !== undefined)) {
    return own;
  }
  return set(object(object(settings.providers)[driver])[key]);
}

/** One of an instance's environment variables, as the settings hold it. */
export interface EnvironmentVariable {
  readonly name: string;
  readonly value: string;
  /** A variable reading from a secret provider is sensitive whatever it says. */
  readonly sensitive: boolean;
  /** The MC holds a value it does not send. */
  readonly redacted: boolean;
  readonly secret: SecretReference | null;
}

export function environmentOf(instance: Json): EnvironmentVariable[] {
  return list(instance.environment).flatMap((entry): EnvironmentVariable[] => {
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

/** Why the MC would refuse a variable of this name; null when it takes it. */
export const variableNameProblem = (name: string): string | null =>
  name === ""
    ? "Enter a name for the variable."
    : /^[A-Za-z_][A-Za-z0-9_]*$/.test(name)
      ? null
      : "Use letters, digits and underscores for the name, not starting with a digit.";

/** What a change to a value the MC does not send back, or not as text, needs. */
export const NEW_VALUE = "Enter a new value to rename it or make it plain text.";

/** What the user changed on a variable. */
export type VariableChanges = Partial<Pick<EnvironmentVariable, "value" | "sensitive" | "secret">>;

/**
 * The instance with the user's `changes` made to the variable stored as `from`, and only
 * those; null adds `variable`, which is the whole one as the user left it, name included.
 * The others stay as the MC sent them. Throws when the changes do not fit what is stored
 * by now: the name is another variable's, the one to change is gone (a new value adds it
 * again), or the value they need is one the MC does not send.
 */
export function withVariable(
  instance: Json,
  from: string | null,
  changes: VariableChanges,
  variable: Pick<EnvironmentVariable, "name" | "value" | "sensitive" | "secret">,
): Json {
  const entries = list(instance.environment);
  const named = (name: string) => entries.findIndex((entry) => object(entry).name === name);
  const { name } = variable;
  const at = from === null ? -1 : named(from);
  const taken = named(name);
  if (taken >= 0 && taken !== at) throw new Error(`${name} is already set.`);
  const valued = changes.value !== undefined || (changes.secret ?? null) !== null;
  if (from !== null && at < 0 && !valued) throw new Error(`${from} is no longer set.`);

  const { secret, valueRedacted, ...stored } = at < 0 ? ({} as Json) : object(entries[at]);
  const hidden = valueRedacted === true;
  const plain = changes.sensitive === false && (hidden || secret !== undefined);
  if (!valued && (plain || (hidden && name !== from))) throw new Error(NEW_VALUE);

  const { value, sensitive, secret: reference = null } = at < 0 ? variable : changes;
  const next: Json = {
    ...stored,
    name,
    ...(value === undefined ? {} : { value }),
    ...(sensitive === undefined ? {} : { sensitive }),
    ...(valued || !hidden ? {} : { valueRedacted }),
    ...(valued || secret === undefined ? {} : { secret }),
    ...(reference === null ? {} : { value: "", sensitive: true, secret: reference }),
  };
  return {
    ...instance,
    environment: at < 0 ? [...entries, next] : entries.map((entry, i) => (i === at ? next : entry)),
  };
}

export const withoutVariable = (instance: Json, name: string): Json => ({
  ...instance,
  environment: list(instance.environment).filter((entry) => object(entry).name !== name),
});

/** A model the user added to an instance. */
export interface CustomModel {
  readonly slug: string;
  readonly name: string;
}

export const customModelsOf = (instance: Json): CustomModel[] =>
  readCustomModelEntries(object(instance.config).customModels).map(({ slug, name }) => ({
    slug,
    name,
  }));

/** Why an instance does not take a model of this slug; null when it does. */
export function customModelProblem(
  slug: string,
  builtIn: ReadonlyArray<string>,
  saved: ReadonlyArray<CustomModel>,
): string | null {
  if (slug === "") return "Enter a model slug.";
  if (builtIn.includes(slug)) return "That model is already built in.";
  if (slug.length > 256) return "Model slugs must be 256 characters or less.";
  return saved.some((model) => model.slug === slug) ? "That custom model is already saved." : null;
}

const slugOf = (entry: unknown): string => {
  const slug = typeof entry === "string" ? entry : object(entry).slug;
  return typeof slug === "string" ? slug.trim() : "";
};

const withModels = (instance: Json, customModels: ReadonlyArray<unknown>): Json => ({
  ...instance,
  config: { ...object(instance.config), customModels },
});

/**
 * The instance with a model given the `name` the user chose, its options kept. One stored
 * already (`from`) is not added again when another client removed it: this throws. Adding
 * one that another client added meanwhile keeps theirs, but for a name the user chose.
 */
export function withCustomModel(
  instance: Json,
  from: string | null,
  slug: string,
  name: string | undefined,
): Json {
  const entries = list(object(instance.config).customModels);
  const saved = readCustomModelEntries(entries).find((entry) => entry.slug === slug);
  if (!saved && from !== null) throw new Error(`${from} is no longer saved.`);
  if (saved && name === undefined) return instance;
  const next = toCustomModelSetting({
    slug,
    name: name?.trim() || slug,
    capabilities: saved?.capabilities ?? null,
  });
  return withModels(
    instance,
    saved ? entries.map((entry) => (slugOf(entry) === slug ? next : entry)) : [...entries, next],
  );
}

export const withoutCustomModel = (instance: Json, slug: string): Json =>
  withModels(
    instance,
    list(object(instance.config).customModels).filter((entry) => slugOf(entry) !== slug),
  );
