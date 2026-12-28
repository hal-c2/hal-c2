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

/**
 * The instance with one variable written: over `from`, else over the one already of its
 * name, else added. The others stay as the MC sent them. Throws when a rename would land
 * on another variable.
 */
export function withVariable(
  instance: Json,
  from: string | null,
  variable: Pick<EnvironmentVariable, "name" | "value" | "sensitive" | "secret">,
): Json {
  const { secret, ...plain } = variable;
  const next = secret === null ? plain : { ...plain, value: "", sensitive: true, secret };
  const entries = list(instance.environment);
  const named = (name: string | null) =>
    name === null ? -1 : entries.findIndex((entry) => object(entry).name === name);
  const [old, taken] = [named(from), named(variable.name)];
  if (old >= 0 && taken >= 0 && old !== taken) throw new Error(`${variable.name} is already set.`);
  const at = old >= 0 ? old : taken;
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
 * The instance with a model added, or (`rename`) the one of its slug given its name with
 * its options kept. Adding one that another client added meanwhile keeps theirs.
 */
export function withCustomModel(instance: Json, model: CustomModel, rename: boolean): Json {
  const entries = list(object(instance.config).customModels);
  const saved = readCustomModelEntries(entries).find((entry) => entry.slug === model.slug);
  if (saved && !rename) return instance;
  const next = toCustomModelSetting({
    slug: model.slug,
    name: model.name.trim() || model.slug,
    capabilities: saved?.capabilities ?? null,
  });
  return withModels(
    instance,
    saved
      ? entries.map((entry) => (slugOf(entry) === model.slug ? next : entry))
      : [...entries, next],
  );
}

export const withoutCustomModel = (instance: Json, slug: string): Json =>
  withModels(
    instance,
    list(object(instance.config).customModels).filter((entry) => slugOf(entry) !== slug),
  );
