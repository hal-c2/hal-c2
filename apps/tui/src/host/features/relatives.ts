import {
  isSideChat,
  isSubagentThread,
  type TuiShellSnapshot,
  type TuiThreadShell,
} from "../../orchestrationV2Adapter.ts";
import { settledLeftOut, SIDEBAR_SETTLED_PAGE } from "../../sidebar.logic.ts";
import { RELATIVES_LABEL } from "../../threadMenu.logic.ts";
import { idFromKey, threadKey } from "../sidebarState.ts";
import { drawnLabel } from "../textDirection.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";

export const RELATIVES_ACTION = "thread.relatives";
/** The option that reads older settled threads; no thread has this id. */
const OLDER = "__older__";

/** What a thread is to the one it was made from. */
const kindOf = (thread: TuiThreadShell) =>
  isSideChat(thread) ? "Side chat" : isSubagentThread(thread) ? "Subagent" : "Fork";

/**
 * The threads linked to `thread`: the one it was made from, then those made from it, the
 * newest first. The list may leave any of them out (settled, a subagent, a side chat).
 */
export function relativesOf(
  threads: ReadonlyArray<TuiThreadShell>,
  thread: TuiThreadShell,
): ReadonlyArray<{ readonly thread: TuiThreadShell; readonly kind: string }> {
  const parentId = thread.lineage?.parentThreadId ?? null;
  const listed = threads.filter(({ id, archivedAt }) => id !== thread.id && archivedAt == null);
  const parent = listed.find(({ id }) => id === parentId);
  const children = listed
    .filter((other) => other !== parent && other.lineage?.parentThreadId === thread.id)
    .toSorted((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt));
  return [
    ...(parent
      ? [{ thread: parent, kind: `This thread is its ${kindOf(thread).toLowerCase()}` }]
      : []),
    ...children.map((child) => ({ thread: child, kind: kindOf(child) })),
  ];
}

/** Whether the picker has anything for the thread: a link, or settled threads not read yet. */
export const hasRelatives = (shell: TuiShellSnapshot | null, thread: TuiThreadShell): boolean =>
  settledLeftOut(shell, (projectId) => projectId === thread.projectId) > 0 ||
  relativesOf(shell?.threads ?? [], thread).length > 0;

const stateOf = (thread: TuiThreadShell) =>
  thread.session?.activeTurnId
    ? "working"
    : thread.settledOverride === "settled"
      ? "settled"
      : null;

/**
 * Going from a thread to the ones linked to it, which the thread list may not show. Settled
 * threads the MC left out of the list are read only when the user asks for them here.
 */
export function createRelativesFeature(kit: FeatureKit): Feature {
  const shell = () => kit.store.getState().shell;
  const threadOf = (id: string | null) =>
    shell()?.threads.find((thread) => thread.id === id && thread.archivedAt == null) ?? null;
  const older = (thread: TuiThreadShell) =>
    settledLeftOut(shell(), (projectId) => projectId === thread.projectId);

  const optionsFor = (thread: TuiThreadShell) => {
    const left = older(thread);
    return [
      ...relativesOf(shell()?.threads ?? [], thread).map((relative) => ({
        label: drawnLabel(relative.thread.title, kit.textWidth()),
        description: [relative.kind, stateOf(relative.thread)].filter(Boolean).join(" · "),
        value: relative.thread.id as string,
      })),
      ...(left > 0
        ? [
            {
              label: "Look through older settled threads",
              description: `${left} of this project ${left === 1 ? "is" : "are"} not loaded.`,
              value: OLDER,
            },
          ]
        : []),
    ];
  };

  const open = (thread: TuiThreadShell, reading = false) =>
    kit.menu({
      title: `threads linked to “${drawnLabel(thread.title, 32)}”`,
      verbs: { enter: "open", escape: "close" },
      options: reading ? [] : optionsFor(thread),
      ...(reading && { status: "loading" as const }),
      emptyText: reading ? "Reading older settled threads…" : "No thread is linked to it.",
      onChoose: (choice) => {
        if (choice === OLDER) readOlder(thread);
        else if (threadOf(choice)) kit.dispatch("thread.open", { key: threadKey(choice) });
        else kit.status("That thread is not listed any more.", "warning");
      },
    });

  /** The picker waits for them; one the user closed meanwhile stays closed. */
  const readOlder = (thread: TuiThreadShell) => {
    const failed = kit.attempt(`${RELATIVES_ACTION}:${thread.id}`);
    const update = open(thread, true);
    const show = () => {
      const options = optionsFor(thread);
      update({ options, emptyText: "No thread is linked to it." });
    };
    const ask = { projectIds: [thread.projectId], plugin: false, limit: SIDEBAR_SETTLED_PAGE };
    void kit.track(
      kit.client.readSettledThreads(ask).then(show, (error: unknown) => {
        show();
        failed(`Older settled threads could not be read: ${drawnLabel(errorText(error), 200)}`);
      }),
    );
  };

  return {
    commands: () => {
      const { selection } = kit.store.getState();
      const thread = selection?.kind === "thread" ? threadOf(selection.id) : null;
      if (!thread || !hasRelatives(shell(), thread)) return [];
      return [
        {
          id: "linked-threads",
          title: RELATIVES_LABEL,
          keywords: "fork lineage parent source child side chat subagent",
          action: RELATIVES_ACTION,
          payload: { key: threadKey(thread.id) },
        },
      ];
    },
    dispatch: (action, payload) => {
      if (action !== RELATIVES_ACTION) return false;
      const key = payloadField(payload, "key");
      const thread = threadOf(typeof key === "string" ? idFromKey(key) : null);
      if (thread) open(thread);
      else kit.status("Open a thread to see the ones linked to it.", "info");
      return true;
    },
  };
}
