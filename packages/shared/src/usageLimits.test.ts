import {
  EnvironmentId,
  ProviderDriverKind,
  ProviderInstanceId,
  type ServerProvider,
  UsageLimitSourceId,
} from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";
import * as DateTime from "effect/DateTime";

import {
  type LimitAccount,
  isUsageLimitsCommand,
  collectProviderUsageLimits,
  sameUsageLimitCommandCoverage,
  withUsageLimitsCommands,
  collectLimitAccounts,
  collectLimitNotices,
  collectLimitPools,
  elapsedShare,
  formatResetsIn,
  limitsNotice,
  paceOf,
  providersWithLimits,
  remainingPercent,
} from "./usageLimits.ts";

const now = Date.parse("2026-09-03T12:00:00.000Z");
const iso = (at: number) => DateTime.formatIso(DateTime.makeUnsafe(at));

const window = {
  id: "five_hour",
  kind: "session",
  label: "Session",
  usedPercent: 40,
  windowDurationMins: 300,
  resetsAt: "2026-09-03T14:00:00.000Z",
} as const;

function provider(overrides: Partial<ServerProvider>): ServerProvider {
  return {
    instanceId: ProviderInstanceId.make("codex"),
    driver: ProviderDriverKind.make("codex"),
    enabled: true,
    installed: true,
    version: null,
    status: "ready",
    auth: { status: "authenticated" },
    checkedAt: "2026-09-03T11:00:00.000Z",
    models: [],
    slashCommands: [],
    skills: [],
    ...overrides,
  };
}

describe("pace", () => {
  it("places the clock three fifths through a five-hour window with two hours left", () => {
    expect(elapsedShare(window, now)).toBeCloseTo(0.6);
    expect(paceOf(window, now)).toBe("under");
    expect(paceOf({ ...window, usedPercent: 62 }, now)).toBe("on");
    expect(paceOf({ ...window, usedPercent: 80 }, now)).toBe("ahead");
  });

  it("has no pace without a reset or a duration", () => {
    expect(paceOf({ ...window, resetsAt: undefined }, now)).toBeNull();
    expect(paceOf({ ...window, windowDurationMins: undefined }, now)).toBeNull();
    expect(formatResetsIn({ ...window, resetsAt: undefined }, now)).toBeNull();
  });

  it("phrases the reset as a countdown", () => {
    expect(formatResetsIn(window, now)).toBe("resets in 2h 0m");
    expect(formatResetsIn({ ...window, resetsAt: "2026-09-06T15:30:00.000Z" }, now)).toBe(
      "resets in 3d 3h",
    );
    expect(formatResetsIn({ ...window, resetsAt: "2026-09-03T11:00:00.000Z" }, now)).toBe(
      "resets now",
    );
    expect(formatResetsIn({ ...window, resetsAt: "2026-09-03T12:00:45.000Z" }, now)).toBe(
      "resets momentarily",
    );
    expect(formatResetsIn({ ...window, resetsAt: "2026-09-03T12:01:00.000Z" }, now)).toBe(
      "resets in 1m",
    );
  });
});

describe("limitsNotice", () => {
  it("explains empty bars and passes provider messages through", () => {
    const checkedAt = "2026-09-03T11:00:00.000Z";
    expect(limitsNotice({ checkedAt, windows: [window] })).toBeNull();
    expect(limitsNotice({ checkedAt, windows: [] })).toBe("No limits reported.");
    expect(limitsNotice({ checkedAt, windows: [], unavailable: { reason: "unsupported" } })).toBe(
      "This account has no subscription limits.",
    );
    expect(
      limitsNotice({
        checkedAt,
        windows: [],
        unavailable: { reason: "probeFailed", message: "Codex timed out." },
      }),
    ).toBe("Codex timed out.");
  });
});

describe("providersWithLimits", () => {
  it("keeps only usable providers whose driver reports limits at all", () => {
    const limits = { checkedAt: "2026-09-03T11:00:00.000Z", windows: [window] };
    const codex = provider({ usageLimits: limits });
    expect(
      providersWithLimits([
        codex,
        provider({
          instanceId: ProviderInstanceId.make("cursor"),
          driver: ProviderDriverKind.make("cursor"),
        }),
        provider({
          instanceId: ProviderInstanceId.make("off"),
          enabled: false,
          usageLimits: limits,
        }),
        provider({
          instanceId: ProviderInstanceId.make("gone"),
          installed: false,
          usageLimits: limits,
        }),
        provider({
          instanceId: ProviderInstanceId.make("shadow"),
          availability: "unavailable",
          usageLimits: limits,
        }),
      ]),
    ).toEqual([codex]);
  });
});

