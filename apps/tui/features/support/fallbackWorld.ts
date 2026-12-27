// The MC's fallback model for new threads, faked: its settings, which accounts are out of
// usage, and the new-thread model each project row then carries, resolved as the MC does
// (`HalC2.NewThread.with_fallback/3` and `HalC2.Shell`). Change `fallbackMc(ctx)`, then
// `emitRows`, as the MC pushes its rows when a limit or a setting changes.
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import {
  DEFAULT_SERVER_SETTINGS,
  type ModelSelection,
  type OrchestrationThread,
  type ServerProvider,
} from "@hal-c2/contracts";

import type { TuiCreateThreadInput } from "../../src/connection.ts";
import { fileMutedThreads } from "../../src/host/mutedThreads.ts";
import { flattenModelOptions } from "../../src/models.ts";
import { project, shell, thread } from "./fakeClient.ts";
import { restartClient, type ControlsWorld } from "./steps/controls.steps.ts";
import { settle } from "./world.ts";

export const SOL = { instanceId: "codex", model: "gpt-6.1-sol" } as ModelSelection;
export const GPT55 = { instanceId: "codex", model: "gpt-5.5" } as ModelSelection;
export const HAIKU = { instanceId: "claudeAgent", model: "haiku" } as ModelSelection;

/** Noon here, so a reset two hours on is today in any time zone. */
export const NOON_MS = new Date(2026, 11, 27, 12).getTime();
export const inHours = (hours: number) => new Date(NOON_MS + hours * 3_600_000).toISOString();

const effort = (id: string) => ({
  optionDescriptors: [
    {
      id,
      label: "Effort",
      type: "select",
      options: [
        { id: "low", label: "Low" },
        { id: "medium", label: "Medium", isDefault: true },
        { id: "high", label: "High" },
      ],
    },
  ],
});

const account = (instanceId: string, displayName: string, models: ReadonlyArray<unknown>) =>
  ({
    instanceId,
    driver: instanceId,
    displayName,
    enabled: true,
    installed: true,
    status: "ready",
    auth: { status: "authenticated" },
    models,
  }) as unknown as ServerProvider;

export const FALLBACK_PROVIDERS = [
  account("codex", "Codex", [
    {
      slug: "gpt-6.1-sol",
      name: "GPT-6.1 Sol",
      isCustom: false,
      capabilities: effort("reasoningEffort"),
    },
    { slug: "gpt-5.5", name: "GPT-5.5", isCustom: false, capabilities: effort("reasoningEffort") },
  ]),
  account("claudeAgent", "Claude", [
    { slug: "haiku", name: "Haiku", isCustom: false, capabilities: effort("effort") },
    { slug: "tiny", name: "Tiny", isCustom: false, capabilities: null },
  ]),
];

export interface FallbackMc {
  settings: Record<string, unknown>;
  version: number;
  /** The accounts out of usage, and when each has usage again (null: not known). */
  readonly spent: Map<string, string | null>;
  /** The projects, before their new-thread model is resolved. */
  projects: Array<Record<string, unknown>>;
  threads: OrchestrationThread[];
}

export interface FallbackWorld extends ControlsWorld {
  fallbackMc?: FallbackMc;
  /** Removes the dismissals' folder: at the scenario's end, not when the client restarts. */
  removeDismissals?: () => void;
}

export const fallbackMc = (ctx: FallbackWorld): FallbackMc =>
  (ctx.fallbackMc ??= {
    settings: { defaultModelSelection: SOL, fallbackModelSelection: HAIKU },
    version: 1,
    spent: new Map(),
    projects: [{ ...project, defaultModelSelection: null }],
    threads: [{ ...thread(), modelSelection: SOL } as OrchestrationThread],
  });

/**
 * A project row as the MC sends it: the model its new threads start on, and why. Another
 * machine's project has its own MC's answer on it already.
 */
