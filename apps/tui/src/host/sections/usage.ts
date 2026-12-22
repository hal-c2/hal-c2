import {
  USAGE_CONTRACT_VERSION,
  USAGE_MERGE_COMPATIBLE_SINCE,
  type UsageSource,
  type UsageSourceAccount,
  type UsageSummary,
} from "@hal-c2/contracts";
import { formatTokens, formatUsd } from "@hal-c2/shared/usageFormat";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import {
  USAGE_METRICS,
  USAGE_WINDOWS,
  type UsageView,
  type UsageViewStore,
} from "../usageViewSetting.ts";
import { environmentOf, errorText, plural, type Machine } from "./shared.ts";

const WINDOW_LABELS: Readonly<Record<UsageView["days"], string>> = {
  1: "past 24 hours",
  7: "past 7 days",
  30: "past 30 days",
  90: "past 90 days",
};

/** What an environment's read stands at. */
type Answer =
  | { readonly status: "scanning" }
  | { readonly status: "failed"; readonly message: string }
  | { readonly status: "ready"; readonly summary: UsageSummary };

const PROVIDERS: Record<string, string> = { claude: "Claude", codex: "Codex", grok: "Grok" };

const day = (ms: number, timeZone: string): string =>
  new Intl.DateTimeFormat("en-CA", { timeZone, dateStyle: "short" }).format(new Date(ms));

interface ProviderTotal {
  readonly provider: string;
  readonly label: string;
  /** False for a plugin's source that other sources already count. */
  readonly inTotals: boolean;
  /** What each account the source pools used, most tokens first, as the MC sums them. */
  readonly accounts: readonly UsageSourceAccount[];
  requests: number;
  inputTokens: number;
  outputTokens: number;
  costUsd: number;
  unpricedRecords: number;
}

/** One environment's answer for the totals, and the label its notices name it by. */
export interface UsageContribution {
  readonly id: string;
  readonly label: string;
  readonly summary: UsageSummary;
}

/** What the environments' answers add up to, each transcript directory counted once. */
export interface MergedUsage {
  /** Per provider, the costliest first, then the plugin sources other sources already count. */
  readonly totals: ProviderTotal[];
  /** Records the counted sources could not understand. */
  readonly skippedRecords: number;
  /** `<label>: <directory>` for each source a newer read of another environment counts. */
  readonly duplicates: readonly string[];
}

/** The transcript directory a source read, as the desktop keys it. */
const fingerprintOf = (source: UsageSource): string => {
  const print = source.fingerprint;
  return [print.hostId, print.provider, print.resolvedHomePath, print.volumeId].join(" ");
};

const readAt = (summary: UsageSummary): number => {
  const at = Date.parse(summary.readAt);
  return Number.isNaN(at) ? -Infinity : at;
};

/**
 * The environments' answers merged as the desktop merges them: the newest read
 * (the lower id on a tie) owns each transcript directory, so a directory two
 * environments read counts once, and an environment keeps only the providers
 * whose directories it owns. A provider an answer names no source for is kept.
 */
