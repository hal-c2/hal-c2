import {
  DEFAULT_SNOOZE_OPTIONS,
  MAX_SNOOZE_OPTIONS,
  type SnoozeOption,
  SnoozeOptions,
} from "@hal-c2/contracts";
import { parseSnoozeOption, snoozeOptionLabel } from "@hal-c2/client-runtime/state/thread-settled";
import { Schema } from "effect";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

const decodeOptions = Schema.decodeUnknownOption(SnoozeOptions);

/** `settings.snoozeOptions` as stored: the defaults when it holds none or none a client can read. */
export function readSnoozeOptions(
  settings: Readonly<Record<string, unknown>>,
): ReadonlyArray<SnoozeOption> {
  if (settings.snoozeOptions === undefined) return DEFAULT_SNOOZE_OPTIONS;
  const decoded = decodeOptions(settings.snoozeOptions);
  return decoded._tag === "Some" ? decoded.value : DEFAULT_SNOOZE_OPTIONS;
}

const sameOption = (a: SnoozeOption, b: SnoozeOption) =>
  snoozeOptionLabel(a) === snoozeOptionLabel(b);

const FORMATS =
  'Write an option as a span ("In 2 hours", "45m", "In 3 days") or a day and time ("Tomorrow at 21:00", "Monday 18:00", "Today at 18:00").';

/**
 * The snooze choices the user keeps (`settings.snoozeOptions`), up to eight,
 * shared by every client of the environment and its cluster. A reset drops the
 * key, so the five defaults are offered again.
 */
export function snoozeOptionsSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machine: Machine | null = null;
  let options: ReadonlyArray<SnoozeOption> | null = null;
  let error: string | null = null;
  let generation = 0;
  let saves: Promise<void> = Promise.resolve();

  const load = () => {
    const asked = ++generation;
    void host.track(
      host
        .machines()
        .then((machines) => {
          if (asked !== generation) return null;
          machine = machines.find((candidate) => candidate.local) ?? null;
          return machine ? readSettings(client, machine) : null;
        })
        .then(
          (document) => {
            if (asked !== generation || document === null) return;
            options = readSnoozeOptions(document.settings);
            error = null;
            host.refresh();
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            error = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  /**
   * Store `change` of the options held when the write is made, one save behind
   * the other in press order; `null` drops the key (the defaults).
   */
  const write = (
    change: (held: ReadonlyArray<SnoozeOption>) => ReadonlyArray<SnoozeOption> | null,
    done: string,
  ) => {
    const target = machine;
    if (!target) return;
    generation += 1;
    const shown = change(options ?? DEFAULT_SNOOZE_OPTIONS);
    options = shown ?? DEFAULT_SNOOZE_OPTIONS;
    host.store.setSnoozeOptions(options);
    host.refresh();
    saves = saves.then(() =>
      changeSettings(client, target, (settings) => {
        const { snoozeOptions: _dropped, ...rest } = settings;
        const next = change(readSnoozeOptions(settings));
        return next === null ? rest : { ...rest, snoozeOptions: next };
      }).then(
        () => host.status(done, "success"),
        (cause: unknown) => {
          host.status(`Could not save the snooze options: ${errorText(cause)}`, "error");
          load();
        },
      ),
    );
    void host.track(saves);
  };

  /** Ask for an option's text; an unreadable one is refused and asked again. */
  const askOption = (label: string, value: string, submit: (option: SnoozeOption | null) => void) =>
    host.ask({ label, value, placeholder: "Tomorrow at 09:00" }, (text) => {
      if (text === "") return submit(null);
      const option = parseSnoozeOption(text);
      if (option === null) {
        host.status(`"${text}" is not a snooze option. ${FORMATS}`, "error");
        return;
      }
      submit(option);
    });

  const add = () => {
    if ((options ?? DEFAULT_SNOOZE_OPTIONS).length >= MAX_SNOOZE_OPTIONS) {
      host.status(`No more than ${MAX_SNOOZE_OPTIONS} snooze options can be kept.`, "error");
      return;
    }
    askOption("new snooze option", "", (option) => {
      if (option === null) return;
      write(
        (held) =>
          held.some((kept) => sameOption(kept, option)) || held.length >= MAX_SNOOZE_OPTIONS
            ? held
            : [...held, option],
        `Added ${snoozeOptionLabel(option)}.`,
      );
    });
  };

  const edit = (old: SnoozeOption) =>
    askOption("snooze option (empty removes it)", snoozeOptionLabel(old), (option) =>
      write(
        (held) =>
          option === null
            ? held.filter((kept) => !sameOption(kept, old))
            : held.map((kept) => (sameOption(kept, old) ? option : kept)),
        option === null
          ? `Removed ${snoozeOptionLabel(old)}.`
          : `Changed to ${snoozeOptionLabel(option)}.`,
      ),
    );

  return {
    id: "snoozeOptions",
    commands: () => [
      {
        id: "section.snoozeOptions",
        title: "Snooze options",
        keywords: "snooze options choices later wake times settings",
        action: "section.open",
        payload: { id: "snoozeOptions" },
      },
    ],
    open: () => {
      options = null;
      error = null;
      load();
    },
    close: () => {
      generation += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      const current = options;
      if (current === null) {
        if (error === null) items.push({ kind: "note", text: "Reading the snooze options…" });
        return { title: "snooze options", items };
      }
      current.forEach((option, index) =>
        items.push({
          kind: "row",
          id: `option:${index}`,
          label: snoozeOptionLabel(option),
          run: () => edit(option),
        }),
      );
      items.push({ kind: "blank" });
      items.push({
        kind: "row",
        id: "add",
        label: "Add a snooze option",
        value: `${current.length} of ${MAX_SNOOZE_OPTIONS}`,
        tone: "accent",
        run: add,
      });
      items.push({
        kind: "row",
        id: "reset",
        label: "Reset to the defaults",
        run: () => write(() => null, "Snooze options reset to the defaults."),
      });
      items.push({
        kind: "note",
        text: `Every device of this environment offers these when a thread is snoozed. ${FORMATS} An empty option removes it.`,
      });
      return { title: "snooze options", items };
    },
  };
}
