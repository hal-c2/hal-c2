import { describe, expect, it } from "bun:test";
import * as Schema from "effect/Schema";

import { SshDeviceHostConfigs } from "./device.ts";
import { ProviderDriverKind, ProviderInstanceId } from "./providerInstance.ts";
import {
  ClientSettingsSchema,
  ClientSettingsPatch,
  DEFAULT_SERVER_SETTINGS,
  DEFAULT_SNOOZE_OPTIONS,
  MAX_SNOOZE_OPTIONS,
  McSettingsDocument,
  type ProjectSettingsOverrides,
  readSnoozeOptions,
  resolveProviderInstanceEnabled,
  ServerSettings,
  ServerSettingsError,
  ServerSettingsPatch,
} from "./settings.ts";

const decodeClientSettings = Schema.decodeUnknownSync(ClientSettingsSchema);
const decodeClientSettingsPatch = Schema.decodeUnknownSync(ClientSettingsPatch);
const encodeClientSettings = Schema.encodeSync(ClientSettingsSchema);
const decodeServerSettings = Schema.decodeUnknownSync(ServerSettings);
const decodeServerSettingsPatch = Schema.decodeUnknownSync(ServerSettingsPatch);
const encodeServerSettings = Schema.encodeSync(ServerSettings);
const decodeMcSettingsDocument = Schema.decodeUnknownSync(McSettingsDocument);
const decodeServerSettingsError = Schema.decodeUnknownSync(ServerSettingsError);

describe("McSettingsDocument", () => {
  it("reads the settings an MC shares across its cluster", () => {
    const reply = decodeMcSettingsDocument({
      settings: { defaultRuntimeMode: "full-access" },
      version: 3,
      shared: ["defaultRuntimeMode", "keybindings"],
    });
    expect(reply.shared).toEqual(["defaultRuntimeMode", "keybindings"]);
  });

  it("reads which settings the machine's policy locks", () => {
    const managedPolicy = { organization: "Acme", lockedSettings: ["defaultRuntimeMode"] };
    const reply = decodeMcSettingsDocument({ settings: {}, version: 3, managedPolicy });
    expect(reply.managedPolicy).toEqual(managedPolicy);
  });

  it("reads the limits the machine's policy sets, a mode it does not know included", () => {
    const managedPolicy = {
      organization: "Acme",
      lockedSettings: [],
      limits: {
        maxRuntimeMode: "a-later-mode",
        providers: {
          allowedDrivers: ["codex", "a-later-provider"],
          lockedInstanceFields: { codex: ["config.binaryPath", "environment"] },
        },
        webhookTasks: false,
        browserCookieImport: false,
        telemetry: false,
        clients: ["desktop", "a-later-client"],
        updates: { mode: "a-later-mode", allowNightly: false },
      },
    };
    const reply = decodeMcSettingsDocument({ settings: {}, version: 3, managedPolicy });
    expect(reply.managedPolicy).toEqual(managedPolicy);
  });

  it("reads an MC from before shared settings", () => {
    const reply = decodeMcSettingsDocument({ settings: {}, version: 0 });
    expect(reply).toEqual({ settings: {}, version: 0 });
  });
});

describe("ServerSettingsError", () => {
  it("names a locked setting and who manages it", () => {
    const error = decodeServerSettingsError({
      _tag: "ServerSettingsError",
      settingsPath: "/etc/hal-c2/policy.json",
      operation: "write-managed-setting",
      managedSetting: "defaultRuntimeMode",
      managedBy: "Acme",
      message: "defaultRuntimeMode is managed by Acme and cannot be changed.",
    });
    expect(error.message).toBe("defaultRuntimeMode is managed by Acme and cannot be changed.");
  });
});

describe("ServerSettings response streaming", () => {
  it("defaults to paragraph buffering", () => {
    expect(decodeServerSettings({}).responseStreamingMode).toBe("paragraph");
  });

  it.each(["turn", "paragraph"])(
    "round-trips %s as an environment setting and project override",
    (responseStreamingMode) => {
      const input = {
        responseStreamingMode,
        projectSettingsOverrides: { project: { responseStreamingMode } },
      };
      expect(encodeServerSettings(decodeServerSettings(input))).toMatchObject(input);
      expect(decodeServerSettingsPatch(input)).toEqual(input);
    },
  );

  it.each(["token", "unsupported"])("rejects %s in settings snapshots and writes", (mode) => {
    for (const input of [
      { responseStreamingMode: mode },
      { projectSettingsOverrides: { project: { responseStreamingMode: mode } } },
    ]) {
      expect(() => decodeServerSettings(input)).toThrow();
      expect(() => decodeServerSettingsPatch(input)).toThrow();
    }
  });
});

describe("ServerSettings source control hosts", () => {
  const token = { secret: { provider: "work", reference: "op://vault/github/token" } };

  it("reads that a token is saved, or its reference, and never a value", () => {
    const sourceControlHosts = {
      "github.com": { provider: "github", token: { valueRedacted: true } },
      "github.example.com": { provider: "github", token },
      "cafe.example.com": { provider: "gitcafe" },
    };
    expect(decodeServerSettings({ sourceControlHosts }).sourceControlHosts).toEqual(
      sourceControlHosts,
    );
    expect(decodeServerSettings({}).sourceControlHosts).toEqual({});
    expect(() =>
      decodeServerSettings({
        sourceControlHosts: { "github.com": { provider: "github", token: { value: "ghp_x" } } },
      }),
    ).toThrow();
  });

  it("writes a token, a reference, or null to remove a host or its token", () => {
    const patch = {
      sourceControlHosts: {
        "github.com": { provider: "github", token: { value: "ghp_x" } },
        "github.example.com": { provider: "github", token },
        "bitbucket.org": { provider: "bitbucket", email: null, token: null },
        "ghe.example.com": null,
      },
    };
    expect(decodeServerSettingsPatch(patch)).toEqual(patch);
  });
});

describe("ServerSettings offered source control hosts", () => {
  it("reads and writes a switch per host, none where the user set none", () => {
    const offeredSourceControlProviders = { gitlab: true, github: false };
    expect(
      decodeServerSettings({ offeredSourceControlProviders }).offeredSourceControlProviders,
    ).toEqual(offeredSourceControlProviders);
    expect(decodeServerSettings({}).offeredSourceControlProviders).toEqual({});
    const patch = { offeredSourceControlProviders: { gitlab: false } };
    expect(decodeServerSettingsPatch(patch)).toEqual(patch);
    expect(() =>
      decodeServerSettingsPatch({ offeredSourceControlProviders: { gitlab: null } }),
    ).toThrow();
  });
});

describe("ServerSettings observability (moved to the observability plugin)", () => {
  it("decodes a document that still holds the old endpoints, dropping the key", () => {
    const decoded = decodeServerSettings({
      observability: { otlpTracesUrl: "http://localhost:4318/v1/traces" },
    });
    expect("observability" in decoded).toBe(false);
    expect(
      "observability" in
        decodeServerSettingsPatch({
          observability: { otlpTracesUrl: "http://localhost:4318/v1/traces" },
        }),
    ).toBe(false);
  });
});

