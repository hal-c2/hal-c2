import * as NodeCrypto from "node:crypto";

import type { ThreadId } from "@hal-c2/contracts";

import { isSideChat, isSubagentThread, type TuiThreadShell } from "../../orchestrationV2Adapter.ts";
import type { MachineFacts } from "../machineFacts.ts";
import { threadMachineId } from "../projectCheckouts.ts";
import { idFromKey, threadKey } from "../sidebarState.ts";
import { drawnLabel } from "../textDirection.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";

export const REGENERATE_TITLE_ACTION = "thread.title.regenerate";
const SEVERAL_ACTION = "thread.titles.regenerate";
const GO = "__regenerate__";
/** How long a thread that never showed the request may still show its new title. */
const UNSEEN_MS = 10_000;

/** Whether the thread's own machine makes titles anew (`capabilities.threadTitleRegeneration`). */
export const regeneratesTitles = (facts: MachineFacts, machineId: string | undefined): boolean => {
  const machine = facts.machine(machineId);
  return machine !== null && facts.can(machine, "threadTitleRegeneration");
};

type Outcome =
  | { readonly kind: "renamed" | "kept" }
  | { readonly kind: "failed"; readonly reason: string };

/** One thread of a request: `requestId` is the mark its MC keeps while it makes the title. */
interface Followed {
  readonly threadId: string;
  readonly requestId: string;
  readonly before: string;
  marked: boolean;
  outcome: Outcome | null;
}

/**
 * Making the title of a thread anew, or of several picked from a list, and saying what came
 * of it. The MC answers a request at once and makes the title later: its row carries the
 * request (`titleRegeneration`) until then, so the row is what tells, also that none could be
 * made (`titleFailed`, though not why). An older MC does not tell that from a title that came
 * out the same: both are then reported as unchanged.
 */
