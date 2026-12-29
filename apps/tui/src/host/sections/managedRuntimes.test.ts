import { describe, expect, it } from "bun:test";
import type { ProviderInstallState } from "@hal-c2/contracts";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

const idle = {
  driver: "antigravity",
  operationId: null,
  phase: "idle",
  downloadedBytes: 0,
  totalBytes: 120_000_000,
  version: "1.2.0",
  installedVersion: null,
  canRemove: false,
  message: null,
};
const installed = { ...idle, phase: "succeeded", installedVersion: "1.2.0", canRemove: true };

/** The page of the Antigravity instance "work", its runtime in `state`. */
async function opened(state: object, scopes?: ReadonlyArray<string>) {
  const fake = fakeClient({
    getServerConfig: (async () => ({
      settings: {},
      providers: [
        { instanceId: "work", driver: "antigravity", enabled: true, setup: { canInstall: true } },
        { instanceId: "codex", driver: "codex", enabled: true, setup: { canInstall: false } },
      ],
      environment: { environmentId: "here", label: "Here", capabilities: {} },
    })) as never,
  });
  const { settings } = fake;
  if (scopes) settings.sessionScopes = scopes;
  settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
  const asked: string[] = [];
  for (const what of ["start", "cancel", "remove"])
    settings.on(`provider.install.${what}`, () => void asked.push(what));
  const followers = new Map<string, (state: ProviderInstallState) => void>();
  settings.providerInstall = (id, onState) => {
    followers.set(id, onState);
    onState(state as ProviderInstallState);
    return () => void followers.delete(id);
  };
  const host = createHost({
    client: fake.client,
    size: { columns: 160, rows: 40 },
    log: () => {},
  });
  fake.connect();
  host.dispatch("section.open", { id: "providers" });
  await host.settled();
  host.dispatch("section.activate", { id: "provider-work" });
  await host.settled();
  return {
    host,
    settings,
    asked,
    followers,
    tell: (next: object) => followers.get("work")!(next as ProviderInstallState),
    press: async (id: string) => {
      host.dispatch("section.activate", { id });
      await host.settled();
    },
    page: () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines
        .join("\n")
        .replace(/\s+/g, " "),
  };
}

describe("the runtimes an MC manages", () => {
  it("follows only the instances with one, until the page closes", async () => {
    const { host, followers } = await opened(idle);
    expect([...followers.keys()]).toEqual(["work"]);
    host.dispatch("section.close");
    expect(followers.size).toBe(0);
  });

  it("cancels the installation it shows, by the id the MC gave it", async () => {
    const { settings, press, tell, page } = await opened(idle);
    tell({ ...idle, phase: "downloading", operationId: "op-1", downloadedBytes: 6_000_000 });
    expect(page()).toContain("Cancel the installation Downloading 6.0 MB of 120.0 MB");
    await press("runtime-cancel");
    expect(settings.callsTo("provider.install.cancel")).toMatchObject([
      { payload: { instanceId: "work", operationId: "op-1" } },
    ]);
  });

  it("removes the runtime once the user agrees", async () => {
    const { host, asked, press, page } = await opened(installed);
    expect(page()).toContain("Reinstall the runtime 1.2.0 installed");
    await press("runtime-remove");
    expect(asked).toEqual([]);
    host.dispatch("section.confirm.yes");
    await host.settled();
    expect(asked).toEqual(["remove"]);
  });

  for (const [what, next] of [
    ["another version was installed", { ...installed, installedVersion: "1.3.0" }],
    ["an installation started", { ...installed, phase: "downloading", operationId: "op-2" }],
    ["it was removed elsewhere", idle],
  ] as const) {
    it(`removes nothing when ${what} while the question was open`, async () => {
      const { host, asked, press, tell } = await opened(installed);
      await press("runtime-remove");
      tell(next);
      host.dispatch("section.confirm.yes");
      await host.settled();
      expect(asked).toEqual([]);
      expect(host.state.get("status")).toMatchObject({
        text: "The runtime changed meanwhile, so it was not removed.",
      });
    });
  }

  it("forgets a failed request once the runtime is there", async () => {
    const { settings, press, tell, page } = await opened(idle);
    settings.on("provider.install.start", () => {
      throw new Error("No room\u001b[2J on this disk.");
    });
    await press("runtime-install");
    expect(page()).toContain("No room on this disk.");
    tell(installed);
    expect(page()).not.toContain("No room");
  });

  it("changes nothing for a session that may only read", async () => {
    const { asked, press, page } = await opened(installed, ["orchestration:read"]);
    expect(page()).toContain("1.2.0 installed · This session may not change it");
    await press("runtime-install");
    await press("runtime-remove");
    expect(asked).toEqual([]);
  });
});