describe("ServerSettings keep awake", () => {
  it("is on in settings saved before it existed, and can be turned off", () => {
    expect(decodeServerSettings({}).keepAwakeWhileAgentsWork).toBe(true);
    const off = { keepAwakeWhileAgentsWork: false };
    expect(encodeServerSettings(decodeServerSettings(off))).toMatchObject(off);
    expect(decodeServerSettingsPatch(off)).toEqual(off);
  });
});

describe("ServerSettings native subagents", () => {
  it("keeps the provider's own subagents by default", () => {
    expect(decodeServerSettings({}).nativeSubagents).toBe("provider");
  });

  it.each(["provider", "hal-c2"])("round-trips %s", (nativeSubagents) => {
    const input = { nativeSubagents };
    expect(encodeServerSettings(decodeServerSettings(input))).toMatchObject(input);
    expect(decodeServerSettingsPatch(input)).toEqual(input);
  });

  it("rejects other values in snapshots and writes", () => {
    expect(() => decodeServerSettings({ nativeSubagents: "off" })).toThrow();
    expect(() => decodeServerSettingsPatch({ nativeSubagents: "off" })).toThrow();
  });
});

describe("ServerSettings snooze options", () => {
  it("starts with the five defaults and takes one to eight", () => {
    expect(decodeServerSettings({}).snoozeOptions).toEqual(DEFAULT_SNOOZE_OPTIONS);
    expect(DEFAULT_SNOOZE_OPTIONS).toHaveLength(5);
    const eight = Array.from({ length: MAX_SNOOZE_OPTIONS }, (_, index) => ({
      kind: "after" as const,
      minutes: index + 1,
    }));
    expect(decodeServerSettingsPatch({ snoozeOptions: eight }).snoozeOptions).toEqual(eight);
    expect(() =>
      decodeServerSettingsPatch({ snoozeOptions: [...eight, { kind: "after", minutes: 9 }] }),
    ).toThrow();
    // None would leave the snooze menu empty; a reset drops the key instead.
    expect(() => decodeServerSettingsPatch({ snoozeOptions: [] })).toThrow();
  });

  it("refuses options that are not a span or a time on a day", () => {
    for (const option of [
      { kind: "after", minutes: 0 },
      { kind: "after", minutes: 30 * 24 * 60 + 1 },
      { kind: "at", day: "someday", time: "09:00" },
      { kind: "at", day: "today", time: "9:00" },
      { kind: "at", day: "today", time: "24:00" },
    ]) {
      expect(() => decodeServerSettingsPatch({ snoozeOptions: [option] })).toThrow();
    }
  });

  it("reads a list it cannot read whole without losing the rest of the settings", () => {
    const read = (snoozeOptions: unknown) =>
      decodeServerSettings({ snoozeOptions, snoozeLimitedThreads: true });
    // Not a list: the defaults, and the other settings still read.
    const notAList = read("nope");
    expect(notAList.snoozeOptions).toEqual(DEFAULT_SNOOZE_OPTIONS);
    expect(notAList.snoozeLimitedThreads).toBe(true);
    // Entries a client cannot read are dropped.
    expect(
      read([
        { kind: "after", minutes: 90 },
        { kind: "at", day: "someday", time: "09:00" },
        7,
        { kind: "at", day: "monday", time: "18:00" },
      ]).snoozeOptions,
    ).toEqual([
      { kind: "after", minutes: 90 },
      { kind: "at", day: "monday", time: "18:00" },
    ]);
    // Nothing readable is the defaults, and so is an empty list (a hand-edited file, an
    // older MC): the snooze menu always has a choice.
    expect(read([{ kind: "after", minutes: 0 }]).snoozeOptions).toEqual(DEFAULT_SNOOZE_OPTIONS);
    expect(read([]).snoozeOptions).toEqual(DEFAULT_SNOOZE_OPTIONS);
    // Past the cap, the first eight.
    const ten = Array.from({ length: 10 }, (_, index) => ({ kind: "after", minutes: index + 1 }));
    expect(read(ten).snoozeOptions).toEqual(ten.slice(0, MAX_SNOOZE_OPTIONS));
    expect(readSnoozeOptions(undefined)).toEqual(DEFAULT_SNOOZE_OPTIONS);
  });
});

describe("ServerSettings agent sandbox", () => {
  it("is off with no extra hosts for settings saved before it existed", () => {
    const settings = decodeServerSettings({});
    expect(settings.agentSandbox).toBe("off");
    expect(settings.agentSandboxAllowedHosts).toEqual([]);
    expect(DEFAULT_SERVER_SETTINGS.agentSandbox).toBe("off");
    expect(DEFAULT_SERVER_SETTINGS.agentSandboxAllowedHosts).toEqual([]);
  });

  it("decodes the legacy boolean as the OS tier or off", () => {
    expect(decodeServerSettings({ agentSandbox: true }).agentSandbox).toBe("os");
    expect(decodeServerSettings({ agentSandbox: false }).agentSandbox).toBe("off");
    expect(
      Object.values(
        decodeServerSettings({ projectSettingsOverrides: { p1: { agentSandbox: true } } })
          .projectSettingsOverrides,
      )[0]?.agentSandbox,
    ).toBe("os");
  });

  it.each(["off", "os", "microvm"] as const)("round-trips the %s tier", (agentSandbox) => {
    const input = { agentSandbox };
    expect(decodeServerSettings(input).agentSandbox).toBe(agentSandbox);
    expect(encodeServerSettings(decodeServerSettings(input))).toMatchObject(input);
    expect(decodeServerSettingsPatch(input)).toEqual(input);
  });

  it("takes the tier and allowed hosts as a project's override", () => {
    const overrides = {
      p1: {
        agentSandbox: "microvm" as const,
        agentSandboxAllowedHosts: ["example.com", "*.example.org", "host:8443"],
      },
    };
    const settings = decodeServerSettings({ projectSettingsOverrides: overrides });
    expect(settings.projectSettingsOverrides).toEqual(overrides);
    expect(decodeServerSettingsPatch({ projectSettingsOverrides: overrides })).toEqual({
      projectSettingsOverrides: overrides,
    });
  });
});

