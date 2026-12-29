// Steps for the secret providers of settings/connections.feature (@shared): the Secrets
// page lists, adds, edits and removes 1Password providers, and the Providers page points
// a sensitive variable or a credential field at one. The fake MC holds a fake 1Password
// (`vaultOf`): what a reference reads, whether it can be read, and the provider entries
// the MC reports while it reads them. Reading the vault is the MC's; these steps check
// what the terminal saves and shows.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  CAPABILITIES,
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle, type World } from "../world.ts";

const ACCOUNT = "team.1password.com";

/** The fake 1Password behind the scenario's secret provider. */
interface FakeVault {
  readonly items: Map<string, string>;
  locked: boolean;
  /** Where the user last pointed a value: read back from a settings document. */
  pointed: ((settings: Record<string, any>) => unknown) | null;
}

interface SecretsWorld extends SettingsWorld {
  vault?: FakeVault;
}

function vaultOf(ctx: SecretsWorld): FakeVault {
  ctx.vault ??= { items: new Map(), locked: false, pointed: null };
  return ctx.vault;
}

const idOf = (label: string) => label.toLowerCase().replace(/[^a-z0-9_-]/g, "-");

/** The provider entries the MC reports: Claude, and the two plugins whose credential can read a secret. */
function providerEntries() {
  return [
    { instanceId: "claudeAgent", driver: "claudeAgent", displayName: "Claude", enabled: true },
    {
      instanceId: "antigravity",
      driver: "antigravity",
      displayName: "Antigravity",
      enabled: true,
      instanceSettings: [{ key: "apiKey", label: "API key", type: "secret", order: 1 }],
    },
    {
      instanceId: "opencode",
      driver: "opencode",
      displayName: "OpenCode",
      enabled: true,
      instanceSettings: [{ key: "serverPassword", label: "Server password", type: "secret" }],
    },
  ] as Array<Record<string, unknown>>;
}

const FIELDS: Record<string, { instance: string; label: string; key: string }> = {
  "Antigravity API key": { instance: "Antigravity", label: "API key", key: "apiKey" },
  "OpenCode server password": {
    instance: "OpenCode",
    label: "Server password",
    key: "serverPassword",
  },
};

/** The provider entries, with `instanceId` marked unavailable for `reason` (none: all available). */
function report(ctx: SecretsWorld, unavailable: Record<string, string> = {}): void {
  const entries = providerEntries().map((entry) => {
    const reason = unavailable[entry.instanceId as string];
    return reason ? { ...entry, availability: "unavailable", unavailableReason: reason } : entry;
  });
  fixture(ctx).local.providers = entries;
  mc(ctx).emitProviders(entries);
}

/** The MC's refresh: it reads the named instance's references again (the fake records the call). */
function answerRefresh(ctx: SecretsWorld): void {
  mc(ctx).on("server.refreshProviders", () => ({ providers: fixture(ctx).local.providers }));
}

/** This machine is "laptop", keeping secret providers and taking references. */
step("the user has opened the Connections settings", (ctx: SecretsWorld) => {
  const local = fixture(ctx).local;
  local.label = "laptop";
  local.capabilities = {
    ...CAPABILITIES,
    secretProviderSettings: true,
    secretReferences: true,
  };
  report(ctx);
  answerRefresh(ctx);
});

step("the user's session may manage this machine's access", (ctx: SecretsWorld) => {
  // The fake MC's default grant: it may manage access and use the terminal.
  expect(mc(ctx).sessionScopes).toContain("access:write");
});

step("secret providers are turned on in this build", (ctx: SecretsWorld) => {
  expect(fixture(ctx).local.capabilities.secretProviderSettings).toBe(true);
});

/** Walk the selection to the row with id `id`, with ↑/↓ as a user would, and press Enter. */
export async function chooseId(ctx: World, id: string): Promise<void> {
  await settle(ctx);
  for (const key of ["Down", "Up"]) {
    for (let guard = 0; guard < 200; guard += 1) {
      if (sectionState(ctx).selectedId === id) {
        await pressKey(ctx, "Enter");
        await settle(ctx);
        return;
      }
      const before = sectionState(ctx).selectedId;
      await pressKey(ctx, key);
      await settle(ctx);
      if (sectionState(ctx).selectedId === before) break;
    }
  }
  throw new Error(`no row ${id} on the page:\n${pageText(ctx)}`);
}

