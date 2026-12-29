import { describe, expect, jest, test } from "bun:test";
import type { SpaceId } from "@hal-c2/contracts";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { MachineOfKey } from "../connection.ts";
import type { SpaceDraft } from "./spaceEdits.ts";
import { createSpaceMachines, type SpaceClient } from "./spaceMachines.ts";

const RETRY = 2000;
const frame = (offset: number): EntityStreamFrame => ({
  type: "snapshot",
  part: 0,
  done: true,
  offset,
  rows: [],
});

interface Follow {
  readonly stream: string;
  readonly frame: (frame: EntityStreamFrame) => void;
  readonly fail: (message: string) => void;
  ended: boolean;
}

/** One MC, with what it was asked and who follows it. */
function fakeMachine() {
  const calls: Array<{ readonly method: string; readonly payload: unknown }> = [];
  const follows: Follow[] = [];
  const answers = { error: null as Error | null };
  const client = {
    mcCall: async (method: string, payload: unknown) => {
      calls.push({ method, payload });
      if (answers.error) throw answers.error;
      return {};
    },
    subscribeMcStream: (
      stream: string,
      onFrame: Follow["frame"],
      onError?: (message: string) => void,
    ) => {
      const follow: Follow = {
        stream,
        frame: onFrame,
        fail: (why) => onError?.(why),
        ended: false,
      };
      follows.push(follow);
      return () => {
        follow.ended = true;
      };
    },
  } as unknown as SpaceClient;
  return { client, calls, follows, answers };
}

/** This machine and "desktop", which may leave and come back. */
function setup() {
  const here = fakeMachine();
  const desktop = { now: fakeMachine(), online: true };
  const machines = createSpaceMachines(
    {
      ...here.client,
      machineOf: (key) => {
        const of = (client: SpaceClient, id: string, machine: MachineOfKey["machine"]) =>
          ({ client, id, machine }) as MachineOfKey;
        for (const label of ["desktop", "attic"]) {
          if (key.startsWith(`env-${label}:`)) {
            const id = key.slice(`env-${label}:`.length);
            return of(desktop.now.client, id, {
              id: `env-${label}`,
              label,
              online: desktop.online,
            });
          }
        }
        return of(here.client, key, null);
      },
    },
    RETRY,
  );
  return { here, desktop, machines };
}

function followed(spaceKey: string) {
  const t = setup();
  const told: Array<string | number> = [];
  const stop = t.machines.follow(spaceKey, {
    stream: (id: SpaceId) => `space:${id}`,
    frame: (next) => told.push(next.type === "snapshot" ? next.offset : -1),
    failed: (message) => told.push(`failed: ${message}`),
    away: (away) => told.push(away ? "away" : "back"),
  });
  return { ...t, told, stop };
}

describe("what is asked of the machine a Space or project is on", () => {
  test("goes there, by that machine's own ids; the same id here goes to this MC", async () => {
    const { here, desktop, machines } = setup();
    await machines.call("space.block.setText", { spaceId: "env-desktop:s1", blockId: "b1" });
    await machines.call("space.block.setText", { spaceId: "s1", blockId: "b1" });
    const asked = { method: "space.block.setText", payload: { spaceId: "s1", blockId: "b1" } };
    expect(desktop.now.calls).toEqual([asked]);
    expect(here.calls).toEqual([asked]);
  });

  test("an image is asked of its page's machine, and a question naming nothing of the one near", async () => {
    const { here, desktop, machines } = setup();
    const resource = { _tag: "space-image", spaceId: "env-desktop:s1", imageId: "i1" };
    await machines.call("assets.createUrl", { resource });
    await machines.call("space.list", {}, "env-desktop:s1");
    await machines.call("space.list", {});
    expect(desktop.now.calls).toEqual([
      { method: "assets.createUrl", payload: { resource: { ...resource, spaceId: "s1" } } },
      { method: "space.list", payload: {} },
    ]);
    expect(here.calls).toEqual([{ method: "space.list", payload: {} }]);
  });

  test("things of two machines are refused together before anything is asked", async () => {
    const { here, desktop, machines } = setup();
    const refused = "That is on another machine: only what is on the same one goes together.";
    for (const payload of [
      { spaceId: "env-desktop:s1", toSpaceId: "s1" },
      { spaceId: "s1", projectId: "env-desktop:p1" },
      { spaceId: "env-desktop:s1", projectId: "env-attic:p1" },
    ]) {
      await expect(machines.call("space.page.copy", payload)).rejects.toThrow(refused);
    }
    expect([...here.calls, ...desktop.now.calls]).toEqual([]);
  });

  test("a machine out of reach is named; its own refusals and this MC's stay as they are", async () => {
    const { here, desktop, machines } = setup();
    const ask = (spaceId: string) => machines.call("space.page.create", { spaceId });
    desktop.now.answers.error = new Error("MC unavailable: noconnection");
    await expect(ask("env-desktop:s1")).rejects.toThrow("desktop cannot be reached.");
    desktop.now.answers.error = new Error("The page is in the trash.");
    await expect(ask("env-desktop:s1")).rejects.toThrow("The page is in the trash.");
    here.answers.error = new Error("MC unavailable: noconnection");
    await expect(ask("s1")).rejects.toThrow("MC unavailable: noconnection");
  });
});