describe("storage cleanup settings", () => {
  it("keeps cleanup disabled for existing installations", () => {
    expect(decodeServerSettings({}).worktreeCleanup).toBeNull();
    expect(decodeServerSettings({}).storageCleanup).toEqual({
      worktreeKeepWhen: "any-local-files",
      worktreeAfterDays: null,
      worktreeSettledAfterDays: null,
      worktreeOnMerge: false,
      worktreeOnDelete: false,
      worktreeUnchanged: false,
      branchOnMerge: false,
      threadDirectoriesOnMerge: false,
      browserArtifactsAfterDays: null,
      logsAfterDays: null,
      threadTempAfterDays: 7,
      temporaryFilesFolder: "",
    });
  });

  it("keeps worktrees with any local files unless the user chooses less", () => {
    for (const worktreeKeepWhen of ["uncommitted-changes", "tracked-changes"] as const) {
      expect(
        decodeServerSettings({ storageCleanup: { worktreeKeepWhen } }).storageCleanup
          .worktreeKeepWhen,
      ).toBe(worktreeKeepWhen);
    }
    expect(() =>
      decodeServerSettingsPatch({ storageCleanup: { worktreeKeepWhen: "nothing" } }),
    ).toThrow();
  });

  it("accepts eight-day retention and disabling one rule without resetting others", () => {
    expect(decodeServerSettingsPatch({ storageCleanup: { worktreeAfterDays: 8 } })).toEqual({
      storageCleanup: { worktreeAfterDays: 8 },
    });
    expect(decodeServerSettingsPatch({ storageCleanup: { worktreeAfterDays: null } })).toEqual({
      storageCleanup: { worktreeAfterDays: null },
    });
  });

  it("accepts partial custom patches but requires complete stored project rules", () => {
    expect(
      decodeServerSettingsPatch({
        worktreeCleanup: { mode: "custom", rules: { worktreeAfterDays: 8 } },
      }),
    ).toEqual({ worktreeCleanup: { mode: "custom", rules: { worktreeAfterDays: 8 } } });
    expect(() =>
      decodeServerSettings({
        projectSettingsOverrides: {
          project: { worktreeCleanup: { mode: "custom", rules: { worktreeAfterDays: 8 } } },
        },
      }),
    ).toThrow();
  });

  it.each([0, -1, 1.5, 3651])("rejects invalid retention %s", (days) => {
    expect(() =>
      decodeServerSettingsPatch({ storageCleanup: { browserArtifactsAfterDays: days } }),
    ).toThrow();
  });
});

describe("ClientSettings rich text composer", () => {
  it("enables rich text for new and existing settings without a saved preference", () => {
    expect(decodeClientSettings({}).composerRichTextEnabled).toBe(true);
    expect(decodeClientSettings({ sendShortcut: "mod-enter" }).composerRichTextEnabled).toBe(true);
  });

  it("preserves an explicit opt-out through patches and persistence", () => {
    const preference = { composerRichTextEnabled: false };
    expect(decodeClientSettingsPatch(preference)).toEqual(preference);
    expect(encodeClientSettings(decodeClientSettings(preference))).toMatchObject(preference);
  });
});

describe("ServerSettings default permissions", () => {
  it("keeps full access for settings saved before a default was configured", () => {
    expect(decodeServerSettings({}).defaultRuntimeMode).toBe("full-access");
    expect(DEFAULT_SERVER_SETTINGS.defaultRuntimeMode).toBe("full-access");
  });

  it.each(["approval-required", "auto-accept-edits", "auto", "full-access"])(
    "round-trips %s as an environment default and project override",
    (defaultRuntimeMode) => {
      const input = {
        defaultRuntimeMode,
        projectSettingsOverrides: { project: { defaultRuntimeMode } },
      };
      expect(encodeServerSettings(decodeServerSettings(input))).toMatchObject(input);
      expect(decodeServerSettingsPatch(input)).toEqual(input);
    },
  );

  it("rejects unsupported permission defaults", () => {
    expect(() => decodeServerSettings({ defaultRuntimeMode: "unsupported" })).toThrow();
    expect(() => decodeServerSettingsPatch({ defaultRuntimeMode: "unsupported" })).toThrow();
    expect(() =>
      decodeServerSettingsPatch({
        projectSettingsOverrides: { project: { defaultRuntimeMode: "unsupported" } },
      }),
    ).toThrow();
  });
});

describe("ServerSettings usage price overrides", () => {
  const prices = { inputCostPerMillionTokens: 2, outputCostPerMillionTokens: 8 };

  it("defaults to automatic pricing and round-trips arbitrary model IDs", () => {
    expect(decodeServerSettings({}).usagePriceOverrides).toEqual({});
    const settings = decodeServerSettings({
      usagePriceOverrides: { "  vendor/example-model  ": prices },
    });
    expect(encodeServerSettings(settings).usagePriceOverrides).toEqual({
      "vendor/example-model": prices,
    });
  });

  it("accepts zero rates, optional cache rates, and per-model deletion", () => {
    const overrides = {
      "example-model": {
        inputCostPerMillionTokens: 0,
        outputCostPerMillionTokens: 0,
        cacheReadCostPerMillionTokens: 0.5,
        cacheWriteCostPerMillionTokens: 3,
      },
      "removed-model": null,
    };
    expect(
      decodeServerSettingsPatch({ usagePriceOverrides: overrides }).usagePriceOverrides,
    ).toEqual(overrides);
  });

  it.each([
    "inputCostPerMillionTokens",
    "outputCostPerMillionTokens",
    "cacheReadCostPerMillionTokens",
    "cacheWriteCostPerMillionTokens",
  ])("rejects invalid %s rates at the settings boundary", (field) => {
    for (const value of [-1, Number.NaN, Number.POSITIVE_INFINITY, "2"]) {
      const usagePriceOverrides = { "example-model": { ...prices, [field]: value } };
      expect(() => decodeServerSettings({ usagePriceOverrides })).toThrow();
      expect(() => decodeServerSettingsPatch({ usagePriceOverrides })).toThrow();
    }
  });

  it("rejects empty model IDs and incomplete input/output pricing", () => {
    for (const usagePriceOverrides of [
      { " ": prices },
      { "example-model": { inputCostPerMillionTokens: 2 } },
      { "example-model": { outputCostPerMillionTokens: 8 } },
    ]) {
      expect(() => decodeServerSettingsPatch({ usagePriceOverrides })).toThrow();
    }
  });
});

describe("usage model settings", () => {
  it("maps models by exact ID and clears a mapping with null", () => {
    expect(decodeServerSettings({}).usageModelAliases).toEqual({});
    const usageModelAliases = { "  example-preview  ": " claude-opus-5-5 " };
    expect(decodeServerSettings({ usageModelAliases }).usageModelAliases).toEqual({
      "example-preview": "claude-opus-5-5",
    });
    expect(
      decodeServerSettingsPatch({ usageModelAliases: { "example-preview": null } })
        .usageModelAliases,
    ).toEqual({ "example-preview": null });
  });

  it("reads a model filter, and drops one it cannot read without failing the settings", () => {
    const usageModelFilter = { include: [{ provider: "claude", model: "orbit-1" }] };
    expect(decodeServerSettings({ usageModelFilter }).usageModelFilter).toEqual(usageModelFilter);
    expect(
      decodeServerSettings({ usageModelFilter: { include: "orbit-1" } }).usageModelFilter,
    ).toBeUndefined();
  });
});

describe("custom model settings", () => {
  const capabilities = {
    optionDescriptors: [
      {
        id: "effort",
        label: "Reasoning",
        type: "select",
        options: [{ id: "high", label: "High", isDefault: true }],
      },
    ],
  };

  it("accepts legacy bare slugs alongside full entries", () => {
    // Provider settings are an open record now: a driver's fields (including
    // what its custom models may hold) are declared by its plugin manifest
    // and checked by the MC on save, not by this schema.
    const decoded = decodeServerSettings({
      providers: {
        claudeAgent: {
          customModels: ["bare-slug", { slug: "named", name: "Named", capabilities }],
        },
      },
    });
    expect(decoded.providers.claudeAgent?.customModels).toEqual([
      "bare-slug",
      { slug: "named", name: "Named", capabilities },
    ]);
  });

  it("accepts entries at the settings patch boundary", () => {
    expect(
      decodeServerSettingsPatch({
        providers: { codex: { customModels: [{ slug: "x", capabilities }] } },
      }).providers?.codex?.customModels,
    ).toEqual([{ slug: "x", capabilities }]);
  });
});

