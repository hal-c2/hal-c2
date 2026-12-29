// What a secret card shows besides its field (the MC's secret_requests.ex): the agent's reason,
// the address to sign in at, and that the value stays out of chat.
import { printable } from "../controlCharacters.ts";
import type { UserInputQuestion } from "../userInput.ts";
import type { Palette } from "../theme.ts";
import { type QuestionLines, questionLines } from "./questionLines.ts";
import type { SecretReference } from "./sections/providerInstance.ts";
import { isWebLink } from "./sections/shared.ts";
import { chunk, styled, wrapChunks } from "./styledText.ts";
import { textLine } from "./timelineState.ts";

/** Rows a reason takes: the MC takes 500 characters, a long link among them. */
const REASON_ROWS = 12;
/** Rows an address takes; a longer one is still copied and opened whole. */
const ADDRESS_ROWS = 8;
/** Rows what becomes of the value takes. */
const NOTE_ROWS = 3;
/** Rows of the conversation's pane the rest of the card, and a line of the conversation, take. */
const AROUND_ROWS = 4;

/** Where a secret provider keeps the answer, with the provider's name. */
export interface CardReference extends SecretReference {
  readonly label: string;
}

/** The MC's own card, which also takes a secret provider's reference for an answer. */
export const takesReference = (requestId: string): boolean =>
  requestId.startsWith("runtime-request:secret:");

/** The end of `text`: of a host, the part that says whose it is. */
const clipStart = (text: string, width: number): string => {
  let shown = text;
  while (Bun.stringWidth(shown) > Math.max(1, width - 1)) shown = shown.slice(1);
  return shown === text ? text : `…${shown}`;
};

/**
 * The address a card sends the user to, and the host that opens: what stands before an "@" is
 * no part of it, and a name in another script is in the letters DNS has for it. Null for one
 * that is no web address.
 */
export function signInAddress(
  url: string | undefined,
): { readonly href: string; readonly host: string } | null {
  if (url === undefined || !isWebLink(url) || !URL.canParse(url)) return null;
  const { href, host } = new URL(url);
  return { href, host };
}

export const signInLabel = (host: string, width: number): string =>
  `Open ${clipStart(host, Math.max(8, width - 5))}`;

/**
 * The card's text: the reason, the address once and whole, and what becomes of the value. In a
 * pane of few `rows` the address and the reason are cut short, so the field stays on the screen.
 */
export function secretLines(
  question: UserInputQuestion,
  width: number,
  rtl: boolean,
  palette: Palette,
  rows = Infinity,
): QuestionLines {
  const signIn = signInAddress(question.signInUrl);
  const said = question.question
    .split("\n\n")
    .filter((part) => !signIn || part !== `Sign in at: ${question.signInUrl}`);
  // The last says where the value goes, so a long reason never takes its place.
  const last = said.length > 1 ? said.pop()! : null;
  const note = last === null ? null : questionLines(last, width, rtl, palette, NOTE_ROWS);
  const room = Math.max(2, rows - AROUND_ROWS - (note?.rows ?? 0));
  const reasonIn = (most: number) =>
    questionLines(said.join("\n\n"), width, rtl, palette, Math.min(REASON_ROWS, most));
  if (!signIn) return stacked([reasonIn(room), note]);
  const whole = [chunk(signIn.href, { fg: palette.accent, underline: true, link: signIn.href })];
  const address = wrapChunks(whole, width);
  const half = Math.min(reasonIn(room).rows, Math.ceil(room / 2));
  const most = Math.min(address.length, ADDRESS_ROWS, Math.max(1, room - half));
  const cut = most < address.length;
  if (cut) {
    const [end = []] = wrapChunks(address[most - 1]!, width - 1);
    address.splice(most - 1, Infinity, [...end, chunk("…", { fg: palette.dim })]);
  }
  // One that fits is one link, which its wrapped rows open alike.
  const shown = cut ? address : [whole];
  const lines = shown.map((row) => textLine({ text: styled(...row) }));
  return stacked([reasonIn(room - most), { lines, width, rows: most }, note]);
}

const stacked = (parts: ReadonlyArray<QuestionLines | null>): QuestionLines => {
  const all = parts.filter((part) => part !== null);
  return {
    lines: all.flatMap(({ lines }) => lines),
    width: Math.max(...all.map((part) => part.width)),
    rows: all.reduce((sum, part) => sum + part.rows, 0),
  };
};

export const referenceOnCard = ({ label, reference }: CardReference): string =>
  printable(`from ${label} · ${reference}`);
