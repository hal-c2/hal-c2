import { type SpacePresencePlace, WS_METHODS } from "@hal-c2/contracts";

import { oneLine, plainLines } from "../format.ts";
import type { SpaceClient } from "./spaceMachines.ts";

/** How often typing is said again while keys come: the MC forgets it after 6 seconds. */
const TYPING_AGAIN_MS = 3000;
const TYPING_LASTS_MS = 6000;
const NO_MARKS: ReadonlyMap<string, string> = new Map();

/** The page the user has open, on the machine that has it, by that machine's own ids. */
export interface PresencePage {
  readonly client: Pick<SpaceClient, "mcCall" | "subscribeSpacePresence">;
  readonly spaceId: string;
  readonly pageId: string;
}

/** Who else has the open page open, where on it they are, and where they are told the user is. */
export interface SpacePresence {
  /** The page now open, or null for none; `key` is the same for as long as it is the same page. */
  readonly follow: (key: string | null, page: () => PresencePage) => void;
  /** The block the user is at. Said when it changes, and nothing is sent when it did not. */
  readonly at: (blockId: string | null) => void;
  /** A key went into the text of this block: said at most every few seconds, as keys come. */
  readonly typed: (blockId: string) => void;
  /** The text the user typed in is closed. */
  readonly typedLast: () => void;
  /** The connection is gone, and with it what was told and said over it. */
  readonly lost: () => void;
  /** "Also here: …", or "" when nobody else is. */
  readonly viewers: () => string;
  /**
   * What to say at the page's blocks of the others there: "Phone is typing…", "Phone is here".
   * Someone at a block in a closed section is shown on the section, the block before it.
   */
  readonly marks: (
    blocks: ReadonlyArray<{ readonly id: string }>,
    hidden: ReadonlySet<string>,
  ) => ReadonlyMap<string, string>;
}

interface Place {
  readonly blockId: string | null;
  readonly typing: boolean;
}

const samePlace = (one: Place | null, other: Place) =>
  one !== null && one.blockId === other.blockId && one.typing === other.typing;

/** A name another device or thread gave itself, safe on one row. */
const named = (name: string) => oneLine(plainLines(name));

/** Who is at a block, those who type there first. */
function placeText(at: ReadonlyArray<SpacePresencePlace>): string {
  const say = (typing: boolean, doing: string) => {
    const names = new Set(
      at.filter((place) => (place.typing ?? false) === typing).map(({ device }) => named(device)),
    );
    return names.size === 0
      ? []
      : [`${[...names].join(", ")} ${names.size === 1 ? "is" : "are"} ${doing}`];
  };
  return [...say(true, "typing…"), ...say(false, "here")].join(" · ");
}

export function createSpacePresence(options: {
  readonly nowMs: () => number;
  readonly changed: () => void;
}): SpacePresence {
  let key: string | null = null;
  let page: PresencePage | null = null;
  let stop: (() => void) | null = null;
  let viewers = "";
  let places: ReadonlyArray<SpacePresencePlace> = [];
  // Where the user is; the MC is told of it while someone else is on the page to see it.
  let here: string | null = null;
  let typing: { readonly blockId: string; readonly saidAt: number } | null = null;
  // What the MC was last told and took; null when it may not know.
  let said: Place | null = null;
  let company = false;
  let saying = false;
  // An MC from before places refuses each one the same way.
  let unserved = false;

  const forget = () => {
    viewers = "";
    places = [];
    said = null;
    company = false;
  };

  const now = (): Place => ({
    blockId: typing?.blockId ?? here,
    typing: typing !== null && options.nowMs() - typing.saidAt < TYPING_LASTS_MS,
  });

  /** Whether the MC has the user at `place`: typing that was not said again it forgets itself. */
  const known = (place: Place) =>
    samePlace(said, place) ||
    (said !== null && typing !== null && !place.typing && said.blockId === place.blockId);

  /** Tells the MC where the user is, one time behind the other: of those meanwhile, the last. */
  const say = async (): Promise<void> => {
    const on = page;
    if (saying || on === null || !company || unserved) return;
    const place = now();
    if (known(place)) return;
    said = place;
    saying = true;
    let refused = false;
    try {
      const { spaceId, pageId } = on;
      await on.client.mcCall(WS_METHODS.spacePresenceUpdate, { spaceId, pageId, ...place });
    } catch (error) {
      // Nothing the user asked for, so nothing is said of it: the next place or viewers try again.
      refused = on === page;
      if (refused && said === place) said = null;
      unserved = refused && /not served by this MC/.test(String(error));
    }
    saying = false;
    if (!refused || !samePlace(place, now())) return say();
  };

  return {
    follow: (next, open) => {
      if (next === key) return;
      stop?.();
      stop = null;
      key = next;
      page = null;
      here = null;
      typing = null;
      unserved = false;
      forget();
      if (next === null) return;
      const on = open();
      page = on;
      stop = on.client.subscribeSpacePresence(
        on.spaceId as never,
        on.pageId as never,
        (list) => {
          if (page !== on) return;
          const names = list.flatMap((viewer) =>
            viewer.type === "user" ? viewer.devices : [`the agent of “${viewer.title}”`],
          );
          viewers = names.length === 0 ? "" : `Also here: ${names.map(named).join(", ")}`;
          places = list.flatMap((viewer) => (viewer.type === "user" ? (viewer.places ?? []) : []));
          company = list.some((viewer) => viewer.type === "user");
          // Also what it says when the MC could not say, and forgot this place.
          if (!company) said = null;
          void say();
          options.changed();
        },
      );
    },
    at: (blockId) => {
      if (blockId === here) return;
      here = blockId;
      void say();
    },
    typed: (blockId) => {
      const at = options.nowMs();
      if (typing?.blockId === blockId && at - typing.saidAt < TYPING_AGAIN_MS) return;
      typing = { blockId, saidAt: at };
      said = null;
      void say();
    },
    typedLast: () => {
      if (typing === null) return;
      typing = null;
      void say();
    },
    lost: forget,
    viewers: () => viewers,
    marks: (blocks, hidden) => {
      if (places.length === 0) return NO_MARKS;
      const byBlock = Map.groupBy(places, (place) => place.blockId as string);
      const shown = new Map<string, SpacePresencePlace[]>();
      let last: string | null = null;
      for (const { id } of blocks) {
        if (!hidden.has(id)) last = id;
        const there = byBlock.get(id);
        if (there && last !== null) shown.set(last, [...(shown.get(last) ?? []), ...there]);
      }
      return new Map([...shown].map(([id, there]) => [id, placeText(there)]));
    },
  };
}
