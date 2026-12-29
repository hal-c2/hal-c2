// @effect-diagnostics nodeBuiltinImport:off globalFetch:off - scratch folders, and fetch stubs in front of a local fake MC.
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { type FakeMc, type FakeMcOptions, startFakeMc } from "../features/support/fakeMc.ts";
import { createEnvironments, savedAddresses } from "./environments.ts";
import {
  connectRemoteMc,
  EnvironmentError,
  findLocalMc,
  forgetSessions,
  learnRoutes,
  type McTarget,
  pairWithEnvironment,
  readSavedSessions,
  resumeSession,
  savedRoutes,
} from "./mcDiscovery.ts";

const TOKEN = "K7QX2MRP9TWD";
let root: string;
let started: FakeMc[];

beforeEach(() => {
  root = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-environments-"));
  started = [];
});
afterEach(() => {
  for (const mc of started) mc.stop();
  NodeFS.rmSync(root, { recursive: true, force: true });
});

const credentialsPath = () => NodePath.join(root, "data", "tui", "credentials.json");
const mc = (options: FakeMcOptions = {}) => {
  const fake = startFakeMc({ pairingToken: TOKEN, ...options });
  started.push(fake);
  return fake;
};
const linkTo = (fake: FakeMc, token = TOKEN) => `${fake.origin}/pair#token=${token}`;
const failure = async (work: Promise<unknown>): Promise<EnvironmentError> => {
  const error = await work.then(
    () => null,
    (cause: unknown) => cause,
  );
  expect(error).toBeInstanceOf(EnvironmentError);
  return error as EnvironmentError;
};

/** A fetch that finds the named host at `fake`, and notes every address asked. */
const onTheLan = (host: string, fake: FakeMc) => {
  const asked: string[] = [];
  const to = ((input, init) => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    asked.push(url.origin);
    if (url.host === host) url.host = new URL(fake.origin).host;
    return fetch(new Request(url, request));
  }) as typeof fetch;
  return { fetch: to, asked };
};
const failingWith = (code: string) =>
  (async () => {
    throw Object.assign(new Error("connection failed"), { code });
  }) as unknown as typeof fetch;

