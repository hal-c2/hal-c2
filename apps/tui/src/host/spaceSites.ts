import { type SpaceDeckSite, type SpaceSite, WS_METHODS } from "@hal-c2/contracts";

import { loopbackHost } from "../thisMachine.ts";

export const SITE_BEHIND_HINT = "Edited since it was published · p publishes again";
/** On a deck `p` presents, so its site is published with L. */
export const DECK_SITE_BEHIND_HINT = "Edited since it was published · L publishes again";
export const SITE_LOCAL_ONLY_HINT =
  "Only this machine can open this link · P publishes over Tailscale";

/** What can be published as a site, by the id its machine knows it by. */
export interface Publishable {
  readonly kind: "page" | "deck";
  readonly id: string;
  readonly title: string;
}

/** The sites of the open Space: what is said of them, and what the user does with them. */
export interface SpaceSites {
  /** What an open page or deck says of its site: the link, and what its reader would miss. */
  readonly lines: (kind: Publishable["kind"], id: string | null) => string[];
  /** " · published", " · published, behind", or "" when it is not. */
  readonly titled: (kind: Publishable["kind"], id: string | null) => string;
  readonly publish: (tailscale: boolean) => void;
  readonly copyLink: () => void;
  readonly unpublish: () => void;
  /** The palette's way to the same, for what is in view. */
  readonly commands: () => Array<{ title: string; action: string }>;
}

export function createSpaceSites(options: {
  readonly spaceId: () => string | null;
  /** The open Space's entities of a kind. */
  readonly entities: (kind: "site" | "deckSite") => ReadonlyArray<unknown>;
  /** The open page or deck, or the one selected in the tree. */
  readonly inView: () => Publishable | null;
  /** This MC's address as this client reached it; "" for a Space of another machine. */
  readonly origin: () => string;
  /** Asks the Space's machine, and says why when it refuses. */
  readonly send: <T>(method: string, payload: unknown) => Promise<T | null>;
  readonly status: (text: string, kind: "info" | "warning") => void;
  readonly copy: (text: string) => boolean;
}): SpaceSites {
  const siteOf = (kind: Publishable["kind"], id: string | null) =>
    kind === "page"
      ? (options.entities("site") as SpaceSite[]).find((site) => site.pageId === id)
      : (options.entities("deckSite") as SpaceDeckSite[]).find((site) => site.deckId === id);

  /** The site of what is in view, saying so when there is none. */
  const published = () => {
    const thing = options.inView();
    const site = thing && siteOf(thing.kind, thing.id);
    if (thing && site) return { thing, site };
    options.status(`This ${thing?.kind ?? "page"} is not published.`, "info");
    return null;
  };

  return {
    lines: (kind, id) => {
      const site = siteOf(kind, id);
      if (!site) return [];
      return [
        `Site: ${site.url}`,
        ...(site.behind ? [kind === "deck" ? DECK_SITE_BEHIND_HINT : SITE_BEHIND_HINT] : []),
        ...(site.localOnly ? [SITE_LOCAL_ONLY_HINT] : []),
      ];
    },
    titled: (kind, id) => {
      const site = siteOf(kind, id);
      return site ? (site.behind ? " · published, behind" : " · published") : "";
    },
    publish: (tailscale) => {
      const thing = options.inView();
      if (thing === null) {
        options.status("Open or select a page or a deck to publish it as a site.", "info");
        return;
      }
      // A link made on loopback is no use to anyone else, so the address that reached
      // this MC goes along, as for a pairing link. Tailscale names its own.
      const origin = options.origin();
      const reachable = origin !== "" && !loopbackHost(new URL(origin).hostname);
      const where = tailscale ? { tailscale: true } : reachable ? { baseUrl: origin } : {};
      const spaceId = options.spaceId();
      void (
        thing.kind === "page"
          ? options.send<{ site: { url: string } }>(WS_METHODS.spacePagePublish, {
              spaceId,
              pageId: thing.id,
              ...where,
            })
          : options.send<{ site: { url: string } }>(WS_METHODS.spaceDeckPublish, {
              spaceId,
              deckId: thing.id,
              ...where,
            })
      ).then((result) => {
        if (result) options.status(`Published “${thing.title}” at ${result.site.url}`, "info");
      });
    },
    copyLink: () => {
      const found = published();
      if (!found) return;
      if (options.copy(found.site.url)) options.status("Site link copied.", "info");
      else options.status("This terminal cannot reach the clipboard.", "warning");
    },
    unpublish: () => {
      const found = published();
      if (!found) return;
      const { kind, id } = found.thing;
      const spaceId = options.spaceId();
      void (
        kind === "page"
          ? options.send(WS_METHODS.spacePageUnpublish, { spaceId, pageId: id })
          : options.send(WS_METHODS.spaceDeckUnpublish, { spaceId, deckId: id })
      ).then((result) => {
        if (result) options.status("Unpublished: the link no longer opens.", "info");
      });
    },
    commands: () => {
      const thing = options.inView();
      const site = thing && siteOf(thing.kind, thing.id);
      return [
        { title: site ? "Publish again" : "Publish as a site", action: "space.publish" },
        { title: "Publish over Tailscale", action: "space.publishTailscale" },
        ...(site
          ? [
              { title: "Copy site link", action: "space.copySiteLink" },
              { title: "Unpublish", action: "space.unpublish" },
            ]
          : []),
      ];
    },
  };
}
