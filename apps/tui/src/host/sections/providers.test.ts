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
});
