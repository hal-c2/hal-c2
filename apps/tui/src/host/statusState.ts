import { clip, oneLine } from "../format.ts";
import { DEFAULT_KEY_NAMES, keyed, keyPair, type KeyNameOf, spelledOut } from "../keymap.ts";
import type { StatusKind } from "../store.ts";
import { statusGlyphColor } from "../theme.ts";

/** What has the keys, and what the thread offers, as the key-hint row reads it. */
export interface TuiStatusRowInput {
  readonly mainWidth: number;
  readonly status: { readonly kind: StatusKind; readonly text: string };
  readonly imagePreview: boolean;
  readonly addingProject: boolean;
  /** A question set aside, with the key that reopens it (threadView.ts), or null. */
  readonly questionBanner: string | null;
  /** The selected thread's terminal drawer is open. */
  readonly terminalOpen: boolean;
  /** The thread's own keys: with a plan, with approvals. */
  readonly threadHints: readonly string[];
  readonly sourceControlOpen: boolean;
  readonly working: boolean;
  readonly draft: boolean;
  /** The connection was lost and is being retried. */
  readonly reconnecting: boolean;
  /** The error the user has not acknowledged yet (statusLog.ts), or null. */
  readonly pinnedError: string | null;
  /** The keys as they are bound now; a command without one is not promised one. */
  readonly keyName?: KeyNameOf;
  /** Whether a key opens the palette in the active keymap layer (host.ts). */
  readonly paletteAvailable?: boolean;
}

/**
 * Published under `statusRow`: the main column's bottom row, as StatusLine.qml
 * draws it. `hint` (dim) is cut to leave `label` (the status glyph and
 * message, in the status colour) its room of up to 32 cells. While an error is
 * pinned and a newer message has come after it, `pinned` carries the error
 * (glyph included) ahead of `label`, and the two share up to half the row. Otherwise
 * `pinned` is empty and the error, if any, is `label` itself.
 */
export interface TuiStatusRowState {
  readonly hint: string;
  readonly label: string;
  readonly kind: StatusKind;
  readonly pinned: string;
  /** An error is pinned: a plugin's replacing contribution leaves the status in place. */
  readonly errorPinned: boolean;
}

/** The glue between a pinned error and the message that came after it. */
const PINNED_SEPARATOR = " · ";
/** How a pinned error says it is waiting to be dismissed, so it does not read as a stuck line. */
const dismissHint = (paletteKey: string) => `click error or ${paletteKey} to dismiss`;
/** Where no key opens the palette (terminal drawer, image preview), only the click is promised. */
const DISMISS_HINT_CLICK_ONLY = "click error to dismiss";