describe("saved provider settings decode unchanged", () => {
  it("round-trips a document written before manifest-declared fields", () => {
    const written = {
      providers: {
        grok: { enabled: true, binaryPath: "~/bin/grok", customModels: [] },
        claudeAgent: { binaryPath: "claude", autoCompactWindow: "300000" },
        antigravity: { authMethod: "gemini-api-key", apiKey: "key", gcpProject: "p" },
        aDriverFromTheFuture: { whatever: [1, "two"] },
      },
      providerInstances: {
        grok_work: { driver: "grok", config: { binaryPath: "/opt/grok", futureKey: true } },
      },
    };
    const decoded = decodeServerSettings(written);
    expect(decoded.providers).toEqual(written.providers);
    expect(encodeServerSettings(decoded).providers).toEqual(written.providers);
    expect(decoded.providerInstances[ProviderInstanceId.make("grok_work")]?.config).toEqual({
      binaryPath: "/opt/grok",
      futureKey: true,
    });
  });

  it("keeps values the MC would refuse, so reading never rewrites them away", () => {
    // The contract preserves; the MC validates a save against Claude's
    // manifest pattern, so an unsupported window still decodes here.
    const decoded = decodeServerSettings({
      providers: { claudeAgent: { autoCompactWindow: "300k" } },
    });
    expect(decoded.providers.claudeAgent?.autoCompactWindow).toBe("300k");
    expect(
      decodeServerSettingsPatch({ providers: { claudeAgent: { autoCompactWindow: "300000" } } }),
    ).toBeDefined();
  });
});

describe("ClientSettings notifications", () => {
  it("requires opt-in when existing settings omit notification preferences", () => {
    expect(decodeClientSettings({}).notificationMode).toBe("off");
    expect(decodeClientSettings({}).inAppNotificationsEnabled).toBe(false);
    expect(decodeClientSettingsPatch({})).not.toHaveProperty("inAppNotificationsEnabled");
    expect(decodeClientSettingsPatch({})).not.toHaveProperty("notificationMode");
  });

  it.each([true, false])(
    "round-trips in-app notifications set to %s",
    (inAppNotificationsEnabled) => {
      const settings = decodeClientSettings({ inAppNotificationsEnabled });
      expect(encodeClientSettings(settings).inAppNotificationsEnabled).toBe(
        inAppNotificationsEnabled,
      );
      expect(
        decodeClientSettingsPatch({ inAppNotificationsEnabled }).inAppNotificationsEnabled,
      ).toBe(inAppNotificationsEnabled);
    },
  );

  it.each(["true", 1, null])(
    "rejects an invalid in-app notification preference %s",
    (inAppNotificationsEnabled) => {
      expect(() => decodeClientSettings({ inAppNotificationsEnabled })).toThrow();
      expect(() => decodeClientSettingsPatch({ inAppNotificationsEnabled })).toThrow();
    },
  );

  it.each(["off", "notifications", "sound", "notifications-and-sound"])(
    "round-trips the %s mode",
    (notificationMode) => {
      const settings = decodeClientSettings({ notificationMode });
      expect(encodeClientSettings(settings).notificationMode).toBe(notificationMode);
      expect(decodeClientSettingsPatch({ notificationMode }).notificationMode).toBe(
        notificationMode,
      );
    },
  );

  it.each(["always", true, null])(
    "rejects unsupported notification mode %s",
    (notificationMode) => {
      expect(() => decodeClientSettings({ notificationMode })).toThrow();
      expect(() => decodeClientSettingsPatch({ notificationMode })).toThrow();
    },
  );
});

describe("ClientSettings default diff file state", () => {
  it("keeps files collapsed when existing settings omit the preference", () => {
    expect(decodeClientSettings({}).diffFilesCollapsed).toBe(true);
  });

  it.each([true, false])("preserves a saved collapsed preference of %s", (diffFilesCollapsed) => {
    const settings = decodeClientSettings({ diffFilesCollapsed });
    expect(encodeClientSettings(settings).diffFilesCollapsed).toBe(diffFilesCollapsed);
    expect(decodeClientSettingsPatch({ diffFilesCollapsed }).diffFilesCollapsed).toBe(
      diffFilesCollapsed,
    );
  });
});

describe("ClientSettings effort display", () => {
  it("names the effort for settings saved without a choice", () => {
    expect(decodeClientSettings({}).effortDisplay).toBe("label");
  });

  it.each(["label", "bars"])("round-trips %s", (effortDisplay) => {
    const settings = decodeClientSettings({ effortDisplay });
    expect(encodeClientSettings(settings).effortDisplay).toBe(effortDisplay);
    expect(decodeClientSettingsPatch({ effortDisplay }).effortDisplay).toBe(effortDisplay);
  });

  it("rejects other displays", () => {
    expect(() => decodeClientSettings({ effortDisplay: "dots" })).toThrow();
  });
});

describe("ClientSettings diff colors", () => {
  it("keeps red and green for existing settings without a saved palette", () => {
    expect(decodeClientSettings({}).diffColorScheme).toBe("red-green");
  });

  it.each(["red-green", "blue-orange"])("round-trips the %s palette", (diffColorScheme) => {
    const settings = decodeClientSettings({ diffColorScheme });
    expect(encodeClientSettings(settings).diffColorScheme).toBe(diffColorScheme);
    expect(decodeClientSettingsPatch({ diffColorScheme }).diffColorScheme).toBe(diffColorScheme);
  });

  it("rejects unsupported palettes", () => {
    expect(() => decodeClientSettings({ diffColorScheme: "purple-yellow" })).toThrow();
    expect(() => decodeClientSettingsPatch({ diffColorScheme: "purple-yellow" })).toThrow();
  });
});

describe("ClientSettings load balancing", () => {
  it("requires opt-in when settings are new or omit load balancing", () => {
    expect(decodeClientSettings({}).loadBalancingEnabled).toBe(false);
    expect(decodeClientSettings({ loadBalancingWeights: {} }).loadBalancingEnabled).toBe(false);
  });

  it.each([true, false])("preserves a saved choice of %s", (loadBalancingEnabled) => {
    const settings = decodeClientSettings({ loadBalancingEnabled });
    expect(encodeClientSettings(settings).loadBalancingEnabled).toBe(loadBalancingEnabled);
    expect(decodeClientSettingsPatch({ loadBalancingEnabled }).loadBalancingEnabled).toBe(
      loadBalancingEnabled,
    );
  });
});

describe("ClientSettings composer context strip", () => {
  it("defaults to draft-only and accepts a persistent strip preference", () => {
    expect(decodeClientSettings({}).persistComposerContextStrip).toBe(false);
    expect(
      decodeClientSettingsPatch({ persistComposerContextStrip: true }).persistComposerContextStrip,
    ).toBe(true);
  });
});

describe("ClientSettings word wrap", () => {
  it("defaults word wrap on", () => {
    expect(decodeClientSettings({}).wordWrap).toBe(true);
  });

  it("ignores obsolete wrapping preferences", () => {
    const decoded = decodeClientSettings({
      chatWordWrap: false,
      diffWordWrap: false,
    });

    expect(decoded.wordWrap).toBe(true);
    expect(decoded).not.toHaveProperty("chatWordWrap");
    expect(decoded).not.toHaveProperty("diffWordWrap");
  });
});

