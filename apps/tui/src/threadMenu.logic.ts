import type { ContextMenuItem } from "@hal-c2/contracts";

import type { Row } from "./sidebar.logic.ts";

// The thread row's context menu, used by the QML host.

export type ThreadContextMenuAction =
  | "resume"
  | "find"
  | "settle"
  | "unsettle"
  | "auto-settle"
  | "snooze"
  | "unsnooze"
  | "woke-dismiss"
  | "mark-unread"
  | "rename"
  | "regenerate-title"
  | "merge-back"
  | "side-chat-back"
  | "side-chat-close"
  | "relatives"
  | "details"
  | "copy-path"
  | "copy-branch"
  | "copy-thread"
  | "copy-thread-id"
  | "copy-thread-link"
  | "move"
  | "archive"
  | "heavy-stop"
  | "delete";

export const FIND_IN_THREAD_LABEL = "Find in thread";
export const MOVE_THREAD_LABEL = "Move to another machine…";
export const DETAILS_MENU_LABEL = "Thread details…";
export const MERGE_BACK_LABEL = "Merge back into its source…";
export const RELATIVES_LABEL = "Linked threads…";
export const AUTO_SETTLE_MENU_LABEL = "Auto-settle behavior…";

/** What a side chat can do besides being closed: it has no place of its own in the list. */
const OF_SIDE_CHAT: ReadonlySet<ThreadContextMenuAction> = new Set([
  "rename",
  "copy-path",
  "copy-thread",
  "copy-thread-id",
  "copy-thread-link",
  "delete",
]);

/** What the menu does without asking the thread's machine. */
export const NEEDS_NO_MACHINE: ReadonlySet<ThreadContextMenuAction> = new Set([
  "find",
  "copy-path",
  "copy-branch",
  "copy-thread",
  "copy-thread-id",
  "copy-thread-link",
]);

export function buildThreadContextMenuItems(input: {
  readonly row: Pick<Extract<Row, { kind: "thread" }>, "section" | "thread">;
  readonly settlementSupported: boolean;
  /** The server understands thread.auto-settle.set (`capabilities.threadAutoSettleOptOut`). */
  readonly autoSettleOptOutSupported?: boolean;
  readonly hasWorkspacePath: boolean;
  /** Whether the thread may be snoozed now; omitted by a host that cannot snooze. */
  readonly canSnooze?: boolean;
  /** The thread woke from a snooze and still says so. */
  readonly woke?: boolean;
  /** The thread has a finished turn the user has seen (`thread.mark-unread`). */
  readonly canMarkUnread?: boolean;
  /** A usage limit stopped the thread, and it can go on now (`limitedRun`). */
  readonly canResume?: boolean;
  /** What the stop of a thread that uses a lot is called; null or absent when it uses none. */
  readonly heavyStop?: string | null;
  /** The cluster has another machine the thread could move to. */
  readonly canMove?: boolean;
  /** The thread's machine says what its directories take (`threadDirectories`). */
  readonly hasDetails?: boolean;
  /** The thread's machine makes titles anew; `making` while it does. */
  readonly regenerateTitle?: "offered" | "making" | null;
  /** The thread is a fork, so what it did can go to the thread it came from. */
  readonly isFork?: boolean;
  /** The thread is a side chat, and whether its answer can go to its thread now. */
  readonly sideChat?: { readonly canBringBack: boolean } | null;
  /** Other threads are linked to it: its source, forks, side chats or subagents. */
  readonly hasRelatives?: boolean;
  /** The menu is the open thread's title's, so it can find text in the thread. */
  readonly canFind?: boolean;
  /** The thread's machine is away, so only what needs no machine is offered. */
  readonly offline?: boolean;
}): ReadonlyArray<ContextMenuItem<ThreadContextMenuAction>> {
  const { row } = input;
  const settled = row.section === "settled";
  const snooze =
    input.canSnooze === undefined
      ? []
      : [
          row.section === "snoozed"
            ? { id: "unsnooze" as const, label: "Wake thread" }
            : { id: "snooze" as const, label: "Snooze", disabled: !input.canSnooze },
        ];
  const items: ReadonlyArray<ContextMenuItem<ThreadContextMenuAction>> = [
    ...(input.canResume ? [{ id: "resume" as const, label: "Resume thread" }] : []),
    ...(input.settlementSupported
      ? [
          settled
            ? { id: "unsettle" as const, label: "Un-settle thread" }
            : // The server owns the settle rules; a rejection reaches the status line.
              { id: "settle" as const, label: "Settle thread" },
        ]
      : []),
    // A setting, not a lifecycle verb: it opens the Enabled / Disabled choice.
    ...(input.autoSettleOptOutSupported
      ? [{ id: "auto-settle" as const, label: AUTO_SETTLE_MENU_LABEL }]
      : []),
    {
      id: "rename",
      label: "Rename thread",
      separatorBefore: input.settlementSupported || input.autoSettleOptOutSupported === true,
    },
    ...(input.regenerateTitle
      ? [
          {
            id: "regenerate-title" as const,
            label: input.regenerateTitle === "making" ? "Regenerating title…" : "Regenerate title",
            disabled: input.regenerateTitle === "making",
          },
        ]
      : []),
    ...(input.isFork ? [{ id: "merge-back" as const, label: MERGE_BACK_LABEL }] : []),
    ...(input.hasRelatives ? [{ id: "relatives" as const, label: RELATIVES_LABEL }] : []),
    ...snooze,
    ...(input.woke ? [{ id: "woke-dismiss" as const, label: "Dismiss woke" }] : []),
    ...(input.canMarkUnread ? [{ id: "mark-unread" as const, label: "Mark unread" }] : []),
    ...(input.hasDetails
      ? [{ id: "details" as const, label: DETAILS_MENU_LABEL, separatorBefore: true }]
      : []),
    {
      id: "copy-path",
      label: "Copy path",
      disabled: !input.hasWorkspacePath,
      separatorBefore: !input.hasDetails,
    },
    ...(row.thread.branch ? [{ id: "copy-branch" as const, label: "Copy branch" }] : []),
    { id: "copy-thread", label: "Copy thread" },
    { id: "copy-thread-id", label: "Copy thread ID" },
    { id: "copy-thread-link", label: "Copy thread link" },
    ...(input.canMove
      ? [{ id: "move" as const, label: MOVE_THREAD_LABEL, separatorBefore: true }]
      : []),
    {
      id: "archive",
      label: "Archive thread",
      disabled: row.thread.session?.status === "running",
      separatorBefore: !input.canMove,
    },
    ...(input.heavyStop
      ? [{ id: "heavy-stop" as const, label: `${input.heavyStop}…`, destructive: true }]
      : []),
    { id: "delete", label: "Delete", destructive: true },
  ];
  const own: typeof items = input.sideChat
    ? [
        { id: "side-chat-back", label: "Bring back", disabled: !input.sideChat.canBringBack },
        { id: "side-chat-close", label: "Close side chat" },
        ...items.filter(({ id }) => OF_SIDE_CHAT.has(id)),
      ]
    : items;
  const offered = input.offline
    ? own
        .filter(({ id }) => NEEDS_NO_MACHINE.has(id))
        .map((item) => ({ ...item, separatorBefore: false }))
    : own;
  if (!input.canFind) return offered;
  const [first, ...rest] = offered;
  return [
    { id: "find", label: FIND_IN_THREAD_LABEL },
    { ...first!, separatorBefore: true },
    ...rest,
  ];
}
