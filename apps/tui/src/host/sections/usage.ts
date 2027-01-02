import {
  PROVIDER_DISPLAY_NAMES,
  USAGE_CONTRACT_VERSION,
  USAGE_MERGE_COMPATIBLE_SINCE,
  type UsageBucket,
  type UsageSource,
  type UsageSourceAccount,
  type UsageSummary,
} from "@hal-c2/contracts";
import {
  formatDateTimeShort,
  formatPercent,
  formatTokens,
  formatUsd,
} from "@hal-c2/shared/usageFormat";

import { printable } from "../../controlCharacters.ts";
import type {
  SectionHost,
  SectionItem,
  SectionPage,
  SettingsSection,
} from "../settingsSections.ts";
import {
  USAGE_METRICS,
  USAGE_WINDOWS,
  type UsageView,
  type UsageViewStore,
} from "../usageViewSetting.ts";
import { environmentOf, errorText, plural, type Machine } from "./shared.ts";
import { bars, usageSteps } from "./usageBars.ts";
import { NOT_SPLIT, partTexts, splitCost } from "./usageCosts.ts";
import { createPriceEditor } from "./usagePrices.ts";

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

/** One window's answers by machine: figures of different windows are never added up. */
interface Period {
  readonly days: UsageView["days"];
  readonly input: ReturnType<typeof windowInput>;
  readonly answers: Map<string, Answer>;
}

/** The id usage counts a provider's driver under. */
export const usageProviderOf = (driver: string): string =>
  driver === "claudeAgent" ? "claude" : driver;

const PROVIDERS: ReadonlyMap<string, string> = new Map(
  Object.entries(PROVIDER_DISPLAY_NAMES).map(([driver, name]) => [
    usageProviderOf(driver),
    name ?? driver,
  ]),
);

/** The view with a provider hidden from usage, or shown again. */
export const toggleProvider = (view: UsageView, provider: string): UsageView => {
  const hidden = view.hidden ?? [];
  return {
    ...view,
    hidden: hidden.includes(provider)
      ? hidden.filter((id) => id !== provider)
      : [...hidden, provider],
  };
};

const day = (ms: number, timeZone: string): string =>
  new Intl.DateTimeFormat("en-CA", { timeZone, dateStyle: "short" }).format(new Date(ms));

/** What a model used; `costUsd` is what its tokens but the `unpricedTokens` cost. */
interface ModelTotal {
  tokens: number;
  costUsd: number;
  unpriced: boolean;
  unpricedTokens: number;
  /** What it is added up from. */
  readonly buckets: UsageBucket[];
}

interface ProviderTotal {
  readonly provider: string;
  readonly label: string;
  /** False for a plugin's source that other sources already count. */
  readonly inTotals: boolean;
  /** What each account the source pools used, most tokens first, as the MC sums them. */
  readonly accounts: readonly UsageSourceAccount[];
  readonly models: Map<string, ModelTotal>;
  /** Whether a source of it is still being read again: its figures are the last saved ones. */
  readonly refreshing: boolean;
  readonly sessions: number;
  requests: number;
  inputTokens: number;
  outputTokens: number;
  costUsd: number;
  unpricedRecords: number;
  /** The tokens `costUsd` leaves out because their model has no known price. */
  unpricedTokens: number;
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
  /** Every provider with usage by name, the hidden ones too. */
  readonly providers: ReadonlyArray<{ readonly id: string; readonly label: string }>;
  /** Whether usage of a provider this app does not know was left out. */
  readonly leftOut: boolean;
  /** What `totals` adds up, but for the plugin sources other sources already count. */
  readonly counted: readonly UsageBucket[];
}

const tokensIn = ({ totals }: UsageBucket): number =>
  totals.uncachedInputTokens + totals.cachedInputTokens + totals.cacheCreationTokens;

