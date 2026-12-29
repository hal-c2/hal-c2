import { expect, test } from "bun:test";

import type { SectionHost } from "../settingsSections.ts";
import { sessionPermissions } from "./sessionPermissions.ts";
import { SESSION_RETRY_MS } from "./updates.ts";

type Phase = "connecting" | "connected" | "reconnecting";

/** The panel over a connection the test moves, answers it gives and a clock it runs. */
function panel() {
  let follow: ((phase: Phase) => void) | null = null;
  const asks: Array<PromiseWithResolvers<ReadonlyArray<string> | null>> = [];
  const timers = new Set<{ ms: number; run: () => void }>();
  const host = {
    refresh: () => {},
    client: {
      subscribeConnection: (onPhase: (phase: Phase) => void) => {
        follow = onPhase;
        onPhase("connecting");
        return () => (follow = null);
      },
      getSessionScopes: () => {
        const ask = Promise.withResolvers<ReadonlyArray<string> | null>();
        asks.push(ask);
        return ask.promise;
      },
    },
  } as unknown as SectionHost;
  const permissions = sessionPermissions(host, (ms, run) => {
    const timer = { ms, run };
    timers.add(timer);
    return () => timers.delete(timer);
  });
  permissions.open();
  return {
    permissions,
    asks,
    timers,
    phase: (phase: Phase) => follow?.(phase),
    following: () => follow !== null,
    says: () =>
      permissions
        .items()
        .slice(1)
        .map((item) => (item.kind === "note" ? item.text : "")),
  };
}

/** Let the answers given so far reach the panel. */
const answered = () => new Promise((done) => setTimeout(done, 0));

test("an answer from before a reconnect does not stand for the new connection", async () => {
  const { asks, phase, says } = panel();
  phase("connected");
  phase("reconnecting");
  phase("connected");
  asks[0]!.resolve(["access:write"]);
  await answered();
  expect(says()).toEqual(["Checking permissions…"]);
  asks[1]!.resolve(["access:read"]);
  await answered();
  expect(says()).toEqual(["access:read"]);
});

test("a failed check is asked again once, and not after the page closes", async () => {
  const { permissions, asks, timers, phase, following, says } = panel();
  phase("connected");
  asks[0]!.reject(new Error("the MC is busy"));
  await answered();
  expect(says()).toEqual(["Could not verify your permissions. Retrying…", "the MC is busy"]);
  expect([...timers].map((timer) => timer.ms)).toEqual([SESSION_RETRY_MS]);
  permissions.close();
  expect(timers.size).toBe(0);
  expect(following()).toBe(false);
});

test("a failure from before a reconnect starts no retry", async () => {
  const { asks, timers, phase } = panel();
  phase("connected");
  phase("reconnecting");
  asks[0]!.reject(new Error("gone"));
  await answered();
  expect(timers.size).toBe(0);
});