const rowIds = (ctx: World) => sectionState(ctx).rows.map((row) => row.id);

/** The page's words with its wrapping undone. */
const pageWords = (ctx: World) => pageText(ctx).replace(/\s+/g, " ");

async function openSecrets(ctx: SecretsWorld): Promise<void> {
  await connected(ctx);
  await runPaletteCommand(ctx, "Secrets");
  expect(sectionState(ctx).id).toBe("secrets");
}

step(
  "the user adds a 1Password secret provider named {string} for the account {string}",
  async (ctx: SecretsWorld, label: string, account: string) => {
    await openSecrets(ctx);
    await chooseId(ctx, "secret-add");
    await fillField(ctx, label);
    await fillField(ctx, account);
    expect(documentOf(ctx).settings.secretProviders).toEqual({
      [idOf(label)]: { kind: "one_password", label, config: { account } },
    });
  },
);

step(
  "Settings > Connections > Secrets lists {string} with its account hidden until clicked",
  async (ctx: SecretsWorld, label: string) => {
    const account = documentOf(ctx).settings.secretProviders[idOf(label)].config.account;
    const row = () => sectionState(ctx).rows.find((known) => known.id === `secret-${idOf(label)}`);
    expect(row()?.text, pageText(ctx)).toContain(label);
    expect(row()?.text).toContain("account hidden");
    expect(pageText(ctx)).not.toContain(account);
    await chooseId(ctx, `secret-${idOf(label)}`);
    expect(row()?.text).toContain(account);
  },
);

step("the user can edit or remove {string}", async (ctx: SecretsWorld, label: string) => {
  const id = idOf(label);
  await chooseId(ctx, `secret-edit-${id}`);
  await fillField(ctx, `${label} vault`);
  await fillField(ctx, ACCOUNT);
  expect(documentOf(ctx).settings.secretProviders[id]).toEqual({
    kind: "one_password",
    label: `${label} vault`,
    config: { account: ACCOUNT },
  });
  expect(pageText(ctx)).toContain(`${label} vault`);

  await chooseId(ctx, `secret-remove-${id}`);
  await pressKey(ctx, "y");
  await settle(ctx);
  expect(documentOf(ctx).settings.secretProviders).toEqual({});
  expect(pageText(ctx)).not.toContain(`${label} vault`);
});

/** A 1Password provider named `label` in this machine's settings. */
export function seedProvider(ctx: SecretsWorld, label: string): void {
  const settings = documentOf(ctx).settings;
  settings.secretProviders = {
    ...settings.secretProviders,
    [idOf(label)]: { kind: "one_password", label, config: { account: ACCOUNT } },
  };
}

step(
  "the user's session on {string} may not change its provider settings",
  (ctx: SecretsWorld, machine: string) => {
    expect(fixture(ctx).local.label).toBe(machine);
    seedProvider(ctx, "Work");
    // The grant the MC's scenario pairs with: no terminal:operate, so the MC refuses the write.
    mc(ctx).sessionScopes = ["orchestration:read", "orchestration:operate", "review:write"];
    documentOf(ctx).refuseWrites = "This session may not change secret providers.";
  },
);

step(
  "the user opens the Secrets settings for {string}",
  async (ctx: SecretsWorld, machine: string) => {
    await openSecrets(ctx);
    expect(pageText(ctx)).toContain(`Secret providers on ${machine}`);
  },
);

step(
  "the secret providers are listed without a way to add, edit or remove them",
  (ctx: SecretsWorld) => {
    expect(rowIds(ctx)).toContain("secret-work");
    expect(rowIds(ctx).filter((id) => /^secret-(add|edit|remove)/.test(id))).toEqual([]);
    expect(pageText(ctx)).toContain("Read only");
    expect(documentOf(ctx).writes).toEqual([]);
  },
);

step("the 1Password secret provider {string} is set up", (ctx: SecretsWorld, label: string) => {
  seedProvider(ctx, label);
  vaultOf(ctx).items.set("op://vault/item/field", "sk-from-1password");
  // A value typed in earlier: the MC keeps it and sends only that there is one.
  documentOf(ctx).settings.providerInstances = {
    claudeAgent: {
      driver: "claudeAgent",
      environment: [{ name: "ANTHROPIC_API_KEY", value: "", sensitive: true, valueRedacted: true }],
    },
  };
});

