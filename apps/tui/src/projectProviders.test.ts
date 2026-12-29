import { describe, expect, it } from "bun:test";
import type { ServerProvider } from "@hal-c2/contracts";

import { flattenModelOptions } from "./models.ts";
import {
  idOnItsMachine,
  modelsInProject,
  providersInProject,
  providerSwitches,
  withProviderSwitch,
} from "./projectProviders.ts";

const provider = (instanceId: string, enabled: boolean) =>
  ({
    instanceId,
    driver: instanceId,
    enabled,
    models: [{ slug: `${instanceId}-model`, name: instanceId, isCustom: false }],
  }) as unknown as ServerProvider;
const PROVIDERS = [provider("codex", true), provider("claude", true), provider("grok", false)];
const listed = flattenModelOptions(PROVIDERS);

describe("a project's provider switches", () => {
  it("are read leniently: anything but a yes or no is the environment's", () => {
    const settings = {
      projectSettingsOverrides: {
        p1: { providerInstances: { codex: { enabled: false }, claude: {}, grok: { enabled: 1 } } },
        p2: { providerInstances: ["codex"] },
      },
    };
    expect(providerSwitches(settings, "p1")).toEqual({ codex: false });
    expect(providerSwitches(settings, "p2")).toEqual({});
    expect(providerSwitches(settings, "p3")).toEqual({});
    expect(providerSwitches({}, "p1")).toEqual({});
  });

  it("win over the environment's in both directions", () => {
    const switches = { codex: false, grok: true };
    expect(providersInProject(PROVIDERS, switches).map((entry) => entry.enabled)).toEqual([
      false,
      true,
      true,
    ]);
    expect(modelsInProject(listed, PROVIDERS, switches).map((option) => option.model)).toEqual([
      "claude-model",
      "grok-model",
    ]);
  });

  it("leave the lists as they are when the project has none", () => {
    expect(providersInProject(PROVIDERS, {})).toBe(PROVIDERS);
    expect(modelsInProject(listed, PROVIDERS, {})).toBe(listed);
  });

  it("are written for each checkout and handed back without a trace", () => {
    const before = {
      theme: "dark",
      projectSettingsOverrides: { p1: { autoPull: true }, p3: { autoPull: false } },
    };
    const off = withProviderSwitch(before, ["p1", "p2"], "codex", false);
    expect(off).toEqual({
      theme: "dark",
      projectSettingsOverrides: {
        p1: { autoPull: true, providerInstances: { codex: { enabled: false } } },
        p2: { providerInstances: { codex: { enabled: false } } },
        p3: { autoPull: false },
      },
    });
    const both = withProviderSwitch(off, ["p1"], "grok", true);
    expect(withProviderSwitch(both, ["p1", "p2"], "codex", null).projectSettingsOverrides).toEqual({
      p1: { autoPull: true, providerInstances: { grok: { enabled: true } } },
      p2: {},
      p3: { autoPull: false },
    });
  });

  it("are kept by each machine under its own id for the project", () => {
    expect(idOnItsMachine({ id: "env-laptop:p1", machineId: "env-laptop" })).toBe("p1");
    // This machine's projects are not prefixed, whether the cluster names it or not.
    expect(idOnItsMachine({ id: "p1", machineId: "env-desktop" })).toBe("p1");
    expect(idOnItsMachine({ id: "p1" })).toBe("p1");
  });
});