describe("pools", () => {
  const checkedAt = "2026-09-03T11:00:00.000Z";
  const weekly = {
    id: "seven_day",
    kind: "weekly",
    label: "Weekly",
    windowDurationMins: 7 * 24 * 60,
    resetsAt: "2026-09-06T12:00:00.000Z",
  } as const;
  const claude = ProviderDriverKind.make("claudeAgent");
  const source = {
    id: UsageLimitSourceId.make("hub"),
    kind: "cliproxy" as const,
    label: "hub",
    checkedAt,
  };
  const laptop = { entry: { target: { label: "Laptop" } } };

  it("merges one account reported natively on two environments and by a hub into one entry", () => {
    const native = provider({
      driver: claude,
      instanceId: ProviderInstanceId.make("claude"),
      auth: { status: "authenticated", email: "Same@example.com" },
      usageLimits: { checkedAt, windows: [{ ...window, usedPercent: 40 }] },
    });
    const input = new Map([
      [EnvironmentId.make("env-a"), { ...laptop, serverConfig: { providers: [native] } }],
      [
        EnvironmentId.make("env-b"),
        {
          entry: { target: { label: "Desktop" } },
          serverConfig: {
            providers: [
              {
                ...native,
                usageLimits: {
                  checkedAt: "2026-09-03T11:30:00.000Z",
                  windows: [{ ...window, usedPercent: 55 }],
                },
              },
            ],
            usageLimitSources: [
              {
                ...source,
                accounts: [
                  {
                    id: "claude-same@example.com.json",
                    driver: claude,
                    email: "same@example.com",
                    plan: "Claude Subscription",
                    usageLimits: { checkedAt, windows: [{ ...window, usedPercent: 10 }] },
                  },
                ],
              },
            ],
          },
        },
      ],
    ]);
    const accounts = collectLimitAccounts(input);
    expect(accounts).toHaveLength(1);
    expect(accounts[0]).toMatchObject({
      key: "env-a:claude",
      sourceLabel: null,
      // Desktop's read is fresher, so its credits and its redeem are the ones on show.
      redeem: { environmentId: "env-b", input: { instanceId: "claude" } },
      environments: [
        { environmentId: "env-a", label: "Laptop" },
        { environmentId: "env-b", label: "Desktop" },
      ],
    });
    // The fresher native snapshot wins; the hub row is pre-filtered by email.
    expect(accounts[0]?.limits.windows[0]?.usedPercent).toBe(55);
  });

  it("takes windows from a fresher hub read but credits and redeem from the native instance", () => {
    const native = provider({
      driver: claude,
      instanceId: ProviderInstanceId.make("claude"),
      auth: { status: "authenticated", email: "same@example.com" },
      usageLimits: {
        checkedAt,
        windows: [{ ...window, usedPercent: 40 }],
        resetCredits: { availableCount: 2 },
      },
    });
    const input = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [native],
            usageLimitSources: [
              {
                ...source,
                accounts: [
                  {
                    id: "claude-same@example.com.json",
                    driver: claude,
                    email: "same@example.com",
                    usageLimits: {
                      checkedAt: "2026-09-03T11:30:00.000Z",
                      windows: [{ ...window, usedPercent: 55 }],
                    },
                  },
                ],
              },
            ],
          },
        },
      ],
    ]);
    const [account] = collectLimitAccounts(input);
    expect(account?.limits.windows[0]?.usedPercent).toBe(55);
    expect(account?.limits.resetCredits?.availableCount).toBe(2);
    expect(account?.redeem).toEqual({ environmentId: "env-a", input: { instanceId: "claude" } });
    expect(account?.environments).toEqual([{ environmentId: "env-a", label: "Laptop" }]);
  });

  it("redeems through the hub when it holds a credit, even with a fresher native read", () => {
    const native = provider({
      driver: claude,
      instanceId: ProviderInstanceId.make("claude"),
      auth: { status: "authenticated", email: "same@example.com" },
      usageLimits: {
        checkedAt: "2026-09-03T11:30:00.000Z",
        windows: [{ ...window, usedPercent: 40 }],
        resetCredits: { availableCount: 3, nextCreditId: "native-credit" },
      },
    });
    const input = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [native],
            usageLimitSources: [
              {
                ...source,
                accounts: [
                  {
                    id: "claude-same@example.com.json",
                    driver: claude,
                    email: "same@example.com",
                    usageLimits: {
                      checkedAt,
                      windows: [{ ...window, usedPercent: 55 }],
                      resetCredits: { availableCount: 2, nextCreditId: "hub-credit" },
                    },
                  },
                ],
              },
            ],
          },
        },
      ],
    ]);
    const [account] = collectLimitAccounts(input);
    // Only the hub path clears the routing cooldown it holds for this account.
    expect(account?.redeem).toEqual({
      environmentId: "env-a",
      input: { sourceId: "hub", accountId: "claude-same@example.com.json", creditId: "hub-credit" },
    });
    // The fresher native balance is still the one shown.
    expect(account?.limits.resetCredits?.availableCount).toBe(3);
  });

  describe("credits that come in kinds", () => {
    const later = "2026-09-03T11:30:00.000Z";
    const weeklyReset = {
      creditId: "weekly-1",
      label: "Weekly reset",
      description: "Refills your weekly limit.",
      availableCount: 2,
      expiresAt: "2026-09-20T12:00:00.000Z",
    };
    const fableReset = {
      creditId: "fable-1",
      label: "Fable reset",
      description: "Refills your Fable allowance.",
      availableCount: 1,
    };
    const kinds = {
      availableCount: 3,
      nextCreditId: "weekly-1",
      options: [weeklyReset, fableReset],
    };
    type Limits = NonNullable<ServerProvider["usageLimits"]>;
    const native = (at: string, resetCredits: Limits["resetCredits"]) =>
      provider({
        driver: claude,
        instanceId: ProviderInstanceId.make("claude"),
        auth: { status: "authenticated", email: "same@example.com" },
        usageLimits: { checkedAt: at, windows: [window], resetCredits },
      });
    const hub = (at: string, resetCredits: Limits["resetCredits"]) => ({
      ...source,
      accounts: [
        {
          id: "claude.json",
          driver: claude,
          email: "same@example.com",
          usageLimits: { checkedAt: at, windows: [window], resetCredits },
        },
      ],
    });
    const on = (
      label: string,
      providers: readonly ServerProvider[],
      usageLimitSources: ReturnType<typeof hub>[] = [],
    ) => ({ entry: { target: { label } }, serverConfig: { providers, usageLimitSources } });
    const targets = (account: LimitAccount | undefined) =>
      account?.resets.map((reset) => [reset.key, reset.redeem.environmentId, reset.redeem.input]);

    it("lists each kind in the MC's order, redeemed by its own credit", () => {
      const [account] = collectLimitAccounts(
        new Map([[EnvironmentId.make("env-a"), on("Laptop", [native(checkedAt, kinds)])]]),
      );
      expect(account?.resets).toMatchObject([weeklyReset, fableReset]);
      expect(targets(account)).toEqual([
        ["Weekly reset", "env-a", { instanceId: "claude", creditId: "weekly-1" }],
        ["Fable reset", "env-a", { instanceId: "claude", creditId: "fable-1" }],
      ]);
    });

    it("tells two kinds of one label apart", () => {
      const twice = { ...kinds, options: [weeklyReset, { ...weeklyReset, creditId: "weekly-2" }] };
      const [account] = collectLimitAccounts(
        new Map([[EnvironmentId.make("env-a"), on("Laptop", [native(checkedAt, twice)])]]),
      );
      expect(new Set(account?.resets.map((reset) => reset.key)).size).toBe(2);
    });

    it("reads no kinds, or none left, as one total", () => {
      for (const options of [undefined, [], [{ ...fableReset, availableCount: 0 }]]) {
        const credits = { availableCount: 1, ...(options ? { options } : {}) };
        const [account] = collectLimitAccounts(
          new Map([[EnvironmentId.make("env-a"), on("Laptop", [native(checkedAt, credits)])]]),
        );
        expect(account?.resets).toEqual([]);
        expect(account?.redeem?.input).toEqual({ instanceId: "claude" });
      }
    });

    it("takes the kinds and their target from the environment read last", () => {
      const [account] = collectLimitAccounts(
        new Map([
          [EnvironmentId.make("env-a"), on("Laptop", [native(checkedAt, kinds)])],
          [
            EnvironmentId.make("env-b"),
            on("Desktop", [
              native(later, {
                availableCount: 1,
                options: [{ ...fableReset, creditId: "fable-2" }],
              }),
            ]),
          ],
        ]),
      );
      expect(targets(account)).toEqual([
        ["Fable reset", "env-b", { instanceId: "claude", creditId: "fable-2" }],
      ]);
    });

    it("uses an instance's kinds on the instance, though a hub holds a credit too", () => {
      const providers = [native(later, kinds)];
      const sources = [hub(checkedAt, { availableCount: 1, nextCreditId: "hub-credit" })];
      const [account] = collectLimitAccounts(
        new Map([[EnvironmentId.make("env-a"), on("Laptop", providers, sources)]]),
      );
      // The hub's credit is not the kind the user is asked about, and the hub
      // does not know the instance's credits.
      expect(targets(account)).toEqual([
        ["Weekly reset", "env-a", { instanceId: "claude", creditId: "weekly-1" }],
        ["Fable reset", "env-a", { instanceId: "claude", creditId: "fable-1" }],
      ]);
      expect(account?.redeem?.input).toEqual({ instanceId: "claude" });
      const report = collectProviderUsageLimits(
        ProviderInstanceId.make("claude"),
        providers,
        sources,
        now,
      );
      expect(report?.accounts[0]?.resetCreditInput).toEqual({ instanceId: "claude" });
    });

    it("uses the hub's total when the hub was read last", () => {
      const providers = [native(checkedAt, kinds)];
      const sources = [hub(later, { availableCount: 1, nextCreditId: "hub-credit" })];
      const throughHub = { sourceId: "hub", accountId: "claude.json", creditId: "hub-credit" };
      const [account] = collectLimitAccounts(
        new Map([[EnvironmentId.make("env-a"), on("Laptop", providers, sources)]]),
      );
      expect(account?.resets).toEqual([]);
      expect(account?.redeem?.input as unknown).toEqual(throughHub);
      const report = collectProviderUsageLimits(
        ProviderInstanceId.make("claude"),
        providers,
        sources,
        now,
      );
      expect(report?.accounts[0]?.resetCreditInput as unknown).toEqual(throughHub);
    });

    it("sends a hub's kinds to the hub", () => {
      const [account] = collectLimitAccounts(
        new Map([
          [
            EnvironmentId.make("env-a"),
            on(
              "Laptop",
              [native(checkedAt, kinds)],
              [hub(later, { ...kinds, options: [fableReset] })],
            ),
          ],
        ]),
      );
      expect(targets(account)).toEqual([
        [
          "Fable reset",
          "env-a",
          { sourceId: "hub", accountId: "claude.json", creditId: "fable-1" },
        ],
      ]);
    });
  });

  it("redeems on the environment whose snapshot supplied the credits on show", () => {
    const stale = provider({
      auth: { status: "authenticated", email: "same@example.com" },
      usageLimits: {
        checkedAt,
        windows: [window],
        resetCredits: { availableCount: 0 },
      },
    });
    const fresh = {
      ...stale,
      usageLimits: {
        checkedAt: "2026-09-03T11:30:00.000Z",
        windows: [window],
        resetCredits: { availableCount: 2 },
      },
    };
    const input = new Map([
      [EnvironmentId.make("env-a"), { ...laptop, serverConfig: { providers: [stale] } }],
      [
        EnvironmentId.make("env-b"),
        { entry: { target: { label: "Desktop" } }, serverConfig: { providers: [fresh] } },
      ],
    ]);
    const [account] = collectLimitAccounts(input);
    expect(account?.limits.resetCredits?.availableCount).toBe(2);
    expect(account?.redeem).toEqual({ environmentId: "env-b", input: { instanceId: "codex" } });
  });

  it("uses the freshest hub credit and its environment even when the account is also native", () => {
    const native = provider({
      auth: { status: "authenticated", email: "same@example.com" },
      usageLimits: { checkedAt, windows: [window], resetCredits: { availableCount: 1 } },
    });
    const hubAccount = {
      id: "codex-same.json",
      driver: native.driver,
      email: "same@example.com",
      usageLimits: {
        checkedAt: "2026-09-03T11:30:00.000Z",
        windows: [window],
        resetCredits: { availableCount: 2, nextCreditId: "credit-2" },
      },
    };
    const input = new Map([
      [EnvironmentId.make("env-a"), { ...laptop, serverConfig: { providers: [native] } }],
      [
        EnvironmentId.make("env-b"),
        {
          ...laptop,
          serverConfig: {
            providers: [],
            usageLimitSources: [{ ...source, accounts: [hubAccount] }],
          },
        },
      ],
    ]);
    const [account] = collectLimitAccounts(input);
    expect(account?.limits.resetCredits?.availableCount).toBe(2);
    expect(account?.redeem).toEqual({
      environmentId: "env-b",
      input: { sourceId: "hub", accountId: "codex-same.json", creditId: "credit-2" },
    });
    hubAccount.usageLimits.resetCredits.availableCount = 0;
    expect(collectLimitAccounts(input)[0]?.limits.resetCredits?.availableCount).toBe(0);
  });

  it("keeps distinct hub accounts redeemable through their own source", () => {
    const hubAccounts = ["first", "second"].map((id) => ({
      id,
      driver: ProviderDriverKind.make("codex"),
      email: `${id}@example.com`,
      usageLimits: {
        checkedAt,
        windows: [window],
        resetCredits: { availableCount: 2, nextCreditId: `${id}-credit` },
      },
    }));
    const input = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [],
            usageLimitSources: [{ ...source, accounts: hubAccounts }],
          },
        },
      ],
    ]);
    expect(collectLimitAccounts(input).map((account) => account.redeem)).toEqual(
      hubAccounts.map((account) => ({
        environmentId: "env-a",
        input: { sourceId: "hub", accountId: account.id, creditId: `${account.id}-credit` },
      })),
    );
  });

  it("does not give old credits the timestamp of a newer window-only read", () => {
    const snapshots = [
      { checkedAt, windows: [window], resetCredits: { availableCount: 2 } },
      { checkedAt: "2026-09-03T12:00:00.000Z", windows: [window] },
      {
        checkedAt: "2026-09-03T11:30:00.000Z",
        windows: [window],
        resetCredits: { availableCount: 1 },
      },
    ];
    const input = new Map(
      snapshots.map((usageLimits, i) => [
        EnvironmentId.make(`env-${i}`),
        {
          ...laptop,
          serverConfig: {
            providers: [
              provider({
                auth: { status: "authenticated", email: "same@example.com" },
                usageLimits,
              }),
            ],
          },
        },
      ]),
    );
    const [account] = collectLimitAccounts(input);
    expect(account?.limits.checkedAt).toBe("2026-09-03T12:00:00.000Z");
    expect(account?.limits.resetCredits?.availableCount).toBe(1);
    expect(account?.redeem?.environmentId).toBe("env-2");
  });

  it("names an environment once however many of its instances share the account", () => {
    const shared = provider({
      auth: { status: "authenticated", email: "same@example.com" },
      usageLimits: { checkedAt, windows: [window] },
    });
    const input = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [shared, { ...shared, instanceId: ProviderInstanceId.make("work") }],
          },
        },
      ],
    ]);
    expect(collectLimitAccounts(input)[0]?.environments).toEqual([
      { environmentId: "env-a", label: "Laptop" },
    ]);
  });

  it("keys a hub account without an email by hub, so two environments on one hub share it", () => {
    const seat = {
      id: "claude-team-seat.json",
      driver: claude,
      usageLimits: { checkedAt, windows: [window] },
    };
    const hub = { ...source, accounts: [seat] };
    const input = new Map([
      [EnvironmentId.make("env-a"), { ...laptop, serverConfig: { usageLimitSources: [hub] } }],
      [
        EnvironmentId.make("env-b"),
        { entry: { target: { label: "Desktop" } }, serverConfig: { usageLimitSources: [hub] } },
      ],
    ]);
    const accounts = collectLimitAccounts(input);
    expect(accounts.map((account) => account.key)).toEqual(["hub:claude-team-seat.json"]);
    expect(accounts[0]?.displayName).toBe("claude-team-seat");
  });

  it.each([
    { on: ["http://hub.test:8317", "http://hub.test:8317"], accounts: 1 },
    { on: ["http://hub.test:8317", "http://other.test:8317"], accounts: 2 },
    // A loopback address is each machine's own.
    { on: ["http://127.0.0.1:8317", "http://127.0.0.1:8317"], accounts: 2 },
    { on: ["http://localhost:8317", "http://localhost:8317"], accounts: 2 },
    { on: ["http://[::1]:8317", "http://[::1]:8317"], accounts: 2 },
  ])("tells the hubs at $on apart by where they are", ({ on, accounts }) => {
    const seat = {
      id: "claude-team-seat.json",
      driver: claude,
      usageLimits: { checkedAt, windows: [window] },
    };
    const input = new Map(
      on.map((endpoint, index) => [
        EnvironmentId.make(`env-${index}`),
        {
          ...laptop,
          serverConfig: { usageLimitSources: [{ ...source, endpoint, accounts: [seat] }] },
        },
      ]),
    );
    const collected = collectLimitAccounts(input);
    expect(collected).toHaveLength(accounts);
    expect(new Set(collected.map((account) => account.key)).size).toBe(accounts);
  });

  it("pools windows by id across accounts and orders resets by when they land", () => {
    const input = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [],
            usageLimitSources: [
              {
                ...source,
                accounts: [
                  {
                    id: "a",
                    driver: claude,
                    usageLimits: {
                      checkedAt,
                      windows: [
                        { ...window, usedPercent: 80, resetsAt: "2026-09-03T13:00:00.000Z" },
                        { ...weekly, usedPercent: 20 },
                      ],
                    },
                  },
                  {
                    id: "b",
                    driver: claude,
                    usageLimits: {
                      checkedAt,
                      windows: [{ ...window, usedPercent: 40 }],
                    },
                  },
                  {
                    id: "c",
                    driver: ProviderDriverKind.make("codex"),
                    usageLimits: { checkedAt, windows: [{ ...weekly, usedPercent: 50 }] },
                  },
                  {
                    id: "unsupported",
                    driver: claude,
                    usageLimits: {
                      checkedAt,
                      windows: [],
                      unavailable: { reason: "unsupported" as const },
                    },
                  },
                ],
              },
            ],
          },
        },
      ],
    ]);
    const pools = collectLimitPools(collectLimitAccounts(input), now);
    expect(pools.map((pool) => [pool.driver, pool.accounts.length])).toEqual([
      ["claudeAgent", 2],
      ["codex", 1],
    ]);
    const [session, week] = pools[0]!.windows;
    // A member with no reset has no clock, so it does not vote on pace.
    const untimed = collectLimitPools(
      collectLimitAccounts(input).map((account) =>
        account.key === "hub:b"
          ? {
              ...account,
              limits: {
                ...account.limits,
                windows: account.limits.windows.map((w) => ({ ...w, resetsAt: undefined })),
              },
            }
          : account,
      ),
      now,
    );
    // Only a votes: 80% used, 80% elapsed.
    expect(untimed[0]?.windows[0]?.pace).toBe("on");
    // a is 80% through its window and b 60%: the pool is 70% elapsed, 60% used.
    expect(session).toMatchObject({
      id: "five_hour",
      remainingPercent: 40,
      usedPercent: 60,
      pace: "under",
    });
    expect(
      session?.resets.map((reset) => [reset.member.account.key, reset.restoresPercent]),
    ).toEqual([
      ["hub:a", 40],
      ["hub:b", 20],
    ]);
    expect(week).toMatchObject({ id: "seven_day", remainingPercent: 80, members: [{}] });
    // Codex reports `primary` for both its five-hour and (on Go) monthly window.
    const mixed = collectLimitPools(
      [
        ...collectLimitAccounts(input),
        {
          key: "go",
          driver: claude,
          displayName: "Go",
          email: undefined,
          plan: undefined,
          accentColor: undefined,
          environments: [],
          sourceLabel: null,
          redeem: null,
          resets: [],
          limits: {
            checkedAt,
            windows: [
              {
                id: "five_hour",
                kind: "monthly",
                label: "Monthly",
                usedPercent: 82,
                windowDurationMins: 30 * 24 * 60,
                resetsAt: "2026-09-14T12:00:00.000Z",
              },
            ],
          },
        },
      ],
      now,
    );
    expect(mixed[0]?.windows.map((window) => [window.kind, window.members.length])).toEqual([
      ["session", 2],
      ["weekly", 1],
      ["monthly", 1],
    ]);
    // Session resets determine the account order for every row.
    expect(session?.members.map((member) => member.account.key)).toEqual(["hub:a", "hub:b"]);
    expect(pools[0]?.accounts.map((account) => account.key)).toEqual(["hub:a", "hub:b"]);
  });
});

