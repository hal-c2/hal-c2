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

/** The card's text: the reason, the address once and whole, and what becomes of the value. */
export function secretLines(
  question: UserInputQuestion,
  width: number,
  rtl: boolean,
  palette: Palette,
): QuestionLines {
  const signIn = signInAddress(question.signInUrl);
  const said = question.question
    .split("\n\n")
    .filter((part) => !signIn || part !== `Sign in at: ${question.signInUrl}`);
  // The last says where the value goes, so a long reason never takes its place.
  const note = said.length > 1 ? said.pop()! : null;
  const parts = [questionLines(said.join("\n\n"), width, rtl, palette, REASON_ROWS)];
  if (signIn) {
    const style = { fg: palette.accent, underline: true, link: signIn.href };
    const whole = [chunk(signIn.href, style)];
    const rows = wrapChunks(whole, width);
    const cut = rows.length > ADDRESS_ROWS;
    const last = cut ? wrapChunks(rows[ADDRESS_ROWS - 1]!, width - 1)[0]! : [];
    const shown = cut
      ? [...rows.slice(0, ADDRESS_ROWS - 1), [...last, chunk("…", { fg: palette.dim })]]
      : [whole];
    parts.push({ lines: shown.map((row) => textLine({ text: styled(...row) })), width });
  }
  if (note !== null) parts.push(questionLines(note, width, rtl, palette));
  return {
    lines: parts.flatMap(({ lines }) => lines),
    width: Math.max(...parts.map((part) => part.width)),
  };
}

export const referenceOnCard = ({ label, reference }: CardReference): string =>
  printable(`from ${label} · ${reference}`);