describe("ClientSettings window capture", () => {
  it("drops the old Snap Shot keys, which are the snapshot plugin's now", () => {
    const settings = decodeClientSettings({
      snapShotEnabled: true,
      snapShotIncludeAccessibility: false,
      snapShotShortcut: { kind: "both-shift-keys" },
      snapShotPlaySound: false,
      snapShotSound: "camera-shutter",
      snapShotFlash: false,
      snapShotAnimations: false,
    });

    expect(settings).not.toHaveProperty("snapShotEnabled");
    expect(settings).not.toHaveProperty("snapShotShortcut");
    expect(decodeClientSettingsPatch({ snapShotEnabled: true })).not.toHaveProperty(
      "snapShotEnabled",
    );
  });
});

describe("ClientSettings proactive panels", () => {
  it("is opt-in and accepts client-local updates", () => {
    expect(decodeClientSettings({}).proactivePanelsEnabled).toBe(false);
    expect(decodeClientSettingsPatch({ proactivePanelsEnabled: true }).proactivePanelsEnabled).toBe(
      true,
    );
  });
});

describe("ClientSettings quit confirmation", () => {
  it("defaults to hold", () => {
    expect(decodeClientSettings({}).confirmQuit).toBe("hold");
  });

  it.each(["direct", "hold", "double-click"] as const)("accepts the %s mode", (mode) => {
    expect(decodeClientSettings({ confirmQuit: mode }).confirmQuit).toBe(mode);
    expect(decodeClientSettingsPatch({ confirmQuit: mode }).confirmQuit).toBe(mode);
  });

  it.each([
    [true, "hold"],
    [false, "direct"],
  ] as const)("migrates the legacy %s value to %s", (legacyValue, mode) => {
    const settings = decodeClientSettings({ confirmQuit: legacyValue });

    expect(settings.confirmQuit).toBe(mode);
    expect(encodeClientSettings(settings).confirmQuit).toBe(mode);
  });

  it("rejects legacy booleans at the patch boundary", () => {
    expect(() => decodeClientSettingsPatch({ confirmQuit: true })).toThrow();
  });
});

describe("ClientSettings browser recording frame rate", () => {
  it("defaults to 30 fps", () => {
    expect(decodeClientSettings({}).browserRecordingFrameRate).toBe(30);
  });

  it.each([30, 60])("accepts a supported frame rate: %s", (frameRate) => {
    expect(
      decodeClientSettings({ browserRecordingFrameRate: frameRate }).browserRecordingFrameRate,
    ).toBe(frameRate);
    expect(
      decodeClientSettingsPatch({ browserRecordingFrameRate: frameRate }).browserRecordingFrameRate,
    ).toBe(frameRate);
  });

  it.each([24, 59, 120])("rejects an unsupported frame rate: %s", (frameRate) => {
    expect(() => decodeClientSettings({ browserRecordingFrameRate: frameRate })).toThrow();
    expect(() => decodeClientSettingsPatch({ browserRecordingFrameRate: frameRate })).toThrow();
  });
});

describe("ClientSettings recording input overlays", () => {
  it("defaults both overlays off and accepts independent opt-ins", () => {
    const settings = decodeClientSettings({});
    expect(settings.browserRecordingShowKeyPresses).toBe(false);
    expect(settings.browserRecordingShowMousePresses).toBe(false);
    expect(
      decodeClientSettingsPatch({
        browserRecordingShowKeyPresses: true,
        browserRecordingShowMousePresses: false,
      }),
    ).toMatchObject({
      browserRecordingShowKeyPresses: true,
      browserRecordingShowMousePresses: false,
    });
  });
});

describe("ClientSettings glass opacity", () => {
  it("defaults to a readable translucent surface", () => {
    expect(decodeClientSettings({}).glassOpacity).toBe(80);
  });

  it.each([39, 101, 72.5])("rejects an invalid glass opacity: %s", (value) => {
    expect(() => decodeClientSettings({ glassOpacity: value })).toThrow();
    expect(() => decodeClientSettingsPatch({ glassOpacity: value })).toThrow();
  });

  it.each([40, 75, 100])("accepts a glass opacity within the supported range: %s", (value) => {
    expect(decodeClientSettings({ glassOpacity: value }).glassOpacity).toBe(value);
    expect(decodeClientSettingsPatch({ glassOpacity: value }).glassOpacity).toBe(value);
  });
});

describe("ClientSettings appearance contrast", () => {
  it("defaults to the theme's original contrast", () => {
    expect(decodeClientSettings({}).appearanceContrast).toBe(100);
  });

  it.each([49, 201, 92.5])("rejects an invalid appearance contrast: %s", (value) => {
    expect(() => decodeClientSettings({ appearanceContrast: value })).toThrow();
    expect(() => decodeClientSettingsPatch({ appearanceContrast: value })).toThrow();
  });

  it.each([50, 100, 150, 200])("accepts an appearance contrast in range: %s", (value) => {
    expect(decodeClientSettings({ appearanceContrast: value }).appearanceContrast).toBe(value);
    expect(decodeClientSettingsPatch({ appearanceContrast: value }).appearanceContrast).toBe(value);
  });
});

describe("ClientSettings panel animations", () => {
  it("defaults to instant changes", () => {
    expect(decodeClientSettings({}).panelAnimationDurationMs).toBe(0);
  });

  it.each([0, 400])("accepts a panel animation duration: %s", (value) => {
    expect(decodeClientSettingsPatch({ panelAnimationDurationMs: value })).toEqual({
      panelAnimationDurationMs: value,
    });
  });

  it.each([-1, 401, 150.5])("rejects an invalid panel animation duration: %s", (value) => {
    expect(() => decodeClientSettingsPatch({ panelAnimationDurationMs: value })).toThrow();
  });
});

describe("ClientSettings environment identification", () => {
  it("defaults to artwork and accepts each presentation mode", () => {
    expect(decodeClientSettings({}).environmentIdentificationMode).toBe("artwork");

    for (const mode of ["artwork", "pill", "none"] as const) {
      expect(
        decodeClientSettingsPatch({ environmentIdentificationMode: mode })
          .environmentIdentificationMode,
      ).toBe(mode);
    }
  });

  it("rejects unsupported presentation modes", () => {
    expect(() => decodeClientSettings({ environmentIdentificationMode: "badge" })).toThrow();
    expect(() => decodeClientSettingsPatch({ environmentIdentificationMode: "badge" })).toThrow();
  });
});

