import { describe, expect, test } from "bun:test";
import type { SpacePresenceViewer } from "@hal-c2/contracts";

import { createSpacePresence } from "./spacePresence.ts";

/** One machine whose answers and viewers the test gives by hand. */
function machine() {
  const said: Array<Record<string, unknown>> = [];
  const answers: Array<{ resolve: () => void; reject: (error: Error) => void }> = [];
  const listeners = new Set<(viewers: ReadonlyArray<SpacePresenceViewer>) => void>();
  const old: Array<(viewers: ReadonlyArray<SpacePresenceViewer>) => void> = [];
  return {
    said,
    answers,
    listeners,
    old,
    client: {
      mcCall: <T>(_method: string, payload: unknown) => {
        said.push(payload as Record<string, unknown>);
        return new Promise<T>((resolve, reject) => {
          answers.push({ resolve: () => resolve({} as T), reject });
        });
      },
      subscribeSpacePresence: (
        _spaceId: unknown,
        _pageId: unknown,
        onViewers: (viewers: ReadonlyArray<SpacePresenceViewer>) => void,
      ) => {
        listeners.add(onViewers);
        old.push(onViewers);
        return () => {
          listeners.delete(onViewers);
        };
      },
    },
    tell: (viewers: ReadonlyArray<SpacePresenceViewer>) => {
      for (const listener of listeners) listener(viewers);
    },
    /** Answers what is asked, and lets the client hear it. */
    answer: async (error?: string) => {
      const next = answers.shift()!;
      if (error) next.reject(new Error(error));
      else next.resolve();
      await Bun.sleep(0);
    },
  };
}

const phone = (places: ReadonlyArray<{ blockId: string; typing?: boolean }> = []) =>
  [
    {
      type: "user",
      devices: ["Phone"],
      places: places.map((place) => ({ device: "Phone", ...place })),
    },
  ] as unknown as ReadonlyArray<SpacePresenceViewer>;

function setup() {
  let nowMs = 0;
  let changes = 0;
  const mc = machine();
  const presence = createSpacePresence({ nowMs: () => nowMs, changed: () => (changes += 1) });
  const open = (pageId: string, on = mc) =>
    presence.follow(`${pageId}`, () => ({ client: on.client, spaceId: "s1", pageId }));
  open("p1");
  return {
    presence,
    mc,
    open,
    pass: (ms: number) => (nowMs += ms),
    changes: () => changes,
    places: () => mc.said.map(({ blockId, typing }) => (typing ? `${blockId} typing` : blockId)),
  };
}

describe("where the user is", () => {
  test("is said when it changes, with the page it is on, and not again", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    expect(t.mc.said).toEqual([{ spaceId: "s1", pageId: "p1", blockId: "b1", typing: false }]);
    await t.mc.answer();
    t.presence.at("b1");
    t.mc.tell(phone([{ blockId: "b2" }]));
    expect(t.mc.said).toHaveLength(1);
    t.presence.at("b2");
    expect(t.places()).toEqual(["b1", "b2"]);
  });

  test("is not said while nobody else is there to see it, and is once someone comes", async () => {
    const t = setup();
    t.mc.tell([]);
    t.presence.at("b1");
    t.presence.typed("b1");
    t.mc.tell([{ type: "agent", threadId: "t1", title: "Work" }] as never);
    expect(t.mc.said).toEqual([]);
    t.presence.typedLast();
    t.mc.tell(phone());
    expect(t.places()).toEqual(["b1"]);
    await t.mc.answer();
    t.mc.tell([]);
    t.mc.tell(phone());
    expect(t.places()).toEqual(["b1", "b1"]);
  });

  test("moving fast sends one at a time, and of the blocks passed only the last", async () => {
    const t = setup();
    t.mc.tell(phone());
    await t.mc.answer();
    for (const id of ["b1", "b2", "b3", "b4"]) t.presence.at(id);
    expect(t.places()).toEqual([null, "b1"]);
    await t.mc.answer();
    expect(t.places()).toEqual([null, "b1", "b4"]);
    await t.mc.answer();
    expect(t.mc.answers).toEqual([]);
  });

  test("one refused is said with the next place or when others are told, not over and over", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    await t.mc.answer("This client does not have that page open.");
    expect(t.places()).toEqual(["b1"]);
    t.mc.tell(phone([{ blockId: "b2" }]));
    expect(t.places()).toEqual(["b1", "b1"]);
  });

  test("an MC from before places is told of none until another page is opened", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    await t.mc.answer("space.presence.update is not served by this MC yet");
    t.presence.at("b2");
    t.mc.tell(phone());
    expect(t.places()).toEqual(["b1"]);
    const newer = machine();
    t.open("p2", newer);
    newer.tell(phone());
    expect(newer.said).toHaveLength(1);
  });

  test("is said again after the connection was lost, and not before the page is back", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    await t.mc.answer();
    t.presence.lost();
    expect(t.presence.viewers()).toBe("");
    t.presence.at("b2");
    expect(t.places()).toEqual(["b1"]);
    t.mc.tell(phone());
    expect(t.places()).toEqual(["b1", "b2"]);
  });

  test("goes to the machine of the page now open, whatever the one before still answers", async () => {
    const t = setup();
    const theirs = machine();
    t.presence.at("b1");
    t.mc.tell(phone());
    // The same ids on another machine.
    t.presence.follow("theirs", () => ({ client: theirs.client, spaceId: "s1", pageId: "p1" }));
    t.presence.at("b1");
    theirs.tell(phone());
    await t.mc.answer("The connection to the MC was lost.");
    expect(t.places()).toEqual(["b1"]);
    expect(theirs.said).toEqual([{ spaceId: "s1", pageId: "p1", blockId: "b1", typing: false }]);
    // Said late by the page left: not of this one.
    t.mc.old[0]!(phone([{ blockId: "b1" }]));
    expect(t.presence.marks([{ id: "b1" }], new Set()).size).toBe(0);
    expect(t.mc.listeners.size).toBe(0);
  });
});

