import type { ServerProvider } from "@hal-c2/contracts";

import { providerReady, type ModelOption } from "./models.ts";

// A model named in a message (upstream #31207): `model:<instance>/<slug>`, plain text the
// agent reads. It names a model to use; the thread keeps running on its own. Pure.

export interface ModelMention {
  /** As the message holds it. */
  readonly token: string;
  readonly name: string;
  readonly provider: string;
  /** The provider's mark, one cell wide. */
  readonly icon: string;
}

const ICONS: Readonly<Record<string, string>> = {
  claudeAgent: "✻",
  codex: "⬡",
  cursor: "◧",
  grok: "⊘",
  opencode: "▣",
  antigravity: "▲",
};

/** The models that can be named: those a ready provider runs. */
export function modelMentions(
  options: ReadonlyArray<ModelOption>,
  providers: ReadonlyArray<ServerProvider>,
): ReadonlyArray<ModelMention> {
  const ready = new Map(
    providers.filter(providerReady).map((provider) => [provider.instanceId, provider]),
  );
  return options.flatMap((option) => {
    const provider = ready.get(option.instanceId);
    if (!provider) return [];
    return [
      {
        token: `model:${option.instanceId}/${option.model}`,
        name: option.buttonLabel ?? option.label,
        provider: option.providerLabel,
        icon: ICONS[provider.driver] ?? "◇",
      },
    ];
  });
}

const words = (text: string) =>
  text
    .toLowerCase()
    .split(/[\s\-_/:]+/)
    .filter(Boolean);

/**
 * The models a search names: each word typed, of two characters or more, starts a word of
 * the model's or its provider's name. A shorter search is for files alone.
 */
export function matchModels(
  mentions: ReadonlyArray<ModelMention>,
  query: string,
): ReadonlyArray<ModelMention> {
  const typed = words(query);
  if (typed.length === 0 || typed.some((word) => word.length < 2)) return [];
  return mentions.filter(({ name, provider, token }) => {
    const named = words(`${name} ${provider} ${token.slice("model:".length)}`);
    return typed.every((word) => named.some((candidate) => candidate.startsWith(word)));
  });
}

/** Finds the model a message names from `at` on: the longest that ends there. */
export type FindModel = (text: string, at: number) => ModelMention | null;

export function modelFinder(mentions: ReadonlyArray<ModelMention>): FindModel {
  const longestFirst = [...mentions].sort((a, b) => b.token.length - a.token.length);
  return (text, at) =>
    longestFirst.find(
      ({ token }) =>
        text.startsWith(token, at) &&
        // What runs on is another name: `claude-opus-5` in `claude-opus-5-5`.
        !/^(?:[\p{L}\p{N}_/[-]|[.:@][\p{L}\p{N}])/u.test(text.slice(at + token.length)),
    ) ?? null;
}

/** The models `text` names, in order, each once. */
export function modelsIn(text: string, find: FindModel): ReadonlyArray<ModelMention> {
  const found = [...text.matchAll(/(?<=^|[\s(])model:/g)].flatMap(({ index }) => {
    const mention = find(text, index);
    return mention ? [mention] : [];
  });
  return [...new Map(found.map((mention) => [mention.token, mention])).values()];
}
