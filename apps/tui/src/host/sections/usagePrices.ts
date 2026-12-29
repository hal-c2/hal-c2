import { printable } from "../../controlCharacters.ts";
import type { SectionHost, SectionItem, SectionPage } from "../settingsSections.ts";
import {
  changeSettings,
  errorText,
  type Machine,
  plural,
  readSettings,
  type SettingsDocument,
} from "./shared.ts";
import {
  applyPriceDrafts,
  parseRate,
  PRICE_FIELDS,
  type PriceDraft,
  type PriceField,
  PriceRefused,
  pricesOf,
  rateOf,
} from "./usagePriceDrafts.ts";

/** What an environment's price settings are here: still being read, out of reach, or held. */
type Held = SettingsDocument["settings"] | "reading" | "failed";

const COULD_NOT_SAVE = "Could not save. Try again.";
const HAS_ROW = "This model already has a row. Edit its prices there.";

/**
 * The model prices page of usage: the user's own prices (`usagePriceOverrides`) and the
 * models usage has no price for. Changes are staged, and saved together to the environments
 * chosen, each reporting its own result. A save reads an environment again and replaces only
 * the staged rates, so another client's change to another rate stays. What failed stays
 * staged, and a retry goes only where it failed. Leaving the page forgets what is staged.
 */