describe("pooled account columns", () => {
  const weekly = {
    ...window,
    id: "seven_day",
    kind: "weekly",
    label: "Weekly",
    windowDurationMins: 7 * 24 * 60,
  } as const;
  const account = (key: string, windows: LimitAccount["limits"]["windows"]): LimitAccount => ({
    resets: [],
    key,
    driver: ProviderDriverKind.make("claudeAgent"),
    displayName: key,
    email: undefined,
    plan: undefined,
    accentColor: undefined,
    environments: [],
    sourceLabel: "Hub",
    redeem: null,
    limits: { checkedAt: "2026-09-03T11:00:00.000Z", windows },
  });
  const keys = (pool: ReturnType<typeof collectLimitPools>[number]) =>
    pool.windows.map((row) =>
      row.columns.map((member) => (member.window ? member.account.key : null)),
    );

  it("keeps session columns across rows with opposite reset and usage orders", () => {
    const accounts = [
      account("a", [
        { ...weekly, usedPercent: 80, resetsAt: "2026-09-05T12:00:00.000Z" },
        { ...window, usedPercent: 10, resetsAt: "2026-09-03T15:00:00.000Z" },
      ]),
      account("b", [
        { ...weekly, usedPercent: 20, resetsAt: "2026-09-06T12:00:00.000Z" },
        { ...window, usedPercent: 90, resetsAt: "2026-09-03T13:00:00.000Z" },
      ]),
    ];
    const [pool] = collectLimitPools(accounts, now);
    expect(pool!.accounts.map((account) => account.key)).toEqual(["b", "a"]);
    expect(keys(pool!)).toEqual([
      ["b", "a"],
      ["b", "a"],
    ]);
    expect(pool!.windows[1]!.resets.map((reset) => reset.member.account.key)).toEqual(["a", "b"]);
    expect(pool!.windows[1]!.remainingPercent).toBe(50);
    expect(keys(collectLimitPools(accounts.toReversed(), now)[0]!)).toEqual(keys(pool!));
  });

  it("preserves gaps without counting missing windows toward pooled quota", () => {
    const [pool] = collectLimitPools(
      [
        account("a", [window]),
        account("b", [
          { ...window, resetsAt: "2026-09-03T15:00:00.000Z" },
          { ...weekly, usedPercent: 80 },
        ]),
        account("c", [weekly]),
      ],
      now,
    );
    expect(keys(pool!)).toEqual([
      ["a", "b", null],
      [null, "b", "c"],
    ]);
    expect(pool!.windows[1]!.members.map((member) => member.account.key)).toEqual(["b", "c"]);
    expect(pool!.windows[1]!.remainingPercent).toBe(40);
    expect(pool!.windows[1]!.resets.map((reset) => reset.restoresPercent)).toEqual([40, 20]);
  });

  it("falls back to weekly resets when no account reports a session", () => {
    const [pool] = collectLimitPools(
      [
        account("a", [{ ...weekly, resetsAt: "2026-09-06T12:00:00.000Z" }]),
        account("b", [{ ...weekly, resetsAt: "2026-09-05T12:00:00.000Z" }]),
      ],
      now,
    );
    expect(keys(pool!)).toEqual([["b", "a"]]);
  });

  it("sorts unknown resets last and breaks ties consistently", () => {
    const accounts = [
      account("z", [{ ...window, resetsAt: undefined }]),
      account("b", [window]),
      account("a", [window]),
      account("y", [{ ...window, resetsAt: "invalid" }]),
    ];
    expect(keys(collectLimitPools(accounts, now)[0]!)).toEqual([["a", "b", "y", "z"]]);
    expect(keys(collectLimitPools(accounts.toReversed(), now)[0]!)).toEqual([["a", "b", "y", "z"]]);
  });
});

