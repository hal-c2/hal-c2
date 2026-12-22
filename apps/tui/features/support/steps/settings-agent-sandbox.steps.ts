// Steps for settings/agent-sandbox.feature (@tui): toggling a project's agent
// sandbox on another MC of the cluster (writing that MC's settings rather than
// this machine's) and disabling edits with a reason when the owning MC is offline.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { project as fixtureProject, shell } from "../fakeClient.ts";
import { chooseRow, pageText, paneWords, sectionState, selectRow } from "../settingsWorld.ts";
import { boot, pressKey, settle, useClient, type World } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface SandboxMachine {
  readonly id: string;
  readonly label: string;
  readonly local: boolean;
  online: boolean;
  settings: Record<string, any>;
  version: number;
  readonly writes: Array<Record<string, any>>;
  /** Why this machine cannot sandbox, as its project row names it. */
  reason?: string;
}

interface SandboxProject {
  readonly ownId: string;
  readonly title: string;
  readonly machine: SandboxMachine;
}

export interface AgentSandboxWorld extends World {
  agentSandbox?: {
    machines: SandboxMachine[];
    projects: SandboxProject[];
  };
}

export const sandboxState = (ctx: AgentSandboxWorld) =>
  (ctx.agentSandbox ??= { machines: [], projects: [] });

function sandboxForRow(machine: SandboxMachine, ownId: string) {
  const own = machine.settings.projectSettingsOverrides?.[ownId] ?? {};
  const saved = own.agentSandbox ?? machine.settings.agentSandbox;
  if (saved === "microvm") return { on: true, tier: "microvm", driver: "microvm" };
  if (saved === true || saved === "os") {
    return {
      on: true,
      tier: "os",
      driver: "bubblewrap",
      ...(machine.reason ? { reason: machine.reason } : {}),
    };
  }
  return { on: false };
}

function buildClusterShell(ctx: AgentSandboxWorld) {
  const { machines, projects } = sandboxState(ctx);
  const clustered = machines.length > 1;
  return {
    ...shell(
      [] as never,
      projects.map(({ ownId, title, machine }) => ({
        ...fixtureProject,
        id: machine.local ? ownId : `${machine.id}:${ownId}`,
        title,
        workspaceRoot: `/work/${machine.label}/${title}`,
        agentSandbox: sandboxForRow(machine, ownId),
        ...(clustered ? { machineId: machine.id, machine: machine.label } : {}),
      })) as never,
    ),
    ...(clustered
      ? {
          machines: machines.map(({ id, label, online }) => ({ id, label, online })),
        }
      : {}),
  };
}

function machineFor(ctx: AgentSandboxWorld, environmentId: string | undefined): SandboxMachine {
  const { machines } = sandboxState(ctx);
  if (environmentId === undefined) {
    const local = machines.find((candidate) => candidate.local);
    if (!local) throw new Error("no local machine in sandbox fixture");
    return local;
  }
  const peer = machines.find((candidate) => candidate.id === environmentId);
  if (!peer) throw new Error(`unknown machine ${environmentId}`);
  return peer;
}

function machineNamed(ctx: AgentSandboxWorld, label: string): SandboxMachine {
  const found = sandboxState(ctx).machines.find((candidate) => candidate.label === label);
  if (!found) throw new Error(`no machine named "${label}"`);
  return found;
}

export async function ensureConnected(ctx: AgentSandboxWorld): Promise<void> {
  if (ctx.app) return;
  // Wide enough that the composer footer is not compact (the sandbox chip shows).
  ctx.columns ??= 140;
  const fake = ctx.fake ?? useClient(ctx);
  const local = machineFor(ctx, undefined);
  fake.override("getServerConfig", (async () => ({
    settings: DEFAULT_SERVER_SETTINGS,
    environment: {
      environmentId: local.id,
      label: local.label,
      serverVersion: "1.4.0",
      capabilities: {},
    },
  })) as never);
  fake.settings.on("hal-c2.readSettings", (_payload, environmentId) => {
    const target = machineFor(ctx, environmentId);
    if (!target.online) throw new Error(`${target.label} is offline`);
    return { settings: target.settings, version: target.version };
  });
  fake.settings.on("hal-c2.writeSettings", (payload, environmentId) => {
    const target = machineFor(ctx, environmentId);
    if (!target.online) throw new Error(`${target.label} is offline`);
    if (payload.version !== target.version) throw new Error("settings changed");
    target.settings = payload.settings;
    target.version += 1;
    target.writes.push(payload.settings);
    // Real MCs project their own settings onto their shell project rows.
    fake.emitShell(buildClusterShell(ctx) as never);
    return { version: target.version };
  });
  await boot(ctx);
  fake.emitConnection("connected");
  fake.emitShell(buildClusterShell(ctx) as never);
  await settle(ctx);
}

