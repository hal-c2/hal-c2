// Steps for settings/usage-limit-sources.feature (@shared): a hub's accounts
// pooled into the limits page. Hubs are the CLIProxyAPI plugin's, managed on
// its page, which the terminal client does not show; the MC publishes their
// accounts with its config either way.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  linkMachine,
  mc,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle } from "../world.ts";
import { usageAnsweredBy } from "./settings-usage-view.steps.ts";

step("an MC the user administers", (ctx: SettingsWorld) => {
  fixture(ctx);
});

// --- Hub accounts in limits -----------------------------------------------------------------
// The limits page pools this machine's provider accounts with its hubs' (the MC
// publishes both with its config). The clock is the scenario's own.

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");
const iso = (ms: number) => new Date(ms).toISOString();
const HUB_ID = "team-hub";

const limitsWindow = (usedPercent: number, resetsInMs: number) => ({
  id: "primary",
  kind: "session",
  label: "5-hour",
  usedPercent,
  resetsAt: iso(NOW_MS + resetsInMs),
  windowDurationMins: 300,
});

/** Codex signed in on this machine, with its limits. */
const codexHere = (email: string, limits: Record<string, unknown>) => ({
  instanceId: "codex",
  driver: "codex",
  displayName: "Codex",
  enabled: true,
  installed: true,
  status: "ready",
  auth: { status: "authenticated", email },
  models: [],
  usageLimits: limits,
});

/** The hub's one Codex account: `codex-ops.json`, half used, resetting in two hours. */
const hubAccount = (email: string | null, credit: boolean) => ({
  id: "codex-ops.json",
  driver: "codex",
  ...(email === null ? {} : { email }),
  usageLimits: {
    checkedAt: iso(NOW_MS),
    windows: [limitsWindow(50, 2 * 3_600_000)],
    ...(credit ? { resetCredits: { availableCount: 1, nextCreditId: "credit-1" } } : {}),
  },
});

function setHub(
  ctx: SettingsWorld,
  label: string,
  accounts: ReadonlyArray<unknown>,
  error?: string,
): void {
  const server = (ctx.fake ?? (fixture(ctx), ctx.fake!)).settings;
  server.usageLimits = {
    ...server.usageLimits,
    sources: [
      {
        id: HUB_ID,
        kind: "cliproxyapi",
        label,
        checkedAt: iso(NOW_MS),
        accounts,
        ...(error === undefined ? {} : { error }),
      },
    ] as never,
  };
  server.emitUsageLimits();
}

function setProviders(ctx: SettingsWorld, providers: ReadonlyArray<unknown>): void {
  const server = (ctx.fake ?? (fixture(ctx), ctx.fake!)).settings;
  server.usageLimits = { ...server.usageLimits, providers: providers as never };
  server.emitUsageLimits();
}

/** The limits page's lines under the Codex heading. */
function codexLines(ctx: SettingsWorld): string[] {
  const lines = sectionState(ctx).lines;
  const from = lines.findIndex((line) => line.startsWith("Codex · "));
  if (from < 0) return [];
  const rest = lines.slice(from);
  const end = rest.findIndex((line) => line.trim() === "");
  return end < 0 ? rest : rest.slice(0, end);
}

/** Worlds whose clock a step moved on since limits were last opened: a re-open keeps it. */
const clockMoved = new WeakSet<SettingsWorld>();

async function openLimits(ctx: SettingsWorld): Promise<void> {
  fixture(ctx);
  if (!clockMoved.delete(ctx)) ctx.nowMs = NOW_MS;
  await connected(ctx);
  await runPaletteCommand(ctx, "Usage limits");
  expect(sectionState(ctx).id).toBe("usageLimits");
  // Limits are followed while the page is open, here and on each machine within reach.
  expect(ctx.fake!.settings.usageLimitWatchers()).toBe(
    1 + fixture(ctx).links.filter((link) => link.online).length,
  );
}

step("the hub {string} reports a Codex account", (ctx: SettingsWorld, label: string) => {
  setHub(ctx, label, [hubAccount(null, false)]);
});

