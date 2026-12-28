// @effect-diagnostics nodeBuiltinImport:off globalFetch:off - scratch folders, and fetch stubs in front of a local fake MC.
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { type FakeMc, type FakeMcOptions, startFakeMc } from "../features/support/fakeMc.ts";
import { createEnvironments } from "./environments.ts";
import {
  connectRemoteMc,
  EnvironmentError,
  findLocalMc,
  type McTarget,
  pairWithEnvironment,
  readSavedSessions,
  resumeSession,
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
