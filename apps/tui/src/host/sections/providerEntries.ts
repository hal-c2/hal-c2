import type { SectionHost, SectionItem } from "../settingsSections.ts";
import {
  type CustomModel,
  customModelProblem,
  customModelsOf,
  type EnvironmentVariable,
  environmentOf,
  type Json,
  type SecretReference,
  variableNameProblem,
  withCustomModel,
  withoutCustomModel,
  withoutVariable,
  withVariable,
} from "./providerInstance.ts";
import { secretKindName, secretProvidersOf } from "./secrets.ts";
import { errorText } from "./shared.ts";

// The two lists a provider instance keeps that the user adds to: its environment
// variables and its custom models. What the user entered stays on the page as a draft
// of the instance it was entered on until the MC has saved it, so a save that fails or
// another client's change loses none of it.

/** The instance a list belongs to. */
export interface EntryOwner {
  readonly instanceId: string;
  readonly driver: string;
  readonly models?: ReadonlyArray<{ readonly slug?: string; readonly isCustom?: boolean }>;
}

export interface EntriesOptions {
  readonly host: SectionHost;
  /** Applies a change to the instance as the MC holds it; rejects with why it was not saved. */
  readonly change: (owner: EntryOwner, change: (instance: Json) => Json) => Promise<void>;
  /** The instance as last read, and the settings it is in. */
  readonly instance: (owner: EntryOwner) => Json;
  readonly settings: () => Json;
  /** Whether the MC reads values from secret providers. */
  readonly secretRefs: () => boolean;
}

/** An entry as the user left it. `from` is the stored one it changes; null adds one. */
interface Draft<Entry> {
  readonly key: string;
  readonly from: string | null;
  readonly entry: Entry;
  /** "typing" is not sent yet; a failed one says why. */
  readonly state: "typing" | "saving" | Failed;
}
interface Failed {
  readonly failed: string;
}
const failureOf = (draft: Draft<unknown> | null): string | null =>
  draft !== null && typeof draft.state === "object" ? draft.state.failed : null;

function createDrafts<Entry>(
  refresh: () => void,
  save: (owner: EntryOwner, draft: Draft<Entry>) => Promise<void>,
) {
  const drafts = new Map<string, Map<string, Draft<Entry>>>();
  const of = (owner: EntryOwner) => {
    const known = drafts.get(owner.instanceId) ?? new Map<string, Draft<Entry>>();
    drafts.set(owner.instanceId, known);
    return known;
  };
  const put = (owner: EntryOwner, draft: Draft<Entry>) => {
    of(owner).set(draft.key, draft);
    refresh();
  };
  return {
    of,
    put,
    /** Sends a draft. Its reply settles this draft alone, never one entered since. */
    send: (owner: EntryOwner, draft: Omit<Draft<Entry>, "state">) => {
      const sent: Draft<Entry> = { ...draft, state: "saving" };
      put(owner, sent);
      const settle = (next: Draft<Entry> | null) => {
        if (of(owner).get(sent.key) !== sent) return;
        if (next) of(owner).set(sent.key, next);
        else of(owner).delete(sent.key);
        refresh();
      };
      return save(owner, sent).then(
        () => settle(null),
        (cause) => settle({ ...sent, state: { failed: errorText(cause) } }),
      );
    },
    discard: (owner: EntryOwner, key: string) => {
      of(owner).delete(key);
      refresh();
    },
  };
}

const draftText = (draft: Draft<unknown>): string =>
  draft.state === "typing"
    ? "not saved yet"
    : draft.state === "saving"
      ? "saving…"
      : `not saved: ${draft.state.failed}`;

const NEW_VALUE = "Enter a new value to rename it or make it plain text.";

/** What a value read from a secret provider shows: the provider's name and the reference. */
export function referenceText(settings: Json, secret: SecretReference): string {
  const from = secretProvidersOf(settings).find((known) => known.id === secret.provider);
  return `from ${from?.label ?? secret.provider} · ${secret.reference}`;
}

