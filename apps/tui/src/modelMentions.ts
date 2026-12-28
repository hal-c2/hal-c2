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

/** How a named model reads: its provider's mark and its name. */
export const modelChip = ({ icon, name }: ModelMention): string => `${icon} ${name}`;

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

/** What may be a model's reference, by its shape; only one that is on offer is shown as one. */
export const MODEL_REFERENCE = /(?<=^|[\s("'])model:[\w.-]+\/(?:[\w.:/@+-]*\w)(?:\[[\w.-]+\])?/u;

/** The models `text` names, in order, each once. */
export function modelsIn(
  text: string,
  named: ReadonlyMap<string, ModelMention>,
): ReadonlyArray<ModelMention> {
  const tokens = text.match(new RegExp(MODEL_REFERENCE, "gu")) ?? [];
  return [...new Set(tokens)].flatMap((token) => named.get(token) ?? []);
}
