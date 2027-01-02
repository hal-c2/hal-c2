import {
  effectiveSnoozed,
  resolveSnoozePresets,
} from "@hal-c2/client-runtime/state/thread-settled";
import type { ContextMenuItem, ThreadDirectoriesResult } from "@hal-c2/contracts";
import { resolveWorktreeCleanup } from "@hal-c2/shared/projectSettings";
import type { PropertyMap } from "opentui-qml";

import type { TuiClient } from "../connection.ts";
import {
  firstContextMenuIndex,
  isSelectable,
  moveContextMenuIndex,
  resolveContextMenuLayout,
} from "../contextMenu.logic.ts";
import { pathLine, printable } from "../controlCharacters.ts";
import { clip } from "../format.ts";
import { machineGlyph } from "../icons.ts";
import { limitedRun } from "../limitedThread.ts";
import { settledLeftOut, type Row } from "../sidebar.logic.ts";
import { isSideChat, mayBeSnoozed, type TuiThreadShell } from "../orchestrationV2Adapter.ts";
import {
  organizeProjects,
  type ProjectPinning,
  projectScopes,
  threadMachineId,
} from "./projectCheckouts.ts";
import { type Store } from "../store.ts";
import { threadLink, threadReference } from "../threadLinks.ts";
import type { TimestampFormat } from "../timestampFormat.ts";
import { isUnseen, THEME, visibleWokeAt } from "../theme.ts";
import { workspacePreparationFailed } from "../workspacePreparation.ts";
import {
  buildThreadContextMenuItems,
  FIND_IN_THREAD_LABEL,
  NEEDS_NO_MACHINE,
  type ThreadContextMenuAction,
} from "../threadMenu.logic.ts";
import { forkSource, MERGE_BACK_ACTION } from "./features/mergeBack.ts";
import { hasRelatives, RELATIVES_ACTION } from "./features/relatives.ts";
import { REGENERATE_TITLE_ACTION, regeneratesTitles } from "./features/threadTitles.ts";
import { HEAVY_STOP_ACTION } from "./heavyRuns.ts";
import type { TuiMode, TuiSize } from "./layoutState.ts";
import type { PaletteCommand } from "./paletteState.ts";
import { pullRequestOf } from "./sidebarPullRequest.ts";
import { mayShow, wholeShell } from "./hiddenThreads.ts";
import { idFromKey, projectKey, threadKey } from "./sidebarState.ts";
import type { PickRequest } from "./composerState.ts";
import type { SideChats } from "./sideChats.ts";
import type { MachineFacts } from "./machineFacts.ts";
import { detailItems, followDirectories, saysDirectories } from "./threadDirectories.ts";
import { chunk, styled, type StyledText } from "./styledText.ts";

/**
 * One painted line of the open menu: a divider or an item (`index` into
 * `items`), with its text as ContextMenu.qml draws it; an active item sits on
 * the selected background.
 */
export type TuiContextMenuRow =
  | { readonly kind: "separator"; readonly key: string; readonly text: StyledText }
  | {
      readonly kind: "item";
      readonly key: string;
      readonly index: number;
      readonly id: string;
      readonly label: string;
      readonly disabled: boolean;
      readonly destructive: boolean;
      readonly selected: boolean;
      readonly active: boolean;
      readonly text: StyledText;
    };

/**
 * Published under `contextMenu`: the contract's `ShellContextMenuState` (null
 * when closed) plus the clamped box and paint rows the terminal draws.
 */
export interface TuiContextMenuState {
  readonly requestId: string;
  readonly surfaceId: "sidebar";
  /** The thread it acts on; null for the menu of a project's folder. */
  readonly threadKey: string | null;
  readonly x: number;
  readonly y: number;
  readonly width: number;
  readonly height: number;
  readonly items: ReadonlyArray<ContextMenuItem>;
  readonly selectedIndex: number;
  readonly rows: ReadonlyArray<TuiContextMenuRow>;
}

/**
 * Published under `overlay`: the rename prompt or the delete confirmation; the
 * confirmation's `line` is ConfirmDeleteMenu's first row.
 */
export type TuiOverlayState =
  | { readonly kind: "rename"; readonly threadKey: string; readonly title: string }
  | {
      readonly kind: "confirmDelete";
      readonly threadKey: string;
      readonly title: string;
      readonly line: StyledText;
    }
  | null;