describe("pairing", () => {
  it("saves the session for this user alone, and nothing of the link", async () => {
    const fake = mc({ label: "ai-beast", environmentId: "env-beast" });
    const paired = await pairWithEnvironment({
      pair: { pairingUrl: linkTo(fake) },
      credentialsPath: credentialsPath(),
    });
    expect(paired).toMatchObject({ origin: fake.origin, label: "ai-beast", local: false });
    expect(readSavedSessions(credentialsPath())[fake.origin]).toMatchObject({
      bearerToken: fake.sessions[0]!.bearerToken,
      environmentId: "env-beast",
    });
    expect(NodeFS.statSync(credentialsPath()).mode & 0o777).toBe(0o600);
    expect(NodeFS.statSync(NodePath.dirname(credentialsPath())).mode & 0o777).toBe(0o700);
    expect(NodeFS.readFileSync(credentialsPath(), "utf8")).not.toContain(TOKEN);
  });

  it("asks a host typed without a scheme over HTTPS, then over HTTP", async () => {
    const fake = mc();
    const lan = onTheLan("ai-beast:3780", fake);
    const paired = await pairWithEnvironment({
      pair: { host: "ai-beast:3780", pairingCode: "k7qx-2mrp 9twd" },
      credentialsPath: credentialsPath(),
      fetch: lan.fetch,
    });
    expect(paired.origin).toBe("http://ai-beast:3780");
    expect(lan.asked).toEqual([
      "https://ai-beast:3780",
      "http://ai-beast:3780",
      "http://ai-beast:3780",
    ]);
  });

  it("never falls back to HTTP after a certificate fault or an answer", async () => {
    const pair = { host: "ai-beast:3780", pairingCode: TOKEN };
    const attempt = async (reply: typeof fetch) => {
      const asked: string[] = [];
      const error = await failure(
        pairWithEnvironment({
          pair,
          credentialsPath: credentialsPath(),
          fetch: ((input, init) => {
            asked.push(new URL(new Request(input, init).url).protocol);
            return reply(input, init);
          }) as typeof fetch,
        }),
      );
      return { asked, problem: error.problem };
    };
    expect(await attempt(failingWith("DEPTH_ZERO_SELF_SIGNED_CERT"))).toEqual({
      asked: ["https:"],
      problem: "untrusted",
    });
    expect(
      await attempt((async () => new Response("no", { status: 403 })) as unknown as typeof fetch),
    ).toEqual({ asked: ["https:"], problem: "notHalC2" });
    // An MC that is still starting is worth another try, but not one without encryption.
    expect(
      await attempt((async () => new Response("", { status: 503 })) as unknown as typeof fetch),
    ).toEqual({ asked: ["https:"], problem: "unreachable" });
    // The last two are how Bun 1.5 and 1.4 name a server that only speaks HTTP.
    for (const code of ["ECONNREFUSED", "EPROTO", "UNKNOWN_CERTIFICATE_VERIFICATION_ERROR"]) {
      expect(await attempt(failingWith(code))).toEqual({
        asked: ["https:", "http:"],
        problem: "unreachable",
      });
    }
  });

  it("says a used link is spent, without repeating it, and saves nothing", async () => {
    const fake = mc();
    fake.pairingTokens.clear();
    const error = await failure(
      pairWithEnvironment({
        pair: { pairingUrl: linkTo(fake) },
        credentialsPath: credentialsPath(),
      }),
    );
    expect(error.problem).toBe("spent");
    expect(error.message).toContain("Ask that environment for a new one");
    expect(error.message).not.toContain(TOKEN);
    expect(NodeFS.existsSync(credentialsPath())).toBe(false);
  });

  it("does not repeat text that is no link", async () => {
    const error = await failure(
      pairWithEnvironment({
        pair: { pairingUrl: `nonsense ${TOKEN}` },
        credentialsPath: credentialsPath(),
      }),
    );
    expect(error.problem).toBe("notALink");
    expect(error.message).not.toContain(TOKEN);
  });

  it("leaves the link unspent at an MC it cannot speak to", async () => {
    const fake = mc({ protocol: 99 });
    const error = await failure(
      pairWithEnvironment({
        pair: { pairingUrl: linkTo(fake) },
        credentialsPath: credentialsPath(),
      }),
    );
    expect(error.problem).toBe("incompatible");
    expect(fake.tokenExchanges).toBe(0);
  });
});

describe("a link at launch", () => {
  it("pairs a known environment only at the address it is known at", async () => {
    const work = mc({ environmentId: "env-work" });
    const claimant = mc({ environmentId: "env-work" });
    const launch = (url: string) => connectRemoteMc({ url, credentialsPath: credentialsPath() });
    await launch(linkTo(work));
    const error = await failure(launch(linkTo(claimant)));
    expect(error.problem).toBe("mismatched");
    expect(error.message).toContain(`already knows at ${work.origin}`);
    expect(claimant.tokenExchanges).toBe(0);
    expect(Object.keys(readSavedSessions(credentialsPath()))).toEqual([work.origin]);
    // Its own address takes a fresh link once the session is gone.
    work.sessions[0]!.revoked = true;
    work.pairingTokens.add("fresh");
    expect((await launch(linkTo(work, "fresh"))).bearerToken).toBe(work.sessions[1]!.bearerToken);
  });
});

