import { describe, expect, it } from "bun:test";

import {
  emptyOutbox,
  MAX_UPLOADS,
  step,
  type Outbox,
  type OutboxEffect,
  type OutboxEvent,
} from "./outbox.ts";

/** Runs events in order; answers with the last state and every effect. */
const run = (events: ReadonlyArray<OutboxEvent>, from: Outbox = emptyOutbox(true)) => {
  const effects: OutboxEffect[] = [];
  let outbox = from;
  for (const event of events) {
    const [next, wanted] = step(outbox, event);
    outbox = next;
    effects.push(...wanted);
  }
  return { outbox, effects };
};
const held = (files: Record<string, string | null>): OutboxEvent => ({
  type: "held",
  files: new Map(Object.entries(files)),
});
const uploaded = (file: string, attempt: number, place = "here"): OutboxEvent => ({
  type: "uploaded",
  file,
  attempt,
  place,
  attachmentId: `${file}@${attempt}`,
  sizeBytes: attempt,
});
const send = (id: string, files: ReadonlyArray<string>, lane = "a"): OutboxEvent => ({
  type: "send",
  id,
  lane,
  files,
});
const dispatched = (effects: ReadonlyArray<OutboxEffect>) =>
  effects.flatMap((effect) => (effect.type === "dispatch" ? [effect.id] : []));

describe("the outbox", () => {
  it("starts a message once its files are there, and the one after it only then", () => {
    const waiting = run([held({ pdf: "here" }), send("m1", ["pdf"]), send("m2", []), held({})]);
    expect(dispatched(waiting.effects)).toEqual([]);
    const there = run([uploaded("pdf", 1)], waiting.outbox);
    expect(dispatched(there.effects)).toEqual(["m1"]);
    const started = run([{ type: "started", id: "m1" }], there.outbox);
    expect(dispatched(started.effects)).toEqual(["m2"]);
    expect(started.effects.some(({ type }) => type === "discard")).toBe(false);
  });

  it("lets go of files the MC took without discarding them", () => {
    const there = run([held({ pdf: "here", log: "here" }), uploaded("pdf", 1), uploaded("log", 2)]);
    const taken = run([{ type: "taken", files: ["pdf"] }, held({})], there.outbox);
    expect(taken.effects).toEqual([{ type: "discard", place: "here", attachmentId: "log@2" }]);
    expect(taken.outbox.uploads.size).toBe(0);
  });

  it("does not hold up another conversation", () => {
    const { effects } = run([held({ pdf: "here" }), send("m1", ["pdf"]), send("m2", [], "b")]);
    expect(dispatched(effects)).toEqual(["m2"]);
  });

  it("hands a message back when one of its files fails, with why, and keeps the file to retry", () => {
    const { outbox, effects } = run([
      held({ pdf: "here", png: "here" }),
      send("m1", ["pdf", "png"]),
      held({}),
      { type: "failed", file: "pdf", attempt: 1, reason: "Too big.", lost: false },
    ]);
    expect(effects.at(-1)).toEqual({ type: "handBack", id: "m1", reason: "Too big." });
    const again = run([held({ pdf: "here", png: "here" }), { type: "retry", file: "pdf" }], outbox);
    expect(again.effects).toEqual([{ type: "upload", file: "pdf", attempt: 3, place: "here" }]);
  });

  it("discards the upload of a file nobody holds, also one that finishes later", () => {
    const { effects } = run([
      held({ pdf: "here", png: "here" }),
      uploaded("pdf", 1),
      held({}),
      uploaded("png", 2),
    ]);
    expect(effects.slice(2)).toEqual([
      { type: "discard", place: "here", attachmentId: "pdf@1" },
      { type: "discard", place: "here", attachmentId: "png@2" },
    ]);
  });

  it("uploads a file again where its thread went", () => {
    const { effects } = run([
      held({ pdf: "here" }),
      uploaded("pdf", 1),
      held({ pdf: null }),
      held({ pdf: "there" }),
    ]);
    expect(effects.slice(1)).toEqual([
      { type: "discard", place: "here", attachmentId: "pdf@1" },
      { type: "upload", file: "pdf", attempt: 2, place: "there" },
    ]);
  });

  it("sends a message the connection was lost under again, and never hands it back", () => {
    const { outbox, effects } = run([
      send("m1", []),
      { type: "refused", id: "m1", reason: "disconnected", lost: true },
      { type: "takeBack", id: "m1" },
      { type: "disconnect" },
      { type: "reconnect" },
    ]);
    expect(effects).toEqual([
      { type: "dispatch", id: "m1" },
      { type: "dispatch", id: "m1" },
    ]);
    // Told of the loss only after the connection was back: nothing else would start it again.
    const late = run([{ type: "refused", id: "m1", reason: "disconnected", lost: true }], {
      ...outbox,
      beforeReconnect: outbox.attempts,
    });
    expect(dispatched(late.effects)).toEqual(["m1"]);
  });
});

/** mulberry32: the same seed gives the same order of events. */
const random = (seed: number) => {
  let state = seed;
  return (below: number) => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % below;
  };
};