export function mergeUsage(contributions: readonly UsageContribution[]): MergedUsage {
  const newest = contributions.toSorted(
    (a, b) => readAt(b.summary) - readAt(a.summary) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
  );
  const owners = new Map<string, string>();
  const duplicates: string[] = [];
  for (const contribution of newest) {
    for (const source of contribution.summary.sources) {
      if (source.status === "missing") continue;
      const key = fingerprintOf(source);
      if (owners.has(key)) {
        duplicates.push(`${contribution.label}: ${source.fingerprint.resolvedHomePath}`);
        continue;
      }
      owners.set(key, contribution.id);
    }
  }

  const labels = new Map<string, string>();
  const aside = new Set<string>();
  const accounts = new Map<string, Map<string, UsageSourceAccount>>();
  const totals = new Map<string, ProviderTotal>();
  let skippedRecords = 0;
  for (const contribution of newest) {
    const live = contribution.summary.sources.filter((source) => source.status !== "missing");
    const owned = live.filter((source) => owners.get(fingerprintOf(source)) === contribution.id);
    const counted = new Set(owned.map((source) => source.fingerprint.provider));
    const disowned = new Set(
      live.map((source) => source.fingerprint.provider).filter((id) => !counted.has(id)),
    );
    for (const source of owned) {
      const provider = source.fingerprint.provider;
      skippedRecords += source.malformedRecords ?? 0;
      if (source.label !== undefined && !labels.has(provider)) labels.set(provider, source.label);
      if (source.countsInTotals === false) aside.add(provider);
      const named = accounts.get(provider) ?? new Map<string, UsageSourceAccount>();
      for (const account of source.accounts ?? []) {
        const before = named.get(account.account);
        named.set(
          account.account,
          before === undefined
            ? account
            : {
                account: account.account,
                requests: before.requests + account.requests,
                totalTokens: before.totalTokens + account.totalTokens,
                costUsd: before.costUsd + account.costUsd,
              },
        );
      }
      accounts.set(provider, named);
    }
    for (const bucket of contribution.summary.buckets) {
      if (disowned.has(bucket.provider)) continue;
      const total = totals.get(bucket.provider) ?? {
        provider: bucket.provider,
        label: bucket.provider,
        inTotals: true,
        accounts: [],
        requests: 0,
        inputTokens: 0,
        outputTokens: 0,
        costUsd: 0,
        unpricedRecords: 0,
      };
      total.inputTokens +=
        bucket.totals.uncachedInputTokens +
        bucket.totals.cachedInputTokens +
        bucket.totals.cacheCreationTokens;
      // Reasoning is part of output already.
      total.outputTokens += bucket.totals.outputTokens;
      total.costUsd += bucket.costUsd;
      total.unpricedRecords += bucket.unpricedRecords;
      total.requests += bucket.records;
      totals.set(bucket.provider, total);
    }
  }
  const listed = [...totals.values()].map((total): ProviderTotal => ({
    ...total,
    label: labels.get(total.provider) ?? PROVIDERS[total.provider] ?? total.provider,
    inTotals: !aside.has(total.provider),
    accounts: [...(accounts.get(total.provider)?.values() ?? [])].toSorted(
      (a, b) => b.totalTokens - a.totalTokens,
    ),
  }));
  return {
    totals: listed.toSorted(
      (a, b) => Number(b.inTotals) - Number(a.inTotals) || b.costUsd - a.costUsd,
    ),
    skippedRecords,
    duplicates,
  };
}

/** One summary's buckets added up per provider, as {@link mergeUsage} adds them. */
export const usageByProvider = (summary: UsageSummary): ProviderTotal[] =>
  mergeUsage([{ id: "", label: "", summary }]).totals;

/** The days (and for the past 24 hours the minutes) a read covers, in the user's zone. */
function windowInput(days: UsageView["days"], now: number, timeZone: string) {
  if (days === 1) {
    const until = now - (now % 60_000);
    const since = until - 86_400_000;
    return {
      sinceDay: day(since, timeZone),
      untilDay: day(until, timeZone),
      timeZone,
      resolution: "hour",
      sinceTime: new Date(since).toISOString(),
      untilTime: new Date(until).toISOString(),
    };
  }
  return {
    sinceDay: day(now - (days - 1) * 86_400_000, timeZone),
    untilDay: day(now, timeZone),
    timeZone,
  };
}

/**
 * Whether a summary's figures add up with this client's: older than the
 * contract's range, newer than it, or within. A summary without a numeric
 * version comes from a server older than versioning, as on the desktop.
 */
const fit = (summary: UsageSummary): "older" | "newer" | "ok" => {
  const version = Number(summary.contractVersion);
  if (!Number.isFinite(version) || version < USAGE_MERGE_COMPATIBLE_SINCE) return "older";
  return version > USAGE_CONTRACT_VERSION ? "newer" : "ok";
};

const next = <T>(choices: ReadonlyArray<T>, current: T): T =>
  choices[(choices.indexOf(current) + 1) % choices.length]!;