describe("typing", () => {
  test("is said as keys come, at most every 3 seconds, and nothing when they stop", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    await t.mc.answer();
    for (let key = 0; key < 40; key += 1) {
      t.presence.typed("b1");
      if (t.mc.answers.length > 0) await t.mc.answer();
      t.pass(100);
    }
    // At 0 s and at 3 s, of 4 seconds of keys.
    expect(t.places()).toEqual(["b1", "b1 typing", "b1 typing"]);
    t.pass(10_000);
    // The MC forgot it by itself, so others coming and going makes the idle user say nothing.
    t.mc.tell(phone([{ blockId: "b2" }]));
    expect(t.mc.said).toHaveLength(3);
    t.presence.typed("b1");
    expect(t.places().at(-1)).toBe("b1 typing");
    expect(t.mc.said).toHaveLength(4);
  });

  test("ends when the field closes, the user where the selection is", async () => {
    const t = setup();
    t.presence.at("b1");
    t.mc.tell(phone());
    await t.mc.answer();
    t.presence.typed("b2");
    await t.mc.answer();
    t.presence.typedLast();
    expect(t.places()).toEqual(["b1", "b2 typing", "b1"]);
  });
});

describe("others at the page's blocks", () => {
  const blocks = ["b1", "b2", "b3"].map((id) => ({ id }));
  const marks = (t: ReturnType<typeof setup>, hidden: string[] = []) =>
    Object.fromEntries(t.presence.marks(blocks, new Set(hidden)));

  test("each block says who is there and who types", () => {
    const t = setup();
    t.mc.tell([
      {
        type: "user",
        devices: ["Phone", "Tablet", "Laptop"],
        places: [
          { device: "Phone", blockId: "b1" },
          { device: "Tablet", blockId: "b1", typing: true },
          { device: "Laptop", blockId: "b3" },
          { device: "Laptop", blockId: "gone" },
        ],
      },
    ] as never);
    expect(marks(t)).toEqual({ b1: "Tablet is typing… · Phone is here", b3: "Laptop is here" });
    expect(t.changes()).toBe(1);
    t.mc.tell(phone());
    expect(marks(t)).toEqual({});
  });

  test("someone in a closed section is at the block the section closes to", () => {
    const t = setup();
    t.mc.tell(phone([{ blockId: "b3" }]));
    expect(marks(t, ["b2", "b3"])).toEqual({ b1: "Phone is here" });
  });

  test("a device's name brings no control characters", () => {
    const t = setup();
    t.mc.tell([
      {
        type: "user",
        devices: ["Ph\u001b[2Jone\nx"],
        places: [{ device: "Ph\u001b[2Jone\nx", blockId: "b1" }],
      },
    ] as never);
    // eslint-disable-next-line no-control-regex
    expect(`${t.presence.viewers()}${marks(t).b1}`).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
  });
});