export function createPriceEditor(
  host: SectionHost,
  options: {
    /** Whether the client is connected to its MC. */
    readonly connected: () => boolean;
    /** The models the usage read has no price for. */
    readonly unpriced: () => ReadonlyArray<string>;
    /** An environment took new prices: its costs are others now. */
    readonly saved: () => void;
  },
) {
  let open = false;
  /** The model whose rates are on the page; null is the list. */
  let editing: string | null = null;
  /** Whether the page opened at that model: Esc leaves from it, past no list. */
  let direct = false;
  let machines: ReadonlyArray<Machine> = [];
  /** The environments a save goes to; null is all of them, those still to come included. */
  let picked: ReadonlySet<string> | null = null;
  const held = new Map<string, Held>();
  const drafts = new Map<string, PriceDraft>();
  /** How the last save went by environment: null while it runs, "" once saved, else why not. */
  const results = new Map<string, { readonly label: string; readonly error: string | null }>();
  let generation = 0;
  /** Each opening of the page: a save an earlier one started no longer changes it. */
  let visit = 0;

  const online = (machine: Machine) => machine.online && options.connected();
  const isPicked = (id: string) => picked === null || picked.has(id);
  const targets = () => machines.filter((machine) => isPicked(machine.id));
  const saving = () => [...results.values()].some((result) => result.error === null);
  const failed = () => [...results].filter(([, result]) => result.error).map(([id]) => id);

  /** Reads the prices of every environment; those held stay on the page meanwhile. */
  const load = () => {
    const asked = ++generation;
    void host.track(
      host.machines().then((found) => {
        if (asked !== generation) return;
        machines = found;
        const land = (machine: Machine, value: Held) => {
          if (asked !== generation) return;
          held.set(machine.id, value);
          host.refresh();
        };
        const reads = found.map((machine) => {
          if (!online(machine)) return land(machine, "failed");
          if (typeof held.get(machine.id) !== "object") held.set(machine.id, "reading");
          return readSettings(host.client, machine).then(
            (document) => land(machine, document.settings),
            () => land(machine, "failed"),
          );
        });
        host.refresh();
        return Promise.all(reads);
      }),
    );
  };

  const forget = () => {
    editing = null;
    direct = false;
    drafts.clear();
    results.clear();
  };

  /** Stages a model's change, or drops it (null). The last save's results are about others. */
  const stage = (model: string, draft: PriceDraft | null) => {
    if (saving()) return;
    if (draft === null) drafts.delete(model);
    else drafts.set(model, draft);
    results.clear();
    host.refresh();
  };

  /** Each chosen environment's own rate: undefined where it has no price for the model. */
  const rates = (model: string, field: PriceField) => {
    const found: Array<number | null | undefined> = [];
    for (const machine of targets()) {
      const settings = held.get(machine.id);
      if (typeof settings !== "object") return "unavailable" as const;
      const price = pricesOf(settings).get(model);
      found.push(price && rateOf(price, field));
    }
    return found.every((rate) => rate === found[0]) ? { rate: found[0] } : ("mixed" as const);
  };

  /** A rate as the page shows it: `value` when there is one to edit, else what stands for it. */
  const cell = (model: string, field: PriceField): { value: string; text: string } => {
    const draft = drafts.get(model);
    if (draft === "reset") return { value: "", text: "Automatic" };
    const typed = draft?.get(field.key);
    const own = rates(model, field);
    if (typed === undefined && own === "unavailable") return { value: "", text: "Unavailable" };
    if (typed === undefined && own === "mixed") return { value: "", text: "Mixed" };
    const rate = typed !== undefined ? typed : typeof own === "object" ? own.rate : null;
    if (typeof rate === "number") return { value: String(rate), text: String(rate) };
    if (rate === undefined && draft === undefined) return { value: "", text: "Automatic" };
    return { value: "", text: field.optional ? "Input rate" : "Required" };
  };

  const askRate = (model: string, field: PriceField, value = cell(model, field).value) => {
    const { text: placeholder } = cell(model, field);
    host.ask(
      { label: `${field.label} price of ${printable(model)}`, value, placeholder },
      (text) => {
        const rate = text === "" ? null : parseRate(text);
        if (text !== "" && rate === null) {
          host.status("Use non-negative numbers for prices.", "warning");
          askRate(model, field, text);
          return;
        }
        const draft = drafts.get(model);
        const cells = new Map(draft === "reset" ? [] : draft);
        const own = rates(model, field);
        // An empty field over rates that differ, or none, was left as it was.
        const untouched =
          typeof own === "object"
            ? rate === (own.rate ?? null)
            : rate === null && (!field.optional || !cells.has(field.key));
        if (untouched) cells.delete(field.key);
        else cells.set(field.key, rate);
        stage(model, cells.size === 0 ? null : cells);
      },
    );
  };

  const edit = (model: string) => {
    editing = model;
    host.select(`rate:${PRICE_FIELDS[0].key}`);
  };

  /** The models with a price of their own, or one staged. */
  const listed = (): string[] => {
    const models = new Set<string>();
    for (const machine of targets()) {
      const settings = held.get(machine.id);
      if (typeof settings === "object")
        for (const model of pricesOf(settings).keys()) models.add(model);
    }
    return [...[...models].toSorted(), ...[...drafts.keys()].filter((model) => !models.has(model))];
  };

  const add = () =>
    host.ask({ label: "Model ID", placeholder: "the exact ID usage names it by" }, (model) => {
      if (model === "") return host.status("Enter a model ID.", "warning");
      if (listed().includes(model)) host.status(HAS_ROW, "info");
      edit(model);
    });

  /** Why the staged prices cannot be saved to `ids`, or null. Nothing is written until none is left. */
  const problem = (ids: ReadonlyArray<string>): string | null => {
    for (const machine of machines) {
      if (!ids.includes(machine.id)) continue;
      const settings = held.get(machine.id);
      if (settings === "reading") return `The prices of ${machine.label} are still being read.`;
      if (typeof settings !== "object") continue;
      try {
        applyPriceDrafts(settings, drafts, machine.label);
      } catch (error) {
        return errorText(error);
      }
    }
    return null;
  };

  const save = (ids: ReadonlyArray<string>) => {
    if (saving()) return;
    if (ids.length === 0) return host.status("Choose an environment to save to.", "warning");
    const refused = problem(ids);
    if (refused !== null) return host.status(printable(refused), "warning");
    const mine = visit;
    const staged = new Map(drafts);
    const labels = new Map(
      ids.map((id) => [
        id,
        machines.find((machine) => machine.id === id)?.label ?? results.get(id)?.label ?? id,
      ]),
    );
    const land = (id: string, error: string | null) => {
      if (mine !== visit) return;
      results.set(id, { label: labels.get(id)!, error });
      host.refresh();
    };
    editing = null;
    direct = false;
    for (const id of ids) land(id, null);
    const reasons: string[] = [];
    const write = async (id: string, machine: Machine | undefined): Promise<void> => {
      const fail = (error: string, reason = error) => {
        reasons.push(`${labels.get(id)}: ${reason}`);
        land(id, error);
      };
      if (!machine) return fail("Environment removed");
      if (!online(machine)) return fail("Offline");
      try {
        await changeSettings(host.client, machine, (settings) =>
          applyPriceDrafts(settings, staged, machine.label),
        );
        land(id, "");
      } catch (error) {
        const reason = errorText(error);
        fail(error instanceof PriceRefused ? reason : COULD_NOT_SAVE, reason);
      }
    };
    void host.track(
      // Asked again: an environment may have gone since the page read them.
      host
        .machines()
        .then((found) =>
          Promise.all(
            ids.map((id) =>
              write(
                id,
                found.find((machine) => machine.id === id),
              ),
            ),
          ),
        )
        .then(() => {
          if (reasons.length === 0) host.status("Model prices saved.", "success");
          else host.status(printable(`Prices not saved on ${reasons.join("; ")}`), "error");
          if (reasons.length < ids.length && host.isOpen()) options.saved();
          if (mine !== visit) return;
          if (reasons.length === 0) drafts.clear();
          load();
        }),
    );
  };

  const saveRows = (): SectionItem[] => {
    if (drafts.size === 0 || saving()) return [];
    const again = failed();
    const staged = plural(drafts.size, "change");
    return [
      { kind: "blank" },
      again.length > 0
        ? {
            kind: "row",
            id: "save",
            label: "Retry failed saves",
            value: staged,
            tone: "accent",
            run: () => save(again),
          }
        : {
            kind: "row",
            id: "save",
            label: "Save",
            value: staged,
            tone: "accent",
            run: () => save(targets().map((machine) => machine.id)),
          },
    ];
  };

  const environmentRow = (id: string, label: string): SectionItem => {
    const result = results.get(id);
    const settings = held.get(id);
    const machine = machines.find((candidate) => candidate.id === id);
    const state =
      result?.error === null
        ? "Saving…"
        : result?.error === ""
          ? "Saved"
          : result
            ? `Not saved · ${result.error}`
            : machine && !online(machine)
              ? "Offline"
              : settings === "failed"
                ? "Prices not loaded"
                : settings === "reading"
                  ? "Reading prices…"
                  : null;
    const chosen = isPicked(id);
    const toggle = () => {
      const next = new Set(machines.filter((known) => isPicked(known.id)).map((known) => known.id));
      if (!next.delete(id) && machine) next.add(id);
      picked = next;
      results.clear();
      host.refresh();
    };
    return {
      kind: "row",
      id: `environment:${id}`,
      label: printable(label),
      value: [chosen ? "yes" : "no", state].filter(Boolean).join(" · "),
      tone: result?.error ? "error" : result?.error === "" ? "success" : "dim",
      ...(saving() || (machines.length < 2 && machine) ? {} : { run: toggle }),
    };
  };

  const summary = (model: string): string => {
    const cells = PRICE_FIELDS.map((field) => ({ field, text: cell(model, field).text }));
    if (cells.every(({ text }) => text === cells[0]!.text && Number.isNaN(Number(text))))
      return cells[0]!.text;
    return cells.map(({ field, text }) => `${field.short} ${text}`).join(" · ");
  };

  const modelRow = (model: string, value: string): SectionItem => ({
    kind: "row",
    id: `model:${model}`,
    label: printable(model),
    value: drafts.has(model) ? `${value} · not saved yet` : value,
    ...(drafts.has(model) ? { tone: "warning" as const } : {}),
    ...(saving() ? {} : { run: () => edit(model) }),
  });

  const warning = (): SectionItem[] => {
    const text = drafts.size === 0 || saving() ? null : problem(targets().map(({ id }) => id));
    return text === null ? [] : [{ kind: "blank" }, { kind: "note", tone: "warning", text }];
  };

  const modelPage = (model: string): SectionItem[] => {
    const draft = drafts.get(model);
    const items: SectionItem[] = PRICE_FIELDS.map((field) => ({
      kind: "row",
      id: `rate:${field.key}`,
      label: field.label,
      value: cell(model, field).text,
      ...(draft !== undefined && (draft === "reset" || draft.has(field.key))
        ? { tone: "warning" as const }
        : {}),
      ...(draft === "reset" ? {} : { run: () => askRate(model, field) }),
    }));
    const priced = PRICE_FIELDS.some((field) => {
      const own = rates(model, field);
      return typeof own !== "object" || own.rate !== undefined;
    });
    items.push({ kind: "blank" });
    if (draft === "reset")
      items.push({ kind: "note", text: "Goes back to automatic pricing once saved." });
    if (draft !== undefined)
      items.push({ kind: "row", id: "undo", label: "Undo", run: () => stage(model, null) });
    if (draft !== "reset" && priced)
      items.push({
        kind: "row",
        id: "reset",
        label: "Reset to automatic",
        run: () => stage(model, "reset"),
      });
    return items;
  };

  const listPage = (): SectionItem[] => {
    const items: SectionItem[] = [{ kind: "heading", text: "Apply to" }];
    for (const machine of machines) items.push(environmentRow(machine.id, machine.label));
    for (const [id, { label }] of results)
      if (!machines.some((machine) => machine.id === id)) items.push(environmentRow(id, label));
    if (machines.length > 1)
      items.push({
        kind: "note",
        text: "Machines of one cluster share their prices: the latest save reaches the others too.",
      });
    items.push({ kind: "blank" }, { kind: "heading", text: "Custom prices" });
    const chosen = targets();
    const models = listed();
    const settled = chosen.every((machine) => typeof held.get(machine.id) === "object");
    if (chosen.length === 0)
      items.push({
        kind: "note",
        text: "Choose an environment to see and change its model prices.",
      });
    else if (models.length === 0 && settled)
      items.push({
        kind: "note",
        text: "No custom prices. Add a row to override automatic pricing.",
      });
    for (const model of models) items.push(modelRow(model, summary(model)));
    if (chosen.length > 0 && !saving())
      items.push({ kind: "row", id: "add", label: "Add model", run: add });
    const unpriced = options.unpriced().filter((model) => !models.includes(model));
    if (unpriced.length > 0 && chosen.length > 0) {
      items.push({ kind: "blank" }, { kind: "heading", text: "Without a price" });
      for (const model of unpriced) items.push(modelRow(model, "Set price"));
    }
    if (chosen.some((machine) => held.get(machine.id) === "failed") && !saving())
      items.push(
        { kind: "blank" },
        { kind: "row", id: "reload", label: "Read prices again", run: load },
      );
    return items;
  };

  return {
    isOpen: () => open,
    /**
     * Shows the page over the environments the usage page is reading (`scope`; null is all),
     * at the list or at `model`'s own rates.
     */
    open: (scope: string | null, model?: string) => {
      open = true;
      visit += 1;
      forget();
      held.clear();
      machines = [];
      picked = scope === null ? null : new Set([scope]);
      if (model !== undefined) {
        edit(model);
        direct = true;
      }
      load();
    },
    close: () => {
      open = false;
      visit += 1;
      generation += 1;
      forget();
    },
    machinesChanged: load,
    /**
     * Esc: from a model to the list, and from the list (or the model it opened at) out,
     * asking first when prices are staged.
     */
    back: (left: () => void) => {
      if (editing !== null && !direct) {
        const model = editing;
        editing = null;
        host.select(`model:${model}`);
      } else if (drafts.size > 0 && !saving())
        host.confirm(`Leave without saving ${plural(drafts.size, "price change")}?`, left);
      else left();
    },
    page: (): SectionPage => {
      const title = editing === null ? "model prices" : `model prices · ${printable(editing)}`;
      const items: SectionItem[] = [];
      if (!options.connected())
        items.push({
          kind: "note",
          tone: "warning",
          text: "Connect an environment to set model prices.",
        });
      if (!options.connected() && drafts.size === 0) return { title, items };
      items.push({
        kind: "note",
        text: "US dollars per million tokens. An empty cache price uses the input rate.",
      });
      items.push({ kind: "blank" });
      if (machines.length === 0) items.push({ kind: "note", text: "Reading prices…" });
      else items.push(...(editing === null ? listPage() : modelPage(editing)));
      return { title, items: [...items, ...warning(), ...saveRows()] };
    },
  };
}
