import { describe, expect, it } from "bun:test";

import type { ServerDirectEndpoint } from "@hal-c2/contracts";
import * as Effect from "effect/Effect";

import { manualClock, runOnClock } from "../features/support/manualClock.ts";
import { HEAD_START_MS, lentRoute, onTailnet, routeRank, walkRoutes } from "./routes.ts";

const at = (kind: ServerDirectEndpoint["kind"], httpBaseUrl: string) => ({ kind, httpBaseUrl });
const LAN = at("lan", "http://192.168.1.20:3780/");
const TAILNET = at("tailnet", "http://100.101.102.103:3780/");

describe("whether this machine is on a tailnet", () => {
  const CGNAT = "100.96.0.1";
  const TAILSCALE = "fd7a:115c:a1e0::5";

  it.each([
    ["tailscale0", [CGNAT], true],
    ["Tailscale", [CGNAT, TAILSCALE], true],
    ["utun4", [CGNAT, TAILSCALE], true],
    // Tailscale that is stopped keeps its interface, without an address of the tailnet.
    ["tailscale0", ["fe80::1"], false],
    // Another VPN's, and an internet provider's behind carrier NAT.
    ["utun4", [CGNAT], false],
    ["CloudflareWARP", [CGNAT], false],
    ["wwan0", [CGNAT], false],
    // A local network's router chooses the addresses there, in any range.
    ["eth0", [CGNAT, TAILSCALE], false],
  ] as const)("%s with %o: %s", (name, addresses, on) => {
    const interfaces = {
      lo: [{ address: "127.0.0.1" }],
      [name]: addresses.map((address) => ({ address })),
    };
    expect(onTailnet(interfaces)).toBe(on);
  });
});

describe("which address a session is lent to", () => {
  it.each([
    ["https://hal.example", LAN, false],
    ["https://192.168.1.20", LAN, false],
    ["http://127.0.0.1:3780", LAN, false],
    ["http://localhost:3780", LAN, false],
    ["http://100.64.0.5:3780", LAN, false],
    ["http://[fd7a:115c:a1e0::5]:3780", LAN, false],
    // A name says nothing of the network it is on.
    ["http://ai-beast:3780", LAN, false],
    ["http://ai-beast.tail1.ts.net:3780", LAN, false],
    // The internet: a credential that goes there in the clear is still not spread.
    ["http://8.8.8.8:3780", LAN, false],
    ["http://192.168.1.9:3780", LAN, true],
    ["http://[::ffff:192.168.1.9]:3780", LAN, true],
    ["http://[::ffff:100.64.0.5]:3780", LAN, false],
    ["https://hal.example", TAILNET, true],
    ["http://127.0.0.1:3780", TAILNET, true],
    ["http://100.64.0.5:3780", TAILNET, true],
    ["http://192.168.1.9:3780", TAILNET, true],
    ["http://ai-beast:3780", TAILNET, true],
  ] as const)("paired at %s, reported %o: %s", (paired, reported, lent) => {
    const { kind, httpBaseUrl } = reported;
    expect(lentRoute(paired, reported)).toEqual(
      lent ? { kind, origin: new URL(httpBaseUrl).origin } : null,
    );
  });

  // Paired in the clear on the local network, which is lent the most.
  const PAIRED = "http://192.168.1.9:3780";

  it.each([
    ["http://10.255.255.255:1/", "http://11.0.0.0:1/"],
    ["http://172.16.0.0:1/", "http://172.15.255.255:1/"],
    ["http://172.31.255.255:1/", "http://172.32.0.0:1/"],
    ["http://192.168.0.0:1/", "http://192.169.0.0:1/"],
    ["http://100.64.0.0:1/", "http://100.63.255.255:1/"],
    ["http://100.127.255.255:1/", "http://100.128.0.0:1/"],
    ["http://[fd00::1]:1/", "http://[fe00::1]:1/"],
    ["http://[::ffff:10.0.0.1]:1/", "http://[::ffff:11.0.0.1]:1/"],
  ])("the local network has %s and not its neighbour %s", (inside, outside) => {
    expect(lentRoute(PAIRED, at("lan", inside))).not.toBeNull();
    expect(lentRoute(PAIRED, at("lan", outside))).toBeNull();
  });

  it.each([
    ["http://100.64.0.0:1/", "http://100.63.255.255:1/"],
    ["http://100.127.255.255:1/", "http://100.128.0.0:1/"],
    ["http://[fd7a:115c:a1e0:ffff::1]:1/", "http://[fd7a:115c:a1e1::1]:1/"],
    ["http://[::ffff:100.64.0.1]:1/", "http://[::ffff:100.63.0.1]:1/"],
  ])("a tailnet has %s and not its neighbour %s", (inside, outside) => {
    expect(lentRoute(PAIRED, at("tailnet", inside))).not.toBeNull();
    expect(lentRoute(PAIRED, at("tailnet", outside))).toBeNull();
  });

  it.each([
    "http://ai-beast:3780/",
    "http://10.0.0.1.example.com:3780/",
    "http://100.64.0.1.nip.io/",
    "http://localhost:3780/",
    "http://127.0.0.1:3780/",
    "http://[::1]:3780/",
    "http://[::ffff:127.0.0.1]:3780/",
    "http://0.0.0.0:3780/",
    "http://8.8.8.8:3780/",
    "http://[2001:db8::1]:3780/",
    "http://user@192.168.1.20:3780/",
    "http://192.168.1.20:3780@8.8.8.8/",
    "http://192.168.1.20:3780/elsewhere",
    "http://192.168.1.20:3780/?to=8.8.8.8",
    "http://192.168.1.20:3780/#x",
    "https://192.168.1.20:3780/",
    "ftp://192.168.1.20/",
    "192.168.1.20:3780",
    "",
  ])("%s is nothing any session is lent to", (url) => {
    for (const kind of ["lan", "tailnet"] as const) {
      expect(lentRoute(PAIRED, at(kind, url))).toBeNull();
    }
  });

  it("a local address called a tailnet one is lent no session paired over HTTPS", () => {
    expect(lentRoute("https://hal.example", at("tailnet", LAN.httpBaseUrl))).toBeNull();
  });

  it("an address on another port is a route of its own", () => {
    expect(lentRoute(PAIRED, at("lan", "http://192.168.1.9:4000/"))?.origin).toBe(
      "http://192.168.1.9:4000",
    );
  });
});

