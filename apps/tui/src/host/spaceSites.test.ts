import { describe, expect, test } from "bun:test";

import { createSpaceSites, type Publishable } from "./spaceSites.ts";

const SITE = { url: "http://10.0.0.2:3773/sites/s1/x", behind: false, localOnly: false };

function setup(inView: Publishable | null, origin = "http://10.0.0.2:3773") {
  const calls: Array<[string, unknown]> = [];
  const statuses: string[] = [];
  const copied: string[] = [];
  const held = { site: [] as unknown[], deckSite: [] as unknown[] };
  let answer: unknown = { site: SITE };
  const sites = createSpaceSites({
    spaceId: () => "s1",
    entities: (kind) => held[kind],
    inView: () => inView,
    origin: () => origin,
    send: async <T>(method: string, payload: unknown) => {
      calls.push([method, payload]);
      return answer as T | null;
    },
    status: (text) => statuses.push(text),
    copy: (text) => copied.push(text) > 0,
  });
  return { sites, calls, statuses, copied, held, refuse: () => (answer = null) };
}

const deck: Publishable = { kind: "deck", id: "same", title: "Kickoff" };
const page: Publishable = { kind: "page", id: "same", title: "Roadmap" };

describe("a deck's site", () => {
  test("is published at the address this client reached the MC at, or over Tailscale", async () => {
    const t = setup(deck);
    t.sites.publish(false);
    t.sites.publish(true);
    await Bun.sleep(0);
    expect(t.calls).toEqual([
      ["space.deck.publish", { spaceId: "s1", deckId: "same", baseUrl: "http://10.0.0.2:3773" }],
      ["space.deck.publish", { spaceId: "s1", deckId: "same", tailscale: true }],
    ]);
    expect(t.statuses[0]).toBe(`Published “Kickoff” at ${SITE.url}`);
  });

  test("names no address on loopback or on another machine, whose own the MC knows", () => {
    for (const origin of ["http://127.0.0.1:3773", ""]) {
      const t = setup(deck, origin);
      t.sites.publish(false);
      expect(t.calls[0]![1]).toEqual({ spaceId: "s1", deckId: "same" });
    }
  });

  test("a refused one is not said to be published", async () => {
    const t = setup(deck);
    t.refuse();
    t.sites.publish(false);
    await Bun.sleep(0);
    expect(t.statuses).toEqual([]);
  });

  test("says its link, that it is behind with the deck's key, and who can open it", () => {
    const t = setup(deck);
    expect(t.sites.lines("deck", "same")).toEqual([]);
    t.held.deckSite = [{ ...SITE, deckId: "same", behind: true, localOnly: true }];
    expect(t.sites.lines("deck", "same")).toEqual([
      `Site: ${SITE.url}`,
      "Edited since it was published · L publishes again",
      "Only this machine can open this link · P publishes over Tailscale",
    ]);
    expect(t.sites.titled("deck", "same")).toBe(" · published, behind");
    // A page of the same id is another thing.
    expect(t.sites.titled("page", "same")).toBe("");
  });

  test("its link is copied, and it is unpublished by the deck", async () => {
    const t = setup(deck);
    t.held.deckSite = [{ ...SITE, deckId: "same" }];
    t.sites.copyLink();
    t.sites.unpublish();
    await Bun.sleep(0);
    expect(t.copied).toEqual([SITE.url]);
    expect(t.calls).toEqual([["space.deck.unpublish", { spaceId: "s1", deckId: "same" }]]);
    expect(t.statuses.at(-1)).toBe("Unpublished: the link no longer opens.");
    expect(t.sites.commands().map(({ title }) => title)).toEqual([
      "Publish again",
      "Publish over Tailscale",
      "Copy site link",
      "Unpublish",
    ]);
  });

  test("one not published has nothing to copy or take down", () => {
    const t = setup(deck);
    t.held.site = [{ ...SITE, pageId: "same" }];
    t.sites.copyLink();
    t.sites.unpublish();
    expect(t.calls).toEqual([]);
    expect(t.statuses).toEqual(["This deck is not published.", "This deck is not published."]);
  });
});

test("a page's site is the page's", () => {
  const t = setup(page);
  t.held.site = [{ ...SITE, pageId: "same", behind: true }];
  t.sites.publish(false);
  t.sites.unpublish();
  expect(t.calls.map(([method]) => method)).toEqual(["space.page.publish", "space.page.unpublish"]);
  expect(t.sites.lines("page", "same")[1]).toContain("p publishes again");
});