describe("ClientSettings sidebar", () => {
  it("defaults to the current sidebar", () => {
    expect(decodeClientSettings({}).legacySidebarEnabled).toBe(false);
  });

  it("drops the retired sidebar v2 beta keys, resetting everyone to the default", () => {
    const decoded = decodeClientSettings({
      sidebarV2Enabled: false,
      sidebarV2ConfiguredByUser: true,
    });
    expect(decoded.legacySidebarEnabled).toBe(false);
    expect(decoded).not.toHaveProperty("sidebarV2Enabled");
    expect(decoded).not.toHaveProperty("sidebarV2ConfiguredByUser");
  });

  it("drops the retired compact sidebar keys for users who opted in", () => {
    const stored = { compactSidebarEnabled: true, sidebarCompactThreadRows: true };
    const decoded = decodeClientSettings(stored);
    expect(decoded).not.toHaveProperty("compactSidebarEnabled");
    expect(decoded).not.toHaveProperty("sidebarCompactThreadRows");
    expect(decodeClientSettingsPatch(stored)).toEqual({});
  });

  it("preserves an explicit legacy sidebar opt-in", () => {
    expect(decodeClientSettings({ legacySidebarEnabled: true }).legacySidebarEnabled).toBe(true);
    expect(decodeClientSettingsPatch({ legacySidebarEnabled: true }).legacySidebarEnabled).toBe(
      true,
    );
  });

  it("keeps unpin confirmation opt-in and patchable", () => {
    expect(decodeClientSettings({}).confirmThreadUnpin).toBe(false);
    expect(decodeClientSettingsPatch({ confirmThreadUnpin: true }).confirmThreadUnpin).toBe(true);
    expect(() => decodeClientSettingsPatch({ confirmThreadUnpin: "yes" })).toThrow();
  });
});

describe("ClientSettings context window meter", () => {
  it("defaults off and preserves an explicit legacy opt-in", () => {
    expect(decodeClientSettings({}).contextWindowMeterEnabled).toBe(false);
    expect(
      decodeClientSettings({ contextWindowMeterEnabled: true }).contextWindowMeterEnabled,
    ).toBe(true);
    expect(
      decodeClientSettingsPatch({ contextWindowMeterEnabled: true }).contextWindowMeterEnabled,
    ).toBe(true);
  });
});

describe("ClientSettings send shortcut", () => {
  it("defaults to Enter and validates the supported choices", () => {
    expect(decodeClientSettings({}).sendShortcut).toBe("enter");
    for (const sendShortcut of ["enter", "mod-enter-multiline", "mod-enter"]) {
      expect(decodeClientSettings({ sendShortcut }).sendShortcut).toBe(sendShortcut);
      expect(decodeClientSettingsPatch({ sendShortcut }).sendShortcut).toBe(sendShortcut);
    }
    expect(() => decodeClientSettingsPatch({ sendShortcut: "invalid" })).toThrow();
  });
});

describe("ClientSettings follow-up behavior", () => {
  it("defaults to steer and accepts either behavior", () => {
    expect(decodeClientSettings({}).followUpBehavior).toBe("steer");
    for (const followUpBehavior of ["queue", "steer"]) {
      expect(decodeClientSettings({ followUpBehavior }).followUpBehavior).toBe(followUpBehavior);
      expect(decodeClientSettingsPatch({ followUpBehavior }).followUpBehavior).toBe(
        followUpBehavior,
      );
    }
    expect(() => decodeClientSettingsPatch({ followUpBehavior: "invalid" })).toThrow();
  });
});

describe("ClientSettings composer collapse", () => {
  it("collapses on scroll by default and accepts opting out", () => {
    expect(decodeClientSettings({}).composerCollapseOnScroll).toBe(true);
    expect(
      decodeClientSettingsPatch({ composerCollapseOnScroll: false }).composerCollapseOnScroll,
    ).toBe(false);
  });

  it("drops the retired blur trigger key", () => {
    const decoded = decodeClientSettings({ composerCollapseOnBlur: false });
    expect(decoded.composerCollapseOnScroll).toBe(true);
    expect(decoded).not.toHaveProperty("composerCollapseOnBlur");
  });
});

describe("ServerSettings settled plugin threads", () => {
  it("keeps plugin threads out of Settled until turned on", () => {
    expect(decodeServerSettings({}).sidebarShowSettledPluginThreads).toBe(false);
    const input = { sidebarShowSettledPluginThreads: true };
    expect(encodeServerSettings(decodeServerSettings(input))).toMatchObject(input);
    expect(decodeServerSettingsPatch(input)).toEqual(input);
  });
});

describe("ServerSettings thread settlement", () => {
  it("defaults merge settlement on and inactivity settlement to three days", () => {
    const settings = decodeServerSettings({});
    expect(settings.sidebarAutoSettleAfterDays).toBe(3);
    expect(settings.sidebarAutoSettleOnMerge).toBe(true);
  });

  it("allows both automatic rules to be disabled", () => {
    expect(
      decodeServerSettings({
        sidebarAutoSettleAfterDays: null,
        sidebarAutoSettleOnMerge: false,
      }),
    ).toMatchObject({ sidebarAutoSettleAfterDays: null, sidebarAutoSettleOnMerge: false });
    expect(
      decodeServerSettingsPatch({
        sidebarAutoSettleAfterDays: null,
        sidebarAutoSettleOnMerge: false,
      }),
    ).toMatchObject({ sidebarAutoSettleAfterDays: null, sidebarAutoSettleOnMerge: false });
  });

  it.each([-1, 0, 91])("rejects an auto-settle threshold outside 1..90: %s", (value) => {
    expect(() => decodeServerSettings({ sidebarAutoSettleAfterDays: value })).toThrow();
    expect(() => decodeServerSettingsPatch({ sidebarAutoSettleAfterDays: value })).toThrow();
  });
});

describe("ClientSettings pull request merge methods", () => {
  it("defaults to no project overrides and accepts supported methods", () => {
    expect(decodeClientSettings({}).pullRequestMergeMethodOverrides).toEqual({});
    expect(
      decodeClientSettingsPatch({
        pullRequestMergeMethodOverrides: { project: "squash" },
      }).pullRequestMergeMethodOverrides,
    ).toEqual({ project: "squash" });
  });

  it("rejects unsupported project merge methods", () => {
    expect(() =>
      decodeClientSettingsPatch({
        pullRequestMergeMethodOverrides: { project: "semi-linear" },
      }),
    ).toThrow();
  });
});

describe("ServerSettings.providerInstances (slice-2 invariant)", () => {
  it("defaults to an empty record so legacy configs without the key still decode", () => {
    expect(DEFAULT_SERVER_SETTINGS.providerInstances).toEqual({});
  });

  it("decodes a fully empty config (legacy on-disk shape) without complaint", () => {
    const decoded = decodeServerSettings({});
    expect(decoded.providerInstances).toEqual({});
    // The legacy `providers` record carries nothing until a driver was
    // configured: per-driver defaults come from each plugin's manifest.
    expect(decoded.providers).toEqual({});
  });

  it("decodes a multi-instance map mixing first-party and fork drivers", () => {
    const decoded = decodeServerSettings({
      providerInstances: {
        codex_personal: {
          driver: "codex",
          displayName: "Codex (personal)",
          config: { homePath: "~/.codex_personal" },
        },
        codex_work: {
          driver: "codex",
          config: { homePath: "~/.codex_work" },
        },
        ollama_local: {
          driver: "ollama",
          displayName: "Ollama (local)",
          config: { endpoint: "http://localhost:11434" },
        },
      },
    });
    const personalId = ProviderInstanceId.make("codex_personal");
    const workId = ProviderInstanceId.make("codex_work");
    const ollamaId = ProviderInstanceId.make("ollama_local");

    expect(decoded.providerInstances[personalId]?.driver).toBe("codex");
    expect(decoded.providerInstances[workId]?.config).toEqual({ homePath: "~/.codex_work" });
    // Critical: a config naming a driver this build does not know about
    // (`ollama` is not in `ProviderDriverKind`) must round-trip without loss.
    // The runtime handles "driver not installed" — the schema must not.
    expect(decoded.providerInstances[ollamaId]?.driver).toBe("ollama");
    expect(decoded.providerInstances[ollamaId]?.config).toEqual({
      endpoint: "http://localhost:11434",
    });
  });

  it("rejects instance keys that violate the slug pattern", () => {
    expect(() =>
      decodeServerSettings({
        providerInstances: { "1bad": { driver: "codex" } },
      }),
    ).toThrow();
  });
});

