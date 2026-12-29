// @effect-diagnostics nodeBuiltinImport:off globalFetch:off - scratch folders, and a fetch that finds the scenario's LAN addresses at local fakes.
// The environments of this terminal client (features/connections/): the list,
// pairing from inside it, and switching. Leaving one environment for another is a
// real client process on pipes against two fake MCs (launchWorld.ts); the rest
// drives the real environments state behind the headless host.
import { expect } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { makeClusterClient } from "../../../src/clusterClient.ts";
import { createEnvironments } from "../../../src/environments.ts";
import { findLocalMc, type McTarget, pairWithEnvironment } from "../../../src/mcDiscovery.ts";
import { THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { type FakeMc, type FakeMcOptions, startFakeMc } from "../fakeMc.ts";
import {
  baseDir,
  clientLog,
  type LaunchWorld,
  runningMc,
  savedSessions,
  startDirect,
} from "../launchWorld.ts";
import {
  chooseRow,
  connected,
  fillField,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { cellAt, expectColour, textAt } from "../design.ts";
import { fakeClient } from "../fakeClient.ts";
import { settle, snapshot, useClient } from "../world.ts";
import { closeClient, runPaletteCommand } from "./controls.steps.ts";

interface EnvironmentsWorld extends LaunchWorld, SettingsWorld {
  local?: FakeMc;
  remote?: FakeMc;
  /** The server that says it is an environment the client knows. */
  claimant?: FakeMc;
  /** Addresses on the scenario's network, and the fake MC that answers plain HTTP there. */
  lan?: Record<string, FakeMc>;
  /** Every origin the client asked something of, in order. */
  asked?: string[];
  /** The environments the client was told to connect to. */
  opened?: McTarget[];
  /** The code the environment shows. */
  code?: string;
  /** The protocol the server of "switched off" speaks, and which machines the client connected to. */
  switchedOff?: { readonly mc: { protocol: number }; readonly connectedTo: string[] };
}

const CODE = "K7QX2MRP9TWD";
const HERE = "machine-here";
const status = (ctx: EnvironmentsWorld) => (ctx.host!.state.get("status") as { text: string }).text;
const saved = (ctx: EnvironmentsWorld) => NodePath.join(baseDir(ctx), "data/tui/credentials.json");

/** An MC on another machine; the one here is `runningMc`. */
function elsewhere(ctx: EnvironmentsWorld, options: FakeMcOptions): FakeMc {
  const mc = startFakeMc(options);
  ctx.cleanups.push(() => mc.stop());
  return mc;
}

// --- The headless client ------------------------------------------------------------

/** The network of the scenario: a `lan` address speaks plain HTTP only, everything else is local. */
const network = (ctx: EnvironmentsWorld) =>
  (async (input: RequestInfo | URL, init?: RequestInit) => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    ctx.asked!.push(url.origin);
    const at = ctx.lan?.[url.host];
    if (at && url.protocol === "https:") {
      throw Object.assign(new Error("connection refused"), { code: "ConnectionRefused" });
    }
    if (at) url.host = new URL(at.origin).host;
    return fetch(new Request(url, request));
  }) as typeof fetch;

/** The client on the MC of this machine, "desk", with the real environments behind it. */
async function onThisMachine(ctx: EnvironmentsWorld): Promise<void> {
  if (ctx.opened) return;
  ctx.local ??= runningMc(ctx, {
    environmentId: "env-desk",
    label: "desk",
    platform: { machine: "desktop", machineId: HERE },
  });
  ctx.asked = [];
  const opened: McTarget[] = (ctx.opened = []);
  const dirs = {
    state: NodePath.join(baseDir(ctx), "state/elixir"),
    data: NodePath.join(baseDir(ctx), "data/elixir"),
  };
  const current = await findLocalMc({ dirs });
  ctx.hostOptions = {
    ...ctx.hostOptions,
    environments: createEnvironments({
      dirs,
      credentialsPath: saved(ctx),
      current: () => current,
      open: (target) => opened.push(target),
      thisMachineId: async () => HERE,
      fetch: network(ctx),
    }),
  };
  ctx.columns = 140;
}

/** An environment this client paired with before the scenario starts. */
async function pairedBefore(ctx: EnvironmentsWorld, remote: FakeMc, host?: string): Promise<void> {
  if (host) ctx.lan = { ...ctx.lan, [host]: remote };
  remote.pairingTokens.add("before");
  await pairWithEnvironment({
    pair: { pairingUrl: `${host ? `http://${host}` : remote.origin}/pair#token=before` },
    credentialsPath: saved(ctx),
    fetch: network(ctx),
  });
}

async function openList(ctx: EnvironmentsWorld): Promise<string> {
  await onThisMachine(ctx);
  await connected(ctx);
  await runPaletteCommand(ctx, "Environments");
  expect(sectionState(ctx).id).toBe("environments");
  return paneWords(ctx);
}

async function pairByCode(ctx: EnvironmentsWorld, host: string, code: string): Promise<void> {
  await openList(ctx);
  ctx.asked = [];
  await chooseRow(ctx, "Pair with a host and code");
  await fillField(ctx, host);
  await fillField(ctx, code);
}

/** The client paired with `remote` as a device of its own, saved that, and went there. */
function expectPaired(ctx: EnvironmentsWorld, remote: FakeMc, origin: string): void {
  expect(remote.sessions).toMatchObject([{ label: "HAL-C2 TUI", revoked: false }]);
  const { bearerToken } = remote.sessions[0]!;
  expect(savedSessions(ctx)).toMatchObject({ [origin]: { bearerToken } });
  expect(ctx.opened).toMatchObject([{ origin, bearerToken }]);
}

const MACHINES = [
  ["▣ desk", "connected · This machine"],
  ["▤ ai-beast", "reachable · Remote link"],
  ["▱ travel", "reachable · SSH"],
  ["▭ attic", "offline · Remote link"],
] as const;

step("the user opens the list of environments", async (ctx: EnvironmentsWorld) => {
  await onThisMachine(ctx);
  const machine = (label: string, kind: string) =>
    elsewhere(ctx, {
      environmentId: `env-${label}`,
      label,
      platform: { machine: kind, machineId: `machine-${label}` },
    });
  await pairedBefore(ctx, machine("ai-beast", "server"), "ai-beast:3780");
  // A port forwarded over SSH: loopback, and not this machine.
  await pairedBefore(ctx, machine("travel", "laptop"));
  const attic = machine("attic", "mac-mini");
  await pairedBefore(ctx, attic, "attic:3780");
  attic.stop();
  await openList(ctx);
});

step(
  "each environment shows its label, its icon and whether it is this machine, a remote link or SSH",
  async (ctx: EnvironmentsWorld) => {
    const page = await paneWords(ctx);
    for (const [name, value] of MACHINES) {
      expect(page).toContain(`${name} ${value}`);
    }
    // One entry per environment.
    const rows = sectionState(ctx).lines.filter((line) => / · (This|Remote|SSH)/.test(line));
    expect(rows).toHaveLength(MACHINES.length);
  },
);

step("each shows whether it is connected", (ctx: EnvironmentsWorld) => {
  const states = pageText(ctx).match(/connected|reachable|offline/g);
  // This machine first, the others by name.
  expect(states).toEqual(["connected", "reachable", "offline", "reachable"]);
});

step("a known environment that is offline", async (ctx: EnvironmentsWorld) => {
  await onThisMachine(ctx);
  const attic = elsewhere(ctx, { environmentId: "env-attic", label: "attic" });
  await pairedBefore(ctx, attic, "attic:3780");
  attic.stop();
});

step("the user tries to activate it", async (ctx: EnvironmentsWorld) => {
  await openList(ctx);
  await chooseRow(ctx, "attic");
});

step("the terminal client says it is unreachable", async (ctx: EnvironmentsWorld) => {
  expect(await paneWords(ctx)).toContain("The HAL-C2 MC at http://attic:3780 could not be reached");
  expect(status(ctx)).toBe("Could not connect to attic; still on desk.");
});

step("stays on the current environment", async (ctx: EnvironmentsWorld) => {
  expect(ctx.opened).toEqual([]);
  expect(await paneWords(ctx)).toContain("desk connected · This machine");
  // Still working: what its MC sends is still shown.
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
  expect(await paneWords(ctx)).toContain("desk reconnecting · This machine");
  expect(Object.keys(savedSessions(ctx))).toEqual(["http://attic:3780"]);
});

step("the client was connected to the environment", async (ctx: EnvironmentsWorld) => {
  await openList(ctx);
  expect(await paneWords(ctx)).toContain("desk connected · This machine");
});

step("the connection drops", async (ctx: EnvironmentsWorld) => {
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
});

step("the environment's status says {string}", async (ctx: EnvironmentsWorld, says: string) => {
  // The page writes every status in lower case.
  expect(await paneWords(ctx)).toContain(`desk ${says.toLowerCase()} · This machine`);
  // Not in the colour of a working connection.
  const { x, y } = await textAt(ctx, `${says.toLowerCase()} · This machine`);
  expectColour((await cellAt(ctx, x, y)).span.fg, THEME.warning);
});

step("it does not say the connection failed", async (ctx: EnvironmentsWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toMatch(/cannot connect|could not connect|offline|failed/i);
  expect(status(ctx)).not.toMatch(/could not|failed/i);
});

step(
  "the user adds an environment with host {string} and a pairing code",
  async (ctx: EnvironmentsWorld, host: string) => {
    ctx.remote ??= elsewhere(ctx, {
      environmentId: "env-remote",
      label: "remote",
      pairingToken: CODE,
    });
    ctx.lan = { [host]: ctx.remote };
    await pairByCode(ctx, host, CODE);
  },
);

step("the client pairs with that environment", (ctx: EnvironmentsWorld) => {
  expectPaired(ctx, ctx.remote!, "http://192.168.1.20:3780");
});

step("an MC on the LAN that serves plain HTTP", (ctx: EnvironmentsWorld) => {
  ctx.remote = elsewhere(ctx, {
    environmentId: "env-beast",
    label: "ai-beast",
    pairingToken: CODE,
  });
});

step(
  "the client tries HTTPS first and pairs over HTTP when that cannot connect",
  (ctx: EnvironmentsWorld) => {
    const origins = [...new Set(ctx.asked)].filter((origin) => origin.includes("ai-beast"));
    expect(origins).toEqual(["https://ai-beast:3780", "http://ai-beast:3780"]);
    expectPaired(ctx, ctx.remote!, "http://ai-beast:3780");
  },
);

step("the MC issued the code {string}", (ctx: EnvironmentsWorld, code: string) => {
  ctx.remote = elsewhere(ctx, { environmentId: "env-remote", label: "remote", pairingToken: code });
});

step("the user enters {string}", async (ctx: EnvironmentsWorld, code: string) => {
  ctx.lan = { "ai-beast:3780": ctx.remote! };
  await pairByCode(ctx, "ai-beast:3780", code);
});

step("the device pairs using the issued code", (ctx: EnvironmentsWorld) => {
  expectPaired(ctx, ctx.remote!, "http://ai-beast:3780");
  expect(ctx.remote!.pairingTokens.size).toBe(0);
});

step("a pairing link that already paired another device", (ctx: EnvironmentsWorld) => {
  ctx.remote = elsewhere(ctx, { environmentId: "env-remote", label: "remote" });
  ctx.pairingLink = `${ctx.remote.origin}/pair#token=${CODE}`;
});

step("the user adds an environment with it", async (ctx: EnvironmentsWorld) => {
  await openList(ctx);
  await chooseRow(ctx, "Pair with a pairing link");
  await fillField(ctx, ctx.pairingLink!);
});

step("the client says the link is invalid or expired", async (ctx: EnvironmentsWorld) => {
  expect(await paneWords(ctx)).toContain(
    `The pairing link for ${ctx.remote!.origin} is invalid, was already used or has expired.`,
  );
  expect(status(ctx)).toBe("Could not pair; still on desk.");
  expect(ctx.remote!.sessions).toEqual([]);
  expect(savedSessions(ctx)).toEqual({});
  expect(ctx.opened).toEqual([]);
});

step("asks for a fresh link", async (ctx: EnvironmentsWorld) => {
  expect(await paneWords(ctx)).toContain("Ask that environment for a new one.");
  // The way to paste one is still there, and starts empty.
  await chooseRow(ctx, "Pair with a pairing link");
  expect(sectionState(ctx).input).toMatchObject({ label: "Pairing link", value: "" });
  expect(await paneWords(ctx)).not.toContain(CODE);
});

// --- An address of a known environment ----------------------------------------------

const WORK = { environmentId: "env-work", label: "work" };

step(
  "a device paired with the environment {string} at {string}",
  async (ctx: EnvironmentsWorld, label: string, host: string) => {
    await onThisMachine(ctx);
    ctx.remote = elsewhere(ctx, { ...WORK, label });
    await pairedBefore(ctx, ctx.remote, host);
  },
);

step(
  "the user pairs with a link to {string} whose server says it is {string}",
  async (ctx: EnvironmentsWorld, host: string, label: string) => {
    ctx.claimant = ctx.lan![host] ?? elsewhere(ctx, { ...WORK, label });
    ctx.lan = { ...ctx.lan, [host]: ctx.claimant };
    ctx.claimant.pairingTokens.add(CODE);
    await openList(ctx);
    await chooseRow(ctx, "Pair with a pairing link");
    await fillField(ctx, `http://${host}/pair#token=${CODE}`);
  },
);

step(
  "the pairing is refused and {string} keeps only {string}",
  async (ctx: EnvironmentsWorld, label: string, host: string) => {
    expect(status(ctx)).toBe("Could not pair; still on desk.");
    expect(await paneWords(ctx)).toContain(
      `says it is an environment this terminal client already knows at http://${host}`,
    );
    // The link's secret never left, and nothing it could be used for was kept.
    expect(ctx.claimant!.tokenExchanges).toBe(0);
    expect(Object.keys(savedSessions(ctx))).toEqual([`http://${host}`]);
    expect(ctx.opened).toEqual([]);
    // Going to it still asks the server it was paired with.
    expect(await paneWords(ctx)).toContain(`Add an address for ${label}`);
    await chooseRow(ctx, `http://${host}`);
    const { bearerToken } = ctx.remote!.sessions[0]!;
    expect(ctx.opened).toMatchObject([{ origin: `http://${host}`, bearerToken }]);
  },
);

step(
  "{string} is paired again at {string} with the new session",
  (ctx: EnvironmentsWorld, label: string, host: string) => {
    const origin = `http://${host}`;
    expect(ctx.remote!.sessions).toHaveLength(2);
    const { bearerToken } = ctx.remote!.sessions[1]!;
    expect(Object.entries(savedSessions(ctx))).toMatchObject([[origin, { bearerToken, label }]]);
    expect(ctx.opened).toMatchObject([{ origin, bearerToken }]);
  },
);

step(
  "a device paired with an environment at {string}",
  async (ctx: EnvironmentsWorld, host: string) => {
    await onThisMachine(ctx);
    ctx.remote = elsewhere(ctx, WORK);
    await pairedBefore(ctx, ctx.remote, host);
  },
);

step(
  "the user adds a route to it from its settings with a fresh link at {string}",
  async (ctx: EnvironmentsWorld, host: string) => {
    ctx.lan = { ...ctx.lan, [host]: ctx.remote! };
    ctx.remote!.pairingTokens.add(CODE);
    await openList(ctx);
    await chooseRow(ctx, "Add an address for work");
    await fillField(ctx, `http://${host}/pair#token=${CODE}`);
  },
);

step("it connects with the new link's session and its access", (ctx: EnvironmentsWorld) => {
  const { bearerToken } = ctx.remote!.sessions[1]!;
  expect(ctx.opened).toMatchObject([{ origin: "http://localhost:3773", bearerToken }]);
});

step(
  "the earlier address is kept as a fallback with its own session",
  async (ctx: EnvironmentsWorld) => {
    const [first, second] = ctx.remote!.sessions;
    const earlier = { origin: "http://127.0.0.1:3773", bearerToken: first!.bearerToken };
    expect(savedSessions(ctx)).toMatchObject({
      [earlier.origin]: { bearerToken: earlier.bearerToken },
      "http://localhost:3773": { bearerToken: second!.bearerToken },
    });
    // One environment, reached at the address that still answers.
    await openList(ctx);
    expect(sectionState(ctx).lines.filter((line) => line.includes("Remove work"))).toHaveLength(1);
    const gone = elsewhere(ctx, WORK);
    gone.stop();
    ctx.lan = { ...ctx.lan, "localhost:3773": gone };
    ctx.opened!.length = 0;
    await chooseRow(ctx, "http://localhost:3773");
    expect(ctx.opened).toMatchObject([earlier]);
  },
);

// --- The MCP address of an environment ----------------------------------------------

/** "studio", paired with at `origins` before, whatever `network` lets answer now. */
async function studioAt(ctx: EnvironmentsWorld, origins: string[]): Promise<void> {
  // A background may have started a client that knows no environments.
  if (ctx.app) await closeClient(ctx);
  await onThisMachine(ctx);
  const studio = (ctx.remote = elsewhere(ctx, { environmentId: "env-studio", label: "studio" }));
  for (const origin of origins) {
    ctx.lan = { ...ctx.lan, [new URL(origin).host]: studio };
    studio.pairingTokens.add("before");
    await pairWithEnvironment({
      pair: { pairingUrl: `${origin}/pair#token=before` },
      credentialsPath: saved(ctx),
      addTo: "env-studio",
      fetch: (async (input: RequestInfo | URL, init?: RequestInit) => {
        const request = new Request(input, init);
        const { pathname, search } = new URL(request.url);
        return fetch(new Request(studio.origin + pathname + search, request));
      }) as typeof fetch,
    });
  }
  expect(Object.keys(savedSessions(ctx)).toSorted()).toEqual(origins.toSorted());
}

step("the user has an environment saved", async (ctx: EnvironmentsWorld) => {
  await studioAt(ctx, ["http://studio.lan:3773"]);
});

step(
  /^the user's environment "studio" is reached over (.+)$/,
  async (ctx: EnvironmentsWorld, routes: string) => {
    await studioAt(
      ctx,
      [...routes.matchAll(/"([^"]+)"/g)].map(([, origin]) => origin!),
    );
    // On this network nothing answers over HTTPS, and plain HTTP does while the MC runs.
    if (routes.endsWith("neither connected")) ctx.remote!.stop();
  },
);

step("the user chooses to copy its MCP address", async (ctx: EnvironmentsWorld) => {
  await openList(ctx);
  await chooseRow(ctx, "Copy the MCP address of studio");
});

step(
  /^the copied address is on (?:the first ranked of them, )?"([^"]+)"$/,
  async (ctx: EnvironmentsWorld, origin: string) => {
    expect(ctx.clipboard).toEqual([`${origin}/mcp`]);
    expect(status(ctx)).toBe(`Copied ${origin}/mcp.`);
    expect(await paneWords(ctx)).toContain(`'${origin}/mcp'`);
  },
);