step(
  /^the hub "([^"]*)" reports the Codex account "([^"]*)"( with a banked reset credit)?$/,
  (ctx: SettingsWorld, label: string, email: string, credit: string | undefined) => {
    setHub(ctx, label, [hubAccount(email, credit !== undefined)]);
  },
);

step(
  "the hub {string} cannot be read: {string}",
  (ctx: SettingsWorld, label: string, error: string) => {
    setHub(ctx, label, [], error);
  },
);

step("Codex is signed in here as {string}", (ctx: SettingsWorld, email: string) => {
  setProviders(ctx, [
    codexHere(email, {
      checkedAt: iso(NOW_MS - 60_000),
      windows: [limitsWindow(40, 3_600_000)],
    }),
  ]);
});

step("Codex has a reset credit banked", (ctx: SettingsWorld) => {
  setProviders(ctx, [
    codexHere("sam@example.com", {
      checkedAt: iso(NOW_MS),
      windows: [limitsWindow(90, 3_600_000)],
      resetCredits: { availableCount: 1, nextExpiresAt: iso(NOW_MS + 27 * 86_400_000) },
    }),
  ]);
});

// --- An account that spent its weekly allowance -----------------------------------------------

const DAY_MS = 86_400_000;
const weeklyWindow = (usedPercent: number, resetsInMs: number) => ({
  id: "secondary",
  kind: "weekly",
  label: "Weekly",
  usedPercent,
  resetsAt: iso(NOW_MS + resetsInMs),
  windowDurationMins: 7 * 24 * 60,
});
const codexAccount = (id: string, windows: ReadonlyArray<unknown>) => ({
  ...codexHere(`${id}@example.com`, { checkedAt: iso(NOW_MS), windows }),
  instanceId: `codex_${id}`,
  displayName: id === "main" ? "Codex" : id,
});

step("two Codex accounts with all their 5-hour quota left", (ctx: SettingsWorld) => {
  const windows = [limitsWindow(0, 2 * 3_600_000), weeklyWindow(10, 5 * DAY_MS)];
  setProviders(ctx, [codexAccount("main", windows), codexAccount("spare", windows)]);
});

step("one of them has spent its whole weekly allowance", (ctx: SettingsWorld) => {
  const [main] = mc(ctx).usageLimits.providers;
  setProviders(ctx, [
    main,
    codexAccount("spare", [limitsWindow(0, 2 * 3_600_000), weeklyWindow(100, 3 * DAY_MS)]),
  ]);
});

/** The pooled window's line and its accounts' under it. */
const windowLines = (ctx: SettingsWorld, label: string): string[] => {
  const lines = codexLines(ctx);
  const from = lines.findIndex((line) => line.startsWith(`  ${label}: `));
  expect(from, pageText(ctx)).toBeGreaterThanOrEqual(0);
  const end = lines.findIndex((line, at) => at > from && !line.startsWith("    "));
  return lines.slice(from, end < 0 ? undefined : end);
};

step("Codex's 5-hour number counts only the other account's quota", (ctx: SettingsWorld) => {
  // One account's whole 5 hours out of the two accounts': half.
  const [pooled, main] = windowLines(ctx, "5-hour");
  expect(pooled).toContain("5-hour: 50% left");
  expect(main).toContain("Codex · 100% left");
});

step(
  "the spent account's session quota is expected back no sooner than its weekly reset",
  (ctx: SettingsWorld) => {
    const spare = windowLines(ctx, "5-hour").find((line) => line.includes("spare"));
    // Its own 5 hours reset in 2h, but the week only in 3 days.
    expect(spare).toContain("spare · 0% left · weekly allowance spent · resets in 3d 0h");
  },
);

// --- Plans of different sizes ------------------------------------------------------------------

const onPlan = (id: string, plan: string | undefined, usedPercent: number) => {
  const account = codexAccount(id, [limitsWindow(usedPercent, 2 * 3_600_000)]);
  return { ...account, auth: { ...account.auth, ...(plan ? { label: plan } : {}) } };
};
const [PRO, PLUS] = ["ChatGPT Pro 200 Subscription", "ChatGPT Plus Subscription"];

step(
  "a usage pool combines an exhausted ChatGPT Pro 200 (20x) account and an unused Plus (1x) account",
  (ctx: SettingsWorld) => {
    setProviders(ctx, [onPlan("main", PRO, 100), onPlan("spare", PLUS, 0)]);
  },
);

step("the user views the pooled limits", openLimits);

step(
  /^the pool shows (\d+)% remaining rather than (\d+)%$/,
  async (ctx: SettingsWorld, left: string, even: string) => {
    expect(windowLines(ctx, "5-hour")[0]).toContain(`5-hour: ${left}% left`);
    expect(await paneWords(ctx)).toContain(`5-hour: ${left}% left`);
    expect(pageText(ctx)).not.toContain(`${even}%`);
  },
);

step(
  "the Pro account's reset shows it restores {int}% of the pool",
  async (ctx: SettingsWorld, restored: number) => {
    // The account's line, which the page wraps, with the unused one's after it.
    const pro = windowLines(ctx, "5-hour").slice(1).join(" ").replace(/\s+/g, " ");
    const says = `resets in 2h 0m · pool +${restored}%`;
    expect(pro).toContain(`Codex · ${PRO} · 0% left · ${says}`);
    expect(await paneWords(ctx)).toContain(says);
    // The unused account's own reset hands nothing back.
    expect(pageText(ctx).match(/pool \+/g)).toHaveLength(1);
  },
);

step(
  "if any member of a pool has an unknown plan all members are weighted equally",
  async (ctx: SettingsWorld) => {
    for (const plan of [undefined, "ChatGPT Business Subscription"]) {
      setProviders(ctx, [
        onPlan("main", PRO, 100),
        onPlan("spare", PLUS, 0),
        onPlan("other", plan, 0),
      ]);
      await settle(ctx);
      expect(windowLines(ctx, "5-hour")[0]).toContain("5-hour: 67% left");
      expect(pageText(ctx)).toContain("pool +33%");
    }
  },
);

// --- One account several environments report ----------------------------------------------------

step(
  /^"([^"]*)" (?:last )?reported (?:the Claude account|the same account) on the (\w+) plan (an hour|a minute) ago$/,
  (ctx: SettingsWorld, label: string, plan: string, ago: string) => {
    mc(ctx).memberLimits.set(linkMachine(ctx, label).id, {
      providers: [
        {
          ...codexHere("sam@example.com", {
            checkedAt: iso(NOW_MS - (ago === "an hour" ? 3_600_000 : 60_000)),
            windows: [limitsWindow(40, 3_600_000)],
          }),
          instanceId: "claudeAgent",
          driver: "claudeAgent",
          displayName: "Claude",
          auth: { status: "authenticated", email: "sam@example.com", label: plan },
        },
      ] as never,
      sources: [],
    });
  },
);