/** A bucket's tokens without a price; an older server gives only its count of records. */
const unpricedTokensOf = (bucket: UsageBucket): number =>
  bucket.unpricedTokens ??
  (bucket.records > 0
    ? ((tokensIn(bucket) + bucket.totals.outputTokens) * bucket.unpricedRecords) / bucket.records
    : 0);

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
 * The `hidden` providers, and those this app does not know and no plugin names,
 * are taken out before anything is added up.
 */
export function mergeUsage(
  contributions: readonly UsageContribution[],
  hidden: readonly string[] = [],
): MergedUsage {
  const sorted = contributions.toSorted(
    (a, b) => readAt(b.summary) - readAt(a.summary) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
  );
  const labels = new Map(PROVIDERS);
  for (const source of sorted.toReversed().flatMap(({ summary }) => summary.sources))
    if (source.label !== undefined) labels.set(source.fingerprint.provider, source.label);
  const used = new Set(
    sorted.flatMap(({ summary }) => summary.buckets.map((bucket) => bucket.provider)),
  );
  const counts = (provider: string) => labels.has(provider) && !hidden.includes(provider);
  const newest = sorted.map((contribution) => ({
    ...contribution,
    summary: {
      ...contribution.summary,
      sources: contribution.summary.sources.filter((each) => counts(each.fingerprint.provider)),
      buckets: contribution.summary.buckets.filter((each) => counts(each.provider)),
    },
  }));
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

  const aside = new Set<string>();
  const refreshing = new Set<string>();
  const sessions = new Map<string, number>();
  const added: UsageBucket[] = [];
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
      sessions.set(provider, (sessions.get(provider) ?? 0) + (source.distinctSessions ?? 0));
      if (source.refreshing) refreshing.add(provider);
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
        models: new Map(),
        refreshing: false,
        sessions: 0,
        requests: 0,
        inputTokens: 0,
        outputTokens: 0,
        costUsd: 0,
        unpricedRecords: 0,
        unpricedTokens: 0,
      };
      added.push(bucket);
      const model = total.models.get(bucket.model) ?? {
        tokens: 0,
        costUsd: 0,
        unpriced: true,
        unpricedTokens: 0,
        buckets: [],
      };
      model.buckets.push(bucket);
      model.tokens += tokensIn(bucket) + bucket.totals.outputTokens;
      model.costUsd += bucket.costUsd;
      model.unpriced &&= bucket.unpricedRecords >= bucket.records;
      model.unpricedTokens += unpricedTokensOf(bucket);
      total.models.set(bucket.model, model);
      total.inputTokens += tokensIn(bucket);
      // Reasoning is part of output already.
      total.outputTokens += bucket.totals.outputTokens;
      total.costUsd += bucket.costUsd;
      total.unpricedRecords += bucket.unpricedRecords;
      total.unpricedTokens += unpricedTokensOf(bucket);
      total.requests += bucket.records;
      totals.set(bucket.provider, total);
    }
  }
  const listed = [...totals.values()].map((total): ProviderTotal => ({
    ...total,
    label: labels.get(total.provider) ?? total.provider,
    inTotals: !aside.has(total.provider),
    refreshing: refreshing.has(total.provider),
    sessions: sessions.get(total.provider) ?? 0,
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
    providers: [...used]
      .flatMap((id) => (labels.has(id) ? [{ id, label: labels.get(id)! }] : []))
      .toSorted((a, b) => a.label.localeCompare(b.label)),
    leftOut: [...used].some((id) => !labels.has(id)),
    counted: added.filter((bucket) => !aside.has(bucket.provider)),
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

/** What `buckets` cost by token type, and by speed when some ran faster; none when nothing says. */
function costNotes(
  buckets: readonly UsageBucket[],
  total: number,
  tone: "dim" | "text",
): SectionItem[] {
  const split = splitCost(buckets);
  if (split === null) return [];
  return (["type", "speed"] as const).flatMap((by): SectionItem[] => {
    const parts = by === "type" ? split.byType : split.bySpeed;
    if (parts.length === 0) return [];
    const amounts = partTexts(total, parts);
    return [
      { kind: "blank" },
      {
        kind: "heading",
        ...(tone === "dim" ? { tone } : {}),
        text: `Cost by ${by === "type" ? "token type" : "speed"} · ${formatUsd(total)}`,
      },
      ...parts.map(({ label, usd }, at): SectionItem => ({
        kind: "note",
        tone,
        text: `${label} ${amounts[at]} · ${shareText(usd / total)}${label === NOT_SPLIT ? " · known only as a total" : ""}`,
      })),
    ];
  });
}

/** A share in percent; one too small to show as a figure is not shown as none. */
const shareText = (share: number): string =>
  share < 0.0005 ? "less than 0.1%" : formatPercent(share);

/**
 * What a model cost, and per million tokens over those that have a price, with how many do
 * not. A row of the list gives `share`, the model's part of the whole, and is written shorter.
 */
function modelCost(model: ModelTotal, share?: string): string {
  if (model.unpriced) return "no known price";
  const priced = model.tokens - model.unpricedTokens;
  return [
    `${formatUsd(model.costUsd)}${share ?? ""}`,
    priced > 0
      ? `${formatUsd((model.costUsd / priced) * 1_000_000)}${share === undefined ? " per " : "/"}1M`
      : null,
    model.unpricedTokens > 0
      ? `${formatTokens(model.unpricedTokens)} tokens without a known price`
      : null,
  ]
    .filter(Boolean)
    .join(" · ");
}

/** The tokens of a model by type, those it used, and how much of its input the cache answered. */
function tokenTypes({ buckets }: ModelTotal): SectionItem[] {
  const sum = (of: (totals: UsageBucket["totals"]) => number) =>
    buckets.reduce((all, bucket) => all + of(bucket.totals), 0);
  const cached = sum((totals) => totals.cachedInputTokens);
  const output = sum((totals) => totals.outputTokens);
  const input = buckets.reduce((all, bucket) => all + tokensIn(bucket), 0);
  const whole = input + output;
  const types: ReadonlyArray<readonly [string, number]> = [
    ["Input", sum((totals) => totals.uncachedInputTokens)],
    ["Cached input", cached],
    ["Cache writes", sum((totals) => totals.cacheCreationTokens)],
    ["Output", output],
  ];
  const reasoning = sum((totals) => totals.reasoningTokens);
  const items = types.flatMap(([label, tokens]): SectionItem[] =>
    tokens > 0
      ? [
          {
            kind: "note",
            indent: 2,
            text: [
              `${label} ${formatTokens(tokens)}`,
              shareText(tokens / whole),
              label === "Output" && reasoning > 0 ? `${formatTokens(reasoning)} reasoning` : null,
            ]
              .filter(Boolean)
              .join(" · "),
          },
        ]
      : [],
  );
  if (input > 0)
    items.push({
      kind: "note",
      tone: "text",
      text: `Cache hit rate ${cached > 0 ? shareText(cached / input) : "0%"} of input tokens`,
    });
  return items;
}

/** A model as the page opens it: two providers may use one of the same name. */
interface OpenModel {
  readonly provider: string;
  readonly name: string;
}

const modelRow = ({ provider, name }: OpenModel) => `model:${provider}:${name}`;

/** The row that opens the window day by day, or hour by hour. */
const EACH_STEP = "each";

const next = <T>(choices: ReadonlyArray<T>, current: T): T =>
  choices[(choices.indexOf(current) + 1) % choices.length]!;

/**
 * Usage: the tokens the provider CLIs used and what they would have cost at
 * API prices, per provider, as each MC adds them up from the CLIs' own
 * transcripts (`server.getUsageSummary`). The cost is an estimate, not what a
 * subscription bills. The metric and the window (past 24 hours to 90 days)
 * are the user's to choose and are kept on this device. Every machine the MC
 * reaches is read and added up, each answering as it finishes; one machine
 * can be chosen alone, and providers can be hidden from every figure.
 *
 * A window not held yet is asked for with what the MC last saved of it, shown
 * dimmed and marked as refreshing until the exact totals land. The window shown
 * before stays, dimmed under its own name, until the new one has figures.
 */
export function usageSection(
  host: SectionHost,
  views: UsageViewStore,
  /** Whether the client is connected to its MC. */
  connected: () => boolean = () => true,
): SettingsSection {
  let view = views.load();
  let machines: Machine[] = [];
  /** The machine chosen alone; null adds them all up. */
  let scope: string | null = null;
  /** The window on the page. */
  let shown: Period | null = null;
  /** A window asked for that has no figures yet, while `shown` still has some. */
  let coming: Period | null = null;
  let generation = 0;
  /** The model whose own figures are on the page, or the page of each day's. */
  let opened: OpenModel | typeof EACH_STEP | null = null;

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
        const chosen = targets();
        const held = shown?.days === view.days ? shown.answers : null;
        const period: Period = { days: view.days, input: asking, answers: new Map() };
        const { answers } = period;
        const statuses = () => chosen.map((machine) => answers.get(machine.id)?.status);
        const waits =
          held === null &&
          chosen.some((machine) => shown?.answers.get(machine.id)?.status === "ready");
        if (!waits) shown = period;
        coming = waits ? period : null;
        /** Puts the new window on the page once it has figures, or none are to come. */
        const arrive = () => {
          if (
            coming === period &&
            (statuses().includes("ready") || !statuses().includes("scanning"))
          ) {
            shown = period;
            coming = null;
          }
          host.refresh();
        };
        const land = (machine: Machine, answer: Answer) => {
          if (asked !== generation) return;
          answers.set(machine.id, answer);
          arrive();
        };
        const reads: Promise<unknown>[] = [];
        for (const machine of chosen) {
          if (!machine.online) {
            answers.set(machine.id, { status: "failed", message: "offline" });
            continue;
          }
          // The last numbers stay until the new ones land.
          const last = held?.get(machine.id);
          const before = last?.status === "ready" ? last : null;
          answers.set(machine.id, before ?? { status: "scanning" });
          const environment = environmentOf(machine);
          const ask = (extra: object) =>
            host.client.mcRead<UsageSummary>(
              "server.getUsageSummary",
              { ...asking, ...extra },
              environment,
            );
          const prices = refresh
            ? host.client.mcCall("server.refreshUsageRates", {}, environment).catch(() => undefined)
            : Promise.resolve();
          reads.push(
            prices
              .then(() => ask(before === null ? { provisional: true } : {}))
              .then((summary) => {
                const saved = summary.sources.some((source) => source.refreshing);
                if (before !== null || !saved || asked !== generation) return summary;
                land(machine, { status: "ready", summary });
                return ask({});
              })
              .then(
                (summary): Answer => ({ status: "ready", summary }),
                (cause: unknown): Answer => ({ status: "failed", message: errorText(cause) }),
              )
              .then((answer) => land(machine, answer)),
          );
        }
        arrive();
        return Promise.all(reads);
      }),
    );
  };

  /** The answers whose figures this client can add up. */
  const contributions = (): UsageContribution[] =>
    targets().flatMap((machine) => {
      const answer = shown?.answers.get(machine.id);
      return answer?.status === "ready" && fit(answer.summary) === "ok"
        ? [{ id: machine.id, label: machine.label, summary: answer.summary }]
        : [];
    });

  /** The window's dates, as every page of its figures names them. */
  const datesOf = (period: Period): string =>
    `${period.input.sinceDay} to ${period.input.untilDay} · ${WINDOW_LABELS[period.days]} · estimated at API prices`;

  const written = (amount: number) =>
    view.metric === "tokens" ? `${formatTokens(amount)} tokens` : formatUsd(amount);

  /** What a bucket used, by the metric chosen. */
  const usedIn = (bucket: UsageBucket): number =>
    view.metric === "tokens" ? tokensIn(bucket) + bucket.totals.outputTokens : bucket.costUsd;

  const stepsOf = (period: Period, buckets: readonly UsageBucket[]) =>
    usageSteps({ ...period.input, days: period.days }, buckets, buckets.map(usedIn));

  /** The line of bars over the window of what `buckets` used, by the metric chosen; none without any. */
  const trend = (
    period: Period,
    buckets: readonly UsageBucket[],
    tone: "dim" | "text",
  ): SectionItem[] => {
    const steps = stepsOf(period, buckets);
    if (steps === null || !steps.values.some((value) => value > 0)) return [];
    const text = `${steps.label} ${bars(steps.values)} most ${written(Math.max(...steps.values))}`;
    return [{ kind: "note", tone, text }];
  };

  /** The providers the totals count, by name: the same place whichever metric ranks them. */
  const inPlace = ({ totals }: MergedUsage) =>
    totals
      .filter((total) => total.inTotals)
      .toSorted((a, b) => a.label.localeCompare(b.label))
      .map((total) => ({ total, buckets: [...total.models.values()].flatMap((m) => m.buckets) }));

  /** A line of bars for each of several providers, all against the most any of them used. */
  const providerTrends = (merged: MergedUsage, period: Period): SectionItem[] => {
    const lines = inPlace(merged).flatMap(({ total, buckets }) => {
      const steps = stepsOf(period, buckets);
      return steps === null ? [] : [{ total, values: steps.values }];
    });
    const most = Math.max(...lines.flatMap(({ values }) => values));
    if (lines.length < 2 || most <= 0) return [];
    return lines.map(({ total, values }) => ({
      kind: "note",
      indent: 2,
      tone: coming !== null || total.refreshing ? "dim" : "text",
      text: `${bars(values, most)} ${total.label} · most ${written(Math.max(...values))}`,
    }));
  };

  /** What each provider used on each day of the window, or in each hour of the past 24. */
  const eachStepPage = (): SectionPage => {
    const hourly = shown?.days === 1;
    const title = `usage · each ${hourly ? "hour" : "day"}`;
    const merged = mergeUsage(contributions(), view.hidden);
    const providers = inPlace(merged);
    const steps = new Map<string, number[]>();
    providers.forEach(({ buckets }, at) => {
      for (const bucket of buckets) {
        const step = (hourly ? bucket.hourStart : undefined) ?? bucket.day;
        const amounts = steps.get(step) ?? providers.map(() => 0);
        amounts[at]! += usedIn(bucket);
        steps.set(step, amounts);
      }
    });
    if (shown === null || steps.size === 0)
      return { title, items: [{ kind: "note", text: "No usage in this window any more." }] };
    const { timeZone } = shown.input;
    const tone =
      coming !== null || providers.some(({ total }) => total.refreshing) ? "dim" : "text";
    return {
      title,
      items: [
        { kind: "note", text: datesOf(shown) },
        ...trend(shown, merged.counted, tone),
        ...providerTrends(merged, shown),
        { kind: "blank" },
        ...[...steps]
          .toSorted(([a], [b]) => (a < b ? 1 : -1))
          .map(([step, amounts]): SectionItem => ({
            kind: "row",
            id: `${EACH_STEP}:${step}`,
            label: step.includes("T") ? formatDateTimeShort(step, timeZone) : step,
            tone,
            value: amounts
              .map((amount, at) => `${providers[at]!.total.label} ${written(amount)}`)
              .join(" · "),
          })),
      ],
    };
  };

  /** One model's figures over the window on the page. */
  const modelPage = ({ provider, name }: OpenModel): SectionPage => {
    const title = `usage · ${printable(name)}`;
    const total = mergeUsage(contributions(), view.hidden).totals.find(
      (each) => each.provider === provider,
    );
    const model = total?.models.get(name);
    if (total === undefined || model === undefined || shown === null)
      return {
        title,
        items: [{ kind: "note", text: "This model has no usage in this window any more." }],
      };
    const tone = coming !== null || total.refreshing ? "dim" : "text";
    const parts = costNotes(model.buckets, model.costUsd, tone);
    const items: SectionItem[] = [
      { kind: "heading", text: `${total.label}${total.refreshing ? " · refreshing" : ""}` },
      { kind: "note", text: datesOf(shown) },
      { kind: "note", tone, text: `Cost ${modelCost(model)}` },
      { kind: "note", tone, text: `Tokens ${formatTokens(model.tokens)}` },
      ...tokenTypes(model),
      ...trend(shown, model.buckets, tone),
      ...(parts.length > 0
        ? parts
        : [
            {
              kind: "note" as const,
              text: "The cost of each token type and speed is not counted.",
            },
          ]),
    ];
    if (model.unpriced || model.unpricedTokens > 0)
      items.push(
        { kind: "blank" },
        {
          kind: "row",
          id: "set-price",
          label: "Set price",
          run: () => prices.open(scope, name),
        },
      );
    return { title, items };
  };

  /** The merged figures of a window: its label and bars, each provider, then the total. */
  const figures = (merged: MergedUsage, period: Period, narrowed: boolean): SectionItem[] => {
    const items: SectionItem[] = [];
    const by = view.metric === "tokens";
    const tokensOf = (total: ProviderTotal) => total.inputTokens + total.outputTokens;
    const amountOf = (total: ProviderTotal) => (by ? tokensOf(total) : total.costUsd);
    const sum = (list: readonly ProviderTotal[], of: (total: ProviderTotal) => number) =>
      list.reduce((all, total) => all + of(total), 0);
    const all = merged.totals.toSorted(
      (a, b) => Number(b.inTotals) - Number(a.inTotals) || amountOf(b) - amountOf(a),
    );
    const totals = all.filter((total) => total.inTotals);
    /** Whether figures are the last ones while newer are read: these, or the whole window. */
    const old = (list: readonly ProviderTotal[]) =>
      coming !== null || list.some((total) => total.refreshing);
    const tone = (list: readonly ProviderTotal[]) => (old(list) ? "dim" : "text");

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
    if (merged.leftOut)
      items.push({
        kind: "note",
        tone: "warning",
        text: "Usage of a provider this app does not know is left out. Update this app to show it.",
      });
    items.push({
      kind: "note",
      text: datesOf(period),
    });
    const unpriced = sum(totals, (total) => total.unpricedTokens);
    if (unpriced > 0)
      items.push({
        kind: "note",
        tone: "warning",
        text: `The cost leaves out ${shareText(unpriced / sum(totals, tokensOf))} of the tokens: their models have no known price.`,
      });
    items.push(...trend(period, merged.counted, tone(totals)));
    if (all.length === 0)
      items.push({
        kind: "note",
        text:
          merged.providers.length > 0
            ? "Every provider with usage in this window is hidden."
            : "No usage in this window.",
      });
    const whole = sum(totals, amountOf);
    const several = sum(totals, (total) => total.models.size) > 1;
    /** What a model used and cost, its share of the whole after the amount the metric ranks by. */
    const modelText = (total: ProviderTotal, model: ModelTotal): string => {
      const amount = by ? model.tokens : model.costUsd;
      const share =
        several && total.inTotals && amount > 0 ? ` (${shareText(amount / whole)})` : "";
      return by
        ? `${formatTokens(model.tokens)} tokens${share} · ${modelCost(model, "")}`
        : `${formatTokens(model.tokens)} tokens · ${modelCost(model, share)}`;
    };
    for (const total of all) {
      items.push({ kind: "blank" });
      items.push({
        kind: "heading",
        ...(old([total]) ? { tone: "dim" as const } : {}),
        text: [
          total.inTotals ? total.label : `${total.label} (not in total)`,
          narrowed && total.inTotals && whole > 0
            ? `${shareText(amountOf(total) / whole)} of ${by ? "tokens" : "cost"}`
            : null,
          total.refreshing ? "refreshing" : null,
        ]
          .filter(Boolean)
          .join(" · "),
      });
      if (!total.inTotals) items.push({ kind: "note", text: plural(total.requests, "request") });
      items.push({
        kind: "note",
        tone: tone([total]),
        text: [
          `${formatTokens(tokensOf(total))} tokens`,
          `${formatTokens(total.inputTokens)} in`,
          `${formatTokens(total.outputTokens)} out`,
          total.sessions > 0 ? plural(total.sessions, "session") : null,
        ]
          .filter(Boolean)
          .join(" · "),
      });
      items.push({
        kind: "note",
        tone: tone([total]),
        text: [
          `${formatUsd(total.costUsd)} estimated`,
          total.unpricedRecords > 0
            ? `${plural(total.unpricedRecords, "response")} without a known price`
            : null,
        ]
          .filter(Boolean)
          .join(" · "),
      });
      for (const [name, model] of [...total.models].toSorted(([, a], [, b]) =>
        by ? b.tokens - a.tokens : b.costUsd - a.costUsd || b.tokens - a.tokens,
      ))
        items.push({
          kind: "row",
          id: modelRow({ provider: total.provider, name }),
          label: printable(name),
          tone: tone([total]),
          value: modelText(total, model),
          run: () => {
            opened = { provider: total.provider, name };
            host.refresh();
          },
        });
      for (const account of total.accounts)
        items.push({
          kind: "note",
          tone: tone([total]),
          text: `  ${account.account} · ${plural(account.requests, "request")} · ${formatTokens(account.totalTokens)} tokens · ${formatUsd(account.costUsd)}`,
        });
    }
    if (totals.length > 1 || all.length > totals.length || (narrowed && totals.length > 0)) {
      const sessions = sum(totals, (total) => total.sessions);
      items.push({ kind: "blank" });
      items.push({
        kind: "note",
        tone: tone(totals),
        text: [
          by ? `Total ${written(whole)}` : `Total ${written(whole)} estimated`,
          sessions > 0 ? plural(sessions, "session") : null,
        ]
          .filter(Boolean)
          .join(" · "),
      });
    }
    if (!by) items.push(...costNotes(merged.counted, whole, tone(totals)));
    return items;
  };

  /** The models of the window on the page that have no price for any of their responses. */
  const unpricedModels = (): string[] => {
    const priced = new Map<string, boolean>();
    for (const { summary } of contributions()) {
      for (const bucket of summary.buckets)
        if (bucket.records > 0 && !view.hidden?.includes(bucket.provider))
          priced.set(
            bucket.model,
            priced.get(bucket.model) === true || bucket.unpricedRecords < bucket.records,
          );
    }
    return [...priced].flatMap(([model, known]) => (known ? [] : [model])).toSorted();
  };

  const prices = createPriceEditor(host, {
    connected,
    unpriced: unpricedModels,
    saved: () => read(),
  });

  return {
    id: "usage",
    machinesChanged: () => {
      read();
      if (prices.isOpen()) prices.machinesChanged();
    },
    commands: () => [
      {
        id: "section.usage",
        title: "Open usage",
        keywords: "tokens cost spend totals providers settings",
        action: "section.open",
        payload: { id: "usage" },
      },
      {
        id: "section.usage.prices",
        title: "Model prices",
        keywords: "usage cost custom rates set price reset automatic unpriced tokens settings",
        action: "section.open",
        payload: { id: "usage", prices: true },
      },
    ],
    open: (payload) => {
      const asksPrices = (payload as { readonly prices?: unknown } | null)?.prices === true;
      // Asked for again from its own page: what is staged there stays.
      if (asksPrices && prices.isOpen()) return;
      prices.close();
      opened = null;
      view = views.load();
      machines = [];
      scope = null;
      shown = null;
      coming = null;
      read();
      if (asksPrices) prices.open(null);
    },
    close: () => {
      generation += 1;
      prices.close();
    },
    back: () => {
      if (prices.isOpen()) {
        prices.back(() => {
          prices.close();
          host.select(opened === null ? "prices" : "set-price");
        });
        return true;
      }
      if (opened === null) return false;
      const row = opened === EACH_STEP ? opened : modelRow(opened);
      opened = null;
      host.select(row);
      return true;
    },
    page: () => {
      if (prices.isOpen()) return prices.page();
      if (opened === EACH_STEP) return eachStepPage();
      if (opened !== null) return modelPage(opened);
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

      const chosen = targets();
      const answerOf = (machine: Machine) => shown?.answers.get(machine.id);
      const spread = chosen.length > 1;
      const labelOf = (machine: Machine) => machine.label;
      const notes: SectionItem[] = [];
      for (const machine of chosen) {
        const answer = answerOf(machine);
        if (answer === undefined) continue;
        if (answer.status === "failed") {
          notes.push({
            kind: "note",
            tone: "error",
            text: spread
              ? `${labelOf(machine)} could not report usage.`
              : `This environment could not report usage. ${answer.message}`,
          });
        } else if (answer.status === "scanning") {
          if (spread) notes.push({ kind: "note", text: `${labelOf(machine)} is still scanning.` });
        } else if (fit(answer.summary) === "newer") {
          notes.push({
            kind: "note",
            tone: "warning",
            text: `${labelOf(machine)} reports usage in a newer format. Update this app to show it.`,
          });
        } else if (fit(answer.summary) === "older") {
          notes.push({
            kind: "note",
            tone: "warning",
            text: `${labelOf(machine)} runs an older server version and is excluded from totals.`,
          });
        }
      }
      const hidden = view.hidden ?? [];
      const ready = contributions();
      const merged = mergeUsage(ready, hidden);
      const listed = [
        ...merged.providers,
        ...hidden
          .filter((id) => !merged.providers.some((provider) => provider.id === id))
          .map((id) => ({ id, label: PROVIDERS.get(id) ?? id })),
      ];
      const narrowed = listed.length > 1 || hidden.length > 0;
      if (narrowed)
        for (const { id, label } of listed)
          items.push({
            kind: "row",
            id: `provider-${id}`,
            label,
            value: hidden.includes(id) ? "hidden" : "shown",
            run: () => choose(toggleProvider(view, id)),
          });
      items.push({ kind: "blank" });
      if (coming !== null && shown !== null)
        items.push({
          kind: "note",
          text: `Reading the ${WINDOW_LABELS[coming.days]}… The ${WINDOW_LABELS[shown.days]} stay until then.`,
        });
      items.push(...notes);

      const reading = chosen.some((machine) => answerOf(machine)?.status === "scanning");
      const failed = chosen.some((machine) => answerOf(machine)?.status === "failed");
      if (ready.length === 0 || shown === null) {
        if (reading && (!spread || !failed)) items.push({ kind: "note", text: "Reading usage…" });
      } else {
        items.push(...figures(merged, shown, narrowed));
      }
      items.push({ kind: "blank" });
      if (merged.counted.length > 0)
        items.push({
          kind: "row",
          id: EACH_STEP,
          label: shown?.days === 1 ? "Each hour" : "Each day",
          run: () => {
            opened = EACH_STEP;
            host.refresh();
          },
        });
      items.push({ kind: "row", id: "refresh", label: "Read usage again", run: () => read(true) });
      const unpriced = unpricedModels().length;
      items.push({
        kind: "row",
        id: "prices",
        label: "Model prices",
        ...(unpriced > 0
          ? { value: `${plural(unpriced, "model")} without a price`, tone: "warning" as const }
          : {}),
        run: () => {
          prices.open(scope);
          host.refresh();
        },
      });
      return { title: "usage", items };
    },
  };
}
