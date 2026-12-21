// More steps for settings/agent-sandbox.feature (@tui): turning the sandbox on, off
// and between tiers from the project's page, its allowed hosts, and what the composer
// footer says about the thread's sandbox. Builds on the cluster world in
// settings-agent-sandbox.steps.ts.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { chooseRow, fillField, pageText, sectionState } from "../settingsWorld.ts";
import { settle, snapshot } from "../world.ts";
import {
  openProjectSettings,
  sandboxState,
  type AgentSandboxWorld,
} from "./settings-agent-sandbox.steps.ts";

const LABELS = { off: "Off", os: "OS sandbox", microvm: "MicroVM" } as const;
type Tier = keyof typeof LABELS;

const tierShown = (ctx: AgentSandboxWorld): string | undefined =>
  Object.values(LABELS).find((label) =>
    new RegExp(`Agent sandbox\\s+${label}(\\s|$)`).test(pageText(ctx)),
  );

/** Press the Agent sandbox row (it cycles Off, OS sandbox, MicroVM) until the page shows `tier`. */
async function pickTier(ctx: AgentSandboxWorld, project: string, tier: Tier) {
  await openProjectSettings(ctx, project);
  for (let presses = 0; tierShown(ctx) !== LABELS[tier]; presses += 1) {
    expect(presses, `the page never shows ${LABELS[tier]}:\n${pageText(ctx)}`).toBeLessThan(3);
    await chooseRow(ctx, "Agent sandbox");
  }
}

const localMachine = (ctx: AgentSandboxWorld) => sandboxState(ctx).machines.find((m) => m.local)!;

step('"{word}" runs its agents in a sandbox', (ctx: AgentSandboxWorld, project: string) => {
  const own = sandboxState(ctx).projects.find((p) => p.title === project)!;
  own.machine.settings = { ...own.machine.settings, agentSandbox: "os" };
});

step(
  /^the project "([^"]+)" lives on "([^"]+)", another MC of the cluster, which runs its agents in a sandbox( but needs socat)?$/,
  (ctx: AgentSandboxWorld, project: string, label: string, socat?: string) => {
    const state = sandboxState(ctx);
    const peer = {
      id: `env-${label}`,
      label,
      local: false,
      online: true,
      settings: { agentSandbox: "os" },
      version: 1,
      writes: [],
      ...(socat ? { reason: "The agent sandbox needs socat, which this machine lacks." } : {}),
    };
    state.machines.push(peer);
    state.projects.push({ ownId: project, title: project, machine: peer });
  },
);

step(
  "the user turns off the agent sandbox in the project settings of {string}",
  (ctx: AgentSandboxWorld, project: string) => pickTier(ctx, project, "off"),
);

step("the user turns off the sandbox of {string}", (ctx: AgentSandboxWorld, project: string) =>
  pickTier(ctx, project, "off"),
);

step(
  "the user picks the {string} agent sandbox tier in the project settings of {string}",
  (ctx: AgentSandboxWorld, tier: string, project: string) => pickTier(ctx, project, tier as Tier),
);

step(
  "the project settings of {string} show the agent sandbox off",
  (ctx: AgentSandboxWorld, project: string) => {
    expect(sectionState(ctx).title).toContain(`project · ${project}`);
    expect(tierShown(ctx)).toBe("Off");
  },
);

step(
  "the project settings of {string} show the {string} agent sandbox tier",
  (ctx: AgentSandboxWorld, project: string, tier: string) => {
    expect(sectionState(ctx).title).toContain(`project · ${project}`);
    expect(tierShown(ctx)).toBe(LABELS[tier as Tier]);
  },
);

step("the user can list more hosts the agents of {string} may reach", (ctx: AgentSandboxWorld) => {
  expect(pageText(ctx)).toMatch(/Allowed hosts\s+\S/);
});

step("the allowed hosts of {string} are not offered", (ctx: AgentSandboxWorld) => {
  expect(pageText(ctx)).not.toContain("Allowed hosts");
});

step(
  "the user allows {string} in the project settings of {string}",
  async (ctx: AgentSandboxWorld, hosts: string, project: string) => {
    await openProjectSettings(ctx, project);
    await chooseRow(ctx, "Allowed hosts");
    await fillField(ctx, hosts);
  },
);

step(
  "{string} lets its agents reach {string}, {string} and {string}",
  (ctx: AgentSandboxWorld, project: string, ...hosts: string[]) => {
    const written = localMachine(ctx).settings.projectSettingsOverrides?.[project];
    expect(written?.agentSandboxAllowedHosts).toEqual(hosts);
  },
);

const footer = async (ctx: AgentSandboxWorld) => (await settle(ctx)) && (await snapshot(ctx));

step("the composer says the thread is sandboxed", async (ctx: AgentSandboxWorld) => {
  expect(await footer(ctx)).toContain("OS sandbox");
});

step(
  "the composer says the thread uses the {string} tier",
  async (ctx: AgentSandboxWorld, tier: string) => {
    // The footer spells a tier in sentence case ("microVM"), the page in title case.
    expect((await footer(ctx)).toLowerCase()).toContain(LABELS[tier as Tier].toLowerCase());
  },
);

step("the composer no longer says the thread is sandboxed", async (ctx: AgentSandboxWorld) => {
  const screen = await footer(ctx);
  expect(screen).not.toMatch(/OS sandbox|microVM|can't sandbox/);
});

step(
  "the composer says the thread cannot be sandboxed because it needs socat",
  async (ctx: AgentSandboxWorld) => {
    expect(ctx.host!.state.get("composer")).toMatchObject({
      sandboxReason: expect.stringContaining("socat"),
    });
    expect(await footer(ctx)).toContain("can't sandbox");
  },
);