step(
  "the address is copied with an example command for adding it to an agent",
  async (ctx: EnvironmentsWorld) => {
    const address = "http://studio.lan:3773/mcp";
    expect(ctx.clipboard).toEqual([address]);
    const command = `claude mcp add --transport http hal-c2-studio '${address}' --header "Authorization: Bearer <credential>"`;
    expect(await paneWords(ctx)).toContain(command);
    await chooseRow(ctx, "Copy this command");
    expect(ctx.clipboard).toEqual([address, command]);
    // The session of this client is no agent's.
    expect(await paneWords(ctx)).not.toContain(ctx.remote!.sessions[0]!.bearerToken);
  },
);

// --- A real client that leaves one environment for another --------------------------

const KEYS = { palette: "\x0b", filter: "\x06", enter: "\r", down: "\x1b[B", escape: "\x1b" };
/** What a client with no thread open shows. */
const AT_START = "Select a thread to view its conversation.";

function press(ctx: EnvironmentsWorld, keys: string): void {
  const { stdin } = ctx.direct!.spawned.proc;
  stdin.write(keys);
  stdin.flush();
}
const screen = (ctx: EnvironmentsWorld) => ctx.direct!.spawned.screen;

/** A client running on this machine's MC, "desk", which has a project and a thread of its own. */
async function runningOnDesk(ctx: EnvironmentsWorld): Promise<void> {
  ctx.local = runningMc(ctx, {
    environmentId: "env-desk",
    label: "desk",
    projects: [{ title: "desk-project", threads: ["Desk thread"] }],
  });
  await startDirect(ctx, ["--base-dir", baseDir(ctx)]);
  await showThreads(ctx, "Desk thread");
  press(ctx, KEYS.escape);
  await screen(ctx).until(AT_START);
}