/**
 * A composer over two threads on two machines, and the MCs behind it. Every
 * answer comes when the generator says so, and a lost connection may have lost
 * the request or only its answer. Threads move between the machines, and while
 * offline the user can leave for another environment and come back.
 */
function world(seed: number) {
  const pick = random(seed);
  const trail: string[] = [];
  let outbox = emptyOutbox(true);
  let count = 0;
  let thread = "a";
  const places: Record<string, string> = { a: "one", b: "two" };
  const drafts = new Map<string, string[]>([
    ["a", []],
    ["b", []],
  ]);
  const sent = new Map<string, { lane: string; files: ReadonlyArray<string> }>();
  const handedBack = new Set<string>();
  const taken = new Map<string, ReadonlyArray<string>>();
  /** What each MC keeps for a message to name. */
  const stored = new Map<string, { file: string; place: string; sizeBytes: number }>();
  let arrivals = 0;
  let settled = 0;
  /** The messages an MC was asked to take. */
  const asked = new Set<string>();
  /** Those the outbox after a return has not been told of yet. */
  const returning = new Set<string>();
  const uploading: Array<Extract<OutboxEffect, { type: "upload" }>> = [];
  const dispatching: string[] = [];
  const check = (what: unknown, message: string) => {
    if (!what) throw new Error(`seed ${seed}: ${message}\n${trail.join("\n")}`);
  };
  const take = <T>(list: T[]): T => list.splice(pick(list.length), 1)[0]!;

  const tell = (event: OutboxEvent) => {
    trail.push(JSON.stringify(event));
    const [next, effects] = step(outbox, event);
    outbox = next;
    for (const effect of effects) {
      trail.push(`  → ${JSON.stringify(effect)}`);
      if (effect.type === "upload") uploading.push(effect);
      else if (effect.type === "discard") stored.delete(effect.attachmentId);
      else if (effect.type === "dispatch") {
        check(!dispatching.includes(effect.id), "a message is sent while it is being sent");
        dispatching.push(effect.id);
        const { lane, files } = sent.get(effect.id)!;
        if (!asked.has(effect.id)) {
          const away = files.some((file) => outbox.uploads.get(file)?.place !== places[lane]);
          check(!away, "a message goes without the files its thread's machine has");
        }
        asked.add(effect.id);
      } else {
        const message = sent.get(effect.id)!;
        check(!taken.has(effect.id), "a message the MC has is handed back");
        check(!handedBack.has(effect.id), "a message is handed back twice");
        handedBack.add(effect.id);
        drafts.get(message.lane)!.push(...message.files);
      }
    }
    check(uploading.length <= MAX_UPLOADS, "too many uploads at once");
    for (const id of sent.keys()) {
      const waiting = outbox.messages.some((message) => message.id === id);
      check(
        waiting || handedBack.has(id) || taken.has(id) || returning.has(id),
        "a message is lost",
      );
      check(!waiting || !handedBack.has(id), "a message both waits and is handed back");
    }
  };
  const hold = () => {
    const wanted = [
      ...drafts,
      ...outbox.messages.map(({ lane, files }) => [lane, files] as const),
    ] as const;
    tell({
      type: "held",
      files: new Map(
        wanted.flatMap(([lane, files]) => files.map((file) => [file, places[lane]!] as const)),
      ),
    });
  };
  /**
   * The MC takes a message: every file it was sent with must be there, as large as it says.
   * It refuses one whose thread has moved here since its files went to the other machine.
   */
  const arrive = (id: string) => {
    if (taken.has(id)) return;
    const { lane, files } = sent.get(id)!;
    const named = files.map((file) => ({ file, ...outbox.uploads.get(file)! }));
    for (const { file, attachmentId, place, sizeBytes } of named) {
      const upload = attachmentId === null ? undefined : stored.get(attachmentId);
      check(upload?.file === file && upload.place === place, `sent without ${file}`);
      check(upload?.sizeBytes === sizeBytes, `${file} is named with another attempt's size`);
    }
    if (named.some(({ place }) => place !== places[lane])) return;
    for (const { attachmentId } of named) stored.delete(attachmentId!);
    const earlier = [...sent].filter(([, message]) => message.lane === sent.get(id)!.lane);
    for (const [other] of earlier.slice(
      0,
      earlier.findIndex(([known]) => known === id),
    )) {
      check(taken.has(other) || handedBack.has(other), "a message overtook an earlier one");
    }
    taken.set(id, files);
  };
  const answerUpload = (outcome: "done" | "failed" | "lost") => {
    const { file, attempt, place } = take(uploading);
    if (outcome !== "done") {
      // The bytes may have arrived all the same; the MC sweeps those itself.
      tell({ type: "failed", file, attempt, reason: "Refused.", lost: outcome === "lost" });
      return;
    }
    // The file on disk grew since the last attempt.
    const sizeBytes = (arrivals += 1);
    const attachmentId = `${file}@${sizeBytes}`;
    stored.set(attachmentId, { file, place, sizeBytes });
    tell({ type: "uploaded", file, attempt, place, attachmentId, sizeBytes });
  };
  const answerDispatch = (outcome: "started" | "refused" | "lost") => {
    const id = take(dispatching);
    if (outcome === "started" || taken.has(id) || (outcome === "lost" && pick(2) === 0)) arrive(id);
    if (outcome === "lost") tell({ type: "refused", id, reason: "disconnected", lost: true });
    else if (taken.has(id)) tell({ type: "started", id });
    else tell({ type: "refused", id, reason: "Not now.", lost: false });
  };

  /**
   * The user leaves for another environment and comes back to a new outbox: the calls on
   * their way are never answered, what the MC was not asked for is a draft again, and the
   * rest is asked about.
   */
  const leaveAndReturn = () => {
    trail.push("leaves and returns");
    for (const id of dispatching.splice(0)) if (pick(2) === 0) arrive(id);
    uploading.splice(0);
    const left = outbox;
    const unsettled = left.messages.filter(({ phase }) => phase !== "waiting");
    for (const { id, lane, files, phase } of left.messages) {
      if (phase !== "waiting") continue;
      check(!asked.has(id), "a message the MC may have is a draft again");
      handedBack.add(id);
      drafts.get(lane)!.push(...files);
    }
    const uploadsOf = (files: ReadonlyArray<string>) =>
      new Map(files.map((file) => [file, left.uploads.get(file)!] as const));
    const named = new Set(
      unsettled.flatMap(({ files }) => files.map((file) => left.uploads.get(file)!.attachmentId)),
    );
    // The MC sweeps what no message names.
    for (const id of stored.keys()) if (!named.has(id)) stored.delete(id);
    outbox = emptyOutbox(pick(2) === 0);
    for (const { id } of unsettled) returning.add(id);
    for (const { id, lane, files } of unsettled) {
      returning.delete(id);
      settled += 1;
      tell({ type: "unsettled", id, lane, uploads: uploadsOf(files) });
    }
    hold();
  };

  const act = () => {
    const draft = drafts.get(thread)!;
    switch (pick(12)) {
      case 0:
        draft.push(`f${(count += 1)}`);
        return hold();
      case 1:
        if (draft.length > 0) take(draft);
        return hold();
      case 2:
      case 3: {
        const id = `m${(count += 1)}`;
        const files = draft.splice(0);
        sent.set(id, { lane: thread, files });
        tell({ type: "send", id, lane: thread, files });
        return hold();
      }
      case 4:
        return uploading.length > 0 && answerUpload(pick(4) === 0 ? "failed" : "done");
      case 5:
        return dispatching.length > 0 && answerDispatch(pick(4) === 0 ? "refused" : "started");
      case 6:
        return draft.length > 0 && tell({ type: "retry", file: draft[pick(draft.length)]! });
      case 7:
        thread = thread === "a" ? "b" : "a";
        return;
      case 8: {
        const waiting = outbox.messages;
        if (waiting.length === 0) return;
        tell({ type: "takeBack", id: waiting[pick(waiting.length)]!.id });
        return hold();
      }
      case 9:
        // The calls on the way fail with the connection, some only after it is back.
        while (dispatching.length > 0 && pick(5) > 0) answerDispatch("lost");
        while (uploading.length > 0 && pick(3) > 0) answerUpload("lost");
        tell({ type: "disconnect" });
        if (pick(2) === 0) return;
        tell({ type: "reconnect" });
        while (dispatching.length > 0) answerDispatch("lost");
        return;
      case 10:
        // With the connection up, leaving waits until a message has gone.
        if (!outbox.online || outbox.messages.length === 0) leaveAndReturn();
        return;
      default:
        if (pick(4) === 0) places[thread] = places[thread] === "one" ? "two" : "one";
        else if (!outbox.online) tell({ type: "reconnect" });
        return hold();
    }
  };
  return {
    act,
    /** Everything answered well: nothing may still wait, and no upload is left behind. */
    end: () => {
      hold();
      tell({ type: "reconnect" });
      while (uploading.length + dispatching.length > 0) {
        if (uploading.length > 0) answerUpload("done");
        else answerDispatch("started");
        hold();
      }
      check(outbox.messages.length === 0, "a message never starts");
      const wanted = [...outbox.uploads.values()].flatMap(({ attachmentId }) =>
        attachmentId === null ? [] : [attachmentId],
      );
      check(
        [...stored.keys()].toSorted().join() === wanted.toSorted().join(),
        "an upload is left behind",
      );
      const files = [...drafts.values()].flat();
      check(files.length === outbox.uploads.size, "a file in a draft has no upload");
      return { taken: taken.size, handedBack: handedBack.size, settled };
    },
  };
}

it("loses, doubles or strips no message in any order of events", () => {
  let taken = 0;
  let handedBack = 0;
  let settled = 0;
  for (let seed = 1; seed <= 400; seed += 1) {
    const composer = world(seed);
    for (let at = 0; at < 60; at += 1) composer.act();
    const end = composer.end();
    taken += end.taken;
    handedBack += end.handedBack;
    settled += end.settled;
  }
  // The orders reach both ends often enough to mean something.
  expect(taken).toBeGreaterThan(400);
  expect(handedBack).toBeGreaterThan(400);
  expect(settled).toBeGreaterThan(50);
});