export async function openProjectSettings(ctx: AgentSandboxWorld, title: string): Promise<void> {
  await ensureConnected(ctx);
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  await runPaletteCommand(ctx, "Projects");
  expect(sectionState(ctx).id).toBe("projects");
  await chooseRow(ctx, title);
  expect(sectionState(ctx).title).toContain(`project · ${title}`);
}

const words = (text: string) => text.replace(/\s+/g, " ");

step(
  "a connected environment {string} with the project {string}",
  (ctx: AgentSandboxWorld, machineLabel: string, projectTitle: string) => {
    const state = sandboxState(ctx);
    const local: SandboxMachine = {
      id: `env-${machineLabel}`,
      label: machineLabel,
      local: true,
      online: true,
      settings: {},
      version: 1,
      writes: [],
    };
    state.machines.push(local);
    state.projects.push({ ownId: projectTitle, title: projectTitle, machine: local });
  },
);

step(
  /^the project "([^"]+)" lives on "([^"]+)", another MC of the cluster(, which is offline)?$/,
  (ctx: AgentSandboxWorld, projectTitle: string, machineLabel: string, offline?: string) => {
    const state = sandboxState(ctx);
    const peer: SandboxMachine = {
      id: `env-${machineLabel}`,
      label: machineLabel,
      local: false,
      online: !offline,
      settings: {},
      version: 1,
      writes: [],
    };
    state.machines.push(peer);
    state.projects.push({ ownId: projectTitle, title: projectTitle, machine: peer });
  },
);

step("the user opens the project settings of {string}", async (ctx: AgentSandboxWorld, project) => {
  await openProjectSettings(ctx, project);
});

step(
  "the user turns on the agent sandbox in the project settings of {string}",
  async (ctx: AgentSandboxWorld, project: string) => {
    await openProjectSettings(ctx, project);
    await chooseRow(ctx, "Agent sandbox");
  },
);

step(
  "{string} records the agent sandbox of {string} as on",
  (ctx: AgentSandboxWorld, machineLabel: string, project: string) => {
    const target = machineNamed(ctx, machineLabel);
    expect(target.writes.length).toBeGreaterThan(0);
    const own = target.settings.projectSettingsOverrides?.[project];
    expect(own?.agentSandbox).toBe("os");
  },
);

step(
  "{string} keeps its own settings unchanged",
  (ctx: AgentSandboxWorld, machineLabel: string) => {
    const target = machineNamed(ctx, machineLabel);
    expect(target.writes).toEqual([]);
    expect(target.settings).toEqual({});
  },
);

step(
  "the project settings of {string} show the agent sandbox on",
  async (ctx: AgentSandboxWorld, project: string) => {
    expect(sectionState(ctx).title).toContain(`project · ${project}`);
    expect(pageText(ctx)).toMatch(/Agent sandbox\s+OS sandbox/);
    expect(words(await paneWords(ctx))).toContain("Agent sandbox");
  },
);

step(
  "the agent sandbox of {string} cannot be changed because {string} is offline",
  async (ctx: AgentSandboxWorld, project: string, machineLabel: string) => {
    expect(sectionState(ctx).title).toContain(`project · ${project}`);
    expect(pageText(ctx)).toContain("Agent sandbox");
    expect(pageText(ctx)).toContain(`${machineLabel} is offline.`);
    // Selecting the row and pressing Enter does nothing.
    await selectRow(ctx, "Agent sandbox");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(ctx.fake!.settings.callsTo("hal-c2.writeSettings")).toEqual([]);
  },
);