describe("an account whose weekly allowance is spent", () => {
  const session = {
    id: "primary",
    kind: "session",
    label: "5-hour",
    usedPercent: 0 as number,
    windowDurationMins: 300,
    resetsAt: "2026-09-03T14:00:00.000Z" as string | undefined,
  } as const;
  const week = {
    id: "secondary",
    kind: "weekly",
    label: "Weekly",
    usedPercent: 100,
    windowDurationMins: 7 * 24 * 60,
    resetsAt: "2026-09-06T12:00:00.000Z",
  } as const;
  const account = (key: string, windows: LimitAccount["limits"]["windows"]): LimitAccount => ({
    resets: [],
    key,
    driver: ProviderDriverKind.make("codex"),
    displayName: key,
    email: undefined,
    plan: undefined,
    accentColor: undefined,
    environments: [],
    sourceLabel: null,
    redeem: null,
    limits: { checkedAt: "2026-09-03T11:00:00.000Z", windows },
  });
  const free = account("free", [session, { ...week, usedPercent: 20 }]);
  const pool = (...accounts: LimitAccount[]) => collectLimitPools(accounts, now)[0]!.windows[0]!;
  const back = (own: Partial<typeof session>, weekly = {}) => {
    const row = pool(
      free,
      account("spent", [
        { ...session, ...own },
        { ...week, ...weekly },
      ]),
    );
    return row.resets
      .filter((reset) => reset.member.account.key === "spent")
      .map((reset) => [iso(reset.at), reset.restoresPercent]);
  };

  it("adds no session quota to the pool, and says when it is back", () => {
    const row = pool(free, account("spent", [session, week]));
    // One account has all of its session left and the other none: half the pool.
    expect(row.remainingPercent).toBe(50);
    const spent = row.members.find((member) => member.account.key === "spent");
    expect(spent).toMatchObject({ weeklySpent: true, window: { usedPercent: 100 } });
    expect(formatResetsIn(spent!.window, now)).toBe("resets in 3d 0h");
    // Its session clock runs on, but it says nothing about a session that cannot be used.
    expect(elapsedShare(spent!.window, now)).toBeNull();
    // The other account is three fifths through its window having used none of it.
    expect(row.pace).toBe("under");
  });

  it("gives back what the weekly reset frees, and no sooner than the session allows", () => {
    // The session resets before the week does: all of it, half the pool, is back with the week.
    expect(back({ usedPercent: 30 })).toEqual([["2026-09-06T12:00:00.000Z", 50]]);
    // Spent past the weekly reset, the session is back at its own.
    const later = "2026-09-06T14:00:00.000Z";
    expect(back({ usedPercent: 100, resetsAt: later })).toEqual([[later, 50]]);
    // Partly spent past it, the week gives back the 70% it still has: 35 points of the pool.
    expect(back({ usedPercent: 30, resetsAt: later })).toEqual([["2026-09-06T12:00:00.000Z", 35]]);
  });

  it("estimates nothing without a weekly reset to come", () => {
    expect(back({}, { resetsAt: undefined })).toEqual([]);
    expect(back({}, { resetsAt: "2026-09-03T11:00:00.000Z" })).toEqual([]);
    expect(back({ usedPercent: 100, resetsAt: undefined })).toEqual([]);
  });

  it("keeps the session of a Claude account that spent one model's week", () => {
    const row = pool(free, account("opus", [session, { ...week, id: "seven_day_opus" }]));
    expect(row.remainingPercent).toBe(100);
    expect(row.members.some((member) => member.weeklySpent)).toBe(false);
  });
});

