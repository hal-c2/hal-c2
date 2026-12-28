// Claude banks resets by kind: each has its own row, is asked about by what it refills, and is
// used by its own credit. An account whose credits are one total keeps its one row.
import { describe, expect, it } from "bun:test";

import { DEFAULT_KEY_NAMES } from "../../keymap.ts";
import {
  createSettingsSections,
  NO_SETTINGS_SECTION,
  type TuiSettingsSectionState,
} from "../settingsSections.ts";
import { usageLimitsSection } from "./usageLimits.ts";

const NOW = Date.parse("2026-09-23T10:00:00.000Z");
const inHours = (hours: number) => new Date(NOW + hours * 3_600_000).toISOString();

const weekly = {
  creditId: "weekly-1",
  label: "Weekly reset",
  description: "Refills your weekly limit.",
  availableCount: 2,
  expiresAt: inHours(75),
};
const fable = {
  creditId: "fable-1",
  label: "Fable reset",
  description: "Refills your Fable allowance.",
  availableCount: 1,
  expiresAt: inHours(30),
};
const account = (instanceId: string, driver: string, resetCredits: unknown) => ({
  instanceId,
  driver,
  displayName: instanceId,
  enabled: true,
  installed: true,
  auth: { status: "authenticated", email: `${instanceId}@example.com` },
  usageLimits: {
    checkedAt: inHours(0),
    windows: [{ id: "w", kind: "weekly", label: "Weekly", usedPercent: 90, resetsAt: inHours(48) }],
    resetCredits,
  },
});
const claude = (options: ReadonlyArray<unknown>, id = "Claude") =>
  account(id, "claudeAgent", { availableCount: options.length, options });

function limitsPage(
  first: ReadonlyArray<unknown>,
  others: {
    machines?: ReadonlyArray<unknown>;
    check?: (environment?: string) => Promise<unknown>;
  } = {},
) {
  let state: TuiSettingsSectionState = NO_SETTINGS_SECTION;
  let mode = "section";
  let emit: (snapshot: never) => void = () => {};
  const said: string[] = [];
  const sent: Array<{ input: unknown; answer: (result: unknown) => void }> = [];
  const report = (providers: ReadonlyArray<unknown>) => emit({ providers, sources: [] } as never);
  const sections = createSettingsSections({
    client: {
      mcCall: (method: string, input: unknown, environment?: string) =>
        method === "provider.consumeResetCredit"
          ? new Promise((answer) => sent.push({ input, answer }))
          : (others.check?.(environment) ?? Promise.resolve({})),
      subscribeUsageLimits: (follow: typeof emit) => {
        emit = follow;
        return () => {};
      },
      getServerConfig: () => Promise.resolve({}),
    } as never,
    machines: { read: () => Promise.resolve(others.machines ?? []), follow: () => {} } as never,
    store: { setStatus: (text: string) => said.push(text) } as never,
    mode: () => mode as never,
    setMode: (next: string) => {
      mode = next;
    },
    restingMode: () => "compose",
    pane: () => ({ width: 200, rows: 60 }),
    copyToClipboard: undefined,
    openThread: () => {},
    now: () => NOW,
    publish: (next) => {
      state = next;
    },
    openChanged: () => {},
    keyName: DEFAULT_KEY_NAMES,
  });
  sections.register("usageLimits", (host) => usageLimitsSection(host));
  const open = (providers: ReadonlyArray<unknown>) => {
    sections.dispatch("section.open", { id: "usageLimits" });
    report(providers);
  };
  open(first);
  return {
    report,
    open,
    leave: () => sections.dispatch("section.close", null),
    sent,
    said,
    settled: () => sections.settled(),
    rows: () => state.rows.filter((row) => row.id.startsWith("credit-")).map((row) => row.text),
    text: () => state.lines.join("\n"),
    asked: () => state.confirm?.lines.join(" ") ?? null,
    choose: (label: string) => {
      const row = state.rows.find((entry) => entry.selectable && entry.text.includes(label));
      if (!row) throw new Error(`no row "${label}":\n${state.lines.join("\n")}`);
      sections.dispatch("section.activate", { id: row.id });
    },
    yes: () => sections.dispatch("section.confirm.yes", null),
    answer: async (result: unknown) => {
      sent.at(-1)!.answer(result);
      await sections.settled();
    },
  };
}

