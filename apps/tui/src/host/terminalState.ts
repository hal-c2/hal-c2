import { RGBA, StyledText, TextAttributes, type TextChunk } from "@opentui/core";
import type {
  ProjectScript,
  ProviderInstanceId,
  TerminalAttachStreamEvent,
  ThreadId,
} from "@hal-c2/contracts";
import * as XtermHeadless from "@xterm/headless";

import { MIN_TERMINAL_DRAWER_ROWS } from "../layout.ts";
import type { TuiClient } from "../connection.ts";
import type { Store } from "../store.ts";
import { colourReply, type TerminalColours } from "../terminalColours.ts";
import { cancelBrokenOff, splitUnfinished, trimHistory } from "../terminalSequences.ts";
import {
  addTab,
  closeTab,
  cycleActiveId,
  initialTabs,
  reduceKnownTerminals,
  tabsWithDiscovered,
  type ThreadTabs,
} from "../terminalTabs.ts";
import {
  encodeTerminalPaste,
  readTerminalFrame,
  readTerminalViewport,
  type TermColor,
  type TermSegment,
} from "../terminalView.ts";
import { clip } from "../format.ts";
import { THEME } from "../theme.ts";
import { chunk, styled, type StyledText as HostStyledText } from "./styledText.ts";
import { DEFAULT_KEY_NAMES, keyed, keyPair, type KeyNameOf } from "../keymap.ts";

// The thread terminal drawer's model (ported from ThreadTerminalDrawer and the
// terminal half of ChatView). Each open tab owns a headless xterm fed by its
// PTY stream; the active one is published as styled rows the `TerminalDrawer`
// brick paints with a `Text` per row.

// Static namespace import: @xterm/headless is CommonJS; see ThreadTerminalDrawer.
const { Terminal } = XtermHeadless;
type XTerm = InstanceType<typeof Terminal>;

/** Cap on terminals per thread (mirrors the web's per-group limit). */
export const MAX_TERMINALS_PER_THREAD = 6;
/** Replay at most this many bytes of terminal history on attach (keeps it fast). */
export const TERMINAL_HISTORY_TAIL = 128 * 1024;
/** Drawer chrome around the screen: header, tab row and the frame's two borders. */
const DRAWER_CHROME_ROWS = 4;
const RENDER_THROTTLE_MS = 16;
/** Output handled that is worth acknowledging at once: a quarter of the MC's window. */
const ACK_BYTES = 16 * 1024;
/** How soon the rest is acknowledged, so a quiet shell leaves nothing waiting. */
const ACK_DELAY_MS = 50;

export type TerminalScrollAction = "line-up" | "line-down" | "page-up" | "page-down" | "bottom";

export interface TuiTerminalTab {
  readonly id: string;
  /** The number the user sees: `term-N` is N. */
  readonly number: number;
  readonly active: boolean;
}

/** Published under `terminal`. */
export interface TuiTerminalState {
  /** A thread is selected, so the drawer can open. */
  readonly available: boolean;
  readonly open: boolean;
  readonly focused: boolean;
  readonly title: string;
  /** `Terminal · <title>` and the key hint, clipped to the drawer like ThreadTerminalDrawer. */
  readonly header: HostStyledText;
  readonly tabs: ReadonlyArray<TuiTerminalTab>;
  readonly activeId: string | null;
  /** Drawer height in rows, chrome included. */
  readonly height: number;
  readonly cols: number;
  readonly rows: number;
  /** The active screen, one styled row each (the scroll note replaces the last row). */
  readonly lines: ReadonlyArray<StyledText>;
  readonly rowCount: number;
  /** `▲ scrollback …` while viewing history, else "". */
  readonly scrollNote: string;
}

type TerminalAction = Pick<ProjectScript, "name" | "command"> &
  Partial<Pick<ProjectScript, "previewUrl" | "autoOpenPreview" | "stopOnSettle">>;

/** A project action on its way into a terminal. */
export interface ActionRun {
  readonly threadId: string;
  readonly terminalId: string;
  readonly action: TerminalAction;
  /** Whether its command reached a shell. */
  readonly started: Promise<boolean>;
}

export interface TerminalThread {
  readonly threadId: string;
  readonly title: string;
  readonly cwd: string;
  readonly worktreePath: string | null;
  /** What a shell of the thread finds in its environment, in that worktree or the checkout. */
  readonly env?: (worktreePath: string | null) => Readonly<Record<string, string>>;
  /** The provider instance its shells are for: they get what that one is given to run with. */
  readonly providerInstanceId?: ProviderInstanceId;
}

export interface TerminalControllerOptions {
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName?: KeyNameOf;
  readonly client: TuiClient;
  readonly store: Store;
  /** The selected thread, or null. */
  readonly thread: () => TerminalThread | null;
  /** Width of the main column the drawer spans. */
  readonly width: () => number;
  /** Rows the layout gives the drawer slot (`layout.drawer.rows`). */
  readonly rows: () => number;
  /** The drawer opened, closed or asked for another height: re-run the layout. */
  readonly layoutChanged: () => void;
  /** Terminal focus is the host's `terminal` mode. */
  readonly isFocused: () => boolean;
  readonly setFocused: (focused: boolean) => void;
  readonly copyToClipboard: (text: string) => boolean;
  /** What the drawer is drawn with now, for a program that asks; null when nothing says. */
  readonly colours?: () => TerminalColours | null;
  readonly publish: (state: TuiTerminalState) => void;
}

