import type { ModelSelection, ProviderInteractionMode, RunId, ThreadId } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import { derivePendingApprovals } from "../approvals.ts";
import type { OrchestrationThread, TuiClient } from "../connection.ts";
import { printable } from "../controlCharacters.ts";
import { keyed, type KeyNameOf } from "../keymap.ts";
import {
  isSideChat,
  isSubagentThread,
  type TuiThreadExtras,
  type TuiThreadShell,
} from "../orchestrationV2Adapter.ts";
import type { StatusKind, Store } from "../store.ts";
import { THEME } from "../theme.ts";
import { isWorking } from "../timeline.ts";
import type { PickRequest } from "./composerState.ts";
import type { MachineFacts } from "./machineFacts.ts";
import type { PaletteCommand } from "./paletteState.ts";
import { threadMachineId } from "./projectCheckouts.ts";
import { drawnLabel } from "./textDirection.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW, type TimelineLine } from "./timelineState.ts";

/** The `layout.rightPanel.kind` while a thread and its side chat share the screen. */
export const SIDE_CHAT_PANE = "sideChat";
export const START_SIDE_CHAT = "sideChat.new";
/** The words that ask in a side chat from the prompt. */
export const SIDE_CHAT_COMMANDS = [
  { name: "side", description: "Ask in a side chat while the thread goes on" },
  { name: "btw", description: "Ask in a side chat while the thread goes on" },
] as const;

/** What the prompt asks in a side chat ("" for nothing yet); null when it is no such command. */
export const sideQuestion = (text: string): string | null =>
  /^\/(?:side|btw)(?:\s+([\s\S]*))?$/i.exec(text.trim())?.map((part) => part ?? "")[1] ?? null;

/** The newest rows the pane beside keeps drawn. */
const PANE_ROWS = 40;

/** Published under `sideChat`; null while the open thread has none open. */
export interface TuiSideChatState {
  /** Over the conversation: what it is and the keys that leave it. */
  readonly bar: string | null;
  /** The one of the two without the prompt; null when the terminal is too narrow for it. */
  readonly pane: {
    readonly title: string;
    readonly state: string;
    readonly hint: string;
    readonly rows: ReadonlyArray<{
      readonly key: string;
      readonly boxed: boolean;
      readonly right: boolean;
      readonly width: number;
      readonly marginTop: number;
      readonly marginBottom: number;
      readonly lines: ReadonlyArray<TimelineLine>;
    }>;
  } | null;
}

type Read = OrchestrationThread & TuiThreadExtras;
const quoted = (title: string) => `“${drawnLabel(title, 32)}”`;
const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

/**
 * Side chats: the open thread and one side chat of it as a pair on screen. Whichever of the two
 * is the selected thread has the prompt, its approvals and its settings, like any other thread;
 * the other is drawn beside it, read only, and one key trades places. The MC names a thread's
 * side chats on its row, and each is a row here (`withSideChats`), so which are open is all this
 * keeps.
 */