/** Opens a provider instance on the Providers page. */
async function openInstance(ctx: SecretsWorld, name: string): Promise<void> {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  await chooseRow(ctx, name);
  expect(pageText(ctx)).toContain("Refresh");
}

/** In the open picker, point the value at `reference` in the provider `label`. */
async function pickReference(ctx: SecretsWorld, label: string, reference: string): Promise<void> {
  await chooseId(ctx, `source-${idOf(label)}`);
  await fillField(ctx, reference);
}

const variableOf = (settings: Record<string, any>, name: string) =>
  settings.providerInstances?.claudeAgent?.environment?.find(
    (entry: { name: string }) => entry.name === name,
  );

step(
  "the user points the Claude instance's {string} at {string} in {string}",
  async (ctx: SecretsWorld, name: string, reference: string, label: string) => {
    await openInstance(ctx, "Claude");
    await chooseId(ctx, `env-${name}`);
    await pickReference(ctx, label, reference);
    vaultOf(ctx).pointed = (settings) => variableOf(settings, name)?.secret;
  },
);

step(
  /^the user points the (Antigravity API key|OpenCode server password) at "([^"]+)" in "([^"]+)"$/,
  async (ctx: SecretsWorld, field: string, reference: string, label: string) => {
    const { instance, key } = FIELDS[field]!;
    await openInstance(ctx, instance);
    await chooseId(ctx, `field-${key}`);
    await pickReference(ctx, label, reference);
    const id = instance.toLowerCase();
    vaultOf(ctx).pointed = (settings) => settings.providerInstances?.[id]?.config?.[key];
  },
);

step("settings keep only {string} and the reference", (ctx: SecretsWorld, label: string) => {
  const document = documentOf(ctx);
  const saved = vaultOf(ctx).pointed!(document.settings);
  expect(saved).toEqual({ provider: idOf(label), reference: "op://vault/item/field" });
  expect(document.settings.secretProviders[idOf(label)].label).toBe(label);
  expect(JSON.stringify(document.writes)).not.toContain("sk-from-1password");
});

step("a value stored earlier for {string} is removed", (ctx: SecretsWorld, name: string) => {
  // No value, and no `valueRedacted` asking the MC to keep the one it holds.
  const saved = variableOf(documentOf(ctx).settings, name);
  expect(saved).toEqual({
    name,
    value: "",
    sensitive: true,
    secret: { provider: "work", reference: "op://vault/item/field" },
  });
});

/** What the MC reads for the saved reference from the fake 1Password. */
function resolve(ctx: SecretsWorld): string | undefined {
  const saved = vaultOf(ctx).pointed!(documentOf(ctx).settings) as { reference: string };
  return vaultOf(ctx).items.get(saved.reference);
}

step("Claude runs with the value 1Password holds", async (ctx: SecretsWorld) => {
  expect(resolve(ctx)).toBe("sk-from-1password");
  const row = sectionState(ctx).rows.find((known) => known.id === "env-ANTHROPIC_API_KEY");
  expect(row?.text).toContain("from Work · op://vault/item/field");
});

step("the MC reads the value from 1Password when it needs it", (ctx: SecretsWorld) => {
  expect(resolve(ctx)).toBe("sk-from-1password");
});

step(
  /^while the reference cannot be read the (Antigravity|OpenCode) instance shows as unavailable with the reason$/,
  async (ctx: SecretsWorld, owner: string) => {
    vaultOf(ctx).locked = true;
    const reason = `Could not read the credential from the secret provider "Work": 1Password is locked.`;
    report(ctx, { [owner.toLowerCase()]: reason });
    await settle(ctx);
    expect(pageWords(ctx)).toContain(`Unavailable: ${reason}`);
  },
);

/** Claude's ANTHROPIC_API_KEY reading `op://vault/item/field` in "Work". */
function seedReference(ctx: SecretsWorld, extra: Record<string, unknown> = { sensitive: true }) {
  seedProvider(ctx, "Work");
  documentOf(ctx).settings.providerInstances = {
    claudeAgent: {
      driver: "claudeAgent",
      environment: [
        {
          name: "ANTHROPIC_API_KEY",
          value: "",
          ...extra,
          secret: { provider: "work", reference: "op://vault/item/field" },
        },
      ],
    },
  };
}

step("the reference behind {string} now holds a new value", (ctx: SecretsWorld, name: string) => {
  expect(name).toBe("ANTHROPIC_API_KEY");
  seedReference(ctx);
  vaultOf(ctx).items.set("op://vault/item/field", "sk-rotated");
});

step("the user refreshes the Claude provider in Settings", async (ctx: SecretsWorld) => {
  await openInstance(ctx, "Claude");
  await chooseId(ctx, "refresh");
});

step("the MC reads the references again", (ctx: SecretsWorld) => {
  expect(
    mc(ctx)
      .callsTo("server.refreshProviders")
      .map((call) => call.payload),
  ).toEqual([{ instanceId: "claudeAgent", reloadSecrets: true }]);
});

step("only the instances whose values changed start again", (ctx: SecretsWorld) => {
  // The refresh names Claude alone, and no settings write restarts the rest.
  const named = mc(ctx)
    .callsTo("server.refreshProviders")
    .map((call) => (call.payload as { instanceId: string }).instanceId);
  expect(named).toEqual(["claudeAgent"]);
  expect(documentOf(ctx).writes).toEqual([]);
});

step("1Password is locked when the MC starts", (ctx: SecretsWorld) => {
  seedReference(ctx);
  vaultOf(ctx).locked = true;
  report(ctx, { claudeAgent: "Reading secrets…" });
});

step("the MC starts without waiting on it", async (ctx: SecretsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(pageText(ctx)).toContain("Claude");
  expect(pageText(ctx)).not.toContain("Reading providers…");
});

step(
  "the instances with references show as unavailable with {string} until the read finishes",
  async (ctx: SecretsWorld, reason: string) => {
    expect(pageWords(ctx)).toContain(`Unavailable: ${reason}`);
    // Others are not held up by it.
    expect(pageText(ctx).match(/Unavailable/g)).toHaveLength(1);
    vaultOf(ctx).locked = false;
    report(ctx);
    await settle(ctx);
    expect(pageText(ctx)).not.toContain(reason);
  },
);

step(
  /^the settings file holds "ANTHROPIC_API_KEY" as a reference to "Work" with (.+)$/,
  (ctx: SecretsWorld, sensitive: string) => {
    seedReference(ctx, sensitive === `"sensitive" set to false` ? { sensitive: false } : {});
  },
);

step("the user opens the Claude instance in Settings", async (ctx: SecretsWorld) => {
  await openInstance(ctx, "Claude");
});

step(
  "{string} shows its reference in the secret source picker",
  async (ctx: SecretsWorld, name: string) => {
    const row = sectionState(ctx).rows.find((known) => known.id === `env-${name}`);
    expect(row?.text).toContain("from Work · op://vault/item/field");
    await chooseId(ctx, `env-${name}`);
    expect(pageWords(ctx)).toContain("Read from Work 1Password · current: op://vault/item/field");
    expect(sectionState(ctx).selectedId).toBe("source-work");
  },
);

step("saving that row keeps the reference", async (ctx: SecretsWorld) => {
  await chooseId(ctx, "source-work");
  // The field opens on the reference; Enter saves it as it is.
  expect(sectionState(ctx).input?.value).toBe("op://vault/item/field");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(documentOf(ctx).writes).toHaveLength(1);
  expect(variableOf(documentOf(ctx).settings, "ANTHROPIC_API_KEY")).toEqual({
    name: "ANTHROPIC_API_KEY",
    value: "",
    sensitive: true,
    secret: { provider: "work", reference: "op://vault/item/field" },
  });
});

step(
  "{string} does not report that it keeps secret providers",
  (ctx: SecretsWorld, machine: string) => {
    const local = fixture(ctx).local;
    expect(local.label).toBe(machine);
    const { secretProviderSettings: _gone, ...older } = local.capabilities;
    local.capabilities = older;
  },
);

step(
  "the page says to update HAL-C2 on {string} instead of showing an empty list",
  (ctx: SecretsWorld, machine: string) => {
    expect(pageWords(ctx)).toContain(`Update HAL-C2 on ${machine}`);
    expect(pageText(ctx)).not.toContain("No secret providers");
    expect(rowIds(ctx).filter((id) => id.startsWith("secret-"))).toEqual([]);
  },
);