export interface TerminalController {
  readonly toggle: () => void;
  readonly open: () => void;
  readonly toggleFocus: () => void;
  readonly newTab: () => void;
  readonly select: (id: string) => void;
  readonly cycle: (delta: 1 | -1) => void;
  readonly close: (id?: string) => void;
  readonly clear: () => void;
  readonly restart: () => void;
  readonly copy: () => void;
  /** The active terminal's screen as text (what `copy` copies), or null with none open. */
  readonly viewportText: () => string | null;
  readonly input: (data: string) => void;
  readonly paste: (text: string) => void;
  /**
   * Type a project action's command into the thread's terminal: the active
   * one, or a new one while that is running something. One that stops when the
   * thread settles never gets a terminal the user opened. False without a thread.
   */
  readonly runAction: (action: TerminalAction) => boolean;
  readonly onActionRun: (listener: (run: ActionRun) => void) => void;
  readonly scroll: (action: TerminalScrollAction) => void;
  /** Grow (+) or shrink (−) the drawer by rows. */
  readonly resizeBy: (delta: number) => void;
  readonly setHeight: (rows: number) => void;
  /** Whether the drawer shows (open, with a thread selected). */
  readonly visible: () => boolean;
  /** The height the user asked for, or null for the layout's default. */
  readonly preferredRows: () => number | null;
  /** The thread was deleted: drops its tabs and what is known of its terminals. */
  readonly forgetThread: (threadId: string) => void;
  /** The selected thread or the window changed. */
  readonly sync: () => void;
  /** Palette commands for the terminal (titles as the palette shows them). */
  readonly commands: () => ReadonlyArray<{ readonly title: string; readonly action: string }>;
  /** Resolves once client calls and emulator writes in flight have landed and are published. */
  readonly settled: () => Promise<void>;
  readonly dispose: () => void;
}

