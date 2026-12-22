import {
  DEFAULT_SNOOZE_OPTIONS,
  MAX_SNOOZE_OPTIONS,
  readSnoozeOptions as readStored,
  type SnoozeOption,
} from "@hal-c2/contracts";
import { parseSnoozeOption, snoozeOptionLabel } from "@hal-c2/client-runtime/state/thread-settled";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

/** `settings.snoozeOptions` as stored, read as every client reads it (`readSnoozeOptions` in contracts). */
export function readSnoozeOptions(
  settings: Readonly<Record<string, unknown>>,
): ReadonlyArray<SnoozeOption> {
  return readStored(settings.snoozeOptions);
}

const sameOption = (a: SnoozeOption, b: SnoozeOption) =>
  snoozeOptionLabel(a) === snoozeOptionLabel(b);

/** Why the last option stays: a reset is the way back to the defaults (the MC refuses an empty list too). */
const LAST = "At least one snooze option must be kept; reset them to bring back the defaults.";

/** Why a change to an option is refused: another device changed it first. */
const GONE = "That option was changed elsewhere; nothing was saved.";

const FORMATS =
  'Write an option as a span ("In 2 hours", "45m", "In 3 days") or a day and time ("Tomorrow at 21:00", "Monday 18:00", "Today at 18:00").';

/**
 * The snooze choices the user keeps (`settings.snoozeOptions`), one to eight,
 * shared by every client of the environment and its cluster. A reset drops the
 * key, so the five defaults are offered again.
 */
export function snoozeOptionsSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machine: Machine | null = null;
  let options: ReadonlyArray<SnoozeOption> | null = null;
  // Whether the MC holds a list of its own, so there is something to reset.
  let custom = false;
  let error: string | null = null;
  let generation = 0;
  let saves: Promise<void> = Promise.resolve();
  // Saves made and not yet answered: the page shows the last one's list until it is.
  let pending = 0;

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
            custom = document.settings.snoozeOptions !== undefined;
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
   * the other in press order; `null` drops the key (the defaults). The page
   * shows the change at once; the snooze menus (`store.snoozeOptions`) take it
   * once the MC has, so a refused save never reaches them. A change that no
   * longer applies to the list held then throws, and the save says why.
   */
  const write = (
    change: (held: ReadonlyArray<SnoozeOption>) => ReadonlyArray<SnoozeOption> | null,
    done: string,
  ) => {
    const target = machine;
    if (!target) return;
    generation += 1;
    pending += 1;
    let saved: ReadonlyArray<SnoozeOption> | null = null;
    try {
      const shown = change(options ?? DEFAULT_SNOOZE_OPTIONS);
      options = shown ?? DEFAULT_SNOOZE_OPTIONS;
      custom = shown !== null;
    } catch {
      // Not on the list shown either; the save below says why.
    }
    host.refresh();
    saves = saves.then(() =>
      changeSettings(client, target, (settings) => {
        const { snoozeOptions: _dropped, ...rest } = settings;
        const next = change(readSnoozeOptions(settings));
        saved = next;
        return next === null ? rest : { ...rest, snoozeOptions: next };
      }).then(
        () => {
          pending -= 1;
          host.store.setSnoozeOptions(saved ?? DEFAULT_SNOOZE_OPTIONS);
          if (pending === 0) {
            options = saved ?? DEFAULT_SNOOZE_OPTIONS;
            custom = saved !== null;
          }
          host.status(done, "success");
        },
        (cause: unknown) => {
          pending -= 1;
          host.status(`Could not save the snooze options: ${errorText(cause)}`, "error");
          // The page goes back to what the MC holds once no later save is waiting.
          if (pending === 0) load();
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
      if ((options ?? DEFAULT_SNOOZE_OPTIONS).some((kept) => sameOption(kept, option))) {
        host.status(`${snoozeOptionLabel(option)} is already a snooze option.`, "error");
        return;
      }
      write(
        (held) => {
          // Another device kept it, or filled the list, first: nothing is added, and the save says why.
          if (held.some((kept) => sameOption(kept, option)))
            throw new Error(`${snoozeOptionLabel(option)} is already a snooze option.`);
          if (held.length >= MAX_SNOOZE_OPTIONS)
            throw new Error(`No more than ${MAX_SNOOZE_OPTIONS} snooze options can be kept.`);
          return [...held, option];
        },
        `Added ${snoozeOptionLabel(option)}.`,
      );
    });
  };

  const edit = (old: SnoozeOption) =>
    askOption("snooze option (empty removes it)", snoozeOptionLabel(old), (option) => {
      const shown = options ?? DEFAULT_SNOOZE_OPTIONS;
      // The last option is refused before anything is written.
      if (option === null && shown.length <= 1) {
        host.status(LAST, "error");
        return;
      }
      // So is a change to an option another row holds: each option is kept once.
      if (
        option !== null &&
        shown.some((kept) => !sameOption(kept, old) && sameOption(kept, option))
      ) {
        host.status(`${snoozeOptionLabel(option)} is already a snooze option.`, "error");
        return;
      }
      write(
        (held) => {
          if (option !== null) {
            // Another device kept it first: each option once, and the save says why.
            if (held.some((kept) => !sameOption(kept, old) && sameOption(kept, option)))
              throw new Error(`${snoozeOptionLabel(option)} is already a snooze option.`);
            // Another device changed or removed it first: nothing is changed.
            if (!held.some((kept) => sameOption(kept, old))) throw new Error(GONE);
            return held.map((kept) => (sameOption(kept, old) ? option : kept));
          }
          const at = held.findIndex((kept) => sameOption(kept, old));
          if (at === -1) return held;
          // Another device removed the others first: the last one stays, and the save says why.
          if (held.length <= 1) throw new Error(LAST);
          return held.toSpliced(at, 1);
        },
        option === null
          ? `Removed ${snoozeOptionLabel(old)}.`
          : `Changed to ${snoozeOptionLabel(option)}.`,
      );
    });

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
      // Offered once the MC holds a list, as on desktop: a reset of nothing it
      // holds would stamp no change, and a member's list would still arrive.
      if (custom)
        items.push({
          kind: "row",
          id: "reset",
          label: "Reset to the defaults",
          run: () => write(() => null, "Snooze options reset to the defaults."),
        });
      items.push({
        kind: "note",
        text: `Every device of this environment offers these when a thread is snoozed. ${FORMATS} An empty option removes it; the last one stays.`,
      });
      return { title: "snooze options", items };
    },
  };
}
