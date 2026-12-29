import { afterEach, describe, expect, it } from "bun:test";

import { connectedOver, ENVIRONMENT, type Place, turns } from "../features/support/routesWorld.ts";

const HOME = "http://192.168.1.20:3780";
const MOVED = "http://192.168.1.30:3780";
const TAILNET = "http://100.101.1.2:3780";
const SESSION = "session-lan";
const MINUTE = 60_000;

const cleanups: Array<() => unknown> = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).toReversed()) await cleanup();
});

const over = (paired: Record<string, string>, setup?: Parameters<typeof connectedOver>[2]) =>
  connectedOver({ cleanups }, paired, setup);
const lan = (origin: string) => ({ kind: "lan", httpBaseUrl: origin }) as const;
const tailnet = (origin: string) => ({ kind: "tailnet", httpBaseUrl: origin }) as const;

describe("where a session is sent", () => {
  it("never to another environment, at an address it was paired or reported at", async () => {
    const world = await over({ [HOME]: SESSION }, { endpoints: [tailnet(TAILNET)] });
    world.places.set(HOME, { answer: "answers", environmentId: "another" });
    world.places.set(TAILNET, { answer: "answers", environmentId: "another" });
    await world.connection.drop();
    await world.pass(5 * MINUTE);
    expect(new Set(world.asked.map(({ origin }) => origin))).toEqual(new Set([HOME, TAILNET]));
    expect(world.sent).toHaveLength(1);
    expect(world.connection.state()).toMatchObject({
      phase: "backoff",
      lastFailure: { detail: `Another environment now answers at ${HOME}.` },
    });
  });

  it("to the environment itself where it moved to, once the old address is another's", async () => {
    const world = await over({ [HOME]: SESSION }, { endpoints: [lan(HOME), lan(MOVED)] });
    world.places.set(HOME, { answer: "answers", environmentId: "another" });
    world.places.set(MOVED, { answer: "answers" });
    await world.connection.drop();
    await world.pass(5_000, () => world.connection.connects.length === 2);
    expect(world.sent.at(-1)).toMatchObject({
      origin: MOVED,
      bearerToken: SESSION,
      environmentId: ENVIRONMENT,
    });
  });
});

describe("a connection that was lost", () => {
  it("waits for the user when the session is turned down and nothing else could take another", async () => {
    const world = await over({ [HOME]: SESSION }, { endpoints: [tailnet(TAILNET)] });
    world.places.set(HOME, { answer: "answers", revoked: true });
    await world.connection.drop();
    // The tailnet address signs in with the same session: its silence changes nothing.
    world.places.set(TAILNET, { answer: "refuses" });
    await world.pass(10 * MINUTE);
    expect(world.connection.state()).toMatchObject({ phase: "blocked", retryAt: null });
    expect(world.sent).toHaveLength(2);
  });

  it("goes on trying while an address with a session of its own may still answer", async () => {
    const world = await over({ [HOME]: SESSION, [TAILNET]: "session-tailnet" });
    world.places.set(HOME, { answer: "answers", revoked: true });
    world.places.set(TAILNET, { answer: "refuses" });
    await world.connection.drop();
    await world.pass(MINUTE);
    expect(world.connection.state().phase).toBe("backoff");
    world.places.set(TAILNET, { answer: "answers" });
    await world.pass(MINUTE, () => world.connection.connects.length === 2);
    expect(world.sent.at(-1)).toMatchObject({ origin: TAILNET, bearerToken: "session-tailnet" });
  });

  it("stops at an MC on a protocol it does not speak, however it is reached", async () => {
    const world = await over({ [HOME]: SESSION, [TAILNET]: "session-tailnet" });
    world.places.set(HOME, { answer: "answers", protocol: 99 });
    world.places.set(TAILNET, { answer: "silent" });
    await world.connection.drop();
    await world.pass(1_000);
    expect(world.connection.state()).toMatchObject({
      phase: "blocked",
      lastFailure: { reason: "unsupported" },
    });
  });
});