it("ranks this machine, the local network, the tailnet and then everything else", () => {
  const origins = [
    "https://hal.example",
    "http://100.64.0.5:1",
    "https://beast.tail1.ts.net",
    "http://ai-beast:1",
    "http://beast.local:1",
    "http://192.168.1.9:1",
    "http://[::1]:1",
  ];
  expect(origins.map((origin) => routeRank(origin))).toEqual([3, 2, 2, 1, 1, 1, 0]);
  // Carrier NAT's range, on a network its MC says is a local one.
  expect(routeRank("http://100.64.0.5:1", "lan")).toBe(1);
});

/** "breaks" is no use now and may be soon, "blocked" is none until the user acts. */
type Answer = "answers" | "refuses" | "silent" | "breaks" | "blocked";

/** A walk over routes that do as `answers` says after `delays`, on a clock the test moves. */
function walking(answers: ReadonlyArray<Answer>, delays: ReadonlyArray<number>, ends?: number) {
  const clock = manualClock();
  const used: Array<{ route: number; at: number }> = [];
  let probed = 0;
  let now = 0;
  const outcome = runOnClock(
    Effect.result(
      walkRoutes([...answers.keys()], {
        probe: (route) =>
          Effect.suspend(() => {
            probed += 1;
            return answers[route] === "silent"
              ? Effect.never
              : Effect.sleep(delays[route]!).pipe(
                  Effect.andThen(
                    answers[route] === "refuses"
                      ? Effect.fail(`no ${route}`)
                      : Effect.succeed(route),
                  ),
                );
          }),
        use: (route) =>
          Effect.suspend(() => {
            used.push({ route, at: now });
            return answers[route] === "breaks" || answers[route] === "blocked"
              ? Effect.fail(`${answers[route]} ${route}`)
              : Effect.succeed(route);
          }),
        ends: (error) => error === `no ${ends}`,
        soonAgain: (error) => error.startsWith("breaks"),
      }),
    ),
    clock,
  );
  /** Moves the time on by one millisecond at a time, letting what woke run. */
  const pass = async (ms: number) => {
    await new Promise((resolve) => setImmediate(resolve));
    for (const end = now + ms; now < end;) {
      now += 1;
      clock.advance(1);
      await new Promise((resolve) => setImmediate(resolve));
    }
  };
  return { outcome, pass, used, probed: () => probed };
}

