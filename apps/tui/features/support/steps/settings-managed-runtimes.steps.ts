// Steps for installing the runtime an MC manages for its provider instances
// (providers/provider-setup.feature): Settings → Providers, each instance's own page.
import { expect } from "bun:test";
import type { ProviderInstallState } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  chooseRow,
  fixture,
  mc,
  openSection,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle } from "../world.ts";

interface RuntimesWorld extends SettingsWorld {
  /** The installation of "work" the MC has not answered yet. */
  heldInstall?: { arrived: Promise<void>; release: (error?: Error) => void };
}

const REFUSED = "Google does not publish an Antigravity runtime for this machine.";
const words = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");
const installs = (ctx: SettingsWorld) =>
  mc(ctx)
    .callsTo("provider.install.start")
    .map(({ payload }) => (payload as { instanceId: string }).instanceId);

/** From one instance's page, or the list, to the page of `name`. */
async function openInstance(ctx: SettingsWorld, name: string): Promise<void> {
  if (sectionState(ctx).rows.some(({ id }) => id === "enabled")) await pressKey(ctx, "Escape");
  await chooseRow(ctx, name);
  expect(sectionState(ctx).rows.some(({ id }) => id === "enabled")).toBe(true);
}

step(
  "the Antigravity instances {string} and {string} are not installed",
  async (ctx: RuntimesWorld, one: string, other: string) => {
    fixture(ctx).local.providers = [one, other].map((instanceId) => ({
      instanceId,
      driver: "antigravity",
      displayName: instanceId,
      enabled: true,
      setup: { canAuthenticate: true, canInstall: true },
    }));
    const state: ProviderInstallState = {
      driver: "antigravity" as ProviderInstallState["driver"],
      operationId: null,
      phase: "idle",
      downloadedBytes: 0,
      totalBytes: 120_000_000,
      version: "1.2.0",
      installedVersion: null,
      canRemove: false,
      message: null,
    };
    const followers = new Map<string, (state: ProviderInstallState) => void>();
    mc(ctx).providerInstall = (instanceId, onState) => {
      followers.set(instanceId, onState);
      onState(state);
      return () => void followers.delete(instanceId);
    };
    mc(ctx).on("provider.install.start", ({ instanceId }) => {
      // The one whose answer is held has not started.
      if (instanceId === one) return state;
      const running = {
        ...state,
        operationId: `install-${instanceId}` as ProviderInstallState["operationId"],
        phase: "downloading" as const,
        downloadedBytes: 30_000_000,
      };
      followers.get(instanceId)?.(running);
      return running;
    });
    await openSection(ctx, "providers");
  },
);

step(
  "the user installs {string} and then {string} before {string} has started",
  async (ctx: RuntimesWorld, first: string, second: string, _held: string) => {
    ctx.heldInstall = mc(ctx).hold(
      "provider.install.start",
      ({ instanceId }) => instanceId === first,
    );
    await openInstance(ctx, first);
    expect(words(ctx)).toContain("Install the runtime not installed · 120.0 MB download");
    ctx.held = (ctx.held ?? 0) + 1;
    await chooseRow(ctx, "Install the runtime");
    await ctx.heldInstall.arrived;
    expect(words(ctx)).toContain("Install the runtime Asking…");
    await openInstance(ctx, second);
    // The other one's installation is its own: this one is still to be asked for.
    expect(words(ctx)).toContain("Install the runtime not installed · 120.0 MB download");
    await chooseRow(ctx, "Install the runtime");
  },
);

step("both installations start", async (ctx: RuntimesWorld) => {
  expect(installs(ctx)).toEqual(["work", "personal"]);
  expect(words(ctx)).toContain("Cancel the installation Downloading 30.0 MB of 120.0 MB");
});

step(
  "an error installing {string} shows only on {string}",
  async (ctx: RuntimesWorld, failed: string, _only: string) => {
    ctx.heldInstall!.release(new Error(REFUSED));
    ctx.held! -= 1;
    await settle(ctx);
    // "personal" is the page that is open: the error of the other one is not its own.
    expect(words(ctx)).not.toContain(REFUSED);
    expect(words(ctx)).toContain("Downloading 30.0 MB of 120.0 MB");
    // The list has it once, under the instance it is about.
    await pressKey(ctx, "Escape");
    await settle(ctx);
    const lines = pageText(ctx).split("\n");
    const at = lines.findIndex((line) => line.includes("Google does not publish"));
    expect(lines[at - 1]).toContain(failed);
    expect(words(ctx).split(REFUSED)).toHaveLength(2);
    await openInstance(ctx, failed);
    expect(words(ctx)).toContain(REFUSED);
    expect(words(ctx)).toContain("Install the runtime not installed");
  },
);