export function buildStatusRow(input: TuiStatusRowInput): TuiStatusRowState {
  const keyName = input.keyName ?? DEFAULT_KEY_NAMES;
  // This row has no room for a leader sequence here: an unbound palette is not offered.
  const paletteKey = keyName("palette.open", "compose", true);
  const threads = keyPair(keyName("thread.previous"), keyName("thread.next"));
  const size = keyPair(keyName("composer.grow"), keyName("composer.shrink"));
  const stop = keyName("composer.escape");
  const quit = keyed(keyName("quit"), "quit");
  const composeHint = [
    ...keyed(threads, "threads"),
    ...keyed(keyName("composer.submit"), "send"),
    ...keyed(keyName("composer.editor.open"), "editor"),
    ...keyed(size, "size"),
    ...keyed(keyName("thread.new"), "new"),
    ...keyed(keyName("terminal.toggle"), "term"),
    ...(input.draft ? [] : input.threadHints),
    ...keyed(paletteKey, "commands"),
    ...keyed(keyName("sidebar.filter.focus"), "find"),
    ...keyed(keyName("rightPanel.toggle"), `panel ${input.sourceControlOpen ? "▾" : "▸"}`),
    ...(input.working ? keyed(stop, "stop") : input.draft ? keyed(stop, "clear") : []),
    ...quit,
  ].join(" · ");
  const terminalSize = keyPair(
    keyName("terminal.grow", "terminal"),
    keyName("terminal.shrink", "terminal"),
  );
  const image = keyName("image.close", "imagePreview");
  const hint = input.imagePreview
    ? [
        "image preview",
        image === null ? "click to close" : `${image} or click to close`,
        ...keyed(keyName("quit", "imagePreview"), "quit"),
      ].join(" · ")
    : input.addingProject
      ? [
          ...keyed(
            keyPair(
              keyName("project.add.previous", "project"),
              keyName("project.add.next", "project"),
            ),
            "navigate",
          ),
          ...keyed(keyName("project.add.activate", "project"), "select"),
          // Spelled out: this row has the room.
          ...keyed(spelledOut(keyName("project.add.action", "project")), "action"),
          ...keyed(keyName("project.add.back", "project"), "back"),
          ...keyed(keyName("quit", "project"), "quit"),
        ].join(" · ")
      : !input.draft && input.questionBanner !== null
        ? [input.questionBanner, ...quit].join(" · ")
        : input.terminalOpen
          ? [
              ...keyed(keyName("terminal.focus.toggle", "terminal"), "prompt"),
              ...keyed(keyName("terminal.toggle", "terminal"), "close term"),
              ...keyed(terminalSize, "size term"),
              "keys → shell",
            ].join(" · ")
          : composeHint;
  const statusLabel = `${statusGlyphColor(input.status.kind).glyph} ${oneLine(input.status.text)}`;
  const beside =
    input.pinnedError !== null &&
    !(input.status.kind === "error" && input.status.text === input.pinnedError);
  const pinnedLabel = beside
    ? `${statusGlyphColor("error").glyph} ${oneLine(input.pinnedError!)}`
    : "";
  // A pinned error announces how to dismiss it at the head of the hints, which
  // `clip` keeps, instead of widening the status budget the layout promises.
  // The key half is only promised where the compose hint is in effect: the
  // terminal drawer and image preview do not open the palette.
  const composeInEffect =
    (input.paletteAvailable ?? true) &&
    !input.imagePreview &&
    !input.addingProject &&
    !(!input.draft && input.questionBanner !== null) &&
    !input.terminalOpen;
  const hintWithDismiss = [
    // Ahead of the rest, as the one key that matters while nothing else gets through.
    ...(composeInEffect && input.reconnecting
      ? keyed(keyName("connection.retry"), "retry now")
      : []),
    ...(input.pinnedError !== null
      ? [composeInEffect && paletteKey !== null ? dismissHint(paletteKey) : DISMISS_HINT_CLICK_ONLY]
      : []),
    hint,
  ].join(" · ");
  const room = Math.max(0, input.mainWidth - 2);
  // Widths are terminal cells, as `clip` counts them: a wide character takes two.
  const statusCells = Bun.stringWidth(statusLabel);
  const pinnedCells = Bun.stringWidth(pinnedLabel);
  // Beside an error the two share what they need, and never more than half the row.
  const besideNeed = pinnedCells + PINNED_SEPARATOR.length + statusCells;
  const statusWidth = beside
    ? Math.min(room, Math.floor(input.mainWidth / 2), besideNeed)
    : Math.min(room, Math.max(8, Math.min(32, statusCells)));
  const hintWidth = Math.max(0, room - statusWidth);
  if (!beside) {
    return {
      hint: clip(hintWithDismiss, hintWidth),
      label: clip(statusLabel, statusWidth),
      kind: input.status.kind,
      pinned: "",
      errorPinned: input.pinnedError !== null,
    };
  }
  // The newer message keeps what it needs up to a third of the shared width, or more
  // when the error is short enough to leave it room; the error takes the rest.
  const labelWidth = Math.min(
    statusCells,
    Math.max(Math.floor(statusWidth / 3), statusWidth - PINNED_SEPARATOR.length - pinnedCells),
  );
  const pinnedWidth = Math.max(0, statusWidth - PINNED_SEPARATOR.length - labelWidth);
  return {
    hint: clip(hintWithDismiss, hintWidth),
    pinned: pinnedWidth > 0 ? clip(pinnedLabel, pinnedWidth) + PINNED_SEPARATOR : "",
    label: clip(statusLabel, labelWidth),
    kind: input.status.kind,
    errorPinned: true,
  };
}
