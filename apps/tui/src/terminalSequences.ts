// Terminal output cut into pieces: where its control sequences end, read the way xterm's
// parser reads them (an introducer starts a new sequence wherever it stands).

/** The most of an unfinished sequence that is kept waiting for its end. */
const MAX_HELD = 4096;

const isIntroducer = (code: number) =>
  code === 0x1b ||
  code === 0x90 ||
  code === 0x98 ||
  code === 0x9b ||
  (code >= 0x9d && code <= 0x9f);

/** The last introducer before `end`, or -1. */
function lastIntroducer(text: string, end: number): number {
  for (let at = end - 1; at >= 0; at -= 1) if (isIntroducer(text.charCodeAt(at))) return at;
  return -1;
}

const matchAt = (pattern: RegExp, text: string, at: number) => {
  pattern.lastIndex = at;
  return pattern.exec(text);
};

// What ends or breaks off each kind of sequence, looked for past its introducer. An
// introducer starts the next one, so it is not part of this one.
const STRING_END = /[\x18\x1a\x1b\x80-\x9f]/g;
const OSC_END = /[\x07\x18\x1a\x1b\x80-\x9f]/g;
const CSI_END = /[\x18\x1a\x1b\x40-\x7e\x80-\uffff]/g;
const ESCAPE_END = /[\x18\x1a\x1b\x30-\x7e\x80-\uffff]/g;

/** Where the sequence introduced at `start` ends, or -1 when `text` ends first. */
function sequenceEnd(text: string, start: number): number {
  const introducer = text.charCodeAt(start);
  const next = introducer === 0x1b ? text[start + 1] : undefined;
  const kind = introducer === 0x1b ? next : String.fromCharCode(introducer - 0x40);
  const body = introducer === 0x1b ? start + 2 : start + 1;
  if (kind === undefined) return -1;
  const pattern =
    kind === "["
      ? CSI_END
      : kind === "]"
        ? OSC_END
        : kind === "P" || kind === "X" || kind === "^" || kind === "_"
          ? STRING_END
          : null;
  const end = pattern ? matchAt(pattern, text, body) : matchAt(ESCAPE_END, text, start + 1);
  if (end === null) return -1;
  const code = text.charCodeAt(end.index);
  // Text past ASCII breaks a CSI off and is printed.
  return isIntroducer(code) || code >= 0xa0 ? end.index : end.index + 1;
}

/** Terminal text split before a sequence it leaves unfinished: `[whole, unfinished]`. */
export function splitUnfinished(text: string): readonly [string, string] {
  const start = lastIntroducer(text, text.length);
  // One too long to wait for goes on as it is.
  if (start < 0 || text.length - start > MAX_HELD || sequenceEnd(text, start) >= 0) {
    return [text, ""];
  }
  return [text.slice(0, start), text.slice(start)];
}

/**
 * The newest `limit` characters of a terminal's history, from a point outside any control
 * sequence: the rest of a window title cut in two would be printed as text.
 */
export function trimHistory(history: string, limit: number): string {
  const cut = history.length - limit;
  if (cut <= 0) return history;
  const start = lastIntroducer(history, cut);
  const end = start < 0 ? cut : sequenceEnd(history, start);
  // Still inside the sequence when the history ends: its start takes what comes next.
  if (end < 0) return history.slice(start, start + 2);
  const from = Math.max(cut, end);
  const low = history.charCodeAt(from);
  return history.slice(low >= 0xdc00 && low <= 0xdfff ? from + 1 : from);
}

const BROKEN_OFF =
  /(?:(?:\x1b\[|\x9b)[\x00-\x17\x19\x1c-\x3f]*|\x1b[\x20-\x2f]*)(?=[\u00a0-\uffff])/g;

/**
 * Cancels a sequence that text past ASCII breaks off, before that text: xterm swallows the
 * first character otherwise, and the MC keeps it. For text `splitUnfinished` calls whole.
 */
export const cancelBrokenOff = (text: string): string => text.replace(BROKEN_OFF, "$&\x18");