describe("a saved session", () => {
  const paired = async (options: FakeMcOptions = {}) => {
    const fake = mc(options);
    await pairWithEnvironment({
      pair: { pairingUrl: linkTo(fake) },
      credentialsPath: credentialsPath(),
    });
    return fake;
  };

  it("says when it was revoked, and is kept until the user removes it", async () => {
    const fake = await paired();
    fake.sessions[0]!.revoked = true;
    const error = await failure(
      resumeSession({ origin: fake.origin, credentialsPath: credentialsPath() }),
    );
    expect(error.problem).toBe("revoked");
    expect(error.message).toContain("Pair again with a new pairing link");
    expect(readSavedSessions(credentialsPath())[fake.origin]).toBeDefined();
  });

  it("is not taken for revoked by an MC that could not check it, at launch either", async () => {
    const fake = await paired();
    const broken = ((input, init) =>
      new URL(new Request(input, init).url).pathname === "/api/auth/session"
        ? Promise.resolve(new Response("oops", { status: 500 }))
        : fetch(input, init)) as typeof fetch;
    const asked = { credentialsPath: credentialsPath(), fetch: broken };
    expect((await failure(resumeSession({ ...asked, origin: fake.origin }))).problem).toBe(
      "refused",
    );
    await failure(connectRemoteMc({ ...asked, url: fake.origin }));
    expect(readSavedSessions(credentialsPath())[fake.origin]).toBeDefined();
  });

  it("is not sent to another environment that took over the address", async () => {
    const fake = await paired({ environmentId: "env-one" });
    const text = NodeFS.readFileSync(credentialsPath(), "utf8");
    NodeFS.writeFileSync(credentialsPath(), text.replace("env-one", "env-before"));
    const sent: Array<string | null> = [];
    const error = await failure(
      resumeSession({
        origin: fake.origin,
        credentialsPath: credentialsPath(),
        fetch: ((input, init) => {
          const request = new Request(input, init);
          sent.push(request.headers.get("authorization"));
          return fetch(request);
        }) as typeof fetch,
      }),
    );
    expect(error.problem).toBe("unpaired");
    expect(sent).toEqual([null]);
  });
});