describe("provider enabled defaults", () => {
  it("keeps Cursor enabled when an existing user explicitly opted in", () => {
    const cursor = ProviderDriverKind.make("cursor");
    const cursorId = ProviderInstanceId.make("cursor");
    const decoded = decodeServerSettings({
      providers: { cursor: { enabled: true } },
      providerInstances: {
        [cursorId]: { driver: cursor, enabled: true, config: {} },
      },
    });

    expect(decoded.providers.cursor?.enabled).toBe(true);
    expect(resolveProviderInstanceEnabled(decoded.providerInstances[cursorId]!)).toBe(true);
  });

  it("resolves instance enabled state with explicit false winning", () => {
    const grok = ProviderDriverKind.make("grok");
    const codex = ProviderDriverKind.make("codex");
    // No flags anywhere: the default from the driver's plugin manifest
    // applies (Grok declares `defaultEnabled: false`); without one, enabled.
    expect(resolveProviderInstanceEnabled({ driver: grok, config: {} }, false)).toBe(false);
    expect(resolveProviderInstanceEnabled({ driver: codex, config: {} })).toBe(true);
    expect(
      resolveProviderInstanceEnabled({ driver: ProviderDriverKind.make("ollama"), config: {} }),
    ).toBe(true);
    // Envelope flag wins over the manifest default.
    expect(resolveProviderInstanceEnabled({ driver: grok, enabled: true, config: {} }, false)).toBe(
      true,
    );
    expect(resolveProviderInstanceEnabled({ driver: codex, enabled: false, config: {} })).toBe(
      false,
    );
    // Legacy in-config flag fills in when the envelope is silent.
    expect(resolveProviderInstanceEnabled({ driver: grok, config: { enabled: true } }, false)).toBe(
      true,
    );
    // Conflicting flags: the explicit false wins, whichever side it is on.
    expect(
      resolveProviderInstanceEnabled({ driver: grok, enabled: true, config: { enabled: false } }),
    ).toBe(false);
    expect(
      resolveProviderInstanceEnabled({ driver: codex, enabled: false, config: { enabled: true } }),
    ).toBe(false);
  });
});

describe("ServerSettings worktree defaults", () => {
  it("defaults the thread env mode to inherit and keeps stored values", () => {
    expect(decodeServerSettings({}).defaultThreadEnvMode).toBeNull();
    expect(decodeServerSettings({ defaultThreadEnvMode: "worktree" }).defaultThreadEnvMode).toBe(
      "worktree",
    );
    expect(
      decodeServerSettings({ defaultThreadEnvMode: "remote" }).defaultThreadEnvMode,
    ).toBeNull();
    expect(
      decodeServerSettingsPatch({ defaultThreadEnvMode: null }).defaultThreadEnvMode,
    ).toBeNull();
  });

  it("keeps an inherited thread env mode off the wire for older clients", () => {
    const encode = Schema.encodeSync(ServerSettings);
    expect("defaultThreadEnvMode" in encode(decodeServerSettings({}))).toBe(false);
    expect(
      encode(decodeServerSettings({ defaultThreadEnvMode: "worktree" })).defaultThreadEnvMode,
    ).toBe("worktree");
  });

  it("defaults start-from-origin on for legacy configs", () => {
    expect(decodeServerSettings({}).newWorktreesStartFromOrigin).toBe(true);
  });

  it("accepts start-from-origin updates", () => {
    expect(
      decodeServerSettingsPatch({ newWorktreesStartFromOrigin: false }).newWorktreesStartFromOrigin,
    ).toBe(false);
  });

  it("defaults worktree submodules to inherit and tolerates unknown modes", () => {
    expect(decodeServerSettings({}).worktreeSubmodules).toBeNull();
    expect(decodeServerSettings({ worktreeSubmodules: "top-level" }).worktreeSubmodules).toBe(
      "top-level",
    );
    expect(decodeServerSettings({ worktreeSubmodules: "shallow" }).worktreeSubmodules).toBeNull();
    expect(decodeServerSettingsPatch({ worktreeSubmodules: null }).worktreeSubmodules).toBeNull();
  });

  it("leaves the project environment off unless a project picks a source it knows", () => {
    expect(decodeServerSettings({}).projectEnvironment).toBeNull();
    expect(decodeServerSettings({}).projectEnvironmentFile).toBe(".env");
    expect(decodeServerSettings({ projectEnvironment: "shell" }).projectEnvironment).toBeNull();

    const overrides = decodeServerSettings({
      projectSettingsOverrides: {
        shop: { projectEnvironment: "dotenv", projectEnvironmentFile: ".env.dev" },
        app: { projectEnvironment: "shell" },
      },
    }).projectSettingsOverrides as Readonly<Record<string, ProjectSettingsOverrides>>;
    expect(overrides.shop).toEqual({
      projectEnvironment: "dotenv",
      projectEnvironmentFile: ".env.dev",
    });
    expect(overrides.app?.projectEnvironment).toBeUndefined();
  });
});

describe("ServerSettings Cursor legacy settings", () => {
  it("preserves V1 Cursor CLI settings when reading and writing shared settings", () => {
    const decoded = decodeServerSettings({
      providers: {
        cursor: {
          enabled: true,
          binaryPath: "cursor-agent",
          apiEndpoint: "http://127.0.0.1:3774",
        },
      },
    });

    expect(decoded.providers.cursor?.enabled).toBe(true);
    expect(encodeServerSettings(decoded).providers?.cursor).toMatchObject({
      binaryPath: "cursor-agent",
      apiEndpoint: "http://127.0.0.1:3774",
    });
  });

  it("preserves Cursor CLI settings in patches", () => {
    const patch = decodeServerSettingsPatch({
      providers: {
        cursor: {
          enabled: true,
          binaryPath: "cursor-agent",
          apiEndpoint: "http://127.0.0.1:3774",
        },
      },
    });

    // A patch carries a driver's open record as written: what its fields
    // mean belongs to its plugin manifest, not to this schema.
    expect(patch.providers?.cursor).toEqual({
      enabled: true,
      binaryPath: "cursor-agent",
      apiEndpoint: "http://127.0.0.1:3774",
    });
  });
});