/** The thread list: on this narrow a screen it shows while it is being filtered. */
async function showThreads(ctx: EnvironmentsWorld, title: string): Promise<void> {
  await screen(ctx).until(AT_START);
  press(ctx, KEYS.filter);
  await screen(ctx).until(title);
}

async function openListOnScreen(ctx: EnvironmentsWorld): Promise<void> {
  press(ctx, KEYS.palette);
  await screen(ctx).until("Type a command");
  press(ctx, "environments");
  await screen(ctx).until("⌘ environments");
  press(ctx, KEYS.enter);
  await screen(ctx).until("Pair with a pairing link");
}

/** The client's one socket is on the remote environment, and it shows what is there and nothing else. */
async function expectOnRemote(ctx: EnvironmentsWorld): Promise<void> {
  await showThreads(ctx, "Beast thread");
  expect(screen(ctx).text()).toContain("beast-project");
  expect(screen(ctx).text()).not.toMatch(/desk/i);
  await ctx.local!.until(() => ctx.local!.openSockets() === 0, "the old connection to close");
  expect(ctx.remote!.openSockets()).toBe(1);
  expect(ctx.remote!.ticketBearers.at(-1)).toBe(ctx.remote!.sessions[0]!.bearerToken);
}

const beast = (ctx: EnvironmentsWorld) =>
  (ctx.remote = elsewhere(ctx, {
    environmentId: "env-beast",
    label: "ai-beast",
    pairingToken: CODE,
    platform: { machineId: "machine-beast" },
    projects: [{ title: "beast-project", threads: ["Beast thread"] }],
  }));