/** Where a secret value comes from: typed in, or read from a secret provider. */
export function secretSourceRows(
  host: SectionHost,
  settings: Json,
  value: {
    readonly name: string;
    readonly current: SecretReference | null;
    readonly typed: (text: string) => void;
    readonly reference: (secret: SecretReference) => void;
  },
): SectionItem[] {
  const { name, current } = value;
  const items: SectionItem[] = [
    { kind: "heading", text: `${name}: where its value comes from` },
    {
      kind: "row",
      id: "source-typed",
      label: "Type a value",
      value: current === null ? "current" : "",
      run: () => host.ask({ label: name, value: "", trim: false, secret: true }, value.typed),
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
            if (reference !== "") value.reference({ provider: source.id, reference });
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
}

/** An instance's variables and custom models: their rows, and the page of the one chosen. */
export function providerEntries(options: EntriesOptions) {
  const { host } = options;
  /** The entry whose page is open, by its draft's key. */
  let open: { readonly list: "variable" | "model"; readonly key: string } | null = null;

  const variables = createDrafts<EnvironmentVariable>(host.refresh, (owner, draft) =>
    options.change(owner, (instance) => {
      const { name, value, sensitive, secret } = draft.entry;
      return withVariable(instance, draft.from, { name, value, sensitive, secret });
    }),
  );
  const models = createDrafts<CustomModel>(host.refresh, (owner, draft) =>
    options.change(owner, (instance) =>
      withCustomModel(instance, draft.entry, draft.from !== null),
    ),
  );

  /** The stored entries with the drafts over them, new ones last, each with its draft. */
  const overlay = <Entry>(
    stored: ReadonlyArray<Entry>,
    keyOf: (entry: Entry) => string,
    drafts: ReadonlyMap<string, Draft<Entry>>,
  ) => {
    const keys = new Set(stored.map(keyOf));
    return [
      ...stored.map((entry) => {
        const draft = drafts.get(keyOf(entry)) ?? null;
        return { key: keyOf(entry), entry: draft?.entry ?? entry, draft };
      }),
      ...[...drafts.values()]
        .filter((draft) => !keys.has(draft.key))
        .map((draft) => ({ key: draft.key, entry: draft.entry, draft })),
    ];
  };
  const variablesOf = (owner: EntryOwner) =>
    overlay(environmentOf(options.instance(owner)), (known) => known.name, variables.of(owner));
  const modelsOf = (owner: EntryOwner) =>
    overlay(customModelsOf(options.instance(owner)), (known) => known.slug, models.of(owner));

  const show = (list: "variable" | "model", key: string, row: string) => {
    open = { list, key };
    host.refresh();
    host.select(row);
  };
  /** Back on the instance's page, on the row of the entry that was open. */
  const leave = () => {
    if (open === null) return;
    const row = open.list === "variable" ? `env-${open.key}` : `custom-model-${open.key}`;
    open = null;
    host.refresh();
    host.select(row);
  };

  const removal = (owner: EntryOwner, name: string, change: (instance: Json) => Json) => {
    leave();
    void host.track(
      options
        .change(owner, change)
        .catch((cause) => host.status(`Could not remove ${name}: ${errorText(cause)}`, "error")),
    );
  };

  // --- Variables ---

  const sendVariable = (
    owner: EntryOwner,
    key: string,
    from: string | null,
    entry: Omit<EnvironmentVariable, "redacted">,
  ) => {
    leave();
    void host.track(variables.send(owner, { key, from, entry: { ...entry, redacted: false } }));
  };

  const addVariable = (owner: EntryOwner, sensitive: boolean, typed = "") =>
    host.ask({ label: "Variable name", value: typed, placeholder: "API_URL" }, (name) => {
      const problem = variablesOf(owner).some((known) => known.entry.name === name)
        ? `${name} is already set.`
        : variableNameProblem(name);
      if (problem !== null) {
        host.status(problem, "warning");
        addVariable(owner, sensitive, name);
        return;
      }
      const entry = { name, value: "", sensitive, secret: null };
      variables.put(owner, {
        key: name,
        from: null,
        entry: { ...entry, redacted: false },
        state: "typing",
      });
      host.select(`env-${name}`);
      host.ask({ label: name, trim: false, secret: sensitive }, (value) =>
        sendVariable(owner, name, null, { ...entry, value }),
      );
    });

  const variablePage = (owner: EntryOwner, key: string): SectionItem[] => {
    const known = variablesOf(owner).find((each) => each.key === key);
    // Another client removed it while its page was open: what is typed here adds it again.
    const variable = known?.entry ?? {
      name: key,
      value: "",
      sensitive: false,
      redacted: false,
      secret: null,
    };
    const draft = known?.draft ?? null;
    const { redacted: _, ...entry } = variable;
    const from = draft ? draft.from : key;
    const send = (next: Partial<typeof entry>) =>
      sendVariable(owner, key, from, { ...entry, ...next });
    /** Makes a change the MC's own copy of the value cannot follow, so asks for it anew. */
    const withNewValue = (next: Partial<typeof entry>) =>
      host.ask(
        {
          label: `New value for ${next.name ?? variable.name}`,
          placeholder: NEW_VALUE,
          trim: false,
          secret: next.sensitive ?? variable.sensitive,
        },
        (value) => {
          if (value === "") host.status(NEW_VALUE, "warning");
          else send({ ...next, value, secret: null });
        },
      );
    /** An empty field over a set secret changes nothing: the page never shows what it holds. */
    const hidden = variable.redacted || (variable.sensitive && variable.value !== "");
    const typed = (value: string) => {
      if (value === "" && hidden) host.status(`${variable.name} was not changed.`);
      else send({ value, secret: null });
    };
    const items: SectionItem[] =
      variable.sensitive && options.secretRefs()
        ? secretSourceRows(host, options.settings(), {
            name: variable.name,
            current: variable.secret,
            typed,
            reference: (secret) => send({ value: "", secret }),
          })
        : [
            { kind: "heading", text: variable.name },
            {
              kind: "row",
              id: "source-typed",
              label: "Value",
              value: variableText(variable),
              run: () =>
                host.ask(
                  {
                    label: variable.name,
                    value: variable.sensitive ? "" : variable.value,
                    trim: false,
                    secret: variable.sensitive,
                  },
                  typed,
                ),
            },
          ];
    items.push(
      {
        kind: "row",
        id: "variable-name",
        label: "Rename",
        value: "",
        run: () =>
          host.ask({ label: "Variable name", value: variable.name }, (name) => {
            if (name === variable.name) return;
            const problem = variableNameProblem(name);
            if (problem !== null) host.status(problem, "warning");
            else if (variable.redacted) withNewValue({ name });
            else send({ name });
          }),
      },
      {
        kind: "row",
        id: "variable-sensitive",
        label: "Kept as a secret",
        value: variable.sensitive ? "yes" : "no",
        run: () => {
          if (!variable.sensitive) send({ sensitive: true });
          else if (variable.redacted || variable.secret !== null)
            withNewValue({ sensitive: false });
          else send({ sensitive: false });
        },
      },
    );
    if (variable.redacted) items.push({ kind: "note", text: NEW_VALUE, tone: "dim" });
    items.push(...failedRows(draft, () => send({})));
    if (draft && draft.state !== "saving") {
      items.push(discardRow(() => variables.discard(owner, key)));
    } else if (known && !draft) {
      items.push({
        kind: "row",
        id: "entry-remove",
        label: "Remove",
        value: "",
        run: () =>
          host.confirm(`Remove ${variable.name}? Its value is forgotten.`, () =>
            removal(owner, variable.name, (instance) => withoutVariable(instance, key)),
          ),
      });
    }
    return items;
  };

  const failedRows = (draft: Draft<unknown> | null, again: () => void): SectionItem[] => {
    const failure = failureOf(draft);
    return failure === null
      ? []
      : [
          { kind: "note", text: `Not saved: ${failure}`, tone: "error" },
          { kind: "row", id: "entry-retry", label: "Save again", value: "", run: again },
        ];
  };

  const discardRow = (discard: () => void): SectionItem => ({
    kind: "row",
    id: "entry-discard",
    label: "Discard this change",
    value: "",
    run: () => {
      leave();
      discard();
    },
  });

  const variableText = (variable: EnvironmentVariable): string =>
    variable.secret !== null
      ? referenceText(options.settings(), variable.secret)
      : variable.sensitive
        ? variable.redacted || variable.value !== ""
          ? "set"
          : "not set"
        : variable.value === ""
          ? "empty"
          : variable.value;

  // --- Custom models ---

  const sendModel = (
    owner: EntryOwner,
    key: string,
    from: string | null,
    entry: CustomModel,
  ): void => {
    leave();
    void host.track(models.send(owner, { key, from, entry }));
  };

  const addModel = (owner: EntryOwner, typed = "") =>
    host.ask({ label: "Model slug", value: typed, placeholder: "my-model" }, (slug) => {
      const builtIn = (owner.models ?? []).flatMap((model) =>
        model.isCustom !== true && model.slug ? [model.slug] : [],
      );
      const saved = modelsOf(owner).map((known) => known.entry);
      const problem = customModelProblem(slug, builtIn, saved);
      if (problem !== null) {
        host.status(problem, "warning");
        addModel(owner, slug);
        return;
      }
      sendModel(owner, slug, null, { slug, name: slug });
      host.select(`custom-model-${slug}`);
    });

  const modelPage = (owner: EntryOwner, key: string): SectionItem[] => {
    const known = modelsOf(owner).find((each) => each.key === key);
    const model = known?.entry ?? { slug: key, name: key };
    const draft = known?.draft ?? null;
    const from = draft ? draft.from : key;
    const items: SectionItem[] = [
      { kind: "heading", text: model.slug },
      {
        kind: "row",
        id: "model-name",
        label: "Name",
        value: model.name,
        run: () =>
          host.ask({ label: "Model name", value: model.name, placeholder: key }, (name) =>
            sendModel(owner, key, from, { slug: key, name: name || key }),
          ),
      },
    ];
    items.push(...failedRows(draft, () => sendModel(owner, key, from, model)));
    if (draft && draft.state !== "saving") {
      items.push(discardRow(() => models.discard(owner, key)));
    } else if (known && !draft) {
      items.push({
        kind: "row",
        id: "entry-remove",
        label: "Remove",
        value: "",
        run: () =>
          host.confirm(`Remove the custom model ${model.name}?`, () =>
            removal(owner, model.name, (instance) => withoutCustomModel(instance, key)),
          ),
      });
    }
    return items;
  };

  return {
    /** The open entry's page; null while the instance's own page shows. */
    page: (owner: EntryOwner): SectionItem[] | null =>
      open === null
        ? null
        : open.list === "variable"
          ? variablePage(owner, open.key)
          : modelPage(owner, open.key),
    /** Steps back from an entry's page; false when none is open. */
    back: (): boolean => {
      if (open === null) return false;
      leave();
      return true;
    },
    /** The page left the instance: its drafts stay for when it is opened again. */
    close: () => {
      open = null;
    },
    /** The instance's lists, under its own settings. */
    rows: (owner: EntryOwner): SectionItem[] => {
      const items: SectionItem[] = [];
      // Antigravity takes no custom models.
      if (owner.driver !== "antigravity") {
        items.push({ kind: "blank" }, { kind: "heading", text: "Custom models" });
        for (const { key, entry, draft } of modelsOf(owner)) {
          items.push({
            kind: "row",
            id: `custom-model-${key}`,
            label: entry.name,
            value: [
              ...(entry.name === key ? [] : [key]),
              ...(draft ? [draftText(draft)] : []),
            ].join(" · "),
            tone: failureOf(draft) === null ? "text" : "warning",
            run: () => show("model", key, "model-name"),
          });
        }
        items.push({
          kind: "row",
          id: "add-model",
          label: "Add a custom model",
          value: "",
          run: () => addModel(owner),
        });
      }
      items.push({ kind: "blank" }, { kind: "heading", text: "Environment" });
      for (const { key, entry, draft } of variablesOf(owner)) {
        const text = draft?.state === "typing" ? "" : variableText(entry);
        items.push({
          kind: "row",
          id: `env-${key}`,
          label: entry.name,
          value: [...(text ? [text] : []), ...(draft ? [draftText(draft)] : [])].join(" · "),
          tone: failureOf(draft) === null ? "text" : "warning",
          run: () =>
            show(
              "variable",
              key,
              entry.sensitive && options.secretRefs() && entry.secret !== null
                ? `source-${entry.secret.provider}`
                : "source-typed",
            ),
        });
      }
      items.push(
        {
          kind: "row",
          id: "add-variable",
          label: "Add a variable",
          value: "",
          run: () => addVariable(owner, false),
        },
        {
          kind: "row",
          id: "add-secret-variable",
          label: "Add a secret variable",
          value: "",
          run: () => addVariable(owner, true),
        },
      );
      return items;
    },
  };
}