step("the user views limits for all environments", openLimits);

step("the Claude limit names the Max plan", (ctx: SettingsWorld) => {
  const text = pageText(ctx);
  expect(text).toContain("Claude · 1 account");
  expect(text).toContain("Claude · Max · 60% left");
  expect(text).not.toContain("Team");
});

step("the user views limits", openLimits);
step("the user opens Limits", openLimits);
step("the user opens limits", openLimits);

// providers/usage-limits.feature: xAI leaves out the usage percentage until the
// account has metered use, so the MC reports no windows and nothing unavailable.
step(
  "Grok is signed in with a subscription and has not used any metered credit yet",
  (ctx: SettingsWorld) => {
    setProviders(ctx, [
      codexHere("sam@example.com", {
        checkedAt: iso(NOW_MS),
        windows: [limitsWindow(40, 3_600_000)],
      }),
      {
        ...codexHere("dev@example.com", { checkedAt: iso(NOW_MS), windows: [] }),
        instanceId: "grok",
        driver: "grok",
        displayName: "Grok",
      },
    ]);
  },
);

// xAI's billing period, as the MC turns it into a window: no usage percentage reads as 0% used.
const GROK_PERIODS: Record<string, { kind: "weekly" | "monthly"; label: string; resets: string }> =
  {
    "a complete weekly billing period": {
      kind: "weekly",
      label: "Weekly",
      resets: "2026-10-05T00:00:00.000Z",
    },
    "a complete monthly billing period": {
      kind: "monthly",
      label: "Monthly",
      resets: "2026-10-01T00:00:00.000Z",
    },
  };

step(
  /^xAI reports (a complete weekly billing period|a complete monthly billing period|an incomplete billing period) without a usage percentage$/,
  (ctx: SettingsWorld, period: string) => {
    const billing = GROK_PERIODS[period];
    const windows = billing
      ? [
          {
            id: billing.kind,
            kind: billing.kind,
            label: billing.label,
            usedPercent: 0,
            resetsAt: billing.resets,
          },
        ]
      : [];
    setProviders(ctx, [
      {
        ...codexHere("dev@example.com", { checkedAt: iso(NOW_MS), windows }),
        instanceId: "grok",
        driver: "grok",
        displayName: "Grok",
      },
    ]);
  },
);

step(
  /^Grok's (weekly|monthly) window reads 0% used with its reset time$/,
  async (ctx: SettingsWorld, kind: string) => {
    const grok = sectionState(ctx)
      .lines.map((line) => line.trim())
      .filter((line) => line !== "");
    const label = kind === "weekly" ? "Weekly" : "Monthly";
    const resets = kind === "weekly" ? "resets in 11d 14h" : "resets in 7d 14h";
    expect(grok).toContain("Grok · 1 account");
    expect(grok).toContain(`${label}: 100% left`);
    expect(grok).toContain(`Grok · 100% left · ${resets}`);
    expect(await paneWords(ctx)).toContain(`${label}: 100% left`);
  },
);

step(
  "Grok's account is listed with the notice {string}",
  async (ctx: SettingsWorld, notice: string) => {
    const lines = sectionState(ctx).lines.map((line) => line.trim());
    expect(lines).toContain(`Grok: ${notice}`);
    expect(await paneWords(ctx)).toContain(`Grok: ${notice}`);
  },
);

step("it is not reported as not supported", (ctx: SettingsWorld) => {
  expect(pageText(ctx)).not.toContain("no subscription limits");
});

step(
  "Codex limits include the account {string} of the hub",
  async (ctx: SettingsWorld, account: string) => {
    const codex = codexLines(ctx).map((line) => line.trim());
    expect(codex[0]).toBe("Codex · 1 account");
    expect(codex).toContain("5-hour: 50% left · under pace");
    expect(codex).toContain(`${account} · Team hub · 50% left · resets in 2h 0m`);
    expect(await paneWords(ctx)).toContain(`${account} · Team hub · 50% left · resets in 2h 0m`);
  },
);

step("Codex limits count one account", async (ctx: SettingsWorld) => {
  const codex = codexLines(ctx).map((line) => line.trim());
  expect(codex[0]).toBe("Codex · 1 account");
  // The account is named once, as this machine signs it in; the hub adds no second line.
  expect(codex.filter((line) => line.includes("% left · resets"))).toHaveLength(1);
  expect(pageText(ctx)).not.toContain("codex-ops");
  expect(await paneWords(ctx)).toContain("Codex · 1 account");
});