export function createThreadTitlesFeature(kit: FeatureKit): Feature {
  /** The requests on their way, each with how to say that it failed. */
  const requests = new Map<ReadonlyArray<Followed>, (error: string) => void>();
  let shell: unknown = null;

  const threads = () => kit.store.getState().shell?.threads ?? [];
  const threadOf = (id: string) => threads().find((thread) => thread.id === id) ?? null;
  const shown = (title: string) => `“${drawnLabel(title, 60)}”`;
  const supported = (thread: TuiThreadShell) =>
    regeneratesTitles(kit.facts, threadMachineId(kit.store.getState().shell, thread));
  const eligible = (thread: TuiThreadShell) =>
    thread.titleRegeneration == null &&
    thread.archivedAt == null &&
    !isSubagentThread(thread) &&
    !isSideChat(thread) &&
    supported(thread);

  /** One line for the whole request, once every thread of it is done. */
  const report = (request: ReadonlyArray<Followed>) => {
    const fail = requests.get(request);
    if (!fail || request.some((item) => item.outcome === null)) return;
    requests.delete(request);
    const failures = request.flatMap(({ outcome }) =>
      outcome?.kind === "failed" ? [outcome] : [],
    );
    const count = (kind: Outcome["kind"]) =>
      request.filter(({ outcome }) => outcome?.kind === kind).length;
    if (request.length === 1) {
      const [{ threadId, before }] = request as [Followed];
      if (failures[0]) return fail(`Failed to regenerate thread title: ${failures[0].reason}`);
      return count("renamed") === 1
        ? kit.status(`Title is now ${shown(threadOf(threadId)?.title ?? before)}.`, "success")
        : kit.status(`Title unchanged: ${shown(before)}.`, "info");
    }
    const rest = [
      count("renamed") > 0 ? `${count("renamed")} renamed` : "",
      count("kept") > 0 ? `${count("kept")} unchanged` : "",
    ].filter(Boolean);
    if (failures.length === 0) {
      kit.status(`Regenerated ${request.length} thread titles: ${rest.join(", ")}.`, "success");
      return;
    }
    const failed = `Failed to regenerate ${failures.length} of ${request.length} thread titles`;
    fail(`${[failed, ...rest].join(", ")}: ${failures[0]!.reason}`);
  };

  const finish = (request: ReadonlyArray<Followed>, item: Followed, outcome: Outcome) => {
    if (item.outcome !== null) return;
    item.outcome = outcome;
    report(request);
  };

  /** What the thread's row says of the request by now. */
  const look = (request: ReadonlyArray<Followed>, item: Followed, last = false) => {
    if (item.outcome !== null) return;
    const thread = threadOf(item.threadId);
    if (!thread) {
      finish(request, item, { kind: "failed", reason: "the thread is no longer listed" });
      return;
    }
    if (thread.titleRegeneration != null) {
      item.marked ||= thread.titleRegeneration.requestId === item.requestId;
      return;
    }
    if (thread.titleFailed?.requestId === item.requestId) {
      finish(request, item, { kind: "failed", reason: "the MC could not make one" });
    } else if (thread.title !== item.before) finish(request, item, { kind: "renamed" });
    else if (item.marked || last) finish(request, item, { kind: "kept" });
  };

  const regenerate = (chosen: ReadonlyArray<TuiThreadShell>) => {
    if (kit.offline()) {
      kit.status("Titles not regenerated: the environment is offline.", "error");
      return;
    }
    const request: ReadonlyArray<Followed> = chosen.map((thread) => ({
      threadId: thread.id,
      requestId: NodeCrypto.randomUUID(),
      before: thread.title,
      marked: false,
      outcome: null,
    }));
    requests.set(request, kit.attempt(REGENERATE_TITLE_ACTION));
    kit.status(
      request.length === 1
        ? `Regenerating the title of ${shown(request[0]!.before)}…`
        : `Regenerating ${request.length} thread titles…`,
      "info",
    );
    for (const item of request) {
      void kit.track(
        kit.client.regenerateThreadTitle(item.threadId as ThreadId, item.requestId).then(
          // A title made at once may arrive with its mark come and gone.
          () => void kit.after(UNSEEN_MS, () => look(request, item, true)),
          (error: unknown) =>
            finish(request, item, { kind: "failed", reason: drawnLabel(errorText(error), 200) }),
        ),
      );
    }
  };

  const one = (payload: unknown) => {
    const key = payloadField(payload, "key");
    const { selection } = kit.store.getState();
    const id = typeof key === "string" ? idFromKey(key) : selection?.id;
    const thread = id === undefined ? null : threadOf(id);
    if (!thread) return;
    if (thread.titleRegeneration != null) {
      kit.status(`The title of ${shown(thread.title)} is already being made.`, "info");
    } else if (!supported(thread)) {
      kit.status("The thread's machine does not make titles anew.", "warning");
    } else regenerate([thread]);
  };

  /** The list to pick several from: Enter or a click takes a thread in or out. */
  const several = (picked: ReadonlySet<string>, index?: number) => {
    const { shell: listed } = kit.store.getState();
    const projects = new Map(listed?.projects.map((project) => [project.id as string, project]));
    const rows = threads()
      .filter(eligible)
      .toSorted((left, right) => right.updatedAt.localeCompare(left.updatedAt));
    if (rows.length === 0) {
      kit.status("No thread here can have its title made anew.", "info");
      return;
    }
    const count = rows.filter(({ id }) => picked.has(id)).length;
    kit.menu({
      title: "regenerate titles",
      searchable: true,
      verbs: { enter: "pick", escape: "cancel" },
      options: [
        {
          label: count === 0 ? "Pick the threads below" : `Regenerate ${count} of them`,
          value: GO,
          command: true,
          disabled: count === 0,
        },
        ...rows.map((thread) => ({
          label: drawnLabel(thread.title, kit.textWidth()),
          description: projects.get(thread.projectId)?.title ?? "",
          value: thread.id as string,
          checked: picked.has(thread.id),
        })),
      ],
      index: index ?? 1,
      onChoose: (value) => {
        if (value !== GO) {
          const next = new Set(picked);
          if (!next.delete(value)) next.add(value);
          several(next, 1 + rows.findIndex(({ id }) => id === value));
          return;
        }
        // One that is being made by now, or went away, is not asked for again.
        const chosen = threads().filter((thread) => picked.has(thread.id) && eligible(thread));
        if (chosen.length > 0) regenerate(chosen);
        else kit.status("Those titles are being made already.", "info");
      },
    });
  };

  return {
    commands: () => {
      const { selection } = kit.store.getState();
      const thread = selection?.kind === "thread" ? threadOf(selection.id) : null;
      return [
        ...(thread && supported(thread)
          ? [
              {
                id: "regenerate-title",
                title: "Regenerate title",
                keywords: "thread rename name generate again",
                action: REGENERATE_TITLE_ACTION,
                payload: { key: threadKey(thread.id) },
              },
            ]
          : []),
        ...(threads().some(eligible)
          ? [
              {
                id: "regenerate-titles",
                title: "Regenerate titles of several threads…",
                keywords: "rename names generate again bulk",
                action: SEVERAL_ACTION,
              },
            ]
          : []),
      ];
    },
    dispatch: (action, payload) => {
      if (action === REGENERATE_TITLE_ACTION) one(payload);
      else if (action === SEVERAL_ACTION) several(new Set());
      else return false;
      return true;
    },
    sync: () => {
      if (requests.size === 0) return;
      const next = kit.store.getState().shell;
      if (next === null || next === shell) return;
      shell = next;
      for (const request of requests.keys()) for (const item of request) look(request, item);
    },
  };
}