function row(mc: FallbackMc, from: Record<string, unknown>) {
  if (from.newThreadModelSelection) return from as { newThreadModelSelection: ModelSelection };
  const wanted = (from.defaultModelSelection ??
    mc.settings.defaultModelSelection) as ModelSelection;
  const fallback = mc.settings.fallbackModelSelection as ModelSelection | null;
  const instead =
    fallback && mc.spent.has(wanted.instanceId) && !mc.spent.has(fallback.instanceId)
      ? fallback
      : null;
  return {
    ...from,
    newThreadModelSelection: instead ?? wanted,
    ...(instead && {
      newThreadFallback: {
        defaultModelSelection: wanted,
        resetsAt: mc.spent.get(wanted.instanceId)!,
      },
    }),
  };
}

const snapshotOf = (mc: FallbackMc) =>
  shell(
    mc.threads.map((detail) => ({
      id: detail.id,
      projectId: detail.projectId,
      title: detail.title,
      updatedAt: detail.updatedAt,
      session: detail.session,
      latestTurn: detail.latestTurn,
      modelSelection: detail.modelSelection,
    })) as never,
    mc.projects.map((from) => row(mc, from)) as never,
  );

/** Send the rows as they are now: a limit was read, a window reset or a setting changed. */
export async function emitRows(ctx: FallbackWorld): Promise<void> {
  ctx.fake!.emitShell({ ...ctx.fake!.latestShell(), ...snapshotOf(fallbackMc(ctx)) });
  await settle(ctx);
}

/** The terminal opened on the first thread, its dismissals kept in a file as they really are. */
export async function openFallback(ctx: FallbackWorld): Promise<void> {
  const mc = fallbackMc(ctx);
  if (!ctx.removeDismissals) ctx.nowMs = NOON_MS;
  if (!ctx.removeDismissals) {
    const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-fallbacks-"));
    ctx.removeDismissals = () => NodeFS.rmSync(dir, { recursive: true, force: true });
    ctx.hostOptions = {
      ...ctx.hostOptions,
      dismissedFallbacks: fileMutedThreads(NodePath.join(dir, "dismissed-fallbacks.json")),
    };
  }
  const kept = ctx.cleanups.indexOf(ctx.removeDismissals);
  if (kept >= 0) ctx.cleanups.splice(kept, 1);
  await restartClient(ctx, {
    detail: mc.threads[0]!,
    shellSnapshot: snapshotOf(mc),
    listModels: async () => flattenModelOptions(FALLBACK_PROVIDERS),
    getServerConfig: async () =>
      ({
        settings: { ...DEFAULT_SERVER_SETTINGS, ...mc.settings },
        providers: FALLBACK_PROVIDERS,
        environment: { environmentId: "env-local", label: "This machine" },
      }) as never,
    // The MC keeps the model it is given, and only chooses one itself when given none.
    createThread: async (input: TuiCreateThreadInput) => {
      const from = mc.projects.find((entry) => entry.id === input.projectId)!;
      return addThread(ctx, {
        id: `t${mc.threads.length + 1}`,
        title: input.title,
        projectId: input.projectId,
        modelSelection: input.modelSelection ?? row(mc, from).newThreadModelSelection,
      }) as never;
    },
  });
  ctx.cleanups.push(ctx.removeDismissals);
  ctx.fake!.settings.on("hal-c2.readSettings", () => ({
    settings: structuredClone(mc.settings),
    version: mc.version,
  }));
  ctx.fake!.settings.on("hal-c2.writeSettings", (payload) => {
    if (payload.version !== mc.version) throw new Error("settings changed");
    mc.settings = payload.settings;
    mc.version += 1;
    ctx.fake!.emitShell({ ...ctx.fake!.latestShell(), ...snapshotOf(mc) });
    return { version: mc.version };
  });
}

/** A thread the MC made, on the model it was given. */
export function addThread(ctx: FallbackWorld, over: Record<string, unknown>): string {
  const mc = fallbackMc(ctx);
  const detail = { ...thread(), ...over } as unknown as OrchestrationThread;
  mc.threads.push(detail);
  ctx.fake!.emitThread(detail);
  ctx.fake!.emitShell({ ...ctx.fake!.latestShell(), ...snapshotOf(mc) });
  return detail.id;
}