step("usage says {string}", async (ctx: SettingsWorld, notice: string) => {
  // A long notice wraps across lines of the page.
  expect(
    sectionState(ctx)
      .lines.map((line) => line.trim())
      .join(" "),
  ).toContain(notice);
  expect(await paneWords(ctx)).toContain(notice);
});

step(
  "usage says this app must be updated to show {string}",
  async (ctx: SettingsWorld, label: string) => {
    const text = sectionState(ctx)
      .lines.map((line) => line.trim())
      .join(" ");
    expect(text).toContain(`${label} reports usage in a newer format`);
    expect(text).toContain("Update this app");
    expect(await paneWords(ctx)).toContain("Update this app");
  },
);

type LimitsWorld = SettingsWorld & { resetOutcome?: string };

/** Spending a credit spends only the credit the payload names in the fake's limits too. */
function spendInFake(
  ctx: SettingsWorld,
  payload: { instanceId?: string; sourceId?: string; accountId?: string; creditId?: string },
): void {
  const server = ctx.fake!.settings;
  const spend = (limits: Record<string, unknown>) => {
    const credits = limits.resetCredits as
      | {
          availableCount: number;
          nextCreditId?: string;
          options?: Array<{ creditId: string; availableCount: number }>;
        }
      | undefined;
    if (!credits) return;
    const { nextCreditId, options, ...rest } = credits;
    limits.resetCredits = {
      ...rest,
      ...(options === undefined
        ? {}
        : {
            options: options
              .map((option) =>
                option.creditId === payload.creditId
                  ? { ...option, availableCount: option.availableCount - 1 }
                  : option,
              )
              .filter((option) => option.availableCount > 0),
          }),
      availableCount: Math.max(0, credits.availableCount - 1),
      ...(nextCreditId !== undefined && nextCreditId !== payload.creditId ? { nextCreditId } : {}),
    };
  };
  if (payload.instanceId !== undefined) {
    for (const provider of server.usageLimits.providers as unknown as Array<
      Record<string, unknown>
    >) {
      if (provider.instanceId === payload.instanceId && provider.usageLimits)
        spend(provider.usageLimits as Record<string, unknown>);
    }
  } else if (payload.sourceId !== undefined) {
    for (const source of server.usageLimits.sources as unknown as Array<Record<string, unknown>>) {
      if (source.id !== payload.sourceId) continue;
      for (const account of (source.accounts ?? []) as Array<Record<string, unknown>>) {
        if (account.id === payload.accountId && account.usageLimits)
          spend(account.usageLimits as Record<string, unknown>);
      }
    }
  }
  server.emitUsageLimits();
}

/** The MC's answer to a reset credit: `resetOutcome`, or a reset that spends it. */
function answerResets(ctx: LimitsWorld): void {
  fixture(ctx);
  ctx.fake!.settings.on("provider.consumeResetCredit", (payload) => {
    const outcome = ctx.resetOutcome ?? "reset";
    if (outcome === "reset") spendInFake(ctx, payload ?? {});
    return { outcome };
  });
}

// --- providers/usage-limits.feature: Claude banks resets by kind ------------------------------
// The options are worded as the MC words them (`ClaudeResetCredits`).

const HOUR = 3_600_000;

step("Claude has two weekly resets and a Fable reset banked", (ctx: LimitsWorld) => {
  answerResets(ctx);
  setProviders(ctx, [
    {
      ...codexHere("sam@example.com", {
        checkedAt: iso(NOW_MS),
        windows: [limitsWindow(90, HOUR)],
        resetCredits: {
          availableCount: 3,
          nextCreditId: "grant-weekly",
          nextExpiresAt: iso(NOW_MS + 30 * HOUR),
          options: [
            {
              creditId: "grant-weekly",
              label: "Weekly reset",
              description: "Refills your weekly limit.",
              availableCount: 2,
              expiresAt: iso(NOW_MS + 75 * HOUR),
            },
            {
              creditId: "grant-fable",
              label: "Fable reset",
              description:
                "Refills your Fable allowance and gives back what Fable used on your weekly limit. It doesn't reset your whole week.",
              availableCount: 1,
              expiresAt: iso(NOW_MS + 30 * HOUR),
            },
          ],
        },
      }),
      instanceId: "claude",
      driver: "claudeAgent",
      displayName: "Claude",
    },
  ]);
});

step(
  "each kind shows how many are banked and when the next one expires",
  async (ctx: LimitsWorld) => {
    const rows = sectionState(ctx).rows.filter((row) => row.id.startsWith("credit-"));
    expect(rows.map((row) => row.text.trim().replace(/\s+/g, " "))).toEqual([
      expect.stringContaining("Use Weekly reset for Claude 2 banked · next expires in 3d 3h"),
      expect.stringContaining("Use Fable reset for Claude 1 banked · next expires in 1d 6h"),
    ]);
    const drawn = await paneWords(ctx);
    expect(drawn).toContain("2 banked · next expires in 3d 3h");
    expect(drawn).toContain("1 banked · next expires in 1d 6h");
  },
);