step(
  "the terminal client knows a local and a remote environment",
  async (ctx: EnvironmentsWorld) => {
    await pairWithEnvironment({
      pair: { pairingUrl: `${beast(ctx).origin}/pair#token=${CODE}` },
      credentialsPath: saved(ctx),
    });
    await runningOnDesk(ctx);
  },
);

step("the user activates the remote environment", async (ctx: EnvironmentsWorld) => {
  await openListOnScreen(ctx);
  await screen(ctx).until("reachable");
  press(ctx, KEYS.down);
  press(ctx, KEYS.enter);
});

step(
  "the terminal client shows that environment's projects and threads",
  async (ctx: EnvironmentsWorld) => {
    await expectOnRemote(ctx);
  },
);

step("a pairing link from another machine", async (ctx: EnvironmentsWorld) => {
  ctx.pairingLink = `${beast(ctx).origin}/pair#token=${CODE}`;
  await runningOnDesk(ctx);
});

step("the user adds an environment with that link", async (ctx: EnvironmentsWorld) => {
  await openListOnScreen(ctx);
  press(ctx, KEYS.down);
  press(ctx, KEYS.enter);
  await screen(ctx).until("paste the link");
  press(ctx, `\x1b[200~${ctx.pairingLink}\x1b[201~`);
  await screen(ctx).until(CODE);
  press(ctx, KEYS.enter);
});