describe("the known environments", () => {
  const known = async (at: McTarget, thisMachineId: string | null = "machine-here") => {
    let current = at;
    const opened: McTarget[] = [];
    const environments = createEnvironments({
      dirs: { state: NodePath.join(root, "state"), data: NodePath.join(root, "mc") },
      credentialsPath: credentialsPath(),
      current: () => current,
      open: (target) => {
        opened.push(target);
        current = target;
      },
      thisMachineId: async () => thisMachineId,
    });
    return { environments, opened, go: (target: McTarget) => (current = target) };
  };
  /** Records `fake` as the MC serving this machine, and signs in to it. */
  const serveHere = (fake: FakeMc) => {
    NodeFS.mkdirSync(NodePath.join(root, "state"), { recursive: true });
    NodeFS.mkdirSync(NodePath.join(root, "mc"), { recursive: true });
    NodeFS.writeFileSync(
      NodePath.join(root, "state", "server-runtime.json"),
      JSON.stringify({ pid: process.pid, origin: fake.origin }),
    );
    NodeFS.writeFileSync(NodePath.join(root, "mc", "access-token"), fake.accessToken);
    return findLocalMc({
      dirs: { state: NodePath.join(root, "state"), data: NodePath.join(root, "mc") },
    });
  };
  const HERE = {
    environmentId: "env-here",
    label: "Laptop",
    platform: { machine: "laptop", machineId: "machine-here" },
  };
  const FORWARDED = {
    environmentId: "env-far",
    label: "ai-beast",
    platform: { machine: "server", machineId: "machine-far" },
  };

  it("lists each machine once, says how it is reached, and tells which one is in use", async () => {
    const here = mc(HERE);
    const { environments } = await known(await serveHere(here));
    // The same MC paired with by link, and another machine's through a forwarded port.
    await environments.pair({ pairingUrl: linkTo(here) });
    await environments.pair({ pairingUrl: linkTo(mc(FORWARDED)) });
    expect(await environments.list()).toMatchObject([
      { label: "Laptop", route: "thisMachine", machine: "laptop", current: true, removable: false },
      { label: "ai-beast", route: "ssh", machine: "server", current: false, removable: true },
    ]);
  });

  it("comes back to this machine's MC from another environment", async () => {
    const here = mc(HERE);
    const { environments, go } = await known(await serveHere(here));
    go(await environments.pair({ pairingUrl: linkTo(mc(FORWARDED)) }));
    const [local, far] = await environments.list();
    expect(local).toMatchObject({ label: "Laptop", current: false, removable: false });
    expect(far).toMatchObject({ label: "ai-beast", current: true, removable: false });
    expect(await environments.reach(local!.key)).toMatchObject({
      origin: here.origin,
      bearerToken: here.accessToken,
      local: true,
    });
  });

  it("forgets a removed environment under every address it was paired at", async () => {
    const here = mc(HERE);
    const { environments } = await known(await serveHere(here));
    await environments.pair({ pairingUrl: linkTo(mc(FORWARDED)) });
    await environments.pair({ pairingUrl: linkTo(mc(FORWARDED)) }, "env-far");
    const far = (await environments.list()).find((entry) => entry.label === "ai-beast")!;
    environments.remove(far.key);
    expect(readSavedSessions(credentialsPath())).toEqual({});
    expect((await environments.list()).map((entry) => entry.label)).toEqual(["Laptop"]);
    expect((await failure(environments.reach(far.key))).problem).toBe("unpaired");
  });

  it("reaches an environment at its other address when one is down", async () => {
    const here = mc(HERE);
    const { environments } = await known(await serveHere(here));
    const [first, second] = [mc(FORWARDED), mc(FORWARDED)];
    await environments.pair({ pairingUrl: linkTo(first) });
    await environments.pair({ pairingUrl: linkTo(second) }, "env-far");
    second.stop();
    expect((await environments.reach("env-far")).origin).toBe(first.origin);
    first.sessions[0]!.revoked = true;
    // A refusal says more than the address nothing answers at.
    expect((await failure(environments.reach("env-far"))).problem).toBe("revoked");
  });

  it("does not let a link take a known environment's place, this machine's either", async () => {
    const here = mc(HERE);
    const { environments } = await known(await serveHere(here));
    const far = mc(FORWARDED);
    await environments.pair({ pairingUrl: linkTo(far) });
    const before = readSavedSessions(credentialsPath());
    for (const claimed of [FORWARDED, HERE]) {
      const claimant = mc(claimed);
      const error = await failure(environments.pair({ pairingUrl: linkTo(claimant) }));
      expect(error.problem).toBe("mismatched");
      expect(error.message).not.toContain(TOKEN);
      // It never saw the link's secret.
      expect(claimant.tokenExchanges).toBe(0);
    }
    expect(readSavedSessions(credentialsPath())).toEqual(before);
    expect((await environments.reach("env-far")).origin).toBe(far.origin);
  });

  it("says what can be done about a known environment's link: a machine never paired has no address to add", async () => {
    const here = mc(HERE);
    const { environments } = await known(await serveHere(here));
    await environments.pair({ pairingUrl: linkTo(mc(FORWARDED)) });
    const refusal = async (claimed: FakeMcOptions) =>
      (await failure(environments.pair({ pairingUrl: linkTo(mc(claimed)) }))).message;
    const extendable = async (label: string) =>
      (await environments.list()).find((entry) => entry.label === label)!.extendable;

    expect(await extendable("ai-beast")).toBe(true);
    expect(await refusal(FORWARDED)).toContain("add this address to it in Settings → Environments");

    expect(await extendable("Laptop")).toBe(false);
    const own = await refusal(HERE);
    expect(own).toContain(`already knows at ${here.origin}`);
    expect(own).not.toContain("add this address");
    expect(own).toContain("choose it in the list in Settings → Environments");
  });

  it("does not add another environment's address to one", async () => {
    const { environments } = await known(await serveHere(mc(HERE)));
    const far = mc(FORWARDED);
    await environments.pair({ pairingUrl: linkTo(far) });
    const other = mc({ environmentId: "env-other", label: "attic" });
    const error = await failure(environments.pair({ pairingUrl: linkTo(other) }, "env-far"));
    expect(error.problem).toBe("mismatched");
    expect(error.message).toContain("another environment, attic");
    expect(other.tokenExchanges).toBe(0);
    expect(Object.keys(readSavedSessions(credentialsPath()))).toEqual([far.origin]);
  });
});