step("the user chooses to use the Fable reset", async (ctx: LimitsWorld) => {
  await chooseRow(ctx, "Use Fable reset for Claude");
});

step(
  "the user is asked first, and told it refills only the Fable limit",
  async (ctx: LimitsWorld) => {
    const asked = sectionState(ctx).confirm?.lines.join(" ") ?? "";
    expect(asked).toContain("Use Fable reset for Claude? Refills your Fable allowance");
    expect(asked).toContain("It doesn't reset your whole week.");
    expect(asked).not.toContain("clears the current limits");
    expect(await paneWords(ctx)).toContain("Refills your Fable allowance");
    expect(ctx.fake!.settings.callsTo("provider.consumeResetCredit")).toEqual([]);
  },
);

step("the Fable reset is used and no other", async (ctx: LimitsWorld) => {
  await settle(ctx);
  expect(
    ctx.fake!.settings.callsTo("provider.consumeResetCredit").map((call) => call.payload),
  ).toEqual([{ instanceId: "claude", creditId: "grant-fable" }]);
  const rows = sectionState(ctx).rows.filter((row) => row.id.startsWith("credit-"));
  expect(rows).toHaveLength(1);
  expect(rows[0]!.text).toContain("Use Weekly reset for Claude");
  expect(rows[0]!.text).toContain("2 banked");
  expect(await paneWords(ctx)).toContain("Fable reset: Reset applied.");
});

step("the user uses the reset credit and confirms", async (ctx: LimitsWorld) => {
  answerResets(ctx);
  await openLimits(ctx);
  await chooseRow(ctx, "Use a reset credit for Codex");
  // Spending a credit asks first.
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain("Use a reset credit for Codex?");
  expect(ctx.fake!.settings.callsTo("provider.consumeResetCredit")).toEqual([]);
  await pressKey(ctx, "y");
  await settle(ctx);
});

// --- settings/usage.feature: notices, leaving, and spending a credit ---

step("Codex could not read its limits", (ctx: SettingsWorld) => {
  setProviders(ctx, [
    codexHere("sam@example.com", {
      checkedAt: iso(NOW_MS),
      windows: [],
      unavailable: { reason: "probeFailed" },
    }),
  ]);
});

// The MC's own message for a Codex that needs signing in (providers/codex usage limits).
const CODEX_SIGN_IN_MESSAGE = "Codex CLI is not authenticated. Run `codex login` and try again.";

step("Codex is not signed in", (ctx: SettingsWorld) => {
  setProviders(ctx, [
    codexHere("sam@example.com", {
      checkedAt: iso(NOW_MS),
      windows: [],
      unavailable: { reason: "probeFailed", message: CODEX_SIGN_IN_MESSAGE },
    }),
  ]);
});

step(
  "the Codex limit says to sign in with {string}",
  async (ctx: SettingsWorld, command: string) => {
    await settle(ctx);
    // A long notice wraps across lines of the page.
    const page = sectionState(ctx)
      .lines.map((line) => line.trim())
      .join(" ");
    expect(page).toContain(`Codex: ${CODEX_SIGN_IN_MESSAGE}`);
    expect(page).toContain(command);
  },
);

step("it does not say {string}", (ctx: SettingsWorld, text: string) => {
  expect(pageText(ctx)).not.toContain(text);
});

step("no provider reports limits", (ctx: SettingsWorld) => {
  setProviders(ctx, []);
});

step("the user leaves usage", async (ctx: SettingsWorld) => {
  await pressKey(ctx, "Esc");
  await settle(ctx);
});

step("limits are no longer followed", (ctx: SettingsWorld) => {
  expect(sectionState(ctx).id).not.toBe("usageLimits");
  expect(ctx.fake!.settings.usageLimitWatchers()).toBe(0);
});

step(
  /^limits show (\d+) reset credits? banked for Codex$/,
  async (ctx: SettingsWorld, count: string) => {
    await settle(ctx);
    const row = sectionState(ctx).rows.find((entry) => entry.id.startsWith("credit-"));
    if (count === "0") {
      expect(row).toBeUndefined();
      expect(pageText(ctx)).not.toContain("banked");
    } else {
      expect(row?.text).toContain(`${count} banked`);
      expect(await paneWords(ctx)).toContain(`${count} banked`);
    }
  },
);

step("the credit is spent on the Codex instance", (ctx: SettingsWorld) => {
  expect(
    ctx.fake!.settings.callsTo("provider.consumeResetCredit").map((call) => call.payload),
  ).toEqual([{ instanceId: "codex" }]);
});

step("the user starts to use the reset credit but cancels", async (ctx: SettingsWorld) => {
  await openLimits(ctx);
  await chooseRow(ctx, "Use a reset credit for Codex");
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain("Use a reset credit for Codex?");
  await pressKey(ctx, "n");
  await settle(ctx);
});