/**
 * Usage: the tokens the provider CLIs used and what they would have cost at
 * API prices, per provider, as each MC adds them up from the CLIs' own
 * transcripts (`server.getUsageSummary`). The cost is an estimate, not what a
 * subscription bills. The metric and the window (past 24 hours to 90 days)
 * are the user's to choose and are kept on this device. Every machine the MC
 * reaches is read and added up, each answering as it finishes; one machine
 * can be chosen alone.
 */
export function usageSection(host: SectionHost, views: UsageViewStore): SettingsSection {
  let view = views.load();
  let machines: Machine[] = [];
  /** The machine chosen alone; null adds them all up. */
  let scope: string | null = null;
  let answers = new Map<string, Answer>();
  let input: ReturnType<typeof windowInput> | null = null;
  let generation = 0;

  const targets = () =>
    scope === null ? machines : machines.filter((machine) => machine.id === scope);

  const choose = (change: Partial<UsageView>) => {
    const before = view;
    view = { ...view, ...change };
    views.save(view);
    // The metric only changes how the held summaries show; only a new window needs a read.
    if (change.days !== undefined && change.days !== before.days) read();
    else host.refresh();
  };

  /** Reads the window from every machine in scope. A refresh asks for the latest model prices first, as the desktop does. */
  const read = (refresh = false) => {
    const asked = ++generation;
    void host.track(
      host.machines().then((found) => {
        if (asked !== generation) return;
        machines = found;
        // A machine the user chose that has since gone: all of them again.
        if (scope !== null && !found.some((machine) => machine.id === scope)) scope = null;
        const timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
        const asking = windowInput(view.days, host.now(), timeZone);
        input = asking;
        const previous = answers;
        answers = new Map();
        const reads: Promise<unknown>[] = [];
        for (const machine of targets()) {
          if (!machine.online) {
            answers.set(machine.id, { status: "failed", message: "offline" });
            continue;
          }
          // The last numbers stay until the new ones land.
          const before = previous.get(machine.id);
          answers.set(machine.id, before?.status === "ready" ? before : { status: "scanning" });
          const environment = environmentOf(machine);
          const prices = refresh
            ? host.client.mcCall("server.refreshUsageRates", {}, environment).catch(() => undefined)
            : Promise.resolve();
          reads.push(
            prices
              .then(() =>
                host.client.mcCall<UsageSummary>("server.getUsageSummary", asking, environment),
              )
              .then(
                (summary): Answer => ({ status: "ready", summary }),
                (cause: unknown): Answer => ({ status: "failed", message: errorText(cause) }),
              )
              .then((answer) => {
                if (asked !== generation) return;
                answers.set(machine.id, answer);
                host.refresh();
              }),
          );
        }
        host.refresh();
        return Promise.all(reads);
      }),
    );
  };

  return {
    id: "usage",
    machinesChanged: () => read(),
    commands: () => [
      {
        id: "section.usage",
        title: "Open usage",
        keywords: "tokens cost spend totals providers settings",
        action: "section.open",
        payload: { id: "usage" },
      },
    ],
    open: () => {
      view = views.load();
      machines = [];
      scope = null;
      answers = new Map();
      input = null;
      read();
    },
    close: () => {
      generation += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      const several = machines.length > 1;
      items.push({
        kind: "row",
        id: "metric",
        label: "Show",
        value: view.metric === "cost" ? "estimated cost" : "tokens",
        run: () => choose({ metric: next(USAGE_METRICS, view.metric) }),
      });
      items.push({
        kind: "row",
        id: "window",
        label: "Window",
        value: WINDOW_LABELS[view.days],
        run: () => choose({ days: next(USAGE_WINDOWS, view.days) }),
      });
      if (several) {
        items.push({
          kind: "row",
          id: "environment",
          label: "Environment",
          value:
            scope === null
              ? "All environments"
              : (machines.find((machine) => machine.id === scope)?.label ?? scope),
          run: () => {
            const ids: Array<string | null> = [...machines.map((machine) => machine.id), null];
            scope = ids[(ids.indexOf(scope) + 1) % ids.length] ?? null;
            read();
          },
        });
      }
      items.push({ kind: "blank" });

      const chosen = targets();
      const spread = chosen.length > 1;
      const labelOf = (machine: Machine) => machine.label;
      const ready: UsageContribution[] = [];
      for (const machine of chosen) {
        const answer = answers.get(machine.id);
        if (answer === undefined) continue;
        if (answer.status === "failed") {
          items.push({
            kind: "note",
            tone: "error",
            text: spread
              ? `${labelOf(machine)} could not report usage.`
              : `This environment could not report usage. ${answer.message}`,
          });
        } else if (answer.status === "scanning") {
          if (spread) items.push({ kind: "note", text: `${labelOf(machine)} is still scanning.` });
        } else if (fit(answer.summary) === "newer") {
          items.push({
            kind: "note",
            tone: "warning",
            text: `${labelOf(machine)} reports usage in a newer format. Update this app to show it.`,
          });
        } else if (fit(answer.summary) === "older") {
          items.push({
            kind: "note",
            tone: "warning",
            text: `${labelOf(machine)} runs an older server version and is excluded from totals.`,
          });
        } else {
          ready.push({ id: machine.id, label: labelOf(machine), summary: answer.summary });
        }
      }
      const reading = chosen.some((machine) => answers.get(machine.id)?.status === "scanning");
      const failed = chosen.some((machine) => answers.get(machine.id)?.status === "failed");
      if (ready.length === 0) {
        if (reading && (!spread || !failed)) items.push({ kind: "note", text: "Reading usage…" });
      } else {
        const merged = mergeUsage(ready);
        if (merged.duplicates.length > 0)
          items.push({
            kind: "note",
            text: `Counted once across environments sharing a transcript directory: ${merged.duplicates.join(", ")}`,
          });
        if (merged.skippedRecords > 0)
          items.push({
            kind: "note",
            tone: "warning",
            text: `Skipped ${plural(merged.skippedRecords, "session record")} that could not be read.`,
          });
        const by = view.metric === "tokens";
        const tokensOf = (total: ProviderTotal) => total.inputTokens + total.outputTokens;
        const all = merged.totals.toSorted(
          (a, b) =>
            Number(b.inTotals) - Number(a.inTotals) ||
            (by ? tokensOf(b) - tokensOf(a) : b.costUsd - a.costUsd),
        );
        const totals = all.filter((total) => total.inTotals);
        items.push({
          kind: "note",
          text: `${input?.sinceDay ?? ""} to ${input?.untilDay ?? ""} · ${WINDOW_LABELS[view.days]} · estimated at API prices`,
        });
        if (all.length === 0) items.push({ kind: "note", text: "No usage in this window." });
        for (const total of all) {
          items.push({ kind: "blank" });
          items.push({
            kind: "heading",
            text: total.inTotals ? total.label : `${total.label} (not in total)`,
          });
          if (!total.inTotals)
            items.push({ kind: "note", text: plural(total.requests, "request") });
          items.push({
            kind: "note",
            tone: "text",
            text: `${formatTokens(total.inputTokens + total.outputTokens)} tokens · ${formatTokens(total.inputTokens)} in · ${formatTokens(total.outputTokens)} out`,
          });
          items.push({
            kind: "note",
            tone: "text",
            text: [
              `${formatUsd(total.costUsd)} estimated`,
              total.unpricedRecords > 0
                ? `${plural(total.unpricedRecords, "response")} without a known price`
                : null,
            ]
              .filter(Boolean)
              .join(" · "),
          });
          for (const account of total.accounts)
            items.push({
              kind: "note",
              tone: "text",
              text: `  ${account.account} · ${plural(account.requests, "request")} · ${formatTokens(account.totalTokens)} tokens · ${formatUsd(account.costUsd)}`,
            });
        }
        if (totals.length > 1 || all.length > totals.length) {
          items.push({ kind: "blank" });
          items.push({
            kind: "note",
            tone: "text",
            text: by
              ? `Total ${formatTokens(totals.reduce((sum, total) => sum + tokensOf(total), 0))} tokens`
              : `Total ${formatUsd(totals.reduce((sum, total) => sum + total.costUsd, 0))} estimated`,
          });
        }
      }
      items.push({ kind: "blank" });
      items.push({ kind: "row", id: "refresh", label: "Read usage again", run: () => read(true) });
      return { title: "usage", items };
    },
  };
}