describe("pooled limits of plans of different sizes", () => {
  type Kind = "session" | "weekly" | "monthly";
  const account = (
    key: string,
    driver: string,
    plan: string | undefined,
    usedPercent: number,
    hoursLeft: number | null,
    kind: Kind,
  ): LimitAccount => ({
    key,
    driver: ProviderDriverKind.make(driver),
    displayName: key,
    email: undefined,
    plan,
    accentColor: undefined,
    environments: [],
    sourceLabel: null,
    redeem: null,
    resets: [],
    limits: {
      checkedAt: iso(now),
      windows: [
        {
          id: kind,
          kind,
          label: kind,
          usedPercent,
          windowDurationMins: 600,
          ...(hoursLeft === null ? {} : { resetsAt: iso(now + hoursLeft * 3_600_000) }),
        },
      ],
    },
  });
  const pooled = (accounts: LimitAccount[]) => {
    const [found] = collectLimitPools(accounts, now)[0]!.windows;
    return {
      left: found!.remainingPercent,
      pace: found!.pace,
      restores: Object.fromEntries(
        found!.resets.map((reset) => [reset.member.account.key, reset.restoresPercent]),
      ),
    };
  };
  const pair = (driver: string, big: string | undefined, small: string, kind: Kind = "session") =>
    pooled([
      account("big", driver, big, 100, 9, kind),
      account("small", driver, small, 0, 1, kind),
    ]);
  const PLUS = "ChatGPT Plus Subscription";

  it("counts each Codex account by its plan's capacity, session and week", () => {
    for (const kind of ["session", "weekly"] as const)
      expect(pair("codex", "ChatGPT Pro 200 Subscription", PLUS, kind)).toEqual({
        left: 5,
        // The big plan's clock counts as its quota does: 95% spent, a seventh elapsed.
        pace: "ahead",
        restores: { big: 95, small: 0 },
      });
    expect(pair("codex", "ChatGPT Pro 100 Subscription", PLUS).left).toBe(17);
  });

  it("weighs the clock by the same shares as the spend", () => {
    // Evenly, 50% used and 50% elapsed would read as on pace.
    expect(
      pooled([
        account("big", "codex", "ChatGPT Pro 200 Subscription", 50, 1, "session"),
        account("small", "codex", PLUS, 50, 9, "session"),
      ]).pace,
    ).toBe("under");
    // An account with no clock has no say in the pace, whatever its size.
    expect(
      pooled([
        account("big", "codex", "ChatGPT Pro 200 Subscription", 100, null, "session"),
        account("small", "codex", PLUS, 50, 5, "session"),
      ]).pace,
    ).toBe("on");
  });

  it("counts Claude accounts by their plan in the session alone", () => {
    const [ultra, max, pro] = ["Ultra", "Max", "Pro"].map((plan) => `Claude ${plan} Subscription`);
    expect(pair("claudeAgent", ultra, pro!).left).toBe(5);
    expect(pair("claudeAgent", ultra, max!).left).toBe(20);
    expect(pair("claudeAgent", ultra, pro!, "weekly").left).toBe(50);
  });

  it("counts every account the same once one plan's capacity is unknown", () => {
    const even = { left: 50, restores: { big: 50, small: 0 } };
    expect(pair("codex", undefined, PLUS)).toMatchObject(even);
    expect(pair("codex", "ChatGPT Business Subscription", PLUS)).toMatchObject(even);
    expect(pair("codex", "ChatGPT Pro 200 Subscription", PLUS, "monthly")).toMatchObject(even);
    expect(
      pair("claudeAgent", "Claude Team Subscription", "Claude Pro Subscription"),
    ).toMatchObject(even);
    expect(pair("grok", "ChatGPT Pro 200 Subscription", PLUS)).toMatchObject(even);
    const three = pooled([
      account("big", "codex", "ChatGPT Pro 200 Subscription", 100, 9, "session"),
      account("small", "codex", PLUS, 0, 1, "session"),
      account("unknown", "codex", undefined, 0, 1, "session"),
    ]);
    expect(three).toMatchObject({ left: 67, restores: { big: 33 } });
  });
});