describe("following a Space of another machine", () => {
  test("follows it by its own id, and stops for good", () => {
    const { here, desktop, told, stop } = followed("env-desktop:s1");
    const [follow] = desktop.now.follows;
    expect(follow!.stream).toBe("space:s1");
    expect(here.follows).toEqual([]);
    follow!.frame(frame(1));
    stop();
    expect(follow!.ended).toBe(true);
    follow!.frame(frame(2));
    follow!.fail("MC unavailable: noconnection");
    expect(told).toEqual([1]);
  });

  test("a machine that goes offline is followed anew once it is back, and once only", () => {
    const { desktop, machines, told } = followed("env-desktop:s1");
    const { follows } = desktop.now;
    follows[0]!.frame(frame(1));
    desktop.online = false;
    // Its stream and the list of machines each say it, in either order.
    follows[0]!.fail("MC unavailable: noconnection");
    machines.changed();
    machines.changed();
    expect(told).toEqual([1, "away"]);
    expect(follows).toHaveLength(1);
    desktop.online = true;
    machines.changed();
    machines.changed();
    expect(follows).toHaveLength(2);
    // What was followed before may still have a frame on its way.
    follows[0]!.frame(frame(2));
    expect(told).toEqual([1, "away"]);
    follows[1]!.frame(frame(3));
    expect(told).toEqual([1, "away", "back", 3]);
  });

  test("the list says it left before its stream does", () => {
    const { desktop, machines, told } = followed("env-desktop:s1");
    desktop.online = false;
    machines.changed();
    desktop.now.follows[0]!.fail("MC unavailable: noconnection");
    expect(told).toEqual(["away"]);
    desktop.online = true;
    machines.changed();
    desktop.now.follows[1]!.frame(frame(4));
    expect(told).toEqual(["away", "back", 4]);
  });

  test("one that left the cluster and joined again is followed on its new client", () => {
    const { desktop, machines, told } = followed("env-desktop:s1");
    const old = desktop.now;
    // A client taken away says nothing, and the list may show only the outcome.
    desktop.now = fakeMachine();
    machines.changed();
    expect(old.follows[0]!.ended).toBe(true);
    old.follows[0]!.frame(frame(1));
    desktop.now.follows[0]!.frame(frame(2));
    expect(told).toEqual([2]);
  });

  test("one still listed as there is asked again after a while, until the page is left", () => {
    jest.useFakeTimers();
    try {
      const { desktop, told, stop } = followed("env-desktop:s1");
      const { follows } = desktop.now;
      follows[0]!.fail("MC unavailable: timeout");
      jest.advanceTimersByTime(RETRY - 1);
      expect(follows).toHaveLength(1);
      jest.advanceTimersByTime(1);
      expect(follows).toHaveLength(2);
      follows[1]!.fail("MC unavailable: timeout");
      stop();
      jest.advanceTimersByTime(10 * RETRY);
      expect(follows).toHaveLength(2);
      expect(told).toEqual(["away"]);
    } finally {
      jest.useRealTimers();
    }
  });

  test("this MC's own refusal is an error, not a machine that is away", () => {
    const { here, machines, told } = followed("s1");
    here.follows[0]!.fail("No such Space.");
    machines.changed();
    expect(told).toEqual(["failed: No such Space."]);
    expect(here.follows).toHaveLength(1);
  });
});

test("what is typed is kept under its machine and that machine's id for the Space", () => {
  const { machines } = setup();
  const kept: SpaceDraft[] = [];
  const store = machines.drafts(
    { list: () => kept, save: (draft) => kept.push(draft), remove: () => {} },
    () => "env-laptop",
  );
  const draft = { machineId: "env-laptop", spaceId: "s1", text: "here" } as unknown as SpaceDraft;
  const theirs = { ...draft, spaceId: "env-desktop:s1", text: "there" } as SpaceDraft;
  store.save(draft);
  store.save(theirs);
  expect(kept.map(({ machineId, spaceId }) => [machineId, spaceId])).toEqual([
    ["env-laptop", "s1"],
    ["env-desktop", "s1"],
  ]);
  expect(store.list()).toEqual([draft, theirs]);
});
