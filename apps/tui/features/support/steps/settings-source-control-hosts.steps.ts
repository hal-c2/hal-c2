// Steps for the tokens of settings/source-control.feature (@shared): a host's token typed in,
// pointed at a secret provider or removed on the terminal's Source Control page. The fake MC
// keeps them as `HalC2.SourceControl.HostTokens` does: a write names the hosts it changes, a
// token written out goes to its secret store, and a client is told only that there is one.
// Asking the host itself is the MC's; these steps check what the terminal saves and shows.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  CAPABILITIES,
  documentOf,
  fillField,
  fixture,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle, useClient } from "../world.ts";
import { chooseId, seedProvider } from "./settings-secrets.steps.ts";

type Entry = Record<string, any>;

interface HostTokens {
  /** The MC's secret store, by host. */
  readonly store: Map<string, string>;
  /** What each write of the terminal said of the hosts, oldest first. */
  readonly sent: Array<Record<string, Entry | null>>;
  /** Where the user pointed a token, and the row it is on. */
  pointed?: { host: string; row: string; reference: string };
}

interface HostsWorld extends SettingsWorld {
  hostTokens?: HostTokens;
}

const EMAIL = "ada@example.com";

/** The fake MC, keeping hosts' tokens. */
function hostsOf(ctx: HostsWorld): HostTokens {
  if (ctx.hostTokens) return ctx.hostTokens;
  const kept: HostTokens = { store: new Map(), sent: [] };
  ctx.hostTokens = kept;
  if (!ctx.fake) useClient(ctx);
  ctx.fake!.override("discoverSourceControl", (async () => ({
    versionControlSystems: [],
    sourceControlProviders: [],
  })) as never);
  fixture(ctx).local.capabilities = {
    ...CAPABILITIES,
    secretProviderSettings: true,
    secretReferences: true,
    sourceControlHostTokens: true,
  };
  mc(ctx).on("hal-c2.writeSettings", (payload) => {
    const document = documentOf(ctx);
    if (payload.version !== document.version) throw new Error("settings changed");
    const sent = payload.settings.sourceControlHosts ?? {};
    kept.sent.push(sent);
    document.settings = { ...payload.settings, sourceControlHosts: written(ctx, sent) };
    document.version += 1;
    return { version: document.version };
  });
  return kept;
}

/** The hosts the MC holds after a write that says `sent` of them. */
function written(ctx: HostsWorld, sent: Record<string, Entry | null>): Record<string, Entry> {
  const { store } = hostsOf(ctx);
  const hosts: Record<string, Entry> = { ...documentOf(ctx).settings.sourceControlHosts };
  for (const [host, change] of Object.entries(sent)) {
    if (change === null) {
      delete hosts[host];
      store.delete(host);
      continue;
    }
    const entry = Object.fromEntries(
      Object.entries({ ...hosts[host], ...change }).filter(([, value]) => value !== null),
    ) as Entry;
    if (entry.token?.value !== undefined) {
      store.set(host, entry.token.value);
      entry.token = { valueRedacted: true };
    } else if (entry.token?.secret !== undefined) store.delete(host);
    hosts[host] = entry;
  }
  return hosts;
}

/** Saves `token` for a host as the MC would have before the terminal opened. */
function seedToken(ctx: HostsWorld, host: string, token: string, entry: Entry): void {
  hostsOf(ctx).store.set(host, token);
  documentOf(ctx).settings.sourceControlHosts = {
    ...documentOf(ctx).settings.sourceControlHosts,
    [host]: { ...entry, token: { valueRedacted: true } },
  };
}

const savedHosts = (ctx: HostsWorld) =>
  documentOf(ctx).settings.sourceControlHosts as Record<string, Entry>;

/** The line of the page with row `id`, as drawn. */
const rowText = (ctx: HostsWorld, id: string) =>
  sectionState(ctx)
    .rows.find((row) => row.id === id)
    ?.text.replace(/\s+/g, " ")
    .trim();

/** Opens a host's page from the Source Control page. */
async function openHost(ctx: HostsWorld, host: string): Promise<void> {
  await openSection(ctx, "sourceControl");
  await chooseId(ctx, `host:${host}`);
  expect(pageText(ctx).split("\n")[0]).toBe(host);
}

async function point(ctx: HostsWorld, host: string, row: string, reference: string) {
  await openHost(ctx, host);
  await chooseId(ctx, row);
  if (row === "host-API-token") await fillField(ctx, EMAIL);
  await chooseId(ctx, "source-work");
  await fillField(ctx, reference);
  hostsOf(ctx).pointed = { host, row, reference };
}

step(
  /^the user sets the Bitbucket (access token|API token) to the reference "([^"]+)"$/,
  async (ctx: HostsWorld, kind: string, reference: string) => {
    hostsOf(ctx);
    seedProvider(ctx, "Work");
    await point(ctx, "bitbucket.org", `host-${kind.replace(" ", "-")}`, reference);
  },
);

/** The host's page and the list of hosts say the reference; the settings hold just that. */
async function referenceShown(ctx: HostsWorld): Promise<void> {
  const { host, row, reference } = hostsOf(ctx).pointed!;
  expect(savedHosts(ctx)[host]!.token).toEqual({ secret: { provider: "work", reference } });
  expect(await paneWords(ctx)).toContain(`from Work · ${reference}`);
  expect(rowText(ctx, row)).toContain("from Work");
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(sectionState(ctx).selectedId).toBe(`host:${host}`);
  expect(rowText(ctx, `host:${host}`)).toStartWith(`${host} from Work`);
  expect(await paneWords(ctx)).toContain(reference);
}

