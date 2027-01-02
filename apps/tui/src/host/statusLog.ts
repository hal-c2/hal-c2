import type { PropertyMap } from "opentui-qml";

import type { ExplainedRefusal } from "@hal-c2/client-runtime/operations";

import { oneLine, plainLines } from "../format.ts";
import type { StatusKind } from "../store.ts";
import type { PaletteCommand } from "./paletteState.ts";
import type { PickRequest } from "./composerState.ts";

/** An error the status line showed, as the history lists it. */
export interface StatusErrorEntry {
  readonly text: string;
  /** What the MC said in full of a call it refused; the history shows it in place of `text`. */
  readonly explained?: string;
  /** ISO time it was raised. */
  readonly at: string;
}

/** Published under `statusError` as `TuiStatusErrorState | null`: the error the user has not acknowledged, or null. */
export interface TuiStatusErrorState {
  readonly text: string;
}

/** Errors kept for the history; older ones drop off. */
export const STATUS_HISTORY_LIMIT = 50;

/**
 * The status line holds one message and anything may replace it, so an error
 * would be gone before it was read. This keeps the latest error pinned until
 * the user acknowledges it (`status.dismiss`: clicking it, the palette, or
 * opening the history) or a newer error replaces it, and keeps the last
 * `STATUS_HISTORY_LIMIT` errors for the palette's "Show status history", which
 * shows the highlighted one whole under the list (the line and the list both cut
 * a long one) and copies the one chosen. A refusal the MC explains (`explain`) is
 * listed with the explanation, wherever its message was shown.
 * Messages that follow an error show beside it (statusState.ts).
 */
export function createStatusLog(ctx: {
  readonly state: PropertyMap;
  readonly now: () => string;
  /** Takes the status line back to its resting message when the pinned error is still the current one. */
  readonly clearCurrent: (errorText: string) => void;
  readonly pick: (request: PickRequest) => void;
  /** Put text on the system clipboard; false when the terminal cannot. */
  readonly copy: (text: string) => boolean;
  /** Sets the status line to an error, which comes back through `note`. */
  readonly fail: (text: string) => void;
  /** Sets the status line (never an error: that would pin). */
  readonly say: (text: string, kind: "info" | "success" | "warning") => void;
  /** A message as it may be read now: it may name a thread the user hides (`sayable`). */
  readonly sayable: (text: string) => string;
}) {
  let pinned: string | null = null;
  /** What the last try of an action failed with, by its key (`attempt`). */
  const failures = new Map<string, string>();
  const history: StatusErrorEntry[] = [];
  const keep = (text: string, explained?: string) => {
    history.unshift({ text, at: ctx.now(), ...(explained === undefined ? {} : { explained }) });
    history.length = Math.min(history.length, STATUS_HISTORY_LIMIT);
  };
  /** The refusal the MC explained last, until an error shows its message. */
  let unshown: (ExplainedRefusal & { readonly entry: StatusErrorEntry | null }) | null = null;
  ctx.state.set("statusError", null);

  const publish = () =>
    ctx.state.set(
      "statusError",
      pinned === null ? null : ({ text: ctx.sayable(pinned) } satisfies TuiStatusErrorState),
    );

  const dismiss = (): boolean => {
    if (pinned === null) return false;
    const text = pinned;
    pinned = null;
    publish();
    ctx.clearCurrent(text);
    return true;
  };

  const withdraw = (text: string) => {
    if (pinned === text) dismiss();
  };

  return {
    /** Every status the store reports, in order; only errors are kept. */
    note: (status: { readonly kind: StatusKind; readonly text: string }) => {
      if (status.kind !== "error" || status.text === pinned) return;
      pinned = status.text;
      // One entry per distinct consecutive error: re-raising the head error
      // after a dismissal re-pins it without evicting older distinct errors.
      if (unshown !== null && status.text.includes(unshown.message)) {
        const { message, explanation, entry } = unshown;
        unshown = null;
        // The line says what failed too, so it takes the place of the refusal alone.
        if (history[0] === entry) history.shift();
        const explained = status.text.replace(message, () => explanation);
        if (history[0]?.text !== status.text || history[0].explained !== explained) {
          keep(status.text, explained);
        }
      } else if (history[0]?.text !== status.text) keep(status.text);
      publish();
    },
    /** The MC refused a call and said why in full: told before anything shows the refusal. */
    explain: (refusal: ExplainedRefusal) => {
      const message = plainLines(refusal.message);
      const explanation = plainLines(refusal.explanation);
      // Listed even if the message is shown elsewhere than on the status line.
      const listed = history[0]?.explained?.includes(explanation) === true;
      if (!listed) keep(message, explanation);
      unshown = { message, explanation, entry: listed ? null : history[0]! };
    },
    /** Other threads may be named now: the pinned error is said as it may be. */
    namesChanged: publish,
    /** The error no longer holds: it is unpinned if it still is, and stays in the history. */
    withdraw,
    /**
     * A try of the action `key` names: takes back the error its last one left, and returns
     * how to say what this one fails with.
     */
    attempt: (key: string): ((text: string) => void) => {
      const last = failures.get(key);
      failures.delete(key);
      if (last !== undefined) withdraw(last);
      return (text) => {
        failures.set(key, text);
        ctx.fail(text);
      };
    },
    commands: (): PaletteCommand[] => [
      ...(pinned === null
        ? []
        : [
            {
              id: "status.dismiss",
              title: "Dismiss the status error",
              keywords: "acknowledge clear failure message",
              action: "status.dismiss",
            },
          ]),
      // Nothing to list until the first error: an empty picker is a dead end.
      ...(history.length === 0
        ? []
        : [
            {
              id: "status.history",
              title: "Show status history",
              keywords: "errors failures messages log",
              action: "status.history",
            },
          ]),
    ],
    dispatch: (action: string): boolean => {
      if (action === "status.dismiss") {
        dismiss();
        return true;
      }
      if (action !== "status.history") return false;
      // Direct callers (shells, plugins) skip the palette's gating: an empty
      // history is a dead-end picker, so this stays a known no-op.
      if (history.length === 0) return true;
      // Opening the history is reading the error.
      dismiss();
      // The list as the picker showed it: errors arriving while it is open must not shift its values.
      const shown = history.slice();
      ctx.pick({
        title: "Status history",
        options: shown.map((entry, index) => ({
          label: oneLine(ctx.sayable(entry.text)),
          detail: ctx.sayable(entry.explained ?? entry.text),
          description: new Date(entry.at).toLocaleTimeString(),
          value: String(index),
        })),
        onChoose: (value) => {
          const entry = shown[Number(value)];
          if (!entry) return;
          if (ctx.copy(ctx.sayable(entry.explained ?? entry.text)))
            ctx.say("Error copied to clipboard.", "success");
          else ctx.say("Clipboard unavailable here.", "warning");
        },
      });
      return true;
    },
  };
}