/** An unmodified arrow, Home or End as a program that asked for application keys reads it. */
const applicationCursorKey = (data: string) => data.replace(/^\x1b\[([A-DHF])$/, "\x1bO$1");

export function terminalNumber(id: string, index: number): number {
  const match = /^term-(\d+)$/.exec(id);
  return match ? Number(match[1]) : index + 1;
}

function errorText(error: unknown): string {
  const { _tag, cwd, reason } = (error ?? {}) as { _tag?: string; cwd?: string; reason?: string };
  if (_tag === "TerminalCwdNotFoundError") {
    const missing = reason ?? `The terminal's folder is missing: ${cwd}.`;
    return `${missing} Restore the folder there, then restart the terminal.`;
  }
  return error instanceof Error ? error.message : String(error);
}

const toRgba = (color: TermColor | undefined): RGBA | undefined =>
  color === undefined ? undefined : typeof color === "string" ? RGBA.fromHex(color) : color;

/**
 * One segment as a text chunk. A cursor on an empty cell is a block glyph, and
 * over text an explicit background, so it stays visible on any palette.
 */
function segmentChunk(segment: TermSegment, focused: boolean): TextChunk {
  const blankCursor = segment.cursor === true && segment.text === " ";
  const cursorColor = focused ? THEME.accent : THEME.faint;
  const inverse = segment.cursor ? false : segment.inverse;
  const fg = segment.cursor
    ? blankCursor
      ? cursorColor
      : (segment.backgroundColor ?? THEME.bg)
    : inverse
      ? (segment.backgroundColor ?? THEME.bg)
      : (segment.color ?? THEME.text);
  const bg = segment.cursor
    ? blankCursor
      ? segment.backgroundColor
      : cursorColor
    : inverse
      ? (segment.color ?? THEME.text)
      : segment.backgroundColor;
  let attributes = 0;
  if (segment.bold) attributes |= TextAttributes.BOLD;
  if (segment.italic) attributes |= TextAttributes.ITALIC;
  if (segment.dimColor) attributes |= TextAttributes.DIM;
  if (segment.underline || segment.href) attributes |= TextAttributes.UNDERLINE;
  // Inverse is resolved into fg/bg above; keep the flag so the style stays visible to readers.
  if (inverse) attributes |= TextAttributes.INVERSE;
  const chunk: TextChunk = { __isChunk: true, text: blankCursor ? "█" : segment.text };
  const fgRgba = toRgba(fg);
  const bgRgba = toRgba(bg);
  if (fgRgba) chunk.fg = fgRgba;
  if (bgRgba) chunk.bg = bgRgba;
  if (attributes) chunk.attributes = attributes;
  if (segment.href) chunk.link = { url: segment.href };
  return chunk;
}

/** The drawer's header row: the label, then as much of the key hint as fits in `cols`. */
export function terminalHeader(
  title: string,
  cols: number,
  focused: boolean,
  keyName: KeyNameOf = DEFAULT_KEY_NAMES,
): HostStyledText {
  const inDrawer = (action: string) => keyName(action, "terminal");
  const parts = focused
    ? [
        ...keyed(inDrawer("terminal.focus.toggle"), "prompt"),
        ...keyed(inDrawer("terminal.toggle"), "close"),
        ...keyed(keyPair(inDrawer("terminal.grow"), inDrawer("terminal.shrink")), "resize"),
        ...keyed(inDrawer("terminal.copy"), "copy"),
        "paste ✓",
      ]
    : [...keyed(keyName("terminal.focus"), "focus"), ...keyed(keyName("terminal.toggle"), "close")];
  const hint = parts.map((part) => ` · ${part}`).join("");
  const label = clip(`Terminal · ${title}`, Math.max(1, cols));
  const visibleHint = clip(hint, Math.max(0, cols - Bun.stringWidth(label)));
  return styled(
    chunk(label, { fg: focused ? THEME.accent : THEME.warning }),
    visibleHint !== "" && chunk(visibleHint, { fg: THEME.dim }),
  );
}

export function terminalRowText(
  segments: ReadonlyArray<TermSegment>,
  focused: boolean,
): StyledText {
  if (segments.length === 0) return new StyledText([{ __isChunk: true, text: " " }]);
  return new StyledText(segments.map((segment) => segmentChunk(segment, focused)));
}

interface Size {
  readonly cols: number;
  readonly rows: number;
}

const sameSize = (a: Size, b: Size) => a.cols === b.cols && a.rows === b.rows;

interface TerminalFolder {
  readonly cwd: string;
  readonly worktreePath: string | null;
  readonly env?: Readonly<Record<string, string>>;
  readonly providerInstanceId?: ProviderInstanceId;
}

interface PaneOptions {
  readonly client: TuiClient;
  readonly threadId: string;
  readonly terminalId: string;
  /** Where its shell runs, if this attach starts it. */
  readonly folder: TerminalFolder;
  readonly size: Size;
  /** Whether a shell it starts is stopped when the thread settles. */
  readonly stopsOnSettle: () => boolean;
  /** This client starts the shell: nobody else was there to answer its programs. */
  readonly starts: boolean;
  readonly shown: (pane: Pane) => boolean;
  readonly colours: () => TerminalColours | null;
  readonly track: (promise: Promise<unknown>) => void;
  readonly changed: (pane: Pane) => void;
}

/**
 * One tab's emulator and live subscription. Output is acknowledged once the emulator has
 * parsed it, painted or not: a background tab keeps up, so the MC never holds it back, and
 * its scrollback bounds what it keeps. A tab without a pane (drawer closed, another thread)
 * has no subscription, and gets a snapshot of the MC's bounded history when it has one again.
 */
class Pane {
  readonly term: XTerm;
  offset = 0;
  /** The attach was refused; a new pane asks again. */
  failed = false;
  private readonly options: PaneOptions;
  private readonly unsubscribe: () => void;
  private disposed = false;
  /** The room this client has, and what the MC was last told of it. */
  private room: Size;
  private told: Size;
  private telling = false;
  private owesSize = false;
  /** The size the program sees: the smallest room of the clients sharing the terminal. */
  private grid: Size | null = null;
  /** The start of a control sequence whose end has not come. The emulator never gets a half. */
  private held = "";
  /** Counts the replays: what was asked before one is not answered after it. */
  private replays = 0;
  private replies = "";
  /**
   * Whether this client answers the program's queries. Every client watching sees them, and a
   * second answer reads as typed keys, so it is the one that started the shell or typed in it.
   */
  private answers: boolean;
  private clearing = false;
  /** Cleared behind a full-screen program: the shell's lines go once it gives the screen back. */
  private clearOnReturn = false;
  // What has been parsed and not acknowledged yet, and the attach to tell.
  private handled: {
    readonly sequence: number;
    readonly ack: (sequence: number) => void;
    bytes: number;
  } | null = null;
  private ackTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(options: PaneOptions) {
    const { client, threadId, terminalId, folder, size, stopsOnSettle } = options;
    this.options = options;
    this.room = size;
    this.told = size;
    this.answers = options.starts;
    this.term = new Terminal({
      cols: size.cols,
      rows: size.rows,
      allowProposedApi: true,
      scrollback: 2000,
      // Its complaints about a program's output would land on the screen.
      logLevel: "off",
    });
    const { parser, buffer } = this.term;
    for (const code of [10, 11] as const) {
      parser.registerOscHandler(code, (data) => {
        this.replies += colourReply(code, data, options.colours());
        return true;
      });
    }
    const keepsScreen = () => this.clearing && buffer.active.type === "alternate";
    parser.registerCsiHandler({ final: "H" }, keepsScreen);
    parser.registerCsiHandler({ final: "J" }, keepsScreen);
    buffer.onBufferChange((active) => {
      if (active.type !== "normal" || !this.clearOnReturn) return;
      this.clearOnReturn = false;
      this.term.clear();
    });
    this.unsubscribe = client.subscribeTerminal(
      {
        threadId: threadId as ThreadId,
        terminalId,
        ...folder,
        size: () => (this.told = this.room),
        maxHistoryBytes: TERMINAL_HISTORY_TAIL,
        stopsOnSettle,
      },
      (event, ack) => this.receive(event, ack),
      (error) => {
        this.failed = true;
        this.note(`terminal error: ${errorText(error)}`);
      },
    );
  }

  private receive(event: TerminalAttachStreamEvent, ack?: (sequence: number) => void) {
    switch (event.type) {
      case "snapshot":
      case "restarted": {
        const { snapshot } = event;
        this.failed = false;
        this.fit(snapshot);
        // A restart's own event comes after the snapshot it carries.
        const sequence = Math.max(
          event.type === "restarted" ? (event.sequence ?? -1) : -1,
          snapshot.sequence ?? -1,
        );
        this.replay(snapshot.history, () => {
          if (sequence >= 0) this.acknowledge(sequence, ACK_BYTES, ack);
        });
        // A catch-up snapshot can be of a shell that ended while this tab was held back.
        if (snapshot.status === "exited") this.note("process exited");
        // The room changed while the attach was on its way.
        if (!sameSize(this.told, this.room) && this.options.shown(this)) this.tellSize();
        return;
      }
      case "activity":
        return this.fit(event);
      case "cleared":
        return this.clear();
      case "output": {
        const { data, sequence } = event;
        const [ready, held] = splitUnfinished(this.held + data);
        this.held = held;
        this.writeLive(cancelBrokenOff(ready), true, () => {
          if (sequence !== undefined) this.acknowledge(sequence, data.length, ack);
        });
        return;
      }
      case "exited":
        return this.note("process exited");
      case "error":
        return this.note(`terminal error: ${event.message}`);
    }
  }

  /**
   * Starts the screen over from the MC's history. The reset is written, not called: what
   * came before it may still wait to be parsed.
   */
  private replay(history: string, after: () => void) {
    this.replays += 1;
    const [ready, held] = splitUnfinished(trimHistory(history, TERMINAL_HISTORY_TAIL));
    // A copy: a slice would keep the whole history in memory.
    this.held = ` ${held}`.slice(1);
    this.write(`\x1bc${cancelBrokenOff(ready)}`, false, () => {
      this.offset = 0;
      this.clearOnReturn = false;
      after();
    });
  }

  /** Empties the screen and its scrollback, and leaves the program's modes as they are. */
  private clear() {
    this.write("", true, () => {
      this.clearing = true;
    });
    this.write("\x1b[H\x1b[2J\x1b[3J", true, () => {
      this.clearing = false;
      this.clearOnReturn = this.term.buffer.active.type === "alternate";
      this.offset = 0;
    });
  }

  /** A line of the client's own among the output. */
  private note(text: string) {
    this.writeLive(`\x18\r\n[${text}]\r\n`, false);
  }

  /** `answer`: a program is waiting for the replies to what `data` asks. */
  private write(data: string, answer: boolean, after?: () => void) {
    const { replays } = this;
    this.options.track(
      new Promise<void>((resolve) =>
        this.term.write(data, () => {
          const { replies } = this;
          this.replies = "";
          if (answer && this.answers && replies !== "" && replays === this.replays) {
            this.writeToShell(replies);
          }
          after?.();
          this.options.changed(this);
          resolve();
        }),
      ),
    );
  }

  /** Live output; a scrolled-back view keeps its lines by following the growth. */
  private writeLive(data: string, answer: boolean, after?: () => void) {
    const previousBaseY = this.term.buffer.active.baseY;
    this.write(data, answer, () => {
      const nextBaseY = this.term.buffer.active.baseY;
      if (this.offset > 0 && nextBaseY > previousBaseY) {
        this.offset = Math.min(nextBaseY, this.offset + nextBaseY - previousBaseY);
      }
      after?.();
    });
  }

  /**
   * Records what the emulator has parsed. Writes finish in order, so the newest sequence
   * covers the rest; the timer sees that the last of a burst is told too, or the MC would
   * hold this tab back waiting on an ack nothing is left to send.
   */
  private acknowledge(sequence: number, bytes: number, ack?: (sequence: number) => void) {
    if (ack === undefined) return;
    this.handled = { sequence, ack, bytes: (this.handled?.bytes ?? 0) + bytes };
    if (this.handled.bytes >= ACK_BYTES) this.flushAck();
    else this.ackTimer ??= setTimeout(() => this.flushAck(), ACK_DELAY_MS);
  }

  private flushAck() {
    if (this.ackTimer !== null) clearTimeout(this.ackTimer);
    this.ackTimer = null;
    this.handled?.ack(this.handled.sequence);
    this.handled = null;
  }

  private writeToShell(data: string) {
    if (this.disposed) return;
    const { client, threadId, terminalId, track } = this.options;
    track(client.terminalWrite(threadId as ThreadId, terminalId, data).catch(() => {}));
  }

  /** What the user typed or pasted. */
  send(data: string) {
    this.answerQueries();
    this.writeToShell(data);
  }

  /** What runs in the terminal now was started from this client. */
  answerQueries() {
    this.answers = true;
  }

  resize(room: Size, tellServer: boolean) {
    this.room = room;
    this.fit();
    if (tellServer) this.tellSize();
  }

  /** Draws the grid the program sees, as far as there is room for it. */
  private fit(shared?: { readonly cols?: number | undefined; readonly rows?: number | undefined }) {
    if (shared?.cols && shared.rows) this.grid = { cols: shared.cols, rows: shared.rows };
    const { room, grid } = this;
    const width = Math.min(grid?.cols ?? room.cols, room.cols);
    const height = Math.min(grid?.rows ?? room.rows, room.rows);
    if (this.term.cols === width && this.term.rows === height) return;
    this.term.resize(width, height);
    this.options.changed(this);
  }

  /** One at a time: the MC handles two at once in any order, and the last one stands. */
  private tellSize() {
    this.owesSize = true;
    if (this.telling) return;
    this.telling = true;
    const { client, threadId, terminalId, track } = this.options;
    const tell = async () => {
      while (this.owesSize && !this.disposed) {
        this.owesSize = false;
        const { cols, rows } = (this.told = this.room);
        await client.terminalResize(threadId as ThreadId, terminalId, cols, rows).catch(() => {});
      }
      this.telling = false;
    };
    track(tell());
  }

  scroll(action: TerminalScrollAction): boolean {
    const max = this.term.buffer.active.baseY;
    const page = Math.max(1, this.term.rows - 1);
    const next = Math.max(
      0,
      Math.min(
        max,
        action === "line-up"
          ? this.offset + 1
          : action === "line-down"
            ? this.offset - 1
            : action === "page-up"
              ? this.offset + page
              : action === "page-down"
                ? this.offset - page
                : 0,
      ),
    );
    if (next === this.offset) return false;
    this.offset = next;
    return true;
  }

  dispose() {
    this.disposed = true;
    if (this.ackTimer !== null) clearTimeout(this.ackTimer);
    this.unsubscribe();
    this.term.dispose();
  }
}

export function createTerminalController(options: TerminalControllerOptions): TerminalController {
  const { client, store } = options;
  let open = false;
  let heightOverride: number | null = null;
  let tabsByThread: ReadonlyMap<string, ThreadTabs> = new Map();
  let known: ReadonlyMap<string, ReadonlyArray<string>> = new Map();
  // Terminals (`thread:terminal`) the server says are running a command.
  const busy = new Set<string>();
  // Terminals with a shell, once the server has said which, and the folder of every one it
  // named: a terminal stays where it was started when its thread moves to another folder.
  let live: Set<string> | null = null;
  const folders = new Map<string, Pick<TerminalFolder, "cwd" | "worktreePath">>();
  // The terminals started here for an action that stops when its thread settles, and by thread
  // the ones the MC stopped since: their output is kept, and the drawer shows it when opened.
  const stopping = new Set<string>();
  const stopped = new Map<string, Set<string>>();
  const panes = new Map<string, Pane>();
  const inFlight = new Set<Promise<unknown>>();
  let renderTimer: ReturnType<typeof setTimeout> | null = null;
  let lastThreadId: string | null = null;
  let lastSize = { cols: 0, rows: 0 };
  let resizedPaneKey: string | null = null;
  let actionRun: (run: ActionRun) => void = () => {};

  const track = (promise: Promise<unknown>) => {
    inFlight.add(promise);
    void promise.finally(() => inFlight.delete(promise));
  };

  const currentTabs = (): ThreadTabs | null => {
    const thread = options.thread();
    return thread ? (tabsByThread.get(thread.threadId) ?? null) : null;
  };
  const visible = () => open && currentTabs() !== null;

  const drawerRows = () => options.rows();
  const paneSize = () => ({
    cols: Math.max(2, options.width() - 4),
    rows: Math.max(2, drawerRows() - DRAWER_CHROME_ROWS),
  });

  const paneKey = (threadId: string, id: string) => `${threadId}:${id}`;
  const activePane = (): Pane | null => {
    const thread = options.thread();
    const tabs = currentTabs();
    return thread && tabs && open
      ? (panes.get(paneKey(thread.threadId, tabs.activeId)) ?? null)
      : null;
  };

  const publishNow = () => {
    if (renderTimer !== null) {
      clearTimeout(renderTimer);
      renderTimer = null;
    }
    const thread = options.thread();
    const tabs = currentTabs();
    const isOpen = visible();
    const focused = isOpen && options.isFocused();
    const size = paneSize();
    const pane = activePane();
    let lines: StyledText[] = [];
    let scrollNote = "";
    if (pane) {
      const frame = readTerminalFrame(pane.term, pane.offset);
      const scrolled = frame.scrollOffset > 0;
      if (scrolled) {
        const page = keyPair(
          options.keyName?.("terminal.scroll.pageUp", "terminal") ?? null,
          options.keyName?.("terminal.scroll.pageDown", "terminal") ?? null,
        );
        const scroll = page === null ? "" : ` · ${page.replace(/Shift\+/g, "⇧")}`;
        scrollNote = `▲ scrollback −${frame.scrollOffset}/${frame.maxScroll}${scroll} · type to return`;
      }
      const body = scrolled ? frame.rows.slice(0, Math.max(0, frame.rows.length - 1)) : frame.rows;
      lines = body.map((segments) => terminalRowText(segments, focused));
    }
    options.publish({
      available: thread !== null,
      open: isOpen,
      focused,
      title: thread?.title ?? "",
      header: terminalHeader(thread?.title ?? "", size.cols, focused, options.keyName),
      tabs: (tabs?.ids ?? []).map((id, index) => ({
        id,
        number: terminalNumber(id, index),
        active: id === tabs?.activeId,
      })),
      activeId: tabs?.activeId ?? null,
      height: isOpen ? drawerRows() : 0,
      cols: size.cols,
      rows: size.rows,
      lines,
      rowCount: lines.length,
      scrollNote,
    });
  };

  const schedulePublish = (pane: Pane) => {
    if (pane !== activePane() || renderTimer !== null) return;
    renderTimer = setTimeout(publishNow, RENDER_THROTTLE_MS);
  };

  /** Where a terminal runs: the folder it was started in, else the thread's. */
  const folderOf = (thread: TerminalThread, key: string): TerminalFolder => {
    const { cwd, worktreePath } = folders.get(key) ?? thread;
    const env = thread.env?.(worktreePath);
    const { providerInstanceId } = thread;
    return {
      cwd,
      worktreePath,
      ...(env ? { env } : {}),
      ...(providerInstanceId ? { providerInstanceId } : {}),
    };
  };

  /** Mount a pane per open tab of the selected thread; drop the rest. */
  const reconcilePanes = () => {
    const thread = options.thread();
    const tabs = currentTabs();
    const wanted = new Set(
      open && thread && tabs ? tabs.ids.map((id) => paneKey(thread.threadId, id)) : [],
    );
    for (const [key, pane] of panes) {
      if (!wanted.has(key)) {
        pane.dispose();
        panes.delete(key);
      }
    }
    if (!thread || !tabs || !open) {
      resizedPaneKey = null;
      return;
    }
    const size = paneSize();
    for (const id of tabs.ids) {
      const key = paneKey(thread.threadId, id);
      if (!panes.has(key)) {
        panes.set(
          key,
          new Pane({
            client,
            threadId: thread.threadId,
            terminalId: id,
            folder: folderOf(thread, key),
            size,
            stopsOnSettle: () => stopping.has(key),
            starts: live !== null && !live.has(key),
            shown: (pane) => pane === activePane(),
            colours: options.colours ?? (() => null),
            track,
            changed: schedulePublish,
          }),
        );
      }
    }
    // Only the visible pane tells the server its size; a hidden one resyncs when shown.
    const activeKey = paneKey(thread.threadId, tabs.activeId);
    const sizeChanged = size.cols !== lastSize.cols || size.rows !== lastSize.rows;
    for (const [key, pane] of panes) {
      const tellServer = key === activeKey && (sizeChanged || resizedPaneKey !== key);
      pane.resize(size, tellServer);
    }
    lastSize = size;
    resizedPaneKey = activeKey;
  };

  /** A tab whose attach was refused gets a new pane, which asks again. */
  const dropFailedPane = (key: string): boolean => {
    const pane = panes.get(key);
    if (!pane?.failed) return false;
    pane.dispose();
    panes.delete(key);
    return true;
  };

  // What the layout last saw; it re-runs only when these change.
  let laidOut = { visible: false, rows: null as number | null };
  const update = () => {
    const shown = visible();
    if (shown !== laidOut.visible || heightOverride !== laidOut.rows) {
      laidOut = { visible: shown, rows: heightOverride };
      options.layoutChanged();
    }
    reconcilePanes();
    publishNow();
  };

  const updateTabs = (threadId: string, change: (tabs: ThreadTabs | null) => ThreadTabs | null) => {
    const current = tabsByThread.get(threadId) ?? null;
    const next = change(current);
    if (next === current) return next;
    const map = new Map(tabsByThread);
    if (next) map.set(threadId, next);
    else map.delete(threadId);
    tabsByThread = map;
    return next;
  };

  const setOpen = (next: boolean) => {
    open = next;
    if (!next) options.setFocused(false);
  };

  const mergeDiscovered = () => {
    const thread = options.thread();
    if (!open || !thread) return;
    updateTabs(thread.threadId, (tabs) =>
      tabsWithDiscovered(tabs, known.get(thread.threadId) ?? []),
    );
  };

  const unsubscribeMetadata = client.subscribeTerminalMetadata((event) => {
    known = reduceKnownTerminals(known, event);
    if (event.type === "snapshot") {
      busy.clear();
      live = new Set();
    }
    for (const summary of event.type === "snapshot"
      ? event.terminals
      : event.type === "upsert"
        ? [event.terminal]
        : []) {
      const key = paneKey(summary.threadId, summary.terminalId);
      if (summary.hasRunningSubprocess) busy.add(key);
      else busy.delete(key);
      if (summary.status === "starting" || summary.status === "running") live?.add(key);
      else live?.delete(key);
      folders.set(key, { cwd: summary.cwd, worktreePath: summary.worktreePath });
    }
    if (event.type === "remove") {
      const key = paneKey(event.threadId, event.terminalId);
      busy.delete(key);
      live?.delete(key);
      folders.delete(key);
      if (stopping.delete(key)) {
        const ids = stopped.get(event.threadId) ?? new Set();
        stopped.set(event.threadId, ids.add(event.terminalId));
      }
    }
    if (
      event.type === "remove" &&
      tabsByThread.get(event.threadId)?.ids.includes(event.terminalId)
    ) {
      const remaining = updateTabs(event.threadId, (tabs) =>
        tabs ? closeTab(tabs, event.terminalId) : tabs,
      );
      if (remaining === null && options.thread()?.threadId === event.threadId && open) {
        setOpen(false);
      }
    }
    mergeDiscovered();
    update();
  });

  const listThreadTerminals = (threadId: string) => {
    track(
      client.listTerminalIds(threadId as ThreadId).then(
        (ids) => {
          if (ids.length === 0) return;
          const map = new Map(known);
          const merged = [...(map.get(threadId) ?? [])];
          for (const id of ids) if (!merged.includes(id)) merged.push(id);
          map.set(threadId, merged);
          known = map;
          mergeDiscovered();
          update();
        },
        (error) => {
          // Nobody asked for the list: opening a thread whose machine is away is no failure.
          if (store.getState().shell?.threads.find(({ id }) => id === threadId)?.offline) return;
          store.setStatus(`Could not list terminal instances: ${errorText(error)}`, "error");
        },
      ),
    );
  };

  const stoppedIn = (threadId: string) => [...(stopped.get(threadId) ?? [])];

  const focusPrompt = () => options.setFocused(false);

  const controller: TerminalController = {
    toggle: () => {
      if (visible()) {
        setOpen(false);
        update();
        return;
      }
      controller.open();
    },
    open: () => {
      const thread = options.thread();
      if (!thread) return;
      updateTabs(
        thread.threadId,
        (tabs) => tabsWithDiscovered(tabs, stoppedIn(thread.threadId)) ?? initialTabs(),
      );
      stopped.delete(thread.threadId);
      open = true;
      mergeDiscovered();
      options.setFocused(true);
      update();
    },
    toggleFocus: () => {
      if (!visible()) return;
      options.setFocused(!options.isFocused());
      update();
    },
    newTab: () => {
      const thread = options.thread();
      if (!thread) return;
      open = true;
      options.setFocused(true);
      updateTabs(thread.threadId, (tabs) => {
        if (tabs && tabs.ids.length >= MAX_TERMINALS_PER_THREAD) {
          store.setStatus(`At most ${MAX_TERMINALS_PER_THREAD} terminals per thread.`);
          return tabs;
        }
        return addTab(tabs, stoppedIn(thread.threadId));
      });
      update();
    },
    select: (id) => {
      const thread = options.thread();
      if (!thread) return;
      updateTabs(thread.threadId, (tabs) =>
        tabs?.ids.includes(id) && tabs.activeId !== id ? { ...tabs, activeId: id } : tabs,
      );
      options.setFocused(true);
      update();
    },
    cycle: (delta) => {
      const thread = options.thread();
      if (!thread) return;
      updateTabs(thread.threadId, (tabs) =>
        tabs ? { ...tabs, activeId: cycleActiveId(tabs, delta) } : tabs,
      );
      options.setFocused(true);
      update();
    },
    close: (id) => {
      const thread = options.thread();
      const tabs = currentTabs();
      if (!thread || !tabs) return;
      const target = id ?? tabs.activeId;
      if (!tabs.ids.includes(target)) return;
      stopping.delete(paneKey(thread.threadId, target));
      track(client.terminalClose(thread.threadId as ThreadId, target).catch(() => {}));
      const remaining = updateTabs(thread.threadId, (current) =>
        current ? closeTab(current, target) : current,
      );
      if (remaining === null) {
        setOpen(false);
        focusPrompt();
      }
      update();
    },
    clear: () => {
      const thread = options.thread();
      const tabs = currentTabs();
      if (!visible() || !thread || !tabs) return;
      store.setStatus("Clearing terminal…", "busy");
      track(
        client.terminalClear(thread.threadId as ThreadId, tabs.activeId).then(
          () => store.setStatus("Terminal cleared.", "success"),
          (error) => store.setStatus(`Could not clear terminal: ${errorText(error)}`, "error"),
        ),
      );
    },
    restart: () => {
      const thread = options.thread();
      const tabs = currentTabs();
      if (!visible() || !thread || !tabs) return;
      const key = paneKey(thread.threadId, tabs.activeId);
      if (dropFailedPane(key)) {
        update();
        return;
      }
      const size = paneSize();
      const folder = folderOf(thread, key);
      // The action is over, and what starts now is a shell of the user's.
      stopping.delete(key);
      panes.get(key)?.answerQueries();
      store.setStatus("Restarting terminal…", "busy");
      track(
        client
          .terminalRestart({
            threadId: thread.threadId as ThreadId,
            terminalId: tabs.activeId,
            ...folder,
            ...size,
          } as Parameters<TuiClient["terminalRestart"]>[0])
          .then(
            () => store.setStatus("Terminal restarted.", "success"),
            (error) => store.setStatus(`Could not restart terminal: ${errorText(error)}`, "error"),
          ),
      );
    },
    viewportText: () => {
      const pane = activePane();
      return pane ? readTerminalViewport(pane.term, pane.offset) : null;
    },
    copy: () => {
      const pane = activePane();
      if (!pane) return;
      const text = readTerminalViewport(pane.term, pane.offset);
      if (text.trim().length === 0) {
        store.setStatus("Terminal is empty.", "info");
        return;
      }
      if (options.copyToClipboard(text))
        store.setStatus("Terminal copied to clipboard.", "success");
      else store.setStatus("Clipboard not supported by this terminal.", "warning");
    },
    input: (data) => {
      const pane = activePane();
      if (!pane) return;
      // Any keystroke returns a scrolled-back view to the live tail first.
      if (pane.scroll("bottom")) publishNow();
      pane.send(pane.term.modes.applicationCursorKeysMode ? applicationCursorKey(data) : data);
    },
    paste: (text) => {
      const pane = activePane();
      if (!pane || text.length === 0) return;
      pane.send(encodeTerminalPaste(text, pane.term.modes.bracketedPasteMode));
    },
    runAction: (action) => {
      const thread = options.thread();
      if (!thread) return false;
      const { threadId } = thread;
      const stopOnSettle = action.stopOnSettle === true;
      const idle = (id: string) => !busy.has(paneKey(threadId, id));
      // Beside every terminal the thread has, the ones the drawer has not shown yet among them.
      const tabs = stopOnSettle
        ? updateTabs(threadId, (current) => tabsWithDiscovered(current, known.get(threadId) ?? []))
        : updateTabs(threadId, (current) => current ?? initialTabs());
      const ids = tabs?.ids ?? [];
      const own = stopOnSettle
        ? [...ids.filter((id) => stopping.has(paneKey(threadId, id))), ...stoppedIn(threadId)]
        : [tabs!.activeId];
      const free = own.find(idle);
      if (ids.length >= MAX_TERMINALS_PER_THREAD && !(free && ids.includes(free))) {
        store.setStatus(`At most ${MAX_TERMINALS_PER_THREAD} terminals per thread.`, "warning");
        return true;
      }
      const terminalId = updateTabs(threadId, (current) =>
        free
          ? { ids: tabsWithDiscovered(current, [free])!.ids, activeId: free }
          : addTab(current, stoppedIn(threadId)),
      )!.activeId;
      const key = paneKey(threadId, terminalId);
      stopped.get(threadId)?.delete(terminalId);
      if (stopOnSettle) stopping.add(key);
      else stopping.delete(key);
      dropFailedPane(key);
      // The drawer shows the run; the keys stay where they are.
      open = true;
      mergeDiscovered();
      update();
      const size = paneSize();
      const env = thread.env?.(thread.worktreePath);
      panes.get(key)?.answerQueries();
      store.setStatus(`Starting ${action.name}…`, "busy");
      const started = client
        // The shell is started first (again, when it has ended), so the command always runs.
        .terminalOpen({
          threadId: thread.threadId as ThreadId,
          terminalId,
          cwd: thread.cwd,
          worktreePath: thread.worktreePath,
          cols: size.cols,
          rows: size.rows,
          ...(env ? { env } : {}),
          ...(thread.providerInstanceId ? { providerInstanceId: thread.providerInstanceId } : {}),
          stopOnSettle,
        })
        .then(() =>
          client.terminalWrite(thread.threadId as ThreadId, terminalId, `${action.command}\r`),
        )
        .then(
          () => {
            store.setStatus(`Running ${action.name} in the terminal.`, "success");
            return true;
          },
          (error) => {
            const text = `Failed to run action "${action.name}": ${errorText(error)}`;
            store.setStatus(text, "error");
            return false;
          },
        );
      track(started);
      actionRun({ threadId: thread.threadId, terminalId, action, started });
      return true;
    },
    onActionRun: (listener) => {
      actionRun = listener;
    },
    scroll: (action) => {
      const pane = activePane();
      if (pane?.scroll(action)) publishNow();
    },
    resizeBy: (delta) => {
      if (!visible()) return;
      heightOverride = Math.max(
        MIN_TERMINAL_DRAWER_ROWS,
        (heightOverride ?? options.rows()) + delta,
      );
      update();
    },
    setHeight: (rows) => {
      heightOverride = Math.max(MIN_TERMINAL_DRAWER_ROWS, Math.floor(rows));
      update();
    },
    visible,
    preferredRows: () => heightOverride,
    forgetThread: (threadId) => {
      updateTabs(threadId, () => null);
      for (const id of known.get(threadId) ?? []) {
        busy.delete(paneKey(threadId, id));
        stopping.delete(paneKey(threadId, id));
      }
      stopped.delete(threadId);
      known = new Map([...known].filter(([thread]) => thread !== threadId));
      update();
    },
    sync: () => {
      const thread = options.thread();
      const threadId = thread?.threadId ?? null;
      if (threadId !== lastThreadId) {
        lastThreadId = threadId;
        // Focus is global but tabs are per thread: a thread switch returns it to the prompt.
        if (options.isFocused()) focusPrompt();
        if (threadId !== null) listThreadTerminals(threadId);
        mergeDiscovered();
      }
      update();
    },
    commands: () => {
      const thread = options.thread();
      const tabs = currentTabs();
      const list: Array<{ title: string; action: string }> = [
        { title: visible() ? "Hide terminal" : "Show terminal", action: "terminal.toggle" },
      ];
      if (thread) list.push({ title: "New terminal", action: "terminal.new" });
      if (tabs && tabs.ids.length > 1) {
        list.push({ title: "Next terminal", action: "terminal.next" });
        list.push({ title: "Previous terminal", action: "terminal.previous" });
      }
      if (visible()) {
        list.push({ title: "Clear terminal", action: "terminal.clear" });
        list.push({ title: "Restart terminal", action: "terminal.restart" });
        list.push({ title: "Close terminal", action: "terminal.close" });
      }
      return list;
    },
    settled: async () => {
      while (inFlight.size > 0) await Promise.all([...inFlight]);
      publishNow();
    },
    dispose: () => {
      unsubscribeMetadata();
      if (renderTimer !== null) clearTimeout(renderTimer);
      for (const pane of panes.values()) pane.dispose();
      panes.clear();
    },
  };
  return controller;
}