step("the client pairs and lists the environment", async (ctx: EnvironmentsWorld) => {
  await screen(ctx).until(AT_START);
  expect(ctx.remote!.sessions).toMatchObject([{ label: "HAL-C2 TUI", revoked: false }]);
  expect(Object.keys(savedSessions(ctx))).toEqual([ctx.remote!.origin]);
  await openListOnScreen(ctx);
  // Listed as soon as it is paired, first as connecting.
  await screen(ctx).until(/ai-beast\s+connected/);
  // The link was a secret: it is not left on the screen, in the log or on disk.
  expect(screen(ctx).text()).not.toContain(CODE);
  expect(clientLog(ctx)).not.toContain(CODE);
  expect(NodeFS.readFileSync(saved(ctx), "utf8")).not.toContain(CODE);
});

step("connects to it", async (ctx: EnvironmentsWorld) => {
  await ctx.local!.until(() => ctx.local!.openSockets() === 0, "the old connection to close");
  expect(ctx.remote!.openSockets()).toBe(1);
  expect(ctx.remote!.ticketBearers.at(-1)).toBe(ctx.remote!.sessions[0]!.bearerToken);
});

// --- Switched off -------------------------------------------------------------------

const SERVER = "server:3780";
const askedServer = (ctx: EnvironmentsWorld) =>
  ctx.asked!.filter((origin) => origin === `http://${SERVER}`);

