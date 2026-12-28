import type { RGBA } from "@opentui/core";

// The colours a program in the integrated terminal is told when it asks for them (OSC 10 and
// 11), so it can pick ones that read on this background.

/** 8-bit red, green and blue. */
export type Rgb = readonly [red: number, green: number, blue: number];

export interface TerminalColours {
  readonly text: Rgb;
  readonly background: Rgb;
}

/** The user's own terminal, as far as it said: a colour each, or light or dark. */
export interface OuterColours {
  readonly text: Rgb | null;
  readonly background: Rgb | null;
  readonly mode: "light" | "dark" | null;
}

const BLACK: Rgb = [0, 0, 0];
const WHITE: Rgb = [255, 255, 255];

/** A theme's own colour, or null for one it leaves to the user's terminal. */
const themed = (colour: RGBA): Rgb | null => {
  if (colour.intent !== "rgb") return null;
  const [red, green, blue] = colour.toInts();
  return [red, green, blue];
};

/** What the integrated terminal is drawn with, or null when nothing says. */
export function terminalColours(
  theme: { readonly text: RGBA; readonly bg: RGBA },
  outer: OuterColours | null,
): TerminalColours | null {
  const light = outer?.mode === "light";
  const known = outer?.mode != null;
  const text = themed(theme.text) ?? outer?.text ?? (known ? (light ? BLACK : WHITE) : null);
  const background =
    themed(theme.bg) ?? outer?.background ?? (known ? (light ? WHITE : BLACK) : null);
  return text && background ? { text, background } : null;
}

const channel = (value: number) => value.toString(16).padStart(2, "0").repeat(2);

/**
 * The reply to an OSC 10 (text) or 11 (background) query, or "" for anything else. `data`
 * only ever says which colours are asked for: `?;?` after 10 asks for both.
 */
export function colourReply(first: 10 | 11, data: string, colours: TerminalColours | null): string {
  if (colours === null) return "";
  return data
    .split(";", 12 - first)
    .map((ask, index) => {
      if (ask !== "?") return "";
      const code = first + index;
      const colour = code === 10 ? colours.text : colours.background;
      return `\x1b]${code};rgb:${colour.map(channel).join("/")}\x1b\\`;
    })
    .join("");
}

const OUTER_REPLY =
  /\x1b\](10|11);rgb:([0-9a-f]{1,4})\/([0-9a-f]{1,4})\/([0-9a-f]{1,4})(?:\x07|\x1b\\)/gi;
const eightBit = (hex: string) => Math.round((parseInt(hex, 16) / (16 ** hex.length - 1)) * 255);

/** Notes the colours the user's terminal answers the renderer's own queries with. */
export function watchOuterColours() {
  let text: Rgb | null = null;
  let background: Rgb | null = null;
  return {
    /** An input handler for the renderer, which still reads them for its light or dark mode. */
    read: (sequence: string): boolean => {
      for (const [, code, red, green, blue] of sequence.matchAll(OUTER_REPLY)) {
        const colour: Rgb = [eightBit(red!), eightBit(green!), eightBit(blue!)];
        if (code === "10") text = colour;
        else background = colour;
      }
      return false;
    },
    colours: (mode: OuterColours["mode"]): OuterColours => ({ text, background, mode }),
  };
}
