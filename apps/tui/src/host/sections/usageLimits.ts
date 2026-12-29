import {
  type EnvironmentId,
  PROVIDER_DISPLAY_NAMES,
  type ServerProvider,
  type ServerProviderUsageWindow,
} from "@hal-c2/contracts";
import {
  collectLimitAccounts,
  collectLimitNotices,
  collectLimitPools,
  elapsedShare,
  formatDuration,
  formatResetsIn,
  type LimitAccount,
  type LimitPresentations,
  type LimitReset,
  limitsNotice,
  paceOf,
  providersWithLimits,
  remainingPercent,
} from "@hal-c2/shared/usageLimits";

import { canonicalColor } from "../../environmentTheme.ts";
import type { UsageLimitsSnapshot } from "../../settingsClient.ts";
import type {
  SectionHost,
  SectionItem,
  SectionTone,
  SettingsSection,
} from "../settingsSections.ts";
import { memoryUsageView, type UsageViewStore } from "../usageViewSetting.ts";
import { environmentOf, errorText, type Machine, plural } from "./shared.ts";
import { toggleProvider, usageProviderOf } from "./usage.ts";

/** How an account reads in the list: its name, then the hub that reports it. */
export function accountName(account: LimitAccount): string {
  const name = account.displayName ?? account.email ?? account.key;
  return account.sourceLabel ? `${name} · ${account.sourceLabel}` : name;
}

/**
 * The colour an account's limits are drawn in: the accent the user gave it, else its
 * provider's own. Undefined for a provider that is drawn in the text's colour.
 */
export const limitColour = (account: LimitAccount): string | undefined =>
  canonicalColor(account.accentColor ?? "") ??
  (account.driver === "claudeAgent" ? "#d97757" : undefined);

const PACE = { ahead: "ahead of pace", on: "on pace", under: "under pace" } as const;

const BAR_CELLS = 12;
const EVEN_PACE = "|";

/**
 * What an account has left of a window as a bar, marked where spending evenly since the
 * window began would have left it, with its pace in words; null when its timing is unknown.
 */
function paceBar(window: ServerProviderUsageWindow, now: number): string | null {
  const elapsed = elapsedShare(window, now);
  const pace = paceOf(window, now);
  if (elapsed === null || pace === null) return null;
  const filled = Math.round((remainingPercent(window) / 100) * BAR_CELLS);
  const bar = [..."█".repeat(filled).padEnd(BAR_CELLS, "░")];
  bar[Math.min(BAR_CELLS - 1, Math.floor((1 - elapsed) * BAR_CELLS))] = EVEN_PACE;
  return `${bar.join("")} ${PACE[pace]}`;
}

// The same words the desktop and the MC use for each outcome.
const OUTCOME: Record<string, string> = {
  reset: "Reset applied. Your windows have cleared.",
  nothingToReset: "Nothing to reset right now.",
  noCredit: "No reset credit left.",
  alreadyRedeemed: "That credit was already redeemed.",
};

const nameOf = (account: LimitAccount) => account.displayName ?? account.email ?? account.key;

/** `2 banked · next expires in 6d 4h`. */
function banked(reset: LimitReset, now: number): string {
  const count = `${reset.availableCount} banked`;
  const left = reset.expiresAt === undefined ? 0 : Date.parse(reset.expiresAt) - now;
  return left > 0 ? `${count} · next expires in ${formatDuration(left)}` : count;
}

/** This machine's key: rows named by it keep their ids when its real id is learnt. */
const HERE = "local";
const keyOf = (machine: Machine) => (machine.local ? HERE : machine.id);

/** A machine whose limits the page follows. */
interface Followed {
  label: string;
  /** What calls address it by; undefined for this machine. */
  readonly environment: string | undefined;
  /** Null until it answers. */
  snapshot: UsageLimitsSnapshot | null;
  stop: () => void;
}

/** Limits are asked for afresh on opening at most this often, unless the user asks. */
const CHECK_EVERY_MS = 5 * 60_000;