describe("the plan of an account several environments report", () => {
  const read = (label: string, minutesAgo: number, plan: string | undefined) => ({
    entry: { target: { label } },
    serverConfig: {
      providers: [
        provider({
          auth: {
            status: "authenticated",
            email: "me@example.com",
            ...(plan === undefined ? {} : { label: plan }),
          },
          usageLimits: {
            checkedAt: iso(now - minutesAgo * 60_000),
            windows: [window],
          },
        }),
      ],
    },
  });
  const planOf = (...reads: ReturnType<typeof read>[]) =>
    collectLimitAccounts(
      new Map(reads.map((each, at) => [EnvironmentId.make(`env-${at}`), each])),
    ).map((account) => account.plan);

  it("is the one the freshest read names, whichever comes first", () => {
    const old = read("laptop", 60, "Team");
    const fresh = read("server", 1, "Max");
    expect(planOf(old, fresh)).toEqual(["Max"]);
    expect(planOf(fresh, old)).toEqual(["Max"]);
  });

  it("is kept when a fresher read names none", () => {
    const old = read("laptop", 60, "Team");
    const middle = read("server", 30, "Max");
    const silent = read("phone", 1, undefined);
    for (const order of [
      [old, middle, silent],
      [old, silent, middle],
      [middle, old, silent],
      [middle, silent, old],
      [silent, old, middle],
      [silent, middle, old],
    ])
      expect(planOf(...order)).toEqual(["Max"]);
  });
});