step("the credit is still banked", async (ctx: SettingsWorld) => {
  expect(ctx.fake!.settings.callsTo("provider.consumeResetCredit")).toEqual([]);
  expect(sectionState(ctx).confirm).toBeNull();
  const row = sectionState(ctx).rows.find((entry) => entry.id.startsWith("credit-"));
  expect(row?.text).toContain("1 banked");
  expect(await paneWords(ctx)).toContain("1 banked");
});

const RESET_IN: Record<string, number> = {
  "2 hours": 2 * 3_600_000,
  "1 minute": 60_000,
  "45 seconds": 45_000,
  "1 second": 1_000,
  "0 seconds": 0,
};

step(
  new RegExp(`^a limit window that resets in (${Object.keys(RESET_IN).join("|")})$`),
  (ctx: SettingsWorld, left: string) => {
    setProviders(ctx, [
      codexHere("sam@example.com", {
        checkedAt: iso(NOW_MS),
        windows: [limitsWindow(40, RESET_IN[left]!)],
      }),
    ]);
  },
);

step("the limit says {string}", async (ctx: SettingsWorld, wording: string) => {
  expect(codexLines(ctx).join("\n")).toContain(wording);
  expect(await paneWords(ctx)).toContain(wording);
});

const RESET_OUTCOMES: Record<string, string> = {
  "no rate-limit window is in use": "nothingToReset",
  "the account has no credit left": "noCredit",
  "the credit was redeemed on another device": "alreadyRedeemed",
};

step(
  new RegExp(`^(${Object.keys(RESET_OUTCOMES).join("|")})$`),
  (ctx: LimitsWorld, situation: string) => {
    ctx.resetOutcome = RESET_OUTCOMES[situation]!;
  },
);

step("the credit is spent through the hub", (ctx: SettingsWorld) => {
  // The hub's credit, not this machine's: only that clears the hub's own cooldown.
  expect(
    ctx.fake!.settings.callsTo("provider.consumeResetCredit").map((call) => call.payload),
  ).toEqual([{ sourceId: HUB_ID, accountId: "codex-ops.json", creditId: "credit-1" }]);
  expect((ctx.host!.state.get("status") as { text: string }).text).toBe(
    "Reset applied. Your windows have cleared.",
  );
});

// --- Reading usage again, and checking limits -------------------------------------------------
// The one "refresh" the scenarios name is the open page's own row.

step("the MC cannot read usage", (ctx: SettingsWorld) => {
  usageAnsweredBy.add(ctx);
  mc(ctx).on("server.getUsageSummary", () => {
    throw new Error("scan failed");
  });
});

step("the MC can read usage again", (ctx: SettingsWorld) => {
  usageAnsweredBy.add(ctx);
  mc(ctx).on("server.getUsageSummary", (payload) => ({
    contractVersion: 6,
    readAt: new Date(ctx.nowMs ?? Date.now()).toISOString(),
    ...(payload as object),
    buckets: [],
    sources: [],
    pricing: { status: "fresh", source: "litellm", knownModels: 0 },
    scanDurationMs: 1,
  }));
});

step("the user refreshes usage", async (ctx: SettingsWorld) => {
  await chooseRow(
    ctx,
    sectionState(ctx).id === "usageLimits" ? "Check limits now" : "Read usage again",
  );
});

step("the usage of this environment is shown", (ctx: SettingsWorld) => {
  expect(pageText(ctx)).toContain("No usage in this window.");
  expect(pageText(ctx)).not.toContain("could not report usage");
});

step("the MC is asked for the latest model prices", (ctx: SettingsWorld) => {
  expect(ctx.fake!.settings.callsTo("server.refreshUsageRates")).toHaveLength(1);
});

step("usage is read again", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(ctx.fake!.settings.callsTo("server.getUsageSummary")).toHaveLength(2);
});

step("limits were checked two minutes ago", async (ctx: SettingsWorld) => {
  await openLimits(ctx);
  expect(ctx.fake!.settings.callsTo("server.refreshProviders")).toHaveLength(1);
  await pressKey(ctx, "Esc");
  await settle(ctx);
  ctx.nowMs = (ctx.nowMs ?? NOW_MS) + 2 * 60_000;
  clockMoved.add(ctx);
});

step("the limits are not checked again", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(ctx.fake!.settings.callsTo("server.refreshProviders")).toHaveLength(1);
});

step("the limits are checked again", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(ctx.fake!.settings.callsTo("server.refreshProviders")).toHaveLength(2);
});

step("two Codex accounts", (ctx: SettingsWorld) => {
  // The later reset is the first account's instance, so the order is the page's own.
  setProviders(ctx, [
    codexHere("late@example.com", {
      checkedAt: iso(NOW_MS),
      windows: [limitsWindow(60, 3 * 3_600_000)],
    }),
    {
      ...codexHere("soon@example.com", {
        checkedAt: iso(NOW_MS),
        windows: [limitsWindow(40, 3_600_000)],
      }),
      instanceId: "codex-work",
    },
  ]);
});