export interface ThreadActionsContext {
  readonly client: TuiClient;
  readonly store: Store;
  readonly state: PropertyMap;
  readonly size: () => TuiSize;
  /** The rows the sidebar shows now (for the menu's section-aware items). */
  readonly rows: () => ReadonlyArray<Row>;
  /** A new try takes back the error `key`'s last one left; the result says why this one failed. */
  readonly attempt: (key: string) => (error: string) => void;
  readonly setMode: (mode: TuiMode) => void;
  /** The mode to return to when a menu or prompt closes. */
  readonly restingMode: () => TuiMode;
  readonly settlementSupported: () => boolean;
  /** The server understands thread.auto-settle.set (`capabilities.threadAutoSettleOptOut`). */
  readonly autoSettleOptOutSupported?: () => boolean;
  /** The server keeps what the user has seen (`capabilities.threadVisitedTracking`). */
  readonly visitedTrackingSupported?: () => boolean;
  /** Say the user saw that the thread woke (`visits.ts`). */
  readonly dismissWoke?: (thread: TuiThreadShell) => Promise<void>;
  readonly copyToClipboard?: ((text: string) => boolean) | undefined;
  /** The environment's own id (from the server config); null until it is known. */
  readonly environmentId?: () => string | null;
  /** The connection to the environment is lost: what it would have to do is refused here. */
  readonly offline: () => boolean;
  /** The clock (ISO), for what a thread may do now and the snooze choices. */
  readonly now: () => string;
  /** How this device writes a time of day. */
  readonly timestampFormat: () => TimestampFormat;
  /** Moving to another machine of the cluster (moveState.ts); offered only when there is one. */
  readonly canMove: () => boolean;
  readonly move: (thread: TuiThreadShell) => void;
  /** Goes on from the usage limit that stopped the thread (composerState.ts: `resumeLimited`). */
  readonly resume?: (thread: TuiThreadShell) => void;
  /** What the stop of a thread that uses a lot is called (heavyRuns.ts); null when it uses none. */
  readonly heavyStop?: (thread: TuiThreadShell) => string | null;
  /** Side chats, for what the menu of one offers. */
  readonly sideChats?: () => Pick<SideChats, "canBringBack">;
  /** The open thread's conversation is on screen, so text can be found in it. */
  readonly canFind: () => boolean;
  readonly find: () => void;
  /** What each machine's MC says of itself; a thread's details come from its own machine. */
  readonly facts?: MachineFacts;
  readonly after?: (ms: number, run: () => void) => unknown;
  /** Pins a project or takes its pin off; null where that is not kept. */
  readonly pinning: ProjectPinning;
  /** Ask the user to choose (the picker). */
  readonly pick: (spec: PickRequest) => unknown;
  /** Any host action, for what a project folder's menu starts. */
  readonly dispatch: (action: string, payload: unknown) => void;
}

/** The palette's entries about a thread's place in the list and its machine: a side chat has neither. */
const NOT_OF_SIDE_CHATS = new Set([
  "archive",
  "settle",
  "auto-settle",
  "snooze",
  "unsnooze",
  "mark-unread",
  "action:move-thread",
]);

/** A second menu where the first was (snooze times): its items and what choosing does. */
interface ThreadSubmenu {
  readonly items: ReadonlyArray<ContextMenuItem>;
  readonly choose: (id: string) => void;
}