describe("reset credits that come in kinds", () => {
  it("shows each kind and uses the one confirmed, by its own credit", async () => {
    const page = limitsPage([claude([weekly, fable])]);
    expect(page.rows()).toHaveLength(2);
    expect(page.rows()[0]).toMatch(/Weekly reset.*2 banked · next expires in 3d 3h/);
    expect(page.rows()[1]).toMatch(/Fable reset.*1 banked · next expires in 1d 6h/);

    page.choose("Fable reset");
    expect(page.asked()).toBe(
      "Use Fable reset for Claude? Refills your Fable allowance. It cannot be taken back.",
    );
    expect(page.sent).toEqual([]);
    page.yes();
    expect(page.sent.map((call) => call.input)).toEqual([
      { instanceId: "Claude", creditId: "fable-1" },
    ]);
    expect(page.rows()[0]).not.toContain("Using…");
    expect(page.rows()[1]).toContain("Using…");
  });

  it("uses one reset of an account at a time", async () => {
    const page = limitsPage([claude([weekly, fable]), claude([weekly], "Work")]);
    page.choose("Fable reset for Claude");
    page.yes();
    page.choose("Weekly reset for Claude");
    expect(page.asked()).toBeNull();
    expect(page.sent).toHaveLength(1);
    // Another account's is its own.
    page.choose("Weekly reset for Work");
    page.yes();
    expect(page.sent.map((call) => call.input)).toEqual([
      { instanceId: "Claude", creditId: "fable-1" },
      { instanceId: "Work", creditId: "weekly-1" },
    ]);
  });

  it("keeps what came of a kind that is used up until the page closes", async () => {
    const page = limitsPage([claude([weekly, fable])]);
    page.choose("Fable reset");
    page.yes();
    page.report([claude([weekly])]);
    await page.answer({ outcome: "reset" });
    expect(page.rows()).toHaveLength(1);
    expect(page.text()).toContain("Fable reset: Reset applied.");
    // A kind refills what it says, not every window.
    expect(page.text()).not.toContain("have cleared");
    page.leave();
    page.open([claude([weekly])]);
    expect(page.text()).not.toContain("Reset applied");
  });

  it("uses nothing when the credit asked about is gone by the time of the answer", () => {
    const page = limitsPage([claude([weekly, fable])]);
    page.choose("Weekly reset");
    page.report([claude([{ ...weekly, creditId: "weekly-2", availableCount: 1 }, fable])]);
    page.yes();
    expect(page.sent).toEqual([]);
    expect(page.text()).toContain("Weekly reset: This reset is no longer offered");
  });

  it("keeps one row, one question and one input for credits that are one total", () => {
    for (const extra of [{}, { options: [] }]) {
      const page = limitsPage([account("Codex", "codex", { availableCount: 2, ...extra })]);
      expect(page.rows()).toHaveLength(1);
      expect(page.rows()[0]).toContain("Use a reset credit for Codex");
      expect(page.rows()[0]).toContain("2 banked");
      page.choose("Use a reset credit");
      expect(page.asked()).toBe(
        "Use a reset credit for Codex? It clears the current limits and cannot be taken back.",
      );
      page.yes();
      expect(page.sent.map((call) => call.input)).toEqual([{ instanceId: "Codex" }]);
    }
  });
});

describe("checking limits now", () => {
  const machine = (id: string, local: boolean) => ({ id, label: id, local, online: true });

  it("names the machine that could not be asked, and asks the others", async () => {
    const asked: Array<string | undefined> = [];
    const page = limitsPage([claude([])], {
      machines: [machine("desk", true), machine("laptop", false), machine("server", false)],
      check: (environment) => {
        asked.push(environment);
        return environment === "laptop"
          ? Promise.reject(new Error("timed out"))
          : Promise.resolve({});
      },
    });
    await page.settled();
    asked.length = 0;
    page.choose("Check limits now");
    await page.settled();
    expect(asked).toEqual([undefined, "laptop", "server"]);
    expect(page.said.at(-1)).toBe("Could not check limits: laptop: timed out");
  });
});