step("Codex shows one 5-hour number made up of both accounts", async (ctx: SettingsWorld) => {
  const codex = codexLines(ctx).map((line) => line.trim());
  expect(codex[0]).toBe("Codex · 2 accounts");
  expect(codex.filter((line) => line.startsWith("5-hour:"))).toHaveLength(1);
  expect(codex.find((line) => line.startsWith("5-hour:"))).toStartWith("5-hour: 50% left");
  expect(await paneWords(ctx)).toContain("5-hour: 50% left");
});

step("the account that resets soonest comes first", (ctx: SettingsWorld) => {
  const resets = codexLines(ctx)
    .filter((line) => line.includes("% left · resets"))
    .map((line) =>
      line
        .trim()
        .split(" · ")
        .find((part) => part.startsWith("resets")),
    );
  expect(resets).toEqual(["resets in 1h 0m", "resets in 3h 0m"]);
});

// --- Even pace -------------------------------------------------------------------------------

/** A Codex account with half of a 5-hour window left, `elapsed` of the way through it. */
const pacedAccount = (name: string, elapsed: number | null) =>
  codexAccount(name, [
    elapsed === null
      ? { id: "primary", kind: "session", label: "5-hour", usedPercent: 50 }
      : limitsWindow(50, (1 - elapsed) * 5 * 3_600_000),
  ]);

step("two Codex accounts whose 5-hour windows are 25% and 75% through", (ctx: SettingsWorld) => {
  setProviders(ctx, [pacedAccount("early", 0.25), pacedAccount("late", 0.75)]);
});

/** What stands under an account's own line in Codex's 5-hour window, up to the next account. */
const underAccount = (ctx: SettingsWorld, name: string): string | undefined => {
  const lines = windowLines(ctx, "5-hour").map((line) => line.trim());
  const at = lines.findIndex((line) => line.startsWith(`${name} · 50% left`));
  expect(at, lines.join("\n")).toBeGreaterThan(0);
  return lines[at + 1];
};

step(
  "Codex's pooled limit marks where each account's usage would be at an even pace",
  async (ctx: SettingsWorld) => {
    // Twelve cells, six of them left. An even pace leaves 75% (nine cells) a quarter of the
    // way through, and 25% (three) three quarters of the way.
    expect(underAccount(ctx, "early")).toStartWith("██████░░░|░░");
    expect(underAccount(ctx, "late")).toStartWith("███|██░░░░░░");
    expect(pageText(ctx)).toContain("| in a bar marks what an even pace would have left.");
    expect(await paneWords(ctx)).toContain("██████░░░|░░");
  },
);

step("each account's pace is also said in words", (ctx: SettingsWorld) => {
  expect(underAccount(ctx, "early")).toEndWith(" ahead of pace");
  expect(underAccount(ctx, "late")).toEndWith(" under pace");
});

step("an account whose window timing is unknown gets no mark", async (ctx: SettingsWorld) => {
  setProviders(ctx, [pacedAccount("early", 0.25), pacedAccount("untimed", null)]);
  await settle(ctx);
  expect(underAccount(ctx, "early")).toStartWith("██████░░░|░░");
  const lines = windowLines(ctx, "5-hour").map((line) => line.trim());
  expect(lines.filter((line) => line.includes("|"))).toHaveLength(1);
  expect(lines).toContain("untimed · 50% left");
  expect(underAccount(ctx, "untimed") ?? "").not.toMatch(/[|█░]|pace/);
});

// --- Accounts without an email, on the hubs of two environments --------------------------------
// Hubs of before the plugin was one share their source's id between environments, and a hub's
// files their names. The MC says where each hub is (`endpoint`, usage_limits_steps.exs).

/** What this environment and the "laptop" each read of a hub, the laptop finding more used. */
function hubsRead(ctx: SettingsWorld, here: string, laptop: string): void {
  const read = (endpoint: string, usedPercent: number, agoMs: number) => ({
    id: "shared",
    kind: "cliproxyapi",
    label: "CLIProxyAPI",
    checkedAt: iso(NOW_MS - agoMs),
    origin: new URL(endpoint).origin,
    endpoint,
    accounts: [
      {
        id: "shared.json",
        driver: "codex",
        usageLimits: {
          checkedAt: iso(NOW_MS - agoMs),
          windows: [limitsWindow(usedPercent, 2 * 3_600_000)],
        },
      },
    ],
  });
  const link = linkMachine(ctx, "laptop");
  const server = mc(ctx);
  server.usageLimits = { ...server.usageLimits, sources: [read(here, 20, 60_000)] as never };
  server.memberLimits.set(link.id, { providers: [], sources: [read(laptop, 60, 0)] as never });
}

interface HubsWorld extends SettingsWorld {
  /** What the limits page shows of Codex for each pair of hubs. */
  hubPages?: { page: string; pane: string }[];
}

/** Codex's quota on the limits page and on the screen, however its lines wrap. */
async function anonymousQuotas(ctx: SettingsWorld) {
  const page = codexLines(ctx).join(" ").split(/\s+/).join(" ");
  return { page, pane: await paneWords(ctx) };
}

