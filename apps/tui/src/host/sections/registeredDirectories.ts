import type { ThreadDirectoriesResult, ThreadDirectory } from "@hal-c2/contracts";

import { pathLine } from "../../controlCharacters.ts";
import { formatDayAwareTimestamp } from "../../timestampFormat.ts";
import { lowDriveText, type MachineFacts } from "../machineFacts.ts";
import type { SectionHost, SectionItem } from "../settingsSections.ts";
import {
  directoryFate,
  directorySize,
  MEASURING_MS,
  readDirectories,
} from "../threadDirectories.ts";
import { errorText, type Machine } from "./shared.ts";

/**
 * What the storage page tells of the machines' disks: their drives below a limit, and the
 * directories their threads registered. A machine that cannot say has no part in either.
 */
export function registeredDirectories(
  host: SectionHost,
  options: {
    readonly facts: MachineFacts;
    readonly after: (ms: number, run: () => void) => () => void;
    /** The machines the page is about now. */
    readonly targets: () => ReadonlyArray<Machine>;
  },
) {
  const { facts, after } = options;
  const answers = new Map<string, ThreadDirectoriesResult | { readonly error: string }>();
  /** Each machine's read under way, or its wait for the next one; the latest is the one shown. */
  const reads = new Map<string, () => void>();
  let unfollow = () => {};

  const asked = () =>
    options
      .targets()
      .filter((machine) => machine.online && facts.can(machine, "threadDirectories"));

  const read = (machine: Machine) => {
    reads.get(machine.id)?.();
    let current = true;
    reads.set(machine.id, () => (current = false));
    const landed = (answer: ThreadDirectoriesResult | { readonly error: string }) => {
      if (!current) return;
      answers.set(machine.id, answer);
      if ("measuring" in answer && answer.measuring)
        reads.set(
          machine.id,
          after(MEASURING_MS, () => read(machine)),
        );
      host.refresh();
    };
    void host.track(
      readDirectories(host.client, machine).then(landed, (cause: unknown) =>
        landed({ error: errorText(cause) }),
      ),
    );
  };

  const stop = () => {
    unfollow();
    unfollow = () => {};
    for (const cancel of reads.values()) cancel();
    reads.clear();
    answers.clear();
  };

  const row = (machine: Machine, directory: ThreadDirectory): SectionItem[] => {
    const thread = host.store.getState().shell?.threads.find(({ id }) => id === directory.threadId);
    return [
      {
        kind: "row",
        id: `directory-${machine.id}-${directory.path}`,
        label: pathLine(thread?.title ?? directory.threadId),
        value: `${directorySize(directory)} · ${directoryFate(directory)}`,
        tone: directory.willGo ? "warning" : "dim",
        ...(thread ? { run: () => host.openThread(thread.id, thread.projectId) } : {}),
      },
      { kind: "note", text: pathLine(directory.path), tone: "dim", indent: 2 },
    ];
  };

  return {
    /** Follows what the machines can say, for as long as the page is open. */
    open: () => {
      stop();
      unfollow = facts.follow(() => {
        for (const machine of asked()) if (!reads.has(machine.id)) read(machine);
        host.refresh();
      });
    },
    close: stop,
    /** Reads what the machines in scope keep again: a rule or the machines changed. */
    load: () => asked().forEach(read),
    drives: (): SectionItem[] =>
      facts.lowDrives().flatMap(({ machine, drives }) =>
        drives.map((drive) => ({
          kind: "note",
          text: `${machine.label}: ${lowDriveText(drive)} (read ${formatDayAwareTimestamp(drive.readAt, "locale", host.now())})`,
          tone: "warning",
        })),
      ),
    items: (): SectionItem[] => {
      const machines = asked();
      return machines.flatMap((machine) => {
        const answer = answers.get(machine.id);
        const items: SectionItem[] = [
          { kind: "blank" },
          {
            kind: "heading",
            text: `Registered directories${machines.length > 1 ? ` on ${machine.label}` : ""}`,
          },
        ];
        if (answer === undefined) return [...items, { kind: "note", text: "Reading…" }];
        if ("error" in answer)
          return [
            ...items,
            { kind: "note", text: `Could not read them: ${answer.error}`, tone: "error" },
          ];
        if (answer.directories.length === 0)
          return [...items, { kind: "note", text: "No thread registered one.", tone: "dim" }];
        return [...items, ...answer.directories.flatMap((directory) => row(machine, directory))];
      });
    },
  };
}