export function createSideChats(deps: {
  readonly client: TuiClient;
  readonly store: Store;
  readonly state: PropertyMap;
  readonly facts: MachineFacts;
  readonly keyName: KeyNameOf;
  readonly nowMs: () => number;
  readonly offline: () => boolean;
  /** The pane's width; null while it is not on screen. */
  readonly paneWidth: () => number | null;
  /** The pair changed: the pane comes or goes. */
  readonly layoutChanged: () => void;
  readonly openThread: (threadId: string, unlisted: boolean) => void;
  readonly status: (text: string, kind?: StatusKind) => void;
  readonly attempt: (key: string) => (error: string) => void;
  readonly menu: (spec: PickRequest) => unknown;
  readonly track: (request: Promise<unknown>) => void;
}) {
  const { client, store, state } = deps;
  /** The side chat open beside each thread. */
  const shown = new Map<string, string>();
  /** The thread of each side chat made here, until its row says so. */
  const made = new Map<string, string>();
  /** Those a message went to from here, whether or not their thread shows it yet. */
  const sent = new Set<string>();
  /** The one of the pair without the prompt, as it reads now. */
  let beside: { readonly id: string; detail: OrchestrationThread | null; stop: () => void } | null =
    null;
  let published = "";

  const rowOf = (id: string | null) =>
    store.getState().shell?.threads.find((thread) => thread.id === id) ?? null;
  const selectedId = () => {
    const { selection } = store.getState();
    return selection?.kind === "thread" ? selection.id : null;
  };
  const readOf = (id: string): Read | null => {
    const { detail } = store.getState();
    if (detail?.id === id) return detail;
    return beside?.id === id ? beside.detail : client.peekThread(id as ThreadId);
  };
  const titleOf = (id: string) => rowOf(id)?.title ?? readOf(id)?.title ?? "the thread";

  /** The thread a side chat is beside; null for any other thread. */
  const parentOf = (id: string | null): string | null => {
    const row = rowOf(id);
    if (row) return isSideChat(row) ? row.lineage.parentThreadId : null;
    return (id !== null && made.get(id)) || null;
  };
  /** The pair on screen, by the selected thread. */
  const pair = () => {
    const id = selectedId();
    if (id === null) return null;
    const parent = parentOf(id);
    if (parent !== null) return { parent, chat: id, other: parent };
    const chat = shown.get(id);
    return chat === undefined ? null : { parent: id, chat, other: chat };
  };
  const chatsOf = (parent: string): ReadonlyArray<TuiThreadShell> =>
    (store.getState().shell?.threads ?? [])
      .filter((row) => isSideChat(row) && row.lineage.parentThreadId === parent)
      .toReversed();

  /** The thread's own machine has side chats (`capabilities.sideChats`). */
  const has = (threadId: string | null): boolean => {
    const row = rowOf(threadId);
    if (!row) return false;
    const machine = deps.facts.machine(threadMachineId(store.getState().shell, row));
    return machine !== null && deps.facts.can(machine, "sideChats");
  };
  /** Why none can be started from the thread, as its MC would say (HalC2.Orchestration.SideChat). */
  const refusal = (threadId: string): string | null => {
    const row = rowOf(threadId);
    const title = titleOf(threadId);
    if (parentOf(threadId) !== null) return "A side chat cannot have a side chat of its own.";
    if (row && isSubagentThread(row))
      return "A subagent's thread cannot have a side chat. Start one from the thread it works for.";
    if (row?.offline) return `${printable(row.machine ?? "Its machine")} is offline.`;
    if (row?.moving || row?.movedTo)
      return `${title} is moving to another machine. Start the side chat there.`;
    if (row && !has(threadId))
      return `The server of ${title} needs an update before it can have side chats.`;
    const read = readOf(threadId);
    if (!read) return `${title} is still loading.`;
    if (read.awaitsWorktree)
      return `The worktree of ${title} is still being set up. Start the side chat once it is ready.`;
    if (read.messages.length === 0)
      return `${title} has no messages yet. Send it one before starting a side chat.`;
    return null;
  };
  const offered = (threadId: string | null): threadId is string =>
    threadId !== null && has(threadId) && refusal(threadId) === null;

  /** Forks a side chat off the thread and shows it, unless the user has gone elsewhere since. */
  const open = async (
    threadId: string,
    runs: {
      readonly modelSelection?: ModelSelection;
      readonly interactionMode?: ProviderInteractionMode;
    },
  ): Promise<ThreadId> => {
    const chat = await client.startSideChat(threadId as ThreadId, runs);
    made.set(chat, threadId);
    shown.set(threadId, chat);
    if (selectedId() === threadId) deps.openThread(chat, rowOf(chat) === null);
    return chat;
  };

  const show = (id: string) => deps.openThread(id, rowOf(id) === null);

  /** Closes the side chat; one nothing was sent in is deleted, unless its MC refuses. */
  const close = () => {
    const at = pair();
    if (!at) return deps.status("No side chat is open.", "info");
    const unsent = readOf(at.chat)?.ownRuns === 0 && !sent.has(at.chat);
    shown.delete(at.parent);
    if (at.other === at.parent) show(at.parent);
    else sync();
    if (!unsent || deps.offline()) {
      return deps.status("Side chat closed; “Reopen a side chat…” brings it back.", "info");
    }
    const failed = deps.attempt(`sideChat.close:${at.chat}`);
    deps.track(
      client.deleteThread(at.chat as ThreadId).then(
        () => deps.status("Side chat closed; nothing had been sent in it.", "info"),
        (error: unknown) => failed(`The side chat was not deleted: ${errorText(error)}`),
      ),
    );
  };

  /** The run "Bring back" takes from the side chat, or why it cannot now. */
  const answer = (chat: string, parent: string): { readonly run: RunId } | string => {
    const read = readOf(chat);
    const row = rowOf(parent);
    if (!read?.ownRuns) return "This side chat has no answer to bring back yet.";
    if (isWorking(read) || read.latestTurn?.state !== "completed")
      return "The side chat has to finish answering before it is brought back.";
    if (row?.session?.activeTurnId || row?.session?.status === "starting")
      return `${quoted(row.title)} is running. Bring the side chat back once it is done.`;
    return { run: read.latestTurn.turnId as string as RunId };
  };
  const bringBack = () => {
    const at = pair();
    if (!at) return deps.status("Open a side chat to bring it back.", "info");
    if (deps.offline())
      return deps.status("Not brought back: the environment is offline.", "error");
    const asked = answer(at.chat, at.parent);
    if (typeof asked === "string") return deps.status(asked, "warning");
    const failed = deps.attempt(`sideChat.bringBack:${at.chat}`);
    const into = quoted(titleOf(at.parent));
    deps.status(`Bringing the side chat back into ${into}…`, "info");
    deps.track(
      client.mergeThreadBack(at.chat as ThreadId, at.parent as ThreadId, asked.run).then(
        () => {
          if (selectedId() === at.chat) show(at.parent);
          deps.status(`The next message to ${into} has what the side chat did.`, "success");
        },
        (error: unknown) => failed(`Failed to bring it back: ${errorText(error)}`),
      ),
    );
  };

  const reopen = () => {
    const id = selectedId();
    const chats = id === null ? [] : chatsOf(id).filter((chat) => shown.get(id) !== chat.id);
    if (chats.length === 0) return deps.status("This thread has no closed side chat.", "info");
    if (chats.length === 1) return show(chats[0]!.id);
    deps.menu({
      title: "side chats",
      verbs: { enter: "open", escape: "close" },
      options: chats.map((chat) => ({
        label: drawnLabel(chat.title, 60),
        description: chat.openRequests ? "waits for you" : "",
        value: chat.id as string,
      })),
      onChoose: show,
    });
  };

  // --- what is drawn ----------------------------------------------------------------------------

  const follow = (id: string | null) => {
    if (beside?.id === id) return;
    beside?.stop();
    beside = null;
    if (id === null) return;
    const next = { id, detail: client.peekThread(id as ThreadId), stop: () => {} };
    beside = next;
    next.stop = client.subscribeThread(
      id as ThreadId,
      (thread) => {
        next.detail = thread;
        if (beside === next) publish();
      },
      { beside: true },
    );
  };

  const paneState = (id: string, isChat: boolean, width: number): TuiSideChatState["pane"] => {
    const detail = beside?.id === id ? beside.detail : null;
    const approvals = detail ? derivePendingApprovals(detail.activities) : [];
    const timeline = buildTimelineState({
      detail,
      keyName: deps.keyName,
      hasOlderTurns: false,
      loadingOlderTurns: false,
      approvalCount: approvals.length,
      view: EMPTY_TIMELINE_VIEW,
      paneWidth: width,
      nowMs: deps.nowMs(),
      palette: THEME,
      emptyHint: "",
    });
    return {
      title: `${isChat ? "Side chat · " : ""}${drawnLabel(titleOf(id), width)}`,
      state: timeline.header?.right?.text.chunks.map(({ text }) => text).join("") ?? "",
      hint: keyed(deps.keyName("sideChat.switch"), "to write here")[0] ?? "",
      // Read only: what a row does in the conversation, it would do to the other thread.
      rows: timeline.items
        .filter(({ kind }) => kind !== "pager")
        .slice(-PANE_ROWS)
        .map((item) => ({
          key: item.key,
          boxed: item.boxed,
          right: item.align === "right",
          width: item.width,
          marginTop: item.marginTop,
          marginBottom: item.marginBottom,
          lines: item.clip
            ? [
                ...item.lines.slice(0, item.clip.from + item.clip.rows),
                ...item.lines.slice(item.clip.to),
              ]
            : item.lines,
        })),
    };
  };

  function publish() {
    const at = pair();
    const width = deps.paneWidth();
    follow(at && width !== null ? at.other : null);
    if (!at) {
      state.set("sideChat", null);
      return;
    }
    const inChat = at.other === at.parent;
    const swap = deps.keyName("sideChat.switch");
    state.set("sideChat", {
      bar: inChat
        ? [
            `Side chat of ${quoted(titleOf(at.parent))}`,
            ...keyed(swap, "back"),
            ...keyed(deps.keyName("sideChat.close"), "close"),
          ].join(" · ")
        : width === null
          ? [`Side chat ${quoted(titleOf(at.chat))}`, ...keyed(swap, "to it")].join(" · ")
          : null,
      pane: width === null ? null : paneState(at.other, !inChat, width),
    } satisfies TuiSideChatState);
  }

  /** After a change of the selection or the list. */
  function sync() {
    const id = selectedId();
    const parent = parentOf(id);
    if (id !== null && parent !== null) shown.set(parent, id);
    for (const [of, chat] of shown) {
      if (rowOf(chat)) made.delete(chat);
      else if (!made.has(chat)) shown.delete(of);
    }
    const at = pair();
    const key = at ? `${at.parent}\n${at.chat}\n${at.other}` : "";
    if (key !== published) {
      published = key;
      deps.layoutChanged();
    } else if (at) publish();
  }

  const commands = (): PaletteCommand[] => {
    const id = selectedId();
    const at = pair();
    const closed = id === null ? [] : chatsOf(id).filter((chat) => shown.get(id) !== chat.id);
    return [
      ...(offered(id)
        ? [
            {
              id: "side-chat",
              title: "Side chat",
              keyOf: START_SIDE_CHAT,
              keywords: "new tab btw ask beside fork question",
              action: START_SIDE_CHAT,
            },
          ]
        : []),
      ...(at
        ? [
            {
              id: "side-chat-switch",
              title: at.other === at.parent ? "Back to the main thread" : "Go to the side chat",
              keyOf: "sideChat.switch",
              keywords: "side chat focus beside",
              action: "sideChat.switch",
            },
            {
              id: "side-chat-close",
              title: "Close the side chat",
              keyOf: "sideChat.close",
              keywords: "tab btw",
              action: "sideChat.close",
            },
          ]
        : []),
      ...(at && typeof answer(at.chat, at.parent) !== "string"
        ? [
            {
              id: "side-chat-back",
              title: "Bring back the side chat",
              keywords: "merge answer next message",
              action: "sideChat.bringBack",
            },
          ]
        : []),
      ...(closed.length > 0
        ? [
            {
              id: "side-chat-reopen",
              title: "Reopen a side chat…",
              keywords: "last closed tab btw",
              action: "sideChat.reopen",
            },
          ]
        : []),
    ];
  };

  return {
    has,
    refusal,
    offered,
    open,
    /** A message is on its way to the thread: a side chat with one is kept. */
    sending: (threadId: string) => void sent.add(threadId),
    /** Whether "Bring back" can be chosen for this side chat now. */
    canBringBack: (chat: string) => {
      const parent = parentOf(chat);
      return parent !== null && typeof answer(chat, parent) !== "string";
    },
    /** The pair on screen: the thread without the prompt, and whether it stands to the left. */
    current: () => {
      const at = pair();
      return at && { other: at.other, before: at.other === at.parent };
    },
    commands,
    sync,
    publish,
    dispatch: (action: string): boolean => {
      switch (action) {
        case "sideChat.switch": {
          const at = pair();
          if (!at) return false;
          show(at.other);
          return true;
        }
        case "sideChat.close":
          close();
          return true;
        case "sideChat.bringBack":
          bringBack();
          return true;
        case "sideChat.reopen":
          reopen();
          return true;
        default:
          return false;
      }
    },
    dispose: () => beside?.stop(),
  };
}
export type SideChats = ReturnType<typeof createSideChats>;