describe("collectLimitNotices", () => {
  const checkedAt = "2026-09-03T11:00:00.000Z";
  const claude = ProviderDriverKind.make("claudeAgent");
  const laptop = { entry: { target: { label: "Laptop" } } };
  const hub = {
    id: UsageLimitSourceId.make("hub"),
    kind: "cliproxy" as const,
    label: "hub",
    checkedAt,
    accounts: [],
  };

  it("names failures and silence, skips unsupported accounts, and labels environments only when several", () => {
    const failed = provider({
      instanceId: ProviderInstanceId.make("claude"),
      driver: claude,
      displayName: "Claude Max",
      usageLimits: { checkedAt, windows: [], unavailable: { reason: "probeFailed" } },
    });
    const apiKey = provider({
      instanceId: ProviderInstanceId.make("api"),
      driver: claude,
      usageLimits: { checkedAt, windows: [], unavailable: { reason: "unsupported" } },
    });
    const silent = provider({ usageLimits: { checkedAt, windows: [] } });
    const one = new Map([
      [
        EnvironmentId.make("env-a"),
        {
          ...laptop,
          serverConfig: {
            providers: [failed, apiKey, silent],
            usageLimitSources: [
              hub,
              { ...hub, id: UsageLimitSourceId.make("down"), label: "down", error: "ECONNREFUSED" },
            ],
          },
        },
      ],
    ]);
    expect(collectLimitNotices(one)).toEqual([
      "Claude Max: Could not read limits.",
      "codex: No limits reported.",
      "hub: No accounts reported.",
      "down: ECONNREFUSED",
    ]);

    one.set(EnvironmentId.make("env-b"), {
      entry: { target: { label: "Desktop" } },
      serverConfig: { providers: [], usageLimitSources: [] },
    });
    expect(collectLimitNotices(one)[0]).toBe("Laptop · Claude Max: Could not read limits.");
  });
});

