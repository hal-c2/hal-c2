import type { ContextMenuItem, ThreadDirectoriesResult, ThreadDirectory } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";
import { pathLine, printable } from "../controlCharacters.ts";
import { clip } from "../format.ts";
import type { MachineFacts } from "./machineFacts.ts";
import { environmentOf, errorText, type Machine, sizeText } from "./sections/shared.ts";

/** How long to wait before asking again for sizes a machine is still measuring. */
export const MEASURING_MS = 2_000;

/** What the threads of a machine keep on disk: one thread's, or every registered directory. */
export const readDirectories = (
  client: TuiClient,
  machine: Machine,
  threadId?: string,
): Promise<ThreadDirectoriesResult> =>
  client.mcCall<ThreadDirectoriesResult>(
    "hal-c2.threadDirectories",
    threadId === undefined ? {} : { threadId },
    environmentOf(machine),
  );

/** A directory's size; what is not known yet is never 0. */
export const directorySize = ({ sizeBytes, measuredAt }: ThreadDirectory): string =>
  sizeBytes !== undefined
    ? sizeText(sizeBytes)
    : measuredAt === undefined
      ? "measuring…"
      : "size unknown";

/** Whether a registered directory will go, and why one that stays does. */
export const directoryFate = ({ willGo, keptBecause }: ThreadDirectory): string =>
  willGo === undefined
    ? "not known yet"
    : willGo
      ? "will be deleted"
      : keptBecause
        ? `stays: ${pathLine(printable(keptBecause))}`
        : "stays";

/** What a thread's directories take together, as far as it is known. */
export function directoriesTotal({ directories, totalBytes, measuring }: ThreadDirectoriesResult) {
  if (directories.length === 0) return "It keeps no directories of its own";
  if (totalBytes !== undefined) return `Its directories take ${sizeText(totalBytes)}`;
  const known = directories.reduce((sum, { sizeBytes }) => sum + (sizeBytes ?? 0), 0);
  const least = known > 0 ? `at least ${sizeText(known)}` : null;
  return measuring
    ? `Its directories take ${least ? `${least}, ` : ""}measuring…`
    : `Its directories take ${least ?? "a size that could not be read"}`;
}

/**
 * The items of a thread's details: the machine it runs on when that is another one, its
 * model's effort, then what its directories take and each to copy its path, if that machine `saysDirectories`.
 */
export const detailItems = (
  thread: {
    readonly title: string;
    /** Its icon and name; null on this machine. */
    readonly machine: string | null;
    /** The effort chosen for its model, by name. */
    readonly effort?: string | null;
    readonly saysDirectories: boolean;
  },
  answer: ThreadDirectoriesResult | null,
  failure: string | null,
): ReadonlyArray<ContextMenuItem> => [
  { id: "header", label: `Details of ${clip(thread.title, 32)}`, header: true },
  ...(thread.machine === null
    ? []
    : [{ id: "machine", label: `Runs on ${thread.machine}`, header: true }]),
  ...(thread.effort ? [{ id: "effort", label: `Effort: ${thread.effort}`, header: true }] : []),
  ...(thread.saysDirectories
    ? [
        {
          id: "total",
          label:
            failure !== null
              ? `Could not read its directories: ${pathLine(printable(failure))}`
              : answer === null
                ? "Reading its directories…"
                : directoriesTotal(answer),
          header: true,
        },
      ]
    : []),
  ...(answer?.directories ?? []).map((directory, index) => ({
    id: `${directory.kind}:${directory.path}`,
    label: `${directorySize(directory)} · ${pathLine(directory.kind)} · ${pathLine(directory.path)}`,
    separatorBefore: index === 0,
  })),
];

/**
 * Reads a thread's directories into its open details, and again while the machine still
 * measures them, for as long as `isOpen` says they are.
 */
export function followDirectories(options: {
  readonly client: TuiClient;
  /** The machine the thread is on now. */
  readonly machine: () => Machine | null;
  readonly threadId: string;
  readonly after: (ms: number, run: () => void) => unknown;
  readonly isOpen: () => boolean;
  readonly show: (answer: ThreadDirectoriesResult | null, failure: string | null) => void;
}): Promise<void> {
  const { client, threadId, isOpen, show } = options;
  const machine = options.machine();
  if (!isOpen()) return Promise.resolve();
  if (!machine) return Promise.resolve(show(null, "its machine is away"));
  return readDirectories(client, machine, threadId).then(
    (answer) => {
      if (!isOpen()) return;
      show(answer, null);
      if (answer.measuring) options.after(MEASURING_MS, () => void followDirectories(options));
    },
    (cause: unknown) => {
      if (isOpen()) show(null, errorText(cause));
    },
  );
}

/** Whether the machine a thread is on can say what its directories take. */
export const saysDirectories = (facts: MachineFacts, machineId: string | undefined): boolean => {
  const machine = facts.machine(machineId);
  return machine !== null && facts.can(machine, "threadDirectories");
};