/**
 * Limits: what is left of each subscription's rolling windows, pooled per
 * provider over the accounts of every machine the MC reaches and the accounts
 * their usage hubs report. An account several report counts once. A banked reset
 * credit is spent from here, after a confirmation, where it was read or through
 * the hub that holds it. An
 * account whose credits come in kinds has a row for each, and what came of a
 * reset stays under them until the page closes.
 * Limits are followed only while the page is open, and checked on opening when
 * the last check is over five minutes old. A provider hidden from usage has a
 * row to show it again in place of its limits.
 */
export function usageLimitsSection(
  host: SectionHost,
  views: UsageViewStore = memoryUsageView(),
): SettingsSection {
  const { client } = host;
  /** The machines followed while the page is open, by key; this one's needs no id to be learnt. */
  let followed = new Map<string, Followed>();
  /** When each machine's limits were last asked for afresh. */
  const checked = new Map<string, number>();
  let generation = 0;
  /** The row each account is spending a credit from: one at a time. */
  const using = new Map<string, string>();
  /** What came of the kinds used since the page opened, by row. */
  let outcomes = new Map<string, { account: string; text: string; tone: SectionTone }>();

  const check = (key: string) => {
    checked.set(key, host.now());
    return client.mcCall("server.refreshProviders", {}, followed.get(key)?.environment);
  };

  const follow = (key: string, label: string, environment: string | undefined) => {
    const machine: Followed = { label, environment, snapshot: null, stop: () => {} };
    followed.set(key, machine);
    machine.stop = client.subscribeUsageLimits((next) => {
      machine.snapshot = next;
      host.refresh();
    }, environment);
    if (host.now() - (checked.get(key) ?? Number.NEGATIVE_INFINITY) >= CHECK_EVERY_MS)
      void host.track(check(key).catch(() => {}));
  };

  const stopAll = () => {
    generation += 1;
    for (const machine of followed.values()) machine.stop();
    followed = new Map();
  };

  /** Follows the machines that can be reached now; one that went away takes its limits with it. */
  const followMachines = () => {
    const asked = generation;
    void host.track(
      host.machines().then((machines) => {
        if (asked !== generation) return;
        const online = new Map(
          machines.filter((each) => each.online).map((each) => [keyOf(each), each]),
        );
        for (const [key, machine] of followed)
          if (key !== HERE && !online.has(key)) {
            machine.stop();
            followed.delete(key);
          }
        for (const [key, machine] of online) {
          const known = followed.get(key);
          if (known) known.label = machine.label;
          else follow(key, machine.label, environmentOf(machine));
        }
        host.refresh();
      }),
    );
  };

  const presentations = (): LimitPresentations =>
    new Map(
      [...followed].flatMap(([key, { label, snapshot }]) =>
        snapshot === null
          ? []
          : [
              [
                key as EnvironmentId,
                {
                  entry: { target: { label } },
                  serverConfig: {
                    providers: snapshot.providers,
                    usageLimitSources: snapshot.sources,
                  },
                },
              ] as const,
            ],
      ),
    );

  const rowId = (account: LimitAccount, reset?: LimitReset) =>
    reset ? `credit-${account.key}:${reset.key}` : `credit-${account.key}`;

  const spend = (account: LimitAccount, reset?: LimitReset) => {
    const redeem = reset?.redeem ?? account.redeem;
    if (!redeem) return;
    if (using.has(account.key)) {
      host.status(`A reset for ${nameOf(account)} is already being used.`, "info");
      return;
    }
    const id = rowId(account, reset);
    const kept = outcomes;
    const told = (text: string, tone: "success" | "info" | "error") => {
      const said = reset ? `${reset.label}: ${text}` : text;
      host.status(said, tone);
      // The status row moves on; the page keeps what came of each kind.
      if (reset)
        kept.set(id, {
          account: account.key,
          text: said,
          tone: tone === "info" ? "dim" : tone,
        });
    };
    outcomes.delete(id);
    const machine = followed.get(redeem.environmentId);
    if (!machine) {
      told("Its environment cannot be reached now, so nothing was used.", "info");
      return;
    }
    if (reset && !stillOffered(account, reset)) {
      told("This reset is no longer offered, so nothing was used.", "info");
      host.refresh();
      return;
    }
    using.set(account.key, id);
    host.refresh();
    void host.track(
      client
        .mcCall<{
          readonly outcome: string;
          readonly warning?: string;
        }>("provider.consumeResetCredit", redeem.input, machine.environment)
        .then(
          (result) =>
            told(
              [
                // A kind refills only what it says, which need not be every window.
                reset && result.outcome === "reset"
                  ? "Reset applied."
                  : (OUTCOME[result.outcome] ?? result.outcome),
                result.warning,
              ]
                .filter(Boolean)
                .join(" "),
              result.outcome === "reset" && !result.warning ? "success" : "info",
            ),
          (cause: unknown) => told(`Could not use the reset credit: ${errorText(cause)}`, "error"),
        )
        .finally(() => {
          using.delete(account.key);
          host.refresh();
        }),
    );
  };

  /** Whether the credit the user was asked about is still the one its row would use. */
  const stillOffered = (account: LimitAccount, reset: LimitReset) =>
    collectLimitAccounts(presentations()).some(
      (now) =>
        now.key === account.key &&
        now.resets.some((offer) => offer.key === reset.key && offer.creditId === reset.creditId),
    );

  /** A row for each kind of reset the account has banked. */
  const resetRows = (account: LimitAccount, now: number): SectionItem[] =>
    account.resets.map((reset) => {
      const id = rowId(account, reset);
      const busy = using.get(account.key) === id;
      const what = /[.!?]$/.test(reset.description) ? reset.description : `${reset.description}.`;
      return {
        kind: "row",
        id,
        label: `Use ${reset.label} for ${nameOf(account)}`,
        value: busy ? "Using…" : banked(reset, now),
        tone: using.has(account.key) ? "dim" : "accent",
        run: () =>
          using.has(account.key)
            ? spend(account, reset)
            : host.confirm(
                `Use ${reset.label} for ${nameOf(account)}? ${what} It cannot be taken back.`,
                () => spend(account, reset),
              ),
      };
    });

  const outcomeNotes = (of: (account: string) => boolean): SectionItem[] =>
    [...outcomes.values()]
      .filter((outcome) => of(outcome.account))
      .map(({ text, tone }) => ({ kind: "note", text, tone }));

  // The provider's own name first: an account's display name would head the whole pool.
  const providerLabel = (driver: ServerProvider["driver"]) =>
    PROVIDER_DISPLAY_NAMES[driver] ??
    [...followed.values()]
      .flatMap((machine) => machine.snapshot?.providers ?? [])
      .find((provider) => provider.driver === driver)?.displayName ??
    `${String(driver).charAt(0).toUpperCase()}${String(driver).slice(1)}`;

  /** The Codex instances signed in with ChatGPT whose limits are read: "Work on studio". */
  const chatGptAccounts = (shown: LimitPresentations): string[] =>
    [...shown.values()].flatMap(({ entry, serverConfig }) =>
      providersWithLimits(serverConfig?.providers ?? [])
        .filter(
          ({ driver, auth, usageLimits }) =>
            driver === "codex" &&
            auth.type === "chatgpt" &&
            auth.status === "authenticated" &&
            usageLimits !== undefined &&
            limitsNotice(usageLimits) === null,
        )
        .map(
          ({ displayName, driver }) =>
            `${displayName?.trim() || PROVIDER_DISPLAY_NAMES[driver]} on ${entry.target.label}`,
        ),
    );

  return {
    id: "usageLimits",
    commands: () => [
      {
        id: "section.usageLimits",
        title: "Usage limits",
        keywords: "limits quota subscription accounts reset credit hub usage settings",
        action: "section.open",
        payload: { id: "usageLimits" },
      },
    ],
    open: () => {
      stopAll();
      // This machine's at once; the others when the MC has named them.
      follow(HERE, "This machine", undefined);
      followMachines();
    },
    machinesChanged: followMachines,
    close: () => {
      stopAll();
      outcomes = new Map();
    },
    page: () => {
      const items: SectionItem[] = [];
      const shown = presentations();
      if (shown.size === 0) {
        items.push({ kind: "note", text: "Reading limits…" });
        return { title: "limits", items };
      }
      const now = host.now();
      for (const notice of collectLimitNotices(shown)) {
        items.push({ kind: "note", text: notice, tone: "error" });
      }
      const pools = collectLimitPools(collectLimitAccounts(shown), now);
      if (pools.length === 0) {
        items.push({
          kind: "note",
          text: "No provider on the selected environments reports subscription limits.",
        });
      }
      const hidden = views.load().hidden ?? [];
      const timed = pools.some(
        (pool) =>
          !hidden.includes(usageProviderOf(pool.driver)) &&
          pool.windows.some((window) => window.pace !== null),
      );
      if (timed)
        items.push({
          kind: "note",
          text: `${EVEN_PACE} in a bar marks what an even pace would have left.`,
        });
      for (const pool of pools) {
        items.push({ kind: "blank" });
        const provider = usageProviderOf(pool.driver);
        if (hidden.includes(provider)) {
          items.push({
            kind: "row",
            id: `provider-${provider}`,
            label: providerLabel(pool.driver),
            value: "hidden from usage",
            run: () => {
              views.save(toggleProvider(views.load(), provider));
              host.refresh();
            },
          });
          continue;
        }
        items.push({
          kind: "heading",
          text: `${providerLabel(pool.driver)} · ${plural(pool.accounts.length, "account")}`,
        });
        const covered = pool.driver === "codex" ? chatGptAccounts(shown) : [];
        if (covered.length > 1)
          items.push({ kind: "note", text: `ChatGPT accounts: ${covered.join(", ")}` });
        for (const window of pool.windows) {
          items.push({
            kind: "note",
            tone: "text",
            text: [
              `${window.label}: ${window.remainingPercent}% left`,
              window.pace ? PACE[window.pace] : null,
            ]
              .filter(Boolean)
              .join(" · "),
          });
          for (const member of window.members) {
            const restores = window.resets.find(
              (reset) => reset.member === member,
            )?.restoresPercent;
            const colour = limitColour(member.account);
            items.push({
              kind: "note",
              indent: 2,
              colour,
              text: [
                accountName(member.account),
                member.account.plan,
                `${remainingPercent(member.window)}% left`,
                member.weeklySpent ? "weekly allowance spent" : null,
                formatResetsIn(member.window, now),
                restores && window.members.length > 1 ? `pool +${restores}%` : null,
              ]
                .filter(Boolean)
                .join(" · "),
            });
            const bar = paceBar(member.window, now);
            if (bar) items.push({ kind: "note", indent: 2, colour, text: bar });
          }
        }
        for (const account of pool.accounts) {
          items.push(...resetRows(account, now), ...outcomeNotes((key) => key === account.key));
          if (account.resets.length > 0) continue;
          const credits = account.limits.resetCredits?.availableCount ?? 0;
          if (credits === 0 || account.redeem === null) continue;
          items.push({
            kind: "row",
            id: `credit-${account.key}`,
            label: `Use a reset credit for ${nameOf(account)}`,
            value: `${credits} banked`,
            tone: "accent",
            run: () =>
              host.confirm(
                `Use a reset credit for ${nameOf(account)}? It clears the current limits and cannot be taken back.`,
                () => spend(account),
              ),
          });
        }
      }
      // An account whose limits cannot be read any more still says what came of its reset.
      const listed = new Set(pools.flatMap((pool) => pool.accounts.map((account) => account.key)));
      items.push(...outcomeNotes((key) => !listed.has(key)));
      items.push({ kind: "blank" });
      items.push({
        kind: "row",
        id: "refresh",
        label: "Check limits now",
        run: () =>
          void host.track(
            Promise.all(
              [...followed].map(([key, { label }]) =>
                check(key).then(
                  () => [],
                  (cause: unknown) => [{ label, text: errorText(cause) }],
                ),
              ),
            ).then((answers) => {
              const failed = answers.flat();
              if (failed.length === 0) return host.status("Limits checked.", "success");
              const why =
                answers.length === 1
                  ? failed[0]!.text
                  : failed.map(({ label, text }) => `${label}: ${text}`).join("; ");
              host.status(`Could not check limits: ${why}`, "error");
            }),
          ),
      });
      return { title: "limits", items };
    },
  };
}
