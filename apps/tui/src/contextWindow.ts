import type { OrchestrationThreadActivity } from "@hal-c2/contracts";

// The context-window usage meter — a trimmed port of the web client's
// lib/contextWindow.deriveLatestContextWindowSnapshot. The provider emits
// `context-window.updated` activities carrying token usage; we surface the most
// recent one as a compact header meter (those activities are otherwise hidden
// from the work log).

export interface ContextWindowSnapshot {
  readonly usedTokens: number;
  readonly maxTokens: number | null;
  readonly remainingTokens: number | null;
  /** 0–100, or null when the max isn't known. */
  readonly usedPercentage: number | null;
  /** Where the provider compacts on its own, when that is before the window's end. */
  readonly autoCompactThreshold: number | null;
  /** What the latest run processed, when the provider counted it (Cursor's ACP usage). */
  readonly totals: { input: number; cached: number; output: number } | null;
}

function asFiniteNumber(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

/** Most recent context-window usage from the activity stream, or null. */
export function deriveContextWindow(
  activities: ReadonlyArray<OrchestrationThreadActivity>,
): ContextWindowSnapshot | null {
  for (let index = activities.length - 1; index >= 0; index -= 1) {
    const activity = activities[index];
    if (!activity || activity.kind !== "context-window.updated") continue;
    const payload =
      activity.payload && typeof activity.payload === "object"
        ? (activity.payload as Record<string, unknown>)
        : null;
    const usedTokens = asFiniteNumber(payload?.usedTokens);
    if (usedTokens === null || usedTokens < 0) continue;
    const maxTokens = asFiniteNumber(payload?.maxTokens);
    const usedPercentage =
      maxTokens !== null && maxTokens > 0 ? Math.min(100, (usedTokens / maxTokens) * 100) : null;
    const remainingTokens =
      maxTokens !== null ? Math.max(0, Math.round(maxTokens - usedTokens)) : null;
    const threshold = asFiniteNumber(payload?.autoCompactThreshold);
    // A threshold at or past the window's end is no compaction point; with no known
    // window there is nothing to compare it against, so it stands.
    const autoCompactThreshold =
      threshold !== null && threshold > 0 && (maxTokens === null || threshold < maxTokens)
        ? threshold
        : null;
    const input = asFiniteNumber(payload?.inputTokens);
    const output = asFiniteNumber(payload?.outputTokens);
    const totals =
      input === null && output === null
        ? null
        : {
            input: input ?? 0,
            cached: asFiniteNumber(payload?.cachedInputTokens) ?? 0,
            output: output ?? 0,
          };
    return {
      usedTokens,
      maxTokens,
      remainingTokens,
      usedPercentage,
      autoCompactThreshold,
      totals,
    };
  }
  return null;
}

/** Compact token count: 940 · 8.5k · 144k · 1.2m. */
export function formatTokens(value: number | null): string {
  if (value === null || !Number.isFinite(value)) return "0";
  if (value < 1_000) return `${Math.round(value)}`;
  if (value < 10_000) return `${(value / 1_000).toFixed(1).replace(/\.0$/, "")}k`;
  // Counts just under a million round up to 1000k; they read as a million.
  if (value < 999_500) return `${Math.round(value / 1_000)}k`;
  return `${(value / 1_000_000).toFixed(1).replace(/\.0$/, "")}m`;
}

/** An N-cell bar like ▓▓▓▓▓▓▓░░░ for a 0–100 percentage. */
export function meterBar(percentage: number | null, cells = 10): string {
  if (percentage === null) return "░".repeat(cells);
  const filled = Math.max(0, Math.min(cells, Math.round((percentage / 100) * cells)));
  return "▓".repeat(filled) + "░".repeat(cells - filled);
}

/**
 * "▓▓▓░░ 72% · 144k/200k" or "144k used" when the max is unknown, then
 * " · compacts ~617k" where the provider says it compacts before the end, then the
 * run's " · in … · cached … · out …" totals when the provider counted them.
 */
export function formatContextWindow(snapshot: ContextWindowSnapshot): string {
  const fill = formatFill(snapshot);
  const totals = snapshot.totals;
  return totals === null
    ? fill
    : `${fill} · in ${formatTokens(totals.input)} · cached ${formatTokens(totals.cached)} · out ${formatTokens(totals.output)}`;
}

function formatFill(snapshot: ContextWindowSnapshot): string {
  const compacts =
    snapshot.autoCompactThreshold === null
      ? ""
      : ` · compacts ~${formatTokens(snapshot.autoCompactThreshold)}`;
  if (snapshot.maxTokens === null || snapshot.usedPercentage === null) {
    return `${formatTokens(snapshot.usedTokens)} used${compacts}`;
  }
  const percent = Math.round(snapshot.usedPercentage);
  return `${meterBar(snapshot.usedPercentage, 8)} ${percent}% · ${formatTokens(snapshot.usedTokens)}/${formatTokens(snapshot.maxTokens)}${compacts}`;
}