step(
  "two CLIProxyAPI hubs have accounts without email sharing a filename and source identifier",
  (ctx: SettingsWorld) => {
    fixture(ctx);
  },
);

step(
  "the hubs have different remote origins or run locally on different machines",
  async (ctx: HubsWorld) => {
    ctx.hubPages = [];
    for (const [here, laptop] of [
      ["http://hub-one.test:8317", "http://hub-two.test:8317"],
      // A hub on each machine, at the address each knows its own by.
      ["http://127.0.0.1:8317", "http://127.0.0.1:8317"],
      ["http://localhost:8317", "http://localhost:8317"],
    ] as const) {
      hubsRead(ctx, here, laptop);
      await openLimits(ctx);
      ctx.hubPages.push(await anonymousQuotas(ctx));
      await runPaletteCommand(ctx, "Open usage");
    }
  },
);

step("Usage Limits shows both quotas", (ctx: HubsWorld) => {
  expect(ctx.hubPages).toHaveLength(3);
  for (const { page, pane } of ctx.hubPages!) {
    for (const text of [page, pane]) {
      // Two accounts, half of whose quota together is what both have left.
      expect(text).toContain("Codex · 2 accounts 5-hour: 60% left");
      expect(text).toContain("shared · This machine · CLIProxyAPI · 80% left");
      expect(text).toContain("shared · laptop · CLIProxyAPI · 40% left");
    }
  }
});

step(
  "two environments report the same email-less account from the same remote hub",
  async (ctx: HubsWorld) => {
    hubsRead(ctx, "http://hub-one.test:8317", "http://hub-one.test:8317");
    await openLimits(ctx);
  },
);

step("Usage Limits counts its quota once", async (ctx: SettingsWorld) => {
  const { page, pane } = await anonymousQuotas(ctx);
  for (const text of [page, pane]) {
    // As the environment that read the hub last found it.
    expect(text).toContain("Codex · 1 account 5-hour: 40% left");
    expect(text.match(/shared · /g)).toHaveLength(1);
    expect(text).not.toContain("80% left");
  }
});

// --- A machine the user switched off --------------------------------------------------------

step(
  "the environments {string} and {string} each report Codex limits",
  async (ctx: SettingsWorld, here: string, there: string) => {
    fixture(ctx).local.label = here;
    const limits = { checkedAt: iso(NOW_MS), windows: [limitsWindow(40, 3_600_000)] };
    const codexOn = (machine: string) => ({
      ...codexHere(`sam@${machine}.example`, limits),
      displayName: `Codex on ${machine}`,
    });
    setProviders(ctx, [codexOn(here)]);
    mc(ctx).memberLimits.set(linkMachine(ctx, there).id, {
      providers: [codexOn(there)] as never,
      sources: [],
    });
    ctx.hostOptions = {
      ...ctx.hostOptions,
      environments: {
        list: async () => [
          {
            key: "env-local",
            label: here,
            origin: "http://127.0.0.1:3780",
            route: "thisMachine",
            machine: undefined,
            current: true,
            removable: false,
            extendable: false,
            learned: [],
            origins: ["http://127.0.0.1:3780"],
          },
        ],
        reach: () => Promise.reject(new Error("There is no other environment to ask.")),
        pair: () => Promise.reject(new Error("There is no other environment to pair with.")),
        remove: () => {},
        open: () => {},
      },
    };
    await openLimits(ctx);
    expect(codexLines(ctx)[0]).toBe("Codex · 2 accounts");
  },
);

/** The machines whose Codex accounts the page on screen lists, by the account's name there. */
const codexAccounts = (ctx: SettingsWorld) =>
  codexLines(ctx).flatMap((line) => line.match(/Codex on (\w+)/)?.[1] ?? []);

step("the user switches {string} off in Connections", async (ctx: SettingsWorld, label: string) => {
  await runPaletteCommand(ctx, "Environments");
  expect(await paneWords(ctx)).toContain(`${label} connected · Enter switches it off`);
  await chooseRow(ctx, "Enter switches it off");
  expect(await paneWords(ctx)).toContain(`${label} switched off · Enter switches it on`);
});

step("limits show only the Codex limits of {string}", async (ctx: SettingsWorld, label: string) => {
  await runPaletteCommand(ctx, "Usage limits");
  expect(codexLines(ctx)[0]).toBe("Codex · 1 account");
  expect(codexAccounts(ctx)).toEqual([label]);
  expect(ctx.fake!.settings.usageLimitWatchers()).toBe(1);
});

// From the palette this time, over the page that shows the limits.
step("the user switches {string} back on", async (ctx: SettingsWorld, label: string) => {
  await runPaletteCommand(ctx, `Switch ${label} on`);
});

step("limits show the Codex limits of both again", async (ctx: SettingsWorld) => {
  await settle(ctx);
  expect(sectionState(ctx).id).toBe("usageLimits");
  expect(codexLines(ctx)[0]).toBe("Codex · 2 accounts");
  expect(codexAccounts(ctx).toSorted()).toEqual(["laptop", "server"]);
  expect(ctx.fake!.settings.usageLimitWatchers()).toBe(2);
});