// A machine of this MC's cluster that the client is also paired with, so there are two ways
// it could be connected to: over this MC, and at its own address.
step("the user switched {string} off", async (ctx: EnvironmentsWorld, label: string) => {
  await onThisMachine(ctx);
  const mc = { environmentId: `env-${label}`, label, protocol: 3 };
  await pairedBefore(ctx, elsewhere(ctx, mc), SERVER);
  mc.protocol = 1;
  const fake = ctx.fake ?? useClient(ctx);
  fake.cluster.members = [
    { id: mc.environmentId, label, addresses: [], connected: false, off: false },
  ];
  const connectedTo: string[] = [];
  ctx.switchedOff = { mc, connectedTo };
  ctx.hostClient = makeClusterClient(fake.client, (environmentId) => {
    connectedTo.push(environmentId);
    return fakeClient().client;
  });
  await openList(ctx);
  expect(await paneWords(ctx)).toContain(`${label} another version · Remote link`);
  await chooseRow(ctx, "Enter switches it off");
  expect(status(ctx)).toBe(`Switched ${label} off.`);
});

step("{string} becomes reachable and compatible", async (ctx: EnvironmentsWorld, label: string) => {
  ctx.switchedOff!.mc.protocol = 3;
  ctx.asked = [];
  // Not even an MC that says it is connected to it changes what the user chose.
  const { cluster } = ctx.fake!;
  cluster.members = cluster.members.map((member) => ({ ...member, connected: true }));
  ctx.fake!.emitCluster();
  await settle(ctx);
  expect(await paneWords(ctx)).toContain(`${label} switched off · Enter switches it on`);
});

