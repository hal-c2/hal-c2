import { describe, expect, it } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";
import { manifestFields } from "./providers.ts";

describe("providers settings", () => {
  it("orders the manifest's fields and leaves hidden ones out", () => {
    const fields = manifestFields({
      instanceSettings: [
        { key: "b", type: "secret", order: 1 },
        { key: "a", label: "A", order: 0 },
        { key: "h", hidden: true },
        { key: "c" },
      ],
    });
    expect(fields.map((field) => [field.key, field.kind])).toEqual([
      ["a", "text"],
      ["b", "secret"],
      ["c", "text"],
    ]);
  });

  it("saves a typed value under the instance's config, keeping other settings", async () => {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [
          {
            instanceId: "grok",
            driver: "grok",
            displayName: "Grok",
            enabled: true,
            instanceSettings: [{ key: "binaryPath", label: "Grok binary", type: "text" }],
          },
        ],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    const document = { settings: { theme: "dark" } as Record<string, unknown>, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    fake.connect();
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    host.dispatch("section.activate", { id: "field-binaryPath" });
    await host.settled();
    host.dispatch("section.input.submit", { text: "/opt/grok" });
    await host.settled();
    expect(document.settings).toEqual({
      theme: "dark",
      providerInstances: { grok: { driver: "grok", config: { binaryPath: "/opt/grok" } } },
    });
    expect(page().lines.join("\n")).toContain("/opt/grok");
    host.destroy();
  });

  /** A host on a fake MC whose one provider is grok, with `fields`, and the settings document it writes. */
  function grokHost(settings: Record<string, unknown>, fields: unknown[]) {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [
          {
            instanceId: "grok",
            driver: "grok",
            displayName: "Grok",
            enabled: true,
            instanceSettings: fields,
          },
        ],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    const document = { settings, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    return { host, document };
  }

  /** Two Codex instances, neither signed in, whose sign-ins the test counts. */
  function codexHost() {
    const codex = (instanceId: string) => ({
      instanceId,
      driver: "codex",
      displayName: instanceId,
      enabled: true,
      auth: { status: "unauthenticated" },
      models: [],
    });
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [codex("codex"), codex("codex-work")],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    const document = { settings: {} as Record<string, unknown>, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    fake.settings.on("provider.auth.start", () => ({}));
    let signIns = 0;
    fake.settings.providerAuth = () => {
      signIns += 1;
      return () => {};
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    // Starts connecting `codex`, and leaves for `codex-work` while its save is in flight.
    const connectThenLeave = async (error?: Error) => {
      host.dispatch("section.open", { id: "providers" });
      await host.settled();
      host.dispatch("section.activate", { id: "provider-codex" });
      await host.settled();
      const save = fake.settings.hold("hal-c2.writeSettings");
      host.dispatch("section.activate", { id: "connect-chatgpt" });
      await save.arrived;
      host.dispatch("section.back", {});
      host.dispatch("section.activate", { id: "provider-codex-work" });
      save.release(error);
      await host.settled();
    };
    return { host, fake, page, connectThenLeave, signIns: () => signIns };
  }

  it("starts no sign-in whose save lands after the page left the provider", async () => {
    const { host, fake, connectThenLeave, signIns } = codexHost();
    await connectThenLeave();
    expect(fake.settings.callsTo("provider.auth.start")).toHaveLength(0);
    expect(signIns()).toBe(0);
    host.destroy();
  });

  it("shows a sign-in's failure only on the provider it started on", async () => {
    const { host, page, connectThenLeave } = codexHost();
    await connectThenLeave(new Error("The settings could not be saved."));
    expect(page()).toContain("codex-work");
    expect(page()).not.toContain("could not be saved");
    host.destroy();
  });

  it("turns off a built-in still held in providers.<driver>, carrying its settings over", async () => {
    const { host, document } = grokHost(
      { providers: { grok: { enabled: true, binaryPath: "/usr/bin/grok" } } },
      [{ key: "binaryPath", type: "text" }],
    );
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    // The form reads the old slot until the instance has its own entry.
    const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    expect(page().lines.join("\n")).toContain("/usr/bin/grok");
    host.dispatch("section.activate", { id: "enabled" });
    await host.settled();
    expect(document.settings.providerInstances).toEqual({
      grok: { driver: "grok", enabled: false, config: { binaryPath: "/usr/bin/grok" } },
    });
    host.destroy();
  });

  it("clears a number field kept when empty by removing it", async () => {
    const { host, document } = grokHost(
      { providerInstances: { grok: { driver: "grok", config: { timeout: 30 } } } },
      [{ key: "timeout", type: "number", clearWhenEmpty: "persist" }],
    );
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    host.dispatch("section.activate", { id: "field-timeout" });
    await host.settled();
    host.dispatch("section.input.submit", { text: "" });
    await host.settled();
    expect(document.settings.providerInstances).toEqual({ grok: { driver: "grok" } });
    host.destroy();
  });
});