describe("/usage-limits", () => {
  const limits = { checkedAt: "2026-09-03T11:00:00.000Z", windows: [window] };
  const selected = provider({
    usageLimits: limits,
    auth: { status: "authenticated", email: "same@example.com" },
  });
  const sources = [
    {
      id: UsageLimitSourceId.make("hub"),
      kind: "cliproxy" as const,
      label: "Accounts",
      checkedAt: limits.checkedAt,
      accounts: [
        {
          id: "duplicate",
          driver: selected.driver,
          email: "SAME@example.com",
          usageLimits: limits,
        },
        { id: "oss", driver: selected.driver, plan: "Codex OSS", usageLimits: limits },
        { id: "other-provider", driver: ProviderDriverKind.make("claude"), usageLimits: limits },
      ],
    },
  ];

  it("uses hub credit balances and redemption targets in the composer, including native duplicates", () => {
    const hubs = sources.map((source) => ({
      ...source,
      accounts: source.accounts.map((account) => ({
        ...account,
        usageLimits: {
          ...account.usageLimits,
          resetCredits: { availableCount: 2, nextCreditId: `${account.id}-credit` },
        },
      })),
    }));
    const report = collectProviderUsageLimits(selected.instanceId, [selected], hubs, now);
    expect(report?.accounts[0]?.limits.resetCredits?.availableCount).toBe(2);
    expect(report?.accounts[0]?.resetCreditInput).toEqual({
      sourceId: "hub",
      accountId: "duplicate",
      creditId: "duplicate-credit",
    });
    expect(report?.accounts.find((account) => account.id === "hub:oss")?.resetCreditInput).toEqual({
      sourceId: "hub",
      accountId: "oss",
      creditId: "oss-credit",
    });
  });

  it("redeems a native duplicate through the hub even when the native snapshot is fresher", () => {
    const fresher = provider({
      usageLimits: {
        checkedAt: "2026-09-03T11:30:00.000Z",
        windows: [window],
        resetCredits: { availableCount: 3, nextCreditId: "native-credit" },
      },
      auth: { status: "authenticated", email: "same@example.com" },
    });
    const stale = [
      {
        id: UsageLimitSourceId.make("hub"),
        kind: "cliproxy" as const,
        label: "Accounts",
        checkedAt: limits.checkedAt,
        accounts: [
          {
            id: "duplicate",
            driver: fresher.driver,
            email: "SAME@example.com",
            usageLimits: {
              ...limits,
              resetCredits: { availableCount: 2, nextCreditId: "hub-credit" },
            },
          },
        ],
      },
    ];
    const report = collectProviderUsageLimits(fresher.instanceId, [fresher], stale, now);
    // Only redeeming through the hub clears the routing cooldown it holds for
    // this account, so the hub wins the path even with a staler balance.
    expect(report?.accounts[0]?.resetCreditInput).toEqual({
      sourceId: "hub",
      accountId: "duplicate",
      creditId: "hub-credit",
    });
    // The fresher native balance is still the one shown.
    expect(report?.accounts[0]?.limits.resetCredits?.availableCount).toBe(3);
  });

  it("keeps accounts and custom instances separate, filtering by driver", () => {
    const report = collectProviderUsageLimits(
      selected.instanceId,
      [
        selected,
        provider({
          instanceId: ProviderInstanceId.make("codex-work"),
          displayName: "Work",
          usageLimits: { ...limits, resetCredits: { availableCount: 2 } },
        }),
        provider({
          driver: ProviderDriverKind.make("claude"),
          instanceId: ProviderInstanceId.make("claude"),
          usageLimits: limits,
        }),
      ],
      sources,
      now,
    );
    expect(report?.createdAt).toBe("2026-09-03T12:00:00.000Z");
    expect(report?.accounts.map((account) => account.id)).toEqual([
      "codex",
      "codex-work",
      "hub:oss",
    ]);
    expect(report?.accounts[0]).toMatchObject({
      instanceId: selected.instanceId,
      email: selected.auth.email,
    });
    expect(report?.accounts[1]).toMatchObject({
      displayName: "Work",
      limits: { resetCredits: { availableCount: 2 } },
    });
    expect(report?.accounts[2]).toMatchObject({
      label: "Accounts · oss",
      sourceLabel: "CLI Proxy",
      plan: "Codex OSS",
    });
    expect(report?.notices).toEqual([]);
  });

  it("supports a source-only provider and keeps duplicates when the native probe failed", () => {
    expect(
      collectProviderUsageLimits(selected.instanceId, [provider({})], sources, now)?.accounts.map(
        (account) => account.id,
      ),
    ).toEqual(["hub:duplicate", "hub:oss"]);
    const failed = provider({ usageLimits: { ...limits, unavailable: { reason: "probeFailed" } } });
    expect(
      collectProviderUsageLimits(selected.instanceId, [failed], sources, now)?.accounts.map(
        (account) => account.id,
      ),
    ).toEqual(["codex", "hub:duplicate", "hub:oss"]);
    expect(collectProviderUsageLimits(selected.instanceId, [provider({})], [], now)).toBeNull();
    expect(
      collectProviderUsageLimits(
        selected.instanceId,
        [provider({ enabled: false, usageLimits: limits })],
        [],
        now,
      ),
    ).toBeNull();
  });

  it("surfaces source errors only for sources that carry the selected driver", () => {
    const failing = { ...sources[0]!, error: "token expired" };
    expect(
      collectProviderUsageLimits(selected.instanceId, [selected], [failing], now)?.notices,
    ).toEqual(["Accounts: token expired"]);
    const claudeOnly = { ...failing, accounts: failing.accounts.slice(2) };
    expect(
      collectProviderUsageLimits(selected.instanceId, [selected], [claudeOnly], now)?.notices,
    ).toEqual([]);
    // A read failure clears the accounts, so the error must not depend on a match.
    const unreadable = { ...failing, accounts: [] };
    expect(
      collectProviderUsageLimits(selected.instanceId, [selected], [unreadable], now)?.notices,
    ).toEqual(["Accounts: token expired"]);
    // A source-only provider still gets the report, carrying only the error.
    const sourceOnly = collectProviderUsageLimits(
      selected.instanceId,
      [provider({})],
      [unreadable],
      now,
    );
    expect(sourceOnly?.accounts).toEqual([]);
    expect(sourceOnly?.notices).toEqual(["Accounts: token expired"]);
  });

  it("advertises global and workspace commands only for providers present in Limits", () => {
    const withWorkspace = provider({
      workspaceSnapshots: [
        { cwd: "/tmp/project", checkedAt: limits.checkedAt, slashCommands: [], skills: [] },
      ],
    });
    const [supported] = withUsageLimitsCommands([withWorkspace], sources);
    expect(supported?.slashCommands.map((command) => command.name)).toEqual(["usage-limits"]);
    expect(
      supported?.workspaceSnapshots?.[0]?.slashCommands.map((command) => command.name),
    ).toEqual(["usage-limits"]);
    expect(withUsageLimitsCommands([withWorkspace], [])[0]?.slashCommands).toEqual([]);
    // A provider's own command of the same name is left alone without coverage.
    const ownCommand = provider({
      slashCommands: [{ name: "usage-limits", description: "Provider's own" }],
    });
    expect(withUsageLimitsCommands([ownCommand], [])[0]?.slashCommands).toEqual([
      { name: "usage-limits", description: "Provider's own" },
    ]);
    const unreadable = { ...sources[0]!, accounts: [], error: "token expired" };
    expect(
      withUsageLimitsCommands([withWorkspace], [unreadable])[0]?.slashCommands.map(
        (command) => command.name,
      ),
    ).toEqual(["usage-limits"]);
    expect(
      withUsageLimitsCommands([selected], [])[0]?.slashCommands.map((command) => command.name),
    ).toEqual(["usage-limits"]);
  });
});

describe("sameUsageLimitCommandCoverage", () => {
  const codexAccount = {
    id: "a",
    driver: ProviderDriverKind.make("codex"),
    usageLimits: { checkedAt: "2026-09-03T11:00:00.000Z", windows: [] },
  };
  const base = {
    id: UsageLimitSourceId.make("hub"),
    kind: "cliproxy" as const,
    label: "Accounts",
    checkedAt: "2026-09-03T11:00:00.000Z",
  };
  it("ignores quota movement but not the drivers offered the command", () => {
    const withCodex = [{ ...base, accounts: [codexAccount] }];
    const withCodexLater = [
      {
        ...base,
        accounts: [
          {
            ...codexAccount,
            usageLimits: { ...codexAccount.usageLimits, checkedAt: "2026-09-03T12:00:00.000Z" },
          },
        ],
      },
    ];
    expect(sameUsageLimitCommandCoverage(withCodex, withCodexLater)).toBe(true);
    expect(sameUsageLimitCommandCoverage(withCodex, [{ ...base, accounts: [] }])).toBe(false);
  });
  it("treats a failed read as a change in coverage, in both directions", () => {
    const empty = [{ ...base, accounts: [] }];
    const failed = [{ ...base, accounts: [], error: "token expired" }];
    expect(sameUsageLimitCommandCoverage(empty, failed)).toBe(false);
    expect(sameUsageLimitCommandCoverage(failed, empty)).toBe(false);
    expect(
      sameUsageLimitCommandCoverage(failed, [{ ...base, accounts: [], error: "still down" }]),
    ).toBe(true);
  });
});

describe("remainingPercent", () => {
  it("inverts and clamps the reported usage", () => {
    expect(remainingPercent(window)).toBe(60);
    expect(remainingPercent({ ...window, usedPercent: 0 })).toBe(100);
    expect(remainingPercent({ ...window, usedPercent: 100 })).toBe(0);
    expect(remainingPercent({ ...window, usedPercent: 33.4 })).toBe(67);
  });
});

describe("isUsageLimitsCommand", () => {
  it("recognizes only the standalone local action", () => {
    expect(isUsageLimitsCommand("  /USAGE-LIMITS\n")).toBe(true);
    expect(isUsageLimitsCommand("/usage-limits explain")).toBe(false);
    expect(isUsageLimitsCommand("Explain /usage-limits")).toBe(false);
    expect(isUsageLimitsCommand("/usage")).toBe(false);
  });
});