step("the client does not connect to {string}", async (ctx: EnvironmentsWorld, label: string) => {
  const { connectedTo } = ctx.switchedOff!;
  const leftAlone = async () => {
    const page = await paneWords(ctx);
    expect(page).toContain(`${label} switched off · Remote link`);
    expect(page).toContain(`${label} switched off · Enter switches it on`);
    await chooseRow(ctx, "switched off · Remote link");
    expect(status(ctx)).toBe(`${label} is switched off. Switch it on first.`);
    expect(askedServer(ctx)).toEqual([]);
    expect(ctx.opened).toEqual([]);
    expect(connectedTo).toEqual([]);
  };
  await leftAlone();
  // The terminal client starts again: its MC still says the machine is off.
  ctx.app!.destroy();
  ctx.host!.destroy();
  delete ctx.app;
  delete ctx.host;
  ctx.hostClient = makeClusterClient(ctx.fake!.client, (environmentId) => {
    connectedTo.push(environmentId);
    return fakeClient().client;
  });
  await openList(ctx);
  await leftAlone();
  // The way back: it is connected to over this MC, and asked at its own address.
  await chooseRow(ctx, "Enter switches it on");
  await settle(ctx);
  expect(status(ctx)).toBe(`Switched ${label} on.`);
  expect(connectedTo).toEqual([`env-${label}`]);
  expect(askedServer(ctx)).not.toEqual([]);
  expect(await paneWords(ctx)).toContain(`${label} reachable · Remote link`);
});