step(
  "the reference is saved and shown as written, not copied into the secret store",
  async (ctx: HostsWorld) => {
    const { host, row, reference } = hostsOf(ctx).pointed!;
    // The other kind of token is not the one in use.
    const other = row === "host-API-token" ? "host-access-token" : "host-API-token";
    expect(rowText(ctx, other)).toEndWith("token not set");
    await referenceShown(ctx);
    expect(hostsOf(ctx).store.size).toBe(0);
    // It was sent as a reference, never as a token to keep.
    expect(hostsOf(ctx).sent).toEqual([
      {
        [host]: {
          provider: "bitbucket",
          email: row === "host-API-token" ? EMAIL : null,
          token: { secret: { provider: "work", reference } },
        },
      },
    ]);
  },
);

step(
  "the MC reads the secret through the reference when it talks to Bitbucket",
  (ctx: HostsWorld) => {
    // The reading is the MC's: with an email it signs in as that account, else with the token.
    const { host, row, reference } = hostsOf(ctx).pointed!;
    expect(savedHosts(ctx)[host]).toEqual({
      provider: "bitbucket",
      ...(row === "host-API-token" ? { email: EMAIL } : {}),
      token: { secret: { provider: "work", reference } },
    });
    expect(documentOf(ctx).settings.secretProviders.work.label).toBe("Work");
  },
);

step(
  /^the user points the token for "([^"]+)" at "([^"]+)" in "([^"]+)"$/,
  async (ctx: HostsWorld, host: string, reference: string, label: string) => {
    expect(label).toBe("Work");
    hostsOf(ctx);
    seedToken(ctx, "github.example.com", "ghp_other", { provider: "github" });
    await point(ctx, host, "host-token", reference);
  },
);

step(
  /^the MC reads the token from "([^"]+)" when it talks to GitHub$/,
  (ctx: HostsWorld, label: string) => {
    // The reading is the MC's, through the reference saved for the host.
    const { host, reference } = hostsOf(ctx).pointed!;
    const { token, provider } = savedHosts(ctx)[host]!;
    expect(provider).toBe("github");
    expect(token.secret.reference).toBe(reference);
    expect(documentOf(ctx).settings.secretProviders[token.secret.provider].label).toBe(label);
  },
);

step("the settings show the reference as written", referenceShown);

step("the token for {string} is still saved as it was", (ctx: HostsWorld, host: string) => {
  expect(hostsOf(ctx).store.get(host)).toBe("ghp_other");
  expect(savedHosts(ctx)[host]).toEqual({ provider: "github", token: { valueRedacted: true } });
  expect(hostsOf(ctx).sent.flatMap((hosts) => Object.keys(hosts))).not.toContain(host);
  expect(rowText(ctx, `host:${host}`)).toBe(`${host} saved, never shown`);
});

const SECRET = "ghp_never-shown";

step("the user saved a secret for a source control host", async (ctx: HostsWorld) => {
  hostsOf(ctx);
  await openHost(ctx, "github.com");
  expect(rowText(ctx, "host-token")).toBe("Token not set");
  await chooseId(ctx, "host-token");
  await chooseId(ctx, "source-typed");
  // Dots while it is typed.
  expect(sectionState(ctx).input?.secret).toBe(true);
  await ctx.app!.typeText(SECRET);
  expect(await settle(ctx)).not.toContain(SECRET);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(hostsOf(ctx).store.get("github.com")).toBe(SECRET);
  ctx.host!.dispatch("section.close", {});
  await settle(ctx);
});

step("the user opens that host's settings on any client", (ctx: HostsWorld) =>
  openHost(ctx, "github.com"),
);

step("the field says a secret is saved without showing it", async (ctx: HostsWorld) => {
  expect(rowText(ctx, "host-token")).toBe("Token saved, never shown");
  expect(await settle(ctx)).not.toContain(SECRET);
  // Replacing it starts from an empty field, not from what is saved.
  await chooseId(ctx, "host-token");
  await chooseId(ctx, "source-typed");
  expect(sectionState(ctx).input).toMatchObject({ value: "", secret: true });
  expect(await settle(ctx)).not.toContain(SECRET);
});

step("a source control host has saved settings and a token", (ctx: HostsWorld) => {
  hostsOf(ctx);
  seedToken(ctx, "bitbucket.org", "bb_token", { provider: "bitbucket", email: EMAIL });
  seedToken(ctx, "github.com", "ghp_other", { provider: "github" });
});

step("the user removes that host's settings", async (ctx: HostsWorld) => {
  await openHost(ctx, "bitbucket.org");
  expect(rowText(ctx, "host-API-token")).toBe("API token saved, never shown");
  await chooseId(ctx, "host-remove");
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain("saved for bitbucket.org?");
  expect(hostsOf(ctx).sent).toEqual([]);
  await pressKey(ctx, "y");
  await settle(ctx);
});

step(
  "the host's settings and token are gone and the host falls back to its environment or CLI sign-in",
  async (ctx: HostsWorld) => {
    expect(Object.keys(savedHosts(ctx))).toEqual(["github.com"]);
    expect([...hostsOf(ctx).store.keys()]).toEqual(["github.com"]);
    const page = await paneWords(ctx);
    expect(page).toContain("the MC signs in with its environment or command-line tool");
    expect(rowText(ctx, "host-access-token")).toBe("Access token not set");
    expect(rowText(ctx, "host-API-token")).toBe("API token not set");
    expect(rowText(ctx, "host-remove")).toBeUndefined();
  },
);