describe("trying the addresses of an environment", () => {
  it("asks all at once, and takes a farther one half a second after a silent nearer one", async () => {
    const walk = walking(["silent", "answers"], [0, 20]);
    await walk.pass(HEAD_START_MS - 1);
    expect(walk.probed()).toBe(2);
    expect(walk.used).toEqual([]);
    await walk.pass(1);
    expect(await walk.outcome).toMatchObject({ success: 1 });
    expect(walk.used).toEqual([{ route: 1, at: HEAD_START_MS }]);
  });

  it("takes a farther one at once when the nearer ones refused", async () => {
    const walk = walking(["refuses", "answers"], [5, 20]);
    await walk.pass(20);
    expect(await walk.outcome).toMatchObject({ success: 1 });
  });

  it("goes on when the one that answered cannot be used", async () => {
    const walk = walking(["breaks", "silent", "answers"], [5, 0, 30]);
    await walk.pass(HEAD_START_MS);
    expect(await walk.outcome).toMatchObject({ success: 2 });
  });

  it("stops at an answer no other address would change", async () => {
    const walk = walking(["silent", "refuses", "answers"], [0, 5, 30], 1);
    await walk.pass(5);
    expect(await walk.outcome).toMatchObject({ failure: [{ route: 1, error: "no 1" }] });
    expect(walk.used).toEqual([]);
  });

  it("waits for no silent one past the head start once another was used in vain", async () => {
    const walk = walking(["breaks", "silent"], [5, 0]);
    let over = false;
    void walk.outcome.then(() => (over = true));
    await walk.pass(HEAD_START_MS - 1);
    expect(over).toBe(false);
    await walk.pass(1);
    expect(await walk.outcome).toMatchObject({ failure: [{ route: 0, error: "breaks 0" }] });
  });

  it.each([["refuses"], ["blocked"]] as const)(
    "waits for a silent one when the other %s",
    async (other) => {
      const walk = walking([other, "answers"], [5, 700]);
      await walk.pass(700);
      expect(await walk.outcome).toMatchObject({ success: 1 });
    },
  );

  it("holds its promises whatever order the addresses answer in", async () => {
    let seed = 20_261_229;
    const random = (below: number) => {
      seed = (Math.imul(seed, 1_103_515_245) + 12_345) >>> 0;
      return (seed >>> 8) % below;
    };
    const kinds: Answer[] = ["answers", "refuses", "silent", "breaks", "blocked"];
    for (let run = 0; run < 60; run++) {
      const answers = Array.from({ length: 1 + random(4) }, () => kinds[random(4)]!);
      // Coarse, so that answers often come together and at the end of the head start.
      const delays = answers.map(() => random(8) * 100);
      const walk = walking(answers, delays);
      const said = `run ${run}: ${answers.map((a, i) => `${a}@${delays[i]}`).join(", ")}`;
      await walk.pass(801);
      // Once one broke, only what answered by the end of the head start or before it is tried.
      const broke = answers.flatMap((answer, at) => (answer === "breaks" ? [delays[at]!] : []));
      const until = Math.max(HEAD_START_MS, Math.min(...broke));
      const inTime = (route: number) => broke.length === 0 || delays[route]! < until;
      const works = answers.flatMap((answer, route) =>
        answer === "answers" && inTime(route) ? [route] : [],
      );
      // Heard at that very moment, one may have been tried or not.
      const may = answers.flatMap((answer, route) =>
        answer === "answers" && delays[route] === until ? [route] : [],
      );
      const order = walk.used.map(({ route }) => route);
      expect(new Set(order).size, said).toBe(order.length);
      if (works.length === 0) {
        if (answers.includes("silent") && broke.length === 0) continue;
        const ended = (await walk.outcome) as unknown as {
          failure?: Array<{ route: number }>;
          success?: number;
        };
        if (ended.failure === undefined) {
          expect(may, said).toContain(ended.success!);
          continue;
        }
        const failed = ended.failure.map(({ route }) => route);
        expect(failed, said).toEqual(
          [...answers.keys()].filter(
            (route) => (inTime(route) && answers[route] !== "silent") || failed.includes(route),
          ),
        );
        expect(failed, said).toSatisfy((all: number[]) =>
          all.every((route) => broke.length === 0 || delays[route]! <= until),
        );
        continue;
      }
      const { success } = (await walk.outcome) as unknown as { success: number };
      expect([...works, ...may], said).toContain(success);
      for (const { route, at: when } of walk.used) {
        // Nothing nearer had answered and was passed over.
        const passedOver = answers
          .slice(0, route)
          .some(
            (answer, nearer) =>
              (answer === "answers" || answer === "breaks") &&
              delays[nearer]! < when &&
              !order.slice(0, order.indexOf(route)).includes(nearer),
          );
        expect(passedOver, said).toBe(false);
        // It was taken as soon as it could be: at its answer or the end of the head start.
        const waited = answers.slice(0, route).some((answer) => answer === "silent");
        expect(when, said).toBeLessThanOrEqual(
          Math.max(delays[route]!, waited ? HEAD_START_MS : 0, ...delays.slice(0, route)) + 1,
        );
      }
    }
  });
});
