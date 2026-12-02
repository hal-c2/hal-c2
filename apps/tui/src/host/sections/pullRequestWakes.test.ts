import { describe, expect, it } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";

function boot() {
  const fake = fakeClient({
    getServerConfig: (async () => ({
      settings: {},
      environment: { environmentId: "here", label: "Here", capabilities: {} },
    })) as never,
  });
  const document = { settings: {} as Record<string, unknown>, version: 4 };
  // The first save is held back, as a slow machine would hold it, so a second
  // press's save could commit first if the row let them run side by side.
  let release = () => {};
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let firstWrite = true;
  fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
  fake.settings.on("hal-c2.writeSettings", async (payload) => {
    if (firstWrite) {
      firstWrite = false;
      await gate;
    }
    if (payload.version !== document.version) throw new Error("settings changed");
    document.settings = payload.settings;
    document.version += 1;
    return { version: document.version };
  });
  const host = createHost({ client: fake.client, size: { columns: 120, rows: 40 }, log: () => {} });
  const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
  return { fake, host, document, page, release: () => release() };
}

describe("pull request wakes settings", () => {
  it("stores the last of two rapid toggles, saving in press order", async () => {
    const { fake, host, document, page, release } = boot();
    fake.connect();
    host.dispatch("section.open", { id: "pullRequestWakes" });
    await host.settled();
    expect(page().lines.join("\n")).toMatch(/Pull request wakes\s+On/);

    host.dispatch("section.activate", { id: "pullRequestWakes" });
    host.dispatch("section.activate", { id: "pullRequestWakes" });
    release();
    await host.settled();

    expect(document.settings.pullRequestWakesEnabled).toBe(true);
    // Serialized saves never go stale against each other: no retries.
    expect(fake.settings.callsTo("hal-c2.writeSettings")).toHaveLength(2);
    expect(page().lines.join("\n")).toMatch(/Pull request wakes\s+On/);
    host.destroy();
  });
});
