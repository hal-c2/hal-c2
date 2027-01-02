import type {
  ModelSelection,
  OrchestrationThread,
  ProviderInteractionMode,
  RuntimeMode,
} from "@hal-c2/contracts";

import { printable } from "./controlCharacters.ts";
import { SPEED_ICONS } from "./icons.ts";

// Friendly labels for the composer controls (runtime modes and the plan/build
// toggle). Kept in one place so the controls row, the pickers, and the footer all
// read the same names.

export const RUNTIME_MODES: ReadonlyArray<RuntimeMode> = [
  "approval-required",
  "auto-accept-edits",
  "auto",
  "full-access",
];

export interface RuntimeModeMeta {
  readonly label: string;
  readonly description: string;
  readonly glyph: string;
}

export const RUNTIME_MODE_META: Record<RuntimeMode, RuntimeModeMeta> = {
  "approval-required": {
    label: "Supervised",
    description: "Ask before commands and file changes.",
    glyph: "⊘",
  },
  "auto-accept-edits": {
    label: "Auto-accept edits",
    description: "Auto-approve edits, ask before other actions.",
    glyph: "✎",
  },
  auto: {
    label: "Auto",
    description: "An AI reviewer approves routine actions; risky ones still ask.",
    glyph: "✦",
  },
  "full-access": {
    label: "Full access",
    description: "Allow commands and edits without prompts.",
    glyph: "⊙",
  },
};

export function runtimeModeLabel(mode: RuntimeMode): string {
  return RUNTIME_MODE_META[mode]?.label ?? mode;
}

export function interactionModeLabel(mode: ProviderInteractionMode): string {
  return mode === "plan" ? "Plan" : "Build";
}

/** The ids providers give the model option that chooses how hard it reasons. */
export const REASONING_OPTION_IDS: ReadonlySet<string> = new Set([
  "reasoningEffort",
  "effort",
  "reasoning",
  "reasoning_effort",
  // Pi's levels; Claude's own "thinking" is a switch, which has no name to read.
  "thinking",
  // Antigravity's.
  "thinking_level",
]);

type ModelSelectionLike = ModelSelection | null | undefined;

/** The chosen reasoning effort on a model selection, or null. */
export function getReasoningEffort(selection: ModelSelectionLike): string | null {
  const options = selection?.options;
  if (!Array.isArray(options)) return null;
  const match = options.find(
    (option) => REASONING_OPTION_IDS.has(option.id) && typeof option.value === "string",
  );
  return match ? (match.value as string) : null;
}

/** The effort as a card or a row names it ("High"); null for a model that has none. */
export function effortName(selection: ModelSelectionLike): string | null {
  const effort = printable(getReasoningEffort(selection) ?? "");
  if (effort === "xhigh") return "Extra High";
  return effort === "" ? null : effort[0]!.toUpperCase() + effort.slice(1);
}

/** How often the speed's glyph is drawn, by the value of a Codex model's service tier. */
const TIER_BOLTS: Readonly<Record<string, number>> = { fast: 1, priority: 1, ultrafast: 2 };

/** The marker of a selection's speed: a bolt for Fast, two for Ultrafast, "" for the standard one. */
export function speedMarker(selection: ModelSelectionLike): string {
  const options = selection?.options;
  if (!Array.isArray(options)) return "";
  const bolts = options.map(({ id, value }) =>
    id === "fastMode" && value === true
      ? 1
      : id === "serviceTier" && typeof value === "string"
        ? (TIER_BOLTS[value] ?? 0)
        : 0,
  );
  return SPEED_ICONS.fast.glyph.repeat(Math.max(0, ...bolts));
}

export interface ComposerControls {
  readonly interactionMode: ProviderInteractionMode;
  readonly runtimeMode: RuntimeMode;
  readonly model: string | null;
  readonly reasoning: string | null;
}

/** The current composer state to render as chips, derived from the thread. */
export function composerControls(
  detail: OrchestrationThread | null,
  modelSelection: ModelSelectionLike = detail?.modelSelection,
  resolvedReasoning?: string | null,
): ComposerControls {
  return {
    interactionMode: detail?.interactionMode ?? "default",
    runtimeMode: detail?.runtimeMode ?? "full-access",
    model: modelSelection?.model ?? null,
    reasoning: resolvedReasoning ?? getReasoningEffort(modelSelection),
  };
}