describe("a connection over a farther address", () => {
  const onTheTailnet = async (place: Place) => {
    const world = await over(
      { [HOME]: SESSION },
      { endpoints: [tailnet(TAILNET)], places: { [TAILNET]: { answer: "answers" } } },
    );
    world.places.set(HOME, { answer: "refuses" });
    await world.connection.drop();
    await world.pass(5_000, () => world.connection.connects.length === 2);
    expect(world.at()).toBe(TAILNET);
    world.places.set(HOME, place);
    return world;
  };

  it("moves to the nearer one without a gap, and lets go of the old a minute later", async () => {
    const world = await onTheTailnet({ answer: "answers" });
    const { phases, closes, connects } = world.connection;
    const [seen, before] = [phases.length, closes.length];
    await world.pass(2 * MINUTE, () => connects.length === 3);
    expect(world.at()).toBe(HOME);
    expect(phases).toHaveLength(seen);
    expect(closes).toHaveLength(before);
    await world.pass(MINUTE);
    expect(closes.slice(before)).toEqual([connects[1]!]);
    expect(world.connection.state().phase).toBe("connected");
  });

  it("keeps the old one while a command runs over it, for an hour at most", async () => {
    for (const ends of [true, false]) {
      const world = await onTheTailnet({ answer: "answers" });
      const { closes, connects, running } = world.connection;
      const before = closes.length;
      running.add(connects[1]!);
      await world.pass(2 * MINUTE, () => connects.length === 3);
      await world.pass(30 * MINUTE);
      expect(world.at()).toBe(HOME);
      expect(closes).toHaveLength(before);
      if (ends) running.clear();
      await world.pass(ends ? MINUTE : 30 * MINUTE);
      expect(closes.slice(before)).toEqual([connects[1]!]);
    }
  });

  it("stays when the nearer one is another environment's, or turns the session down", async () => {
    for (const place of [
      { answer: "answers", environmentId: "another" },
      { answer: "answers", revoked: true },
    ] as const) {
      const world = await onTheTailnet(place);
      await world.pass(10 * MINUTE);
      expect(world.at()).toBe(TAILNET);
      expect(world.connection.state().phase).toBe("connected");
      expect(world.sent.filter(({ environmentId }) => environmentId !== ENVIRONMENT)).toEqual([]);
    }
  });
});

// Whatever its addresses do, in whatever order: the session only goes to its environment, at
// an address it may be used at, and the client is connected soon after one of them answers.
describe("addresses that come and go", () => {
  const random = (seed: number) => () => {
    seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648;
    return seed / 2_147_483_648;
  };
  const PUBLIC = "http://203.0.113.7:3780";
  const PLACES = [HOME, MOVED, TAILNET];

  for (let seed = 1; seed <= 25; seed++) {
    it(`order ${seed}`, async () => {
      const next = random(seed);
      const pick = <T>(of: readonly T[]) => of[Math.floor(next() * of.length)]!;
      const world = await over({ [HOME]: SESSION });
      const done: string[] = [];
      for (let turn = 0; turn < 12; turn++) {
        const at = pick([...PLACES, PUBLIC]);
        switch (pick(["place", "place", "report", "drop", "wait"])) {
          case "place": {
            const answer = pick(["answers", "answers", "silent", "refuses"] as const);
            const environmentId = pick([ENVIRONMENT, ENVIRONMENT, "another"]);
            world.places.set(at, { answer, environmentId, afterMs: pick([0, 300, 900]) });
            done.push(`${at} ${answer} as ${environmentId}`);
            break;
          }
          case "report":
            world.endpoints = [HOME, MOVED, PUBLIC]
              .filter(() => next() < 0.5)
              .map(lan)
              .concat(next() < 0.5 ? [tailnet(TAILNET) as never] : []);
            done.push(`reports ${world.endpoints.map((each) => each.httpBaseUrl).join()}`);
            break;
          case "drop":
            done.push("drop");
            if (world.connection.state().phase === "connected") await world.connection.drop();
            break;
          case "wait":
            done.push("wait");
            await world.pass(pick([400, 5_000, 90_000]));
        }
        await turns();
      }
      // The paired address comes back: nothing above keeps the client from it.
      world.places.set(HOME, { answer: "answers" });
      await world.pass(2 * MINUTE, () => world.connection.state().phase === "connected");
      const story = done.join("\n");
      expect(world.connection.state().phase, story).toBe("connected");
      for (const to of world.sent) {
        expect(PLACES, story).toContain(to.origin);
        expect(to, story).toMatchObject({ environmentId: ENVIRONMENT, bearerToken: SESSION });
      }
      expect(Object.keys(world.saved()), story).toEqual([HOME]);
    });
  }
});