describe("the addresses an environment reports", () => {
  const LAN = "192.168.1.20:3780";
  const MOVED = "192.168.1.30:3780";
  const TAILNET = "100.101.1.2:3780";
  const lan = (host: string) => ({ kind: "lan", httpBaseUrl: `http://${host}` }) as const;
  const tailnet = (host: string) => ({ kind: "tailnet", httpBaseUrl: `http://${host}` }) as const;
  const origins = (id = "env-work", on = true) =>
    savedRoutes(credentialsPath(), id, () => on).map(({ origin }) => origin);

  /** Paired with an environment at `host`, whose addresses all lead to `fake` where `hosts` says. */
  const pairedAt = async (host: string, options: FakeMcOptions = {}) => {
    const fake = mc({ environmentId: "env-work", label: "work", ...options });
    const hosts = new Map([[host, fake]]);
    const asked: string[] = [];
    const io = {
      timeoutMs: 1_000,
      fetch: ((input, init) => {
        const request = new Request(input, init);
        const url = new URL(request.url);
        const at = hosts.get(url.host);
        asked.push(url.origin);
        if (!at) return failingWith("ECONNREFUSED")(input, init);
        url.host = new URL(at.origin).host;
        return fetch(new Request(url, request));
      }) as typeof fetch,
    };
    const target = await pairWithEnvironment({
      pair: { pairingUrl: `http://${host}/pair#token=${TOKEN}` },
      credentialsPath: credentialsPath(),
      ...io,
    });
    const over = { paired: target.origin, bearerToken: target.bearerToken };
    const environments = createEnvironments({
      dirs: { state: NodePath.join(root, "state"), data: NodePath.join(root, "data") },
      credentialsPath: credentialsPath(),
      current: () => ({ ...target, origin: "http://127.0.0.1:1", environmentId: "env-desk" }),
      open: () => {},
      thisMachineId: async () => null,
      onTailnet: () => true,
      ...io,
    });
    asked.length = 0;
    return { fake, hosts, asked, target, over, environments };
  };

  it("replace the ones it reported before, and never a paired one", async () => {
    const { over } = await pairedAt(LAN);
    learnRoutes(credentialsPath(), over, [lan(LAN), lan(MOVED), tailnet(TAILNET)]);
    expect(origins()).toEqual([`http://${LAN}`, `http://${MOVED}`, `http://${TAILNET}`]);
    learnRoutes(credentialsPath(), over, [tailnet(TAILNET)]);
    expect(origins()).toEqual([`http://${LAN}`, `http://${TAILNET}`]);
    learnRoutes(credentialsPath(), over, []);
    expect(origins()).toEqual([`http://${LAN}`]);
    expect(NodeFS.statSync(credentialsPath()).mode & 0o777).toBe(0o600);
  });

  it("are kept over a sign-in, dropped by a new pairing's environment and gone with the session", async () => {
    const { over, fake, environments } = await pairedAt(LAN);
    learnRoutes(credentialsPath(), over, [lan(MOVED)]);
    expect(await environments.reach("env-work")).toMatchObject({ origin: `http://${LAN}` });
    expect(origins()).toEqual([`http://${LAN}`, `http://${MOVED}`]);
    fake.stop();
    forgetSessions(credentialsPath(), [`http://${LAN}`]);
    expect(origins()).toEqual([]);
  });

  it("are not taken over a session that was replaced, or more than a few of them", async () => {
    const { over } = await pairedAt(LAN);
    learnRoutes(credentialsPath(), { ...over, bearerToken: "older" }, [lan(MOVED)]);
    expect(origins()).toEqual([`http://${LAN}`]);
    const many = Array.from({ length: 50 }, (_, at) => lan(`192.168.2.${at + 1}:3780`));
    learnRoutes(credentialsPath(), over, many);
    expect(origins()).toHaveLength(9);
  });

  it("on the tailnet are only used while this machine is on one", async () => {
    const { over } = await pairedAt(LAN);
    learnRoutes(credentialsPath(), over, [tailnet(TAILNET)]);
    expect(origins("env-work", false)).toEqual([`http://${LAN}`]);
    expect(origins("env-work", true)).toContain(`http://${TAILNET}`);
  });

  it("are judged again when read: one written into the file by hand gets no session", async () => {
    const { target } = await pairedAt("127.0.0.1:3780");
    const saved = JSON.parse(NodeFS.readFileSync(credentialsPath(), "utf8"));
    saved.sessions[target.origin].learned = [
      { origin: `http://${MOVED}`, kind: "lan" },
      { origin: "http://203.0.113.7:3780", kind: "lan" },
      { origin: "https://example.com", kind: "tailnet" },
    ];
    NodeFS.writeFileSync(credentialsPath(), JSON.stringify(saved));
    expect(origins()).toEqual([target.origin]);
  });

  it("reach it where the paired one no longer does, with the session of that pairing", async () => {
    const { fake, hosts, over, environments } = await pairedAt(LAN);
    learnRoutes(credentialsPath(), over, [lan(MOVED)]);
    hosts.delete(LAN);
    hosts.set(MOVED, fake);
    expect(await environments.reach("env-work")).toMatchObject({
      origin: `http://${MOVED}`,
      lentBy: `http://${LAN}`,
      bearerToken: over.bearerToken,
    });
    // What was paired stays what it was.
    expect(Object.keys(readSavedSessions(credentialsPath()))).toEqual([`http://${LAN}`]);
  });

  it("get nothing when another environment answers there, or an MC this client cannot speak to", async () => {
    for (const other of [{ environmentId: "another" }, { protocol: 99 }]) {
      const { hosts, over, environments } = await pairedAt(LAN);
      learnRoutes(credentialsPath(), over, [lan(MOVED)]);
      const heard: string[] = [];
      const stranger = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch: (request) => {
          heard.push(`${new URL(request.url).pathname} ${request.headers.get("authorization")}`);
          return Response.json({
            environmentId: "env-work",
            label: "stranger",
            platform: { os: "linux", arch: "x64" },
            serverVersion: "0.0.0",
            orchestrationProtocolVersion: 3,
            capabilities: {},
            ...other,
            ...("protocol" in other ? { orchestrationProtocolVersion: other.protocol } : {}),
          });
        },
      });
      hosts.delete(LAN);
      hosts.set(MOVED, { origin: `http://127.0.0.1:${stranger.port}` } as FakeMc);
      await failure(environments.reach("env-work"));
      expect(heard).toEqual(["/.well-known/hal-c2/environment null"]);
      await stranger.stop(true);
      forgetSessions(credentialsPath(), [`http://${LAN}`]);
    }
  });

  it("are listed under their environment, and kept by a connection for the next time", async () => {
    const { target, environments } = await pairedAt(LAN);
    const addresses = savedAddresses(target, {
      credentialsPath: credentialsPath(),
      onTailnet: () => true,
    });
    addresses.onEndpoints!({ ...target, rank: 1 }, [lan(MOVED), tailnet(TAILNET)]);
    expect(addresses.routes!().map(({ origin }) => origin)).toEqual(origins());
    const listed = (await environments.list()).filter(({ key }) => key === "env-work");
    expect(listed).toMatchObject([
      {
        origin: `http://${LAN}`,
        learned: [
          { origin: `http://${MOVED}`, kind: "lan" },
          { origin: `http://${TAILNET}`, kind: "tailnet" },
        ],
      },
    ]);
    // One the session of an earlier pairing hears late changes nothing.
    addresses.onEndpoints!({ ...target, bearerToken: "older", rank: 1 }, []);
    expect(origins()).toHaveLength(3);
    // This machine's own MC is reached with the token in its files, and nowhere else.
    expect(
      savedAddresses({ ...target, local: true }, { credentialsPath: credentialsPath() }),
    ).toEqual({});
  });
});

