// The skills a typed answer names ("$name"): plain text the agent reads, shown as chips. Pure.

/** What may name a skill, by its shape; only one on offer is shown as one. */
const NAMED = /(?<=^|\s)\$(\S*[\p{L}\p{N}_-])/gu;

/** The skills `text` names, in order, each once. */
export const skillsIn = (text: string, offered: (name: string) => boolean): string[] => [
  ...new Set([...text.matchAll(NAMED)].map(([, name]) => name!).filter(offered)),
];

/** `text` without the skill, wherever it names it. */
export const withoutSkill = (text: string, skill: string): string =>
  text.replace(new RegExp(`${NAMED.source} ?`, "gu"), (named, name: string) =>
    name === skill ? "" : named,
  );