const field = (payload: unknown, name: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[name]
    : undefined;

const errorText = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

/**
 * Thread lifecycle from the sidebar and the palette: the row context menu,
 * rename and delete prompts, settle/archive/stop, copy and move, plus the palette
 * entries for them. `dispatch` returns false for actions it does not own.
 */
export function createThreadActions(ctx: ThreadActionsContext) {
  const { client, store, state } = ctx;
  let menu: TuiContextMenuState | null = null;
  // Set while the open menu is a submenu: choosing an item runs this instead of a thread action.
  let menuChoose: ((id: string) => void) | null = null;
  // Where the thread's menu last opened: a submenu opens in its place.
  let menuAt: { x: number; y: number; threadId: string | null } = { x: 0, y: 0, threadId: null };
  let overlay: TuiOverlayState = null;
  let menuRequests = 0;
  /** The thread settled last here and the place it had, which settling clears on the MC. */
  let lastSettled: {
    readonly threadId: string;
    readonly pinned: boolean;
    readonly orderKey: string | null;
  } | null = null;

  const shellThread = (id: string): TuiThreadShell | null =>
    store.getState().shell?.threads.find((thread) => thread.id === id) ?? null;
  const threadFromPayload = (payload: unknown): TuiThreadShell | null => {
    const key = field(payload, "key");
    if (typeof key === "string") return shellThread(idFromKey(key));
    const selection = store.getState().selection;
    return selection?.kind === "thread" ? shellThread(selection.id) : null;
  };
  const workspacePath = (thread: TuiThreadShell): string | null =>
    thread.worktreePath ||
    store.getState().shell?.projects.find((project) => project.id === thread.projectId)
      ?.workspaceRoot ||
    null;

  const report = (
    promise: Promise<unknown>,
    success: string,
    failure: string,
    failed = (text: string) => store.setStatus(text, "error"),
  ) => {
    void promise.then(
      () => store.setStatus(success, "success"),
      (error: unknown) => failed(`${failure}: ${errorText(error)}`),
    );
  };

  const publishMenu = () => {
    if (menu) {
      let separators = 0;
      const rows: TuiContextMenuRow[] = [];
      // Inside the border and a cell of padding on each side.
      const labelWidth = Math.max(1, menu.width - 4);
      menu.items.forEach((item, index) => {
        if (item.separatorBefore) {
          rows.push({
            kind: "separator",
            key: `sep:${separators++}`,
            text: styled(chunk("─".repeat(labelWidth), { fg: THEME.faint })),
          });
        }
        const active = index === menu!.selectedIndex && isSelectable(item);
        const colour = item.destructive
          ? THEME.error
          : item.disabled || item.header
            ? THEME.faint
            : active
              ? THEME.text
              : THEME.dim;
        rows.push({
          kind: "item",
          key: item.id,
          index,
          id: item.id,
          label: item.label,
          disabled: item.disabled === true || item.header === true,
          destructive: item.destructive === true,
          selected: index === menu!.selectedIndex,
          active,
          text: styled(
            chunk(active ? "▸ " : "  ", { fg: active ? THEME.accent : THEME.faint }),
            chunk(clip(item.label, labelWidth - 2), { fg: colour }),
          ),
        });
      });
      menu = { ...menu, rows };
    }
    state.set("contextMenu", menu);
  };
  const publishOverlay = () => state.set("overlay", overlay);

  const closeMenu = () => {
    if (!menu) return;
    menu = null;
    menuChoose = null;
    publishMenu();
  };

  const showMenu = (
    thread: TuiThreadShell | null,
    items: ReadonlyArray<ContextMenuItem>,
    at: { x: number; y: number },
    choose: ((id: string) => void) | null,
  ) => {
    const { columns, rows } = ctx.size();
    // The menu acts on its own thread; the open thread stays as it was.
    const box = resolveContextMenuLayout(items, at, { width: columns, height: rows });
    menuRequests += 1;
    menu = {
      requestId: `thread-menu-${menuRequests}`,
      surfaceId: "sidebar",
      threadKey: thread && threadKey(thread.id),
      ...box,
      items,
      selectedIndex: firstContextMenuIndex(items),
      rows: [],
    };
    menuChoose = choose;
    publishMenu();
    ctx.setMode("contextMenu");
  };

  const maySnooze = (thread: TuiThreadShell) => mayBeSnoozed(thread, ctx.now());
  const tracksVisits = () => ctx.visitedTrackingSupported?.() ?? false;
  const woke = (thread: TuiThreadShell) =>
    tracksVisits() && visibleWokeAt(thread, ctx.now()) !== null;
  /** The MC marks a finished run unread; one that is unread already has nothing to mark. */
  const canMarkUnread = (thread: TuiThreadShell) =>
    tracksVisits() && thread.latestTurn?.completedAt != null && !isUnseen(thread);

  /** `find`: the menu on the open thread's title, which also finds text in the thread. */
  const openMenu = (thread: TuiThreadShell, x: number, y: number, find = false) => {
    const row = ctx
      .rows()
      .find(
        (candidate): candidate is Extract<Row, { kind: "thread" }> =>
          candidate.kind === "thread" && candidate.id === thread.id,
      );
    const items = buildThreadContextMenuItems({
      row: row ?? { section: "active", thread },
      settlementSupported: ctx.settlementSupported(),
      autoSettleOptOutSupported: autoSettleOptOut(),
      hasWorkspacePath: workspacePath(thread) !== null,
      canSnooze: maySnooze(thread),
      woke: woke(thread),
      canMarkUnread: canMarkUnread(thread),
      canMove: ctx.canMove(),
      canResume: ctx.resume !== undefined && limitedRun(thread) !== null,
      canFind: find && ctx.canFind(),
      hasDetails: hasDetails(thread),
      heavyStop: ctx.heavyStop?.(thread) ?? null,
      regenerateTitle:
        ctx.facts && regeneratesTitles(ctx.facts, machineIdOf(thread))
          ? thread.titleRegeneration == null
            ? "offered"
            : "making"
          : null,
      isFork: forkSource(thread) !== null,
      sideChat: isSideChat(thread)
        ? { canBringBack: ctx.sideChats?.().canBringBack(thread.id) ?? false }
        : null,
      offline: thread.offline === true,
      hasRelatives: hasRelatives(store.getState().shell, thread),
    });
    menuAt = { x, y, threadId: thread.id };
    showMenu(thread, items, menuAt, null);
  };

  /** The menu of a project's folder, `projectId` its first checkout. */
  const openFolderMenu = (projectId: string, at: { x: number; y: number }) => {
    const project = store.getState().shell?.projects.find(({ id }) => id === projectId);
    if (!project) return;
    const pin = ctx.pinning(projectId);
    showMenu(
      null,
      [
        { id: "new-thread", label: "New thread" },
        { id: "copy-path", label: "Copy path" },
        ...(pin ? [{ id: "pin", label: pin.label }] : []),
        { id: "settings", label: "Project settings" },
      ],
      at,
      (id) => {
        if (id === "new-thread") ctx.dispatch("thread.new", { projectKey: projectKey(projectId) });
        else if (id === "copy-path") copy(project.workspaceRoot, "Path");
        else if (id === "pin") pin?.run();
        else ctx.dispatch("section.open", { id: "projects", projectId });
      },
    );
  };

  /** A second menu for `thread` (in the first one's place, or mid-screen from the palette). */
  const openSubmenu = (thread: TuiThreadShell, submenu: ThreadSubmenu) => {
    const { columns, rows } = ctx.size();
    const at =
      menuAt.threadId === thread.id
        ? menuAt
        : { x: Math.floor(columns / 3), y: Math.floor(rows / 3) };
    showMenu(thread, submenu.items, at, submenu.choose);
  };

  /** The machine a thread is on; undefined on this one. */
  const machineIdOf = (thread: TuiThreadShell) => threadMachineId(store.getState().shell, thread);
  const tellsDirectories = (thread: TuiThreadShell) =>
    ctx.facts !== undefined && saysDirectories(ctx.facts, machineIdOf(thread));
  /** The icon and name of the machine a thread is on; null on this one. */
  const remoteMachine = (thread: TuiThreadShell): string | null => {
    const id = machineIdOf(thread);
    const here = store.getState().shell?.machines?.[0]?.id;
    if (id === undefined || id === here || !thread.machine || !ctx.facts) return null;
    const icon = machineGlyph(ctx.facts.kind(ctx.facts.machine(id)));
    return `${icon} ${pathLine(printable(thread.machine))}`;
  };
  const hasDetails = (thread: TuiThreadShell) =>
    tellsDirectories(thread) || remoteMachine(thread) !== null;

  const reads = new Set<Promise<void>>();

  /**
   * The machine `thread` runs on and what it keeps on disk, as a submenu whose items copy the
   * paths; it follows the sizes.
   */
  const openDetails = (thread: TuiThreadShell) => {
    if (!hasDetails(thread)) return;
    const items = (answer: ThreadDirectoriesResult | null, failure: string | null) =>
      detailItems(
        {
          title: thread.title,
          machine: remoteMachine(thread),
          saysDirectories: tellsDirectories(thread),
        },
        answer,
        failure,
      );
    openSubmenu(thread, {
      items: items(null, null),
      choose: (id) => copy(id.slice(id.indexOf(":") + 1), "Path"),
    });
    if (!tellsDirectories(thread)) return;
    const at = { x: menu!.x, y: menu!.y };
    const { requestId } = menu!;
    const read = followDirectories({
      client,
      machine: () => ctx.facts!.machine(machineIdOf(thread)),
      threadId: thread.id,
      after: ctx.after ?? (() => {}),
      isOpen: () => menu?.requestId === requestId,
      show: (answer, failure) => {
        const next = items(answer, failure);
        const { columns, rows } = ctx.size();
        const chosen = menu!.items[menu!.selectedIndex]?.id;
        const kept = next.findIndex((item) => item.id === chosen && isSelectable(item));
        menu = {
          ...menu!,
          ...resolveContextMenuLayout(next, at, { width: columns, height: rows }),
          items: next,
          selectedIndex: kept < 0 ? firstContextMenuIndex(next) : kept,
        };
        publishMenu();
      },
    });
    reads.add(read);
    void read.finally(() => reads.delete(read));
  };

  /** The times a thread can be snoozed until, as a submenu. */
  const snoozeMenu = (thread: TuiThreadShell): ThreadSubmenu => {
    const presets = resolveSnoozePresets(
      new Date(ctx.now()),
      ctx.store.getState().snoozeOptions,
      ctx.timestampFormat(),
    );
    return {
      items: [
        { id: "header", label: `Snooze ${clip(thread.title, 24)} until`, header: true },
        ...presets.map((preset) => ({
          id: preset.id,
          label: `${preset.label} · ${preset.whenLabel}`,
        })),
      ],
      choose: (id) => {
        const preset = presets.find((candidate) => candidate.id === id);
        if (!preset) return;
        report(
          client.snoozeThread(thread.id as never, preset.snoozedUntil),
          `Snoozed until ${preset.whenLabel}.`,
          "Failed to snooze thread",
        );
      },
    };
  };

  /** Auto-settle's two settings for `thread`, the current one checked, as a submenu. */
  const autoSettleMenu = (thread: TuiThreadShell): ThreadSubmenu => {
    const enabled = thread.autoSettleDisabledAt == null;
    const option = (on: boolean) => ({
      id: on ? "enabled" : "disabled",
      label: `${on === enabled ? "✓" : " "} ${on ? "Enabled" : "Disabled"}`,
    });
    return {
      items: [
        { id: "header", label: `Auto-settle ${clip(thread.title, 24)}`, header: true },
        option(true),
        option(false),
      ],
      choose: (id) => setAutoSettle(thread, id === "enabled"),
    };
  };

  const setAutoSettle = (thread: TuiThreadShell, enabled: boolean) =>
    report(
      client.setThreadAutoSettle(thread.id as never, enabled),
      enabled ? "Auto-settle turned on." : "Auto-settle turned off.",
      "Failed to change auto-settle",
    );

  const autoSettleOptOut = () => ctx.autoSettleOptOutSupported?.() ?? false;

  const copy = (value: string, label: string) => {
    const copied = ctx.copyToClipboard?.(value) ?? false;
    store.setStatus(
      copied ? `${label} copied.` : "Clipboard not supported by this terminal.",
      copied ? "success" : "warning",
    );
  };

  /** Runs `use` with the environment the thread is on, which may be another machine's. */
  const withEnvironment = (thread: TuiThreadShell, use: (environmentId: string) => void) => {
    const { shell } = store.getState();
    const machine = shell?.projects.find(({ id }) => id === thread.projectId)?.machineId;
    const away = machine !== undefined && machine !== shell?.machines?.[0]?.id;
    const environmentId = away ? machine : (ctx.environmentId?.() ?? null);
    if (environmentId === null) store.setStatus("The environment is not known yet.", "warning");
    else use(environmentId);
  };

  /** What the copy-thread key copies: the thread's pull request where it has one. */
  const copyReference = (thread: TuiThreadShell) => {
    const link = pullRequestOf(
      thread.pullRequests?.filter(({ url }) => /^https?:\/\/[^\s\p{Cc}]+$/iu.test(url)),
    );
    if (link) copy(link.url, "Pull request link");
    else runMenuAction(thread, "copy-thread");
  };

  const openOverlay = (next: Exclude<TuiOverlayState, null>) => {
    overlay = next;
    publishOverlay();
    ctx.setMode(next.kind);
  };
  const closeOverlay = () => {
    overlay = null;
    publishOverlay();
    ctx.setMode(ctx.restingMode());
  };

  /** Closes the menu and the overlay of a thread that may not be named any more. */
  const closeHidden = () => {
    const { shell } = store.getState();
    const hidden = (key: string) => !mayShow(shell, idFromKey(key));
    if (menu?.threadKey && hidden(menu.threadKey)) {
      closeMenu();
      ctx.setMode(ctx.restingMode());
    }
    if (overlay && hidden(overlay.threadKey)) closeOverlay();
  };

  const runMenuAction = (thread: TuiThreadShell, action: ThreadContextMenuAction) => {
    if (thread.offline && !NEEDS_NO_MACHINE.has(action)) {
      return store.setStatus(
        `${printable(thread.machine ?? "Its machine")} is offline.`,
        "warning",
      );
    }
    switch (action) {
      case "resume":
        return ctx.resume?.(thread);
      case "find":
        return ctx.find();
      case "settle":
        return settle(thread);
      case "unsettle":
        return report(client.unsettleThread(thread.id as never), "Un-settled.", "Un-settle failed");
      case "auto-settle":
        return openSubmenu(thread, autoSettleMenu(thread));
      case "rename":
        return openOverlay({
          kind: "rename",
          threadKey: threadKey(thread.id),
          title: thread.title,
        });
      case "regenerate-title":
        return ctx.dispatch(REGENERATE_TITLE_ACTION, { key: threadKey(thread.id) });
      case "merge-back":
        return ctx.dispatch(MERGE_BACK_ACTION, { key: threadKey(thread.id) });
      case "side-chat-back":
        return ctx.dispatch("sideChat.bringBack", null);
      case "side-chat-close":
        return ctx.dispatch("sideChat.close", null);
      case "relatives":
        return ctx.dispatch(RELATIVES_ACTION, { key: threadKey(thread.id) });
      case "details":
        return openDetails(thread);
      case "copy-path": {
        const path = workspacePath(thread);
        if (path) copy(path, "Path");
        return;
      }
      case "copy-branch":
        if (thread.branch) copy(thread.branch, "Branch");
        return;
      case "copy-thread-id":
        return copy(thread.id, "Thread ID");
      case "copy-thread":
        return withEnvironment(thread, (environmentId) =>
          copy(threadReference(thread.title, environmentId, thread.id), "Thread"),
        );
      case "copy-thread-link":
        return withEnvironment(thread, (environmentId) =>
          copy(threadLink(environmentId, thread.id), "Link"),
        );
      case "snooze":
        // The same rule the server enforces: a thread that waits on the user stays in view.
        if (!maySnooze(thread)) {
          store.setStatus("This thread is waiting on you and cannot be snoozed.", "warning");
          return;
        }
        return openSubmenu(thread, snoozeMenu(thread));
      case "unsnooze":
        return report(client.unsnoozeThread(thread.id as never), "Woken.", "Failed to wake thread");
      case "woke-dismiss":
        void ctx.dismissWoke?.(thread).catch((error: unknown) => {
          store.setStatus(`Failed to dismiss Woke: ${errorText(error)}`, "error");
        });
        return;
      case "mark-unread":
        return report(
          client.markThreadUnread(thread.id as never),
          "Marked unread.",
          "Failed to mark unread",
        );
      case "move":
        return ctx.move(thread);
      case "heavy-stop":
        return ctx.dispatch(HEAVY_STOP_ACTION, { key: threadKey(thread.id) });
      case "archive":
        return report(client.archiveThread(thread.id as never), "Archived.", "Archive failed");
      case "delete":
        if (ctx.offline()) {
          store.setStatus("Delete failed: the environment is offline.", "error");
          return;
        }
        return openOverlay({
          kind: "confirmDelete",
          threadKey: threadKey(thread.id),
          title: thread.title,
          line: styled(
            chunk("delete ", { fg: THEME.error }),
            chunk(clip(thread.title, 48), { fg: THEME.text }),
            chunk(" — this can't be undone", { fg: THEME.dim }),
          ),
        });
    }
  };

  // The server owns the settle rules and rejects a thread that still needs
  // attention, so its answer is what the status line reports.
  const settle = (thread: TuiThreadShell) => {
    const next = nextActive(thread.id);
    const settled = client.settleThread(thread.id as never).then(() => {
      lastSettled = {
        threadId: thread.id,
        pinned: thread.pinnedAt != null,
        orderKey: (thread.pinnedAt != null ? thread.pinOrderKey : thread.activeOrderKey) ?? null,
      };
      // Staying on the thread would take the list along to the settled shelf.
      const { selection } = store.getState();
      if (next !== null && selection?.kind === "thread" && selection.id === thread.id) {
        store.select({ kind: "thread", id: next });
      }
    });
    report(settled, "Settled.", "Settle failed");
  };

  /** The thread Undo settle brings back; null once it is not settled any more. */
  const undoable = (): TuiThreadShell | null => {
    const thread = lastSettled && shellThread(lastSettled.threadId);
    return thread?.settledOverride === "settled" && !thread.offline ? thread : null;
  };

  /** Bring the thread settled last back to its place, and the user with it. */
  const undoSettle = () => {
    const thread = undoable();
    const place = lastSettled;
    if (!thread || !place) return;
    lastSettled = null;
    const undone = client.unsettleThread(thread.id as never).then(
      () => {
        store.select({ kind: "thread", id: thread.id });
        return client.restoreThreadPlace(thread.id as never, place);
      },
      (error: unknown) => {
        lastSettled ??= place;
        throw error;
      },
    );
    report(undone, `${thread.title} is active again.`, "Undo settle failed");
  };

  /**
   * What to ask once thread `id` is deleted: whether its worktree goes too, when nothing listed
   * works there but the side chats that are deleted with it. Settled threads the list leaves out
   * may; the question says so, and keeping the worktree is its first answer.
   */
  const worktreeOffer = (id: string): (() => void) => {
    // Threads the user hides work in it too.
    const shell = wholeShell(store.getState().shell);
    const thread = shellThread(id);
    const place = (path: string | null) => path?.replace(/(?<=.)\/+$/, "") ?? null;
    const path = place(thread?.worktreePath ?? null);
    const project = shell?.projects.find((entry) => entry.id === thread?.projectId);
    if (!thread || !project || path === null) return () => {};
    const shared = shell!.threads.some(
      (other) =>
        other.id !== id &&
        place(other.worktreePath) === path &&
        machineIdOf(other) === machineIdOf(thread) &&
        !(isSideChat(other) && other.lineage.parentThreadId === id),
    );
    if (shared) return () => {};
    const unread = settledLeftOut(shell, (projectId) => projectId === project.id);
    const removes = `Deletes ${pathLine(path)}${thread.branch ? `; the branch ${pathLine(thread.branch)} stays` : ""}.`;
    const ask = () =>
      void ctx.pick({
        title: "Remove its worktree too?",
        options: [
          { label: "Keep the worktree", description: pathLine(path), value: "keep" },
          {
            label: "Remove the worktree",
            description:
              unread > 0
                ? `${removes} ${unread} settled threads are not listed and may work in it.`
                : removes,
            value: "remove",
          },
        ],
        onChoose: (choice) => {
          if (choice !== "remove") return;
          report(
            client.removeWorktree(project.workspaceRoot, path, project.id),
            "Worktree removed.",
            "Failed to delete worktree",
          );
        },
      });
    // "Delete worktrees with deleted threads", the project's own rule first: its MC removes it,
    // once it is safe to, so keeping it is no answer to offer.
    return () =>
      void client
        .getServerConfig(project.workspaceRoot, project.id)
        .then(
          ({ settings }) =>
            resolveWorktreeCleanup(settings, project.id as never).worktreeOnDelete || ask(),
          ask,
        );
  };

  /** The active thread listed after this one, else the one before it; null when it is alone. */
  const nextActive = (threadId: string): string | null => {
    const active = ctx
      .rows()
      .filter((row) => row.kind === "thread" && ["working", "active"].includes(row.section));
    const index = active.findIndex((row) => row.id === threadId);
    return index < 0 ? null : ((active[index + 1] ?? active[index - 1])?.id ?? null);
  };

  const rename = (thread: TuiThreadShell, raw: string) => {
    const title = raw.trim();
    if (title.length === 0) {
      store.setStatus("Thread title cannot be empty", "warning");
      return;
    }
    if (title === thread.title) return;
    report(client.renameThread(thread.id as never, title), "Renamed.", "Rename failed");
  };

  /** The selected thread's lifecycle, the project scope and the filter, as palette entries. */
  const paletteCommands = (): PaletteCommand[] => {
    const selection = store.getState().selection;
    const thread = selection?.kind === "thread" ? shellThread(selection.id) : null;
    const list: PaletteCommand[] = [];
    if (ctx.canFind()) {
      list.push({
        id: "find",
        title: FIND_IN_THREAD_LABEL,
        keywords: "search text match",
        action: "thread.find.open",
      });
    }
    const settledLast = undoable();
    if (settledLast) {
      list.push({
        id: "undo-settle",
        title: `Undo settle: ${clip(settledLast.title, 32)}`,
        keywords: "un-settle restore back active",
        action: "thread.settle.undo",
      });
    }
    if (thread) {
      const payload = { key: threadKey(thread.id) };
      list.push({ id: "rename", title: "Rename thread", action: "thread.rename", payload });
      list.push(
        thread.archivedAt != null
          ? { id: "unarchive", title: "Unarchive thread", action: "thread.unarchive", payload }
          : { id: "archive", title: "Archive thread", action: "thread.archive", payload },
      );
      if (ctx.settlementSupported()) {
        const settled = thread.settledOverride === "settled";
        list.push({
          id: "settle",
          title: settled ? "Un-settle thread" : "Settle thread",
          keywords: "park done inbox active lifecycle",
          action: settled ? "thread.unsettle" : "thread.settle",
          payload,
        });
      }
      if (autoSettleOptOut()) {
        const enabled = thread.autoSettleDisabledAt == null;
        list.push({
          id: "auto-settle",
          title: enabled ? "Turn auto-settle off" : "Turn auto-settle on",
          keywords: "auto settle automatic disable enable long-running",
          action: "thread.auto-settle.set",
          payload: { ...payload, enabled: !enabled },
        });
      }
      const snoozed = effectiveSnoozed(thread, { now: ctx.now() });
      list.push(
        snoozed
          ? {
              id: "unsnooze",
              title: "Wake thread",
              keywords: "unsnooze snooze",
              action: "thread.unsnooze",
              payload,
            }
          : {
              id: "snooze",
              title: "Snooze thread…",
              keywords: "later park hide wake",
              action: "thread.snooze",
              payload,
            },
      );
      if (woke(thread)) {
        list.push({
          id: "woke-dismiss",
          title: "Dismiss woke",
          keywords: "snooze seen clear",
          action: "thread.wokeDismiss",
          payload,
        });
      }
      if (canMarkUnread(thread)) {
        list.push({
          id: "mark-unread",
          title: "Mark unread",
          keywords: "done unseen later",
          action: "thread.markUnread",
          payload,
        });
      }
      if (ctx.canMove()) {
        list.push({
          id: "action:move-thread",
          title: "Move to another machine",
          keywords: "thread cluster machine transfer",
          action: "thread.move",
          payload,
        });
      }
      if (hasDetails(thread)) {
        list.push({
          id: "thread-details",
          title: "Thread details",
          keywords: "size disk directories worktree space machine",
          action: "thread.details",
          payload,
        });
      }
      list.push({
        id: "copy-thread",
        title: "Copy thread",
        keywords: "reference pull request pr link mention",
        keyOf: "thread.copyReference",
        action: "thread.copyReference",
        payload,
      });
      list.push({
        id: "copy-thread-link",
        title: "Copy thread link",
        keywords: "url share hal-c2 reference",
        action: "thread.copy",
        payload: { ...payload, what: "link" },
      });
      list.push({ id: "delete", title: "Delete thread", action: "thread.delete", payload });
      list.push({ id: "stop", title: "Stop session", action: "thread.stop", payload });
      // The failure shows in the timeline; this is the way back in. The entry goes with it.
      const open = store.getState().detail;
      if (open?.id === thread.id && workspacePreparationFailed(open)) {
        list.push({
          id: "retry-workspace",
          title: "Retry workspace preparation",
          keywords: "worktree setup failed again",
          action: "thread.retry-workspace",
          payload,
        });
      }
    }
    // The thread list's project scope (the old sidebar's project picker).
    const { projectScopeIds } = store.getState();
    const { pickable } = organizeProjects(store.getState().shell?.projects ?? []);
    for (const { label, ids } of projectScopes(pickable)) {
      // Not the one the list is filtered to already.
      if (ids.length === projectScopeIds.length && ids.every((id) => projectScopeIds.includes(id)))
        continue;
      list.push({
        id: `scope:${ids.join()}`,
        title: `Show project ${label}`,
        keywords: "scope filter projects",
        action: "sidebar.scope",
        payload:
          ids.length === 1
            ? { projectKey: projectKey(ids[0]!) }
            : { projectKeys: ids.map(projectKey) },
      });
    }
    if (projectScopeIds.length > 0) {
      list.push({
        id: "scope:all",
        title: "Show all projects",
        keywords: "scope filter projects",
        action: "sidebar.scope",
        payload: { projectKey: null },
      });
    }
    list.push({
      id: "filter",
      title: "Filter threads",
      keyOf: "sidebar.filter.focus",
      keywords: "search",
      action: "sidebar.filter.focus",
    });
    if (thread && isSideChat(thread)) {
      return list.filter(({ id }) => !NOT_OF_SIDE_CHATS.has(id));
    }
    if (thread?.offline) {
      // What names the thread in its payload asks its machine, all but the copies.
      return list.filter(
        ({ id, payload }) => field(payload, "key") === undefined || id.startsWith("copy-"),
      );
    }
    return list;
  };

  publishMenu();
  publishOverlay();

  const dispatch = (action: string, payload?: unknown): boolean => {
    switch (action) {
      case "thread.menu": {
        const thread = threadFromPayload(payload);
        if (!thread) return true;
        const x = Number(field(payload, "x") ?? 0);
        const y = Number(field(payload, "y") ?? 0);
        openMenu(thread, x, y);
        return true;
      }
      case "project.folder.menu": {
        const key = field(payload, "key");
        const at = { x: Number(field(payload, "x") ?? 0), y: Number(field(payload, "y") ?? 0) };
        if (typeof key === "string") openFolderMenu(idFromKey(key), at);
        return true;
      }
      case "thread.title.menu": {
        const { selection } = store.getState();
        const thread = selection?.kind === "thread" ? shellThread(selection.id) : null;
        if (!thread) return true;
        openMenu(thread, Number(field(payload, "x") ?? 0), Number(field(payload, "y") ?? 0), true);
        return true;
      }
      case "contextMenu.move": {
        if (!menu) return true;
        const delta = Number(field(payload, "delta")) < 0 ? -1 : 1;
        menu = {
          ...menu,
          selectedIndex: moveContextMenuIndex(menu.items, menu.selectedIndex, delta),
        };
        publishMenu();
        return true;
      }
      case "contextMenu.hover": {
        // The pointer over an item selects it (ContextMenu.qml's hover).
        const index = Number(field(payload, "index"));
        if (!menu || index === menu.selectedIndex || !isSelectable(menu.items[index])) return true;
        menu = { ...menu, selectedIndex: index };
        publishMenu();
        return true;
      }
      case "contextMenu.select": {
        if (!menu) return true;
        const requestId = field(payload, "requestId");
        if (requestId !== undefined && requestId !== menu.requestId) return true;
        const id = field(payload, "id");
        const item = menu.items.find((candidate) => candidate.id === id);
        const thread = menu.threadKey === null ? null : shellThread(idFromKey(menu.threadKey));
        if (id !== null && (!item || item.disabled || item.header)) return true;
        const choose = menuChoose;
        const menuOfThread = menu.threadKey !== null;
        closeMenu();
        ctx.setMode(ctx.restingMode());
        // A menu whose thread is gone does nothing; a folder's has none.
        if (!item || (menuOfThread && !thread)) return true;
        if (choose) choose(item.id);
        else if (thread) runMenuAction(thread, item.id as ThreadContextMenuAction);
        return true;
      }
      case "thread.rename": {
        const thread = threadFromPayload(payload);
        const title = field(payload, "title");
        if (typeof title === "string") {
          // Left as it was opened, it keeps a title another device gave the thread meanwhile.
          const untouched = overlay?.kind === "rename" && title === overlay.title;
          if (overlay?.kind === "rename") closeOverlay();
          if (thread && !untouched) rename(thread, title);
          return true;
        }
        if (thread) runMenuAction(thread, "rename");
        return true;
      }
      case "thread.delete": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "delete");
        return true;
      }
      case "thread.delete.confirm": {
        if (overlay?.kind !== "confirmDelete") return true;
        const id = idFromKey(overlay.threadKey);
        closeOverlay();
        if (ctx.offline()) {
          store.setStatus("Delete failed: the environment is offline.", "error");
          return true;
        }
        const offer = worktreeOffer(id);
        report(client.deleteThread(id as never).then(offer), "Deleted.", "Delete failed");
        return true;
      }
      case "thread.details": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "details");
        return true;
      }
      case "thread.snooze": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "snooze");
        return true;
      }
      case "thread.unsnooze": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "unsnooze");
        return true;
      }
      case "thread.wokeDismiss": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "woke-dismiss");
        return true;
      }
      case "thread.markUnread": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "mark-unread");
        return true;
      }
      case "overlay.cancel":
        if (overlay) closeOverlay();
        return true;
      case "thread.settle": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "settle");
        return true;
      }
      case "thread.settle.undo":
        undoSettle();
        return true;
      case "thread.unsettle": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "unsettle");
        return true;
      }
      case "thread.auto-settle.set": {
        const thread = threadFromPayload(payload);
        if (thread) setAutoSettle(thread, field(payload, "enabled") === true);
        return true;
      }
      case "thread.move": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "move");
        return true;
      }
      case "thread.archive": {
        const thread = threadFromPayload(payload);
        if (thread) runMenuAction(thread, "archive");
        return true;
      }
      case "thread.unarchive": {
        const thread = threadFromPayload(payload);
        if (thread) {
          report(client.unarchiveThread(thread.id as never), "Unarchived.", "Unarchive failed");
        }
        return true;
      }
      case "thread.stop": {
        const thread = threadFromPayload(payload);
        if (thread) {
          const failed = ctx.attempt(`thread.stop:${thread.id}`);
          store.setStatus("Stopping the session…");
          report(client.stopSession(thread.id as never), "Session stopped.", "Stop failed", failed);
        }
        return true;
      }
      case "thread.retry-workspace": {
        const thread = threadFromPayload(payload);
        if (!thread) return true;
        if (ctx.offline()) {
          store.setStatus("Retry failed: the environment is offline.", "error");
          return true;
        }
        void client.retryWorktreeSetup(thread.id as never).then(
          (retried) =>
            retried
              ? store.setStatus("Retrying the preparation.", "success")
              : store.setStatus(
                  "Nothing to retry: the preparation is not waiting on you.",
                  "warning",
                ),
          (error: unknown) => store.setStatus(`Retry failed: ${errorText(error)}`, "error"),
        );
        return true;
      }
      case "thread.copyReference": {
        const thread = threadFromPayload(payload);
        if (thread) copyReference(thread);
        else store.setStatus("Open a thread to copy it.", "info");
        return true;
      }
      case "thread.copy": {
        const thread = threadFromPayload(payload);
        const what = field(payload, "what");
        if (!thread) return true;
        if (what === "path") runMenuAction(thread, "copy-path");
        else if (what === "branch") runMenuAction(thread, "copy-branch");
        else if (what === "link") runMenuAction(thread, "copy-thread-link");
        else runMenuAction(thread, "copy-thread-id");
        return true;
      }
      default:
        return false;
    }
  };

  return {
    closeHidden,
    dispatch,
    paletteCommands,
    /** The palette opening over an open menu closes the menu. */
    closeMenu,
    /** Resolves once the reads of a thread's details have landed. */
    settled: async () => {
      while (reads.size > 0) await Promise.allSettled(reads);
    },
  };
}