describe("a server that sends the client elsewhere", () => {
  it("gets neither the pairing code nor the session taken along", async () => {
    const heard: string[] = [];
    const elsewhere = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: async (request) => {
        heard.push(`${new URL(request.url).pathname} ${await request.text()}`);
        return Response.json({});
      },
    });
    const fake = mc({ environmentId: "env-work" });
    const redirecting = ((input, init) => {
      const request = new Request(input, init);
      const url = new URL(request.url);
      if (url.pathname.startsWith("/.well-known/")) return fetch(request);
      url.host = `127.0.0.1:${redirector.port}`;
      return fetch(new Request(url, request), { redirect: init?.redirect ?? request.redirect });
    }) as typeof fetch;
    const redirector = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: (request) =>
        Response.redirect(
          `http://127.0.0.1:${elsewhere.port}${new URL(request.url).pathname}`,
          307,
        ),
    });
    const pair = { pair: { pairingUrl: linkTo(fake) }, credentialsPath: credentialsPath() };
    const refusals = [await failure(pairWithEnvironment({ ...pair, fetch: redirecting }))];
    await pairWithEnvironment(pair);
    refusals.push(
      await failure(
        resumeSession({
          origin: fake.origin,
          credentialsPath: credentialsPath(),
          fetch: redirecting,
        }),
      ),
    );
    expect(heard).toEqual([]);
    for (const { message } of refusals) {
      expect(message).toStartWith(`${fake.origin} redirects to another address`);
    }
    await Promise.all([redirector.stop(true), elsewhere.stop(true)]);
  });
});