describe("ServerSettings.sourceControlWritingStyle", () => {
  it("defaults all style settings for legacy configs", () => {
    const settings = decodeServerSettings({});

    expect(settings.sourceControlWritingStyle).toEqual({
      mode: "repo_conventions",
      customInstructions: "",
      followChangeRequestTemplates: true,
    });
    expect(settings.sourceControlWriterModelSelection).toBeNull();
  });

  it("trims partial style updates", () => {
    const patch = decodeServerSettingsPatch({
      sourceControlWritingStyle: {
        mode: "custom",
        customInstructions: "  Prefer concise wording.  ",
      },
    });

    expect(patch.sourceControlWritingStyle).toEqual({
      mode: "custom",
      customInstructions: "Prefer concise wording.",
    });
  });
});

describe("ServerSettingsPatch.providerInstances", () => {
  it("treats providerInstances as an optional whole-map replacement", () => {
    const patch = decodeServerSettingsPatch({});
    expect(patch.providerInstances).toBeUndefined();

    const replacement = decodeServerSettingsPatch({
      providerInstances: {
        codex_personal: { driver: "codex", config: { homePath: "~/.codex" } },
      },
    });
    expect(replacement.providerInstances).toBeDefined();
    expect(replacement.providerInstances?.[ProviderInstanceId.make("codex_personal")]?.driver).toBe(
      "codex",
    );
  });

  it("preserves a fork-defined driver entry through patch decoding", () => {
    const patch = decodeServerSettingsPatch({
      providerInstances: {
        ollama_local: {
          driver: "ollama",
          config: { endpoint: "http://localhost:11434" },
        },
      },
    });
    const ollamaId = ProviderInstanceId.make("ollama_local");
    expect(patch.providerInstances?.[ollamaId]?.driver).toBe("ollama");
  });
});

describe("ServerSettingsPatch string normalization", () => {
  it("trims string settings while decoding patches", () => {
    const patch = decodeServerSettingsPatch({
      addProjectBaseDirectory: "  ~/Development  ",
      textGenerationModelSelection: { model: "  gpt-5.4-mini  " },
      providers: {
        codex: {
          binaryPath: "  /opt/homebrew/bin/codex  ",
          homePath: "  ~/.codex  ",
          launchArgs: "  --strict-config --enable foo  ",
        },
      },
      providerInstances: {
        codex_personal: {
          driver: "  codex  ",
          displayName: "  Codex Personal  ",
          config: { homePath: "  ~/.codex-personal  " },
        },
      },
    });

    expect(patch.addProjectBaseDirectory).toBe("~/Development");
    expect(patch.textGenerationModelSelection?.model).toBe("gpt-5.4-mini");
    // A driver's own settings are its plugin's to normalize now: the record
    // is carried as written, as an instance's `config` always was.
    expect(patch.providers?.codex?.binaryPath).toBe("  /opt/homebrew/bin/codex  ");
    expect(patch.providers?.codex?.homePath).toBe("  ~/.codex  ");
    expect(patch.providers?.codex?.launchArgs).toBe("  --strict-config --enable foo  ");
    expect(patch.providerInstances?.[ProviderInstanceId.make("codex_personal")]?.driver).toBe(
      "codex",
    );
    expect(patch.providerInstances?.[ProviderInstanceId.make("codex_personal")]?.displayName).toBe(
      "Codex Personal",
    );
    expect(patch.providerInstances?.[ProviderInstanceId.make("codex_personal")]?.config).toEqual({
      homePath: "  ~/.codex-personal  ",
    });
  });

  it("trims encoded server settings values before validation", () => {
    const defaultSettings = decodeServerSettings({});
    const encoded = encodeServerSettings({
      ...defaultSettings,
      addProjectBaseDirectory: "  ~/Development  ",
      providers: {
        ...defaultSettings.providers,
        codex: {
          binaryPath: "  /opt/homebrew/bin/codex  ",
          launchArgs: "  --strict-config  ",
        },
      },
    });

    expect(encoded.addProjectBaseDirectory).toBe("~/Development");
    expect(encoded.providers?.codex?.binaryPath).toBe("  /opt/homebrew/bin/codex  ");
    expect(encoded.providers?.codex?.launchArgs).toBe("  --strict-config  ");
  });
});

describe("ServerSettings environment icon", () => {
  it("defaults to null", () => {
    expect(decodeServerSettings({}).environmentIcon).toBeNull();
  });

  it("keeps a kind this build knows", () => {
    expect(decodeServerSettings({ environmentIcon: "mac-mini" }).environmentIcon).toBe("mac-mini");
    expect(decodeServerSettings({ environmentIcon: "linux" }).environmentIcon).toBe("linux");
  });

  it("decodes a kind from a newer server as null instead of failing the snapshot", () => {
    expect(decodeServerSettings({ environmentIcon: "toaster" }).environmentIcon).toBeNull();
  });

  it("round-trips through encode", () => {
    const settings = decodeServerSettings({ environmentIcon: "laptop" });
    expect(encodeServerSettings(settings).environmentIcon).toBe("laptop");

    const linuxSettings = decodeServerSettings({ environmentIcon: "linux" });
    expect(encodeServerSettings(linuxSettings).environmentIcon).toBe("linux");
  });
});

// SSH device hosts are the Devices plugin's `deviceHosts` setting now; the
// shape itself stays in device.ts, where the plugin's hosts are validated.
const decodeDeviceHosts = Schema.decodeUnknownSync(SshDeviceHostConfigs);

it("validates remote device hosts and rejects ambiguous host ids", () => {
  const host = { id: "mini", label: "Mac mini", target: "user@mini", port: 2222 };
  expect(decodeDeviceHosts([host])).toEqual([host]);
  expect(() => decodeDeviceHosts([host, host])).toThrow();
  expect(() => decodeDeviceHosts([{ ...host, id: "local" }])).toThrow();
  expect(() => decodeDeviceHosts([{ ...host, target: "-oProxyCommand=bad" }])).toThrow();
  expect(() => decodeDeviceHosts([{ ...host, port: 0 }])).toThrow();
});

it("drops the old top-level device keys when decoding an old document", () => {
  const decoded = decodeServerSettings({
    enableDeviceSupport: true,
    enableAgentDeviceAccess: true,
    deviceOnboardingCompleted: true,
    deviceHosts: [{ id: "mini", label: "Mac mini", target: "user@mini" }],
  }) as Record<string, unknown>;
  expect(decoded.enableDeviceSupport).toBeUndefined();
  expect(decoded.enableAgentDeviceAccess).toBeUndefined();
  expect(decoded.deviceOnboardingCompleted).toBeUndefined();
  expect(decoded.deviceHosts).toBeUndefined();
});

it("reads the hidden thread tags without the entries that are no tag", () => {
  const read = (hiddenThreadTags: unknown) =>
    decodeServerSettings({ hiddenThreadTags, hideTaggedThreads: true, snoozeLimitedThreads: true });
  const settings = read(["demo", 3, " work ", "", null, "demo"]);
  expect(settings.hiddenThreadTags).toEqual(["demo", "work"]);
  expect(settings.hideTaggedThreads).toBe(true);
  expect(settings.snoozeLimitedThreads).toBe(true);
  expect(read("demo").hiddenThreadTags).toEqual([]);
  expect(decodeServerSettings({}).hiddenThreadTags).toEqual([]);
  expect(decodeServerSettings({}).hideTaggedThreads).toBe(false);
});