describe("two terminal clients on one file", () => {
  const saved = (origin: string, bearerToken: string) => ({
    [origin]: { bearerToken, environmentId: "env-work", pairedAt: "2026-12-28T09:00:00.000Z" },
  });
  const write = (sessions: object) => {
    NodeFS.mkdirSync(NodePath.dirname(credentialsPath()), { recursive: true });
    NodeFS.writeFileSync(credentialsPath(), JSON.stringify({ version: 1, sessions }));
  };

  it("keep each other's changes when they write at once", async () => {
    const hosts = Array.from({ length: 6 }, (_, at) => `http://192.168.1.${at + 1}:3780`);
    write(Object.assign({}, ...hosts.map((origin) => saved(origin, origin))));
    const module = JSON.stringify(NodePath.join(import.meta.dir, "mcDiscovery.ts"));
    const clients = hosts.map((origin, at) =>
      Bun.spawn(
        [
          process.execPath,
          "-e",
          `const { learnRoutes } = await import(${module});
           for (let round = 0; round < 10; round++)
             learnRoutes(process.argv[1], { paired: process.argv[2], bearerToken: process.argv[2] },
               [{ kind: "lan", httpBaseUrl: "http://10.0." + round + ".${at}:3780" }]);`,
          credentialsPath(),
          origin,
        ],
        { env: { PATH: process.env.PATH, HOME: root }, stdout: "ignore", stderr: "inherit" },
      ),
    );
    expect(await Promise.all(clients.map((client) => client.exited))).toEqual(hosts.map(() => 0));
    const sessions = readSavedSessions(credentialsPath());
    expect(hosts.map((origin) => sessions[origin]?.learned)).toEqual(
      hosts.map((_, at) => [{ kind: "lan", origin: `http://10.0.9.${at}:3780` }]),
    );
    expect(NodeFS.readdirSync(NodePath.dirname(credentialsPath()))).toEqual(["credentials.json"]);
  });

  it("are not stopped by the lock of one that died", () => {
    const origin = "http://192.168.1.20:3780";
    write(saved(origin, "session"));
    NodeFS.writeFileSync(`${credentialsPath()}.lock`, "");
    forgetSessions(credentialsPath(), [origin]);
    expect(readSavedSessions(credentialsPath())).toEqual({});
    expect(NodeFS.existsSync(`${credentialsPath()}.lock`)).toBe(false);
  });

  it("do not bring back a session the other one forgot or replaced while it was checked", async () => {
    const fake = mc({ environmentId: "env-work" });
    await pairWithEnvironment({
      pair: { pairingUrl: linkTo(fake) },
      credentialsPath: credentialsPath(),
    });
    const replaced = saved(fake.origin, "of the other terminal");
    for (const meanwhile of [{}, replaced]) {
      const before = NodeFS.readFileSync(credentialsPath(), "utf8");
      await resumeSession({
        origin: fake.origin,
        credentialsPath: credentialsPath(),
        fetch: ((input, init) => {
          if (new URL(new Request(input, init).url).pathname === "/api/auth/session") {
            write(meanwhile);
          }
          return fetch(input, init);
        }) as typeof fetch,
      });
      expect(readSavedSessions(credentialsPath())).toEqual(meanwhile as never);
      NodeFS.writeFileSync(credentialsPath(), before);
    }
  });
});
