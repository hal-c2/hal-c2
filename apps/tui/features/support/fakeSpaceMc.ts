// The MC's Spaces, faked in memory under the rules of HalC2.Space (space.ex,
// space/pages.ex, space/blocks.ex, space/order.ex, space/markdown.ex): the
// `space.*` RPCs a client sends, and the `spaces` and `space:<id>` streams it
// follows. One fake serves every client of a scenario, so a second client sees
// the first one's edits as they land; `restart` sends each watcher a fresh
// snapshot, as a reconnection after an MC restart does.
import type { SpaceAuthor, SpacePresenceViewer } from "@hal-c2/contracts";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { FakeSettingsMc } from "./fakeSettingsMc.ts";
import { editedBlock, editedTable, readTable, stamp } from "./fakeSpaceBlocks.ts";

type Entity = Record<string, any>;
type Patch = { s?: Entity; u?: string[]; d?: true };
type Change = readonly [kind: string, id: string, patch: Patch];

/** A refusal as the MC's socket sends it: the message, and the tagged detail. */
export class FakeSpaceRefusal extends Error {
  readonly detail: { readonly _tag: string; readonly reason: string };
  constructor(tag: string, reason: string, message: string) {
    super(message);
    this.detail = { _tag: tag, reason };
  }
}

const refuse = (reason: string, message: string): never => {
  throw new FakeSpaceRefusal("SpaceError", reason, message);
};

export type FakeGeneration =
  | { readonly kind: "available"; readonly title: string; readonly markdown: string }
  | { readonly kind: "unavailable"; readonly message: string }
  | { readonly kind: "failed"; readonly message: string };

export type FakeImageGeneration =
  | { readonly kind: "available" }
  | { readonly kind: "unavailable"; readonly message: string }
  | { readonly kind: "failed"; readonly message: string };

// HalC2.Space.ImageFile.check, as far as a scenario needs: the content decides.
const imageMime = (bytes: Uint8Array): string | null => {
  const text = String.fromCharCode(...bytes.subarray(0, 12));
  if (text.startsWith("\x89PNG")) return "image/png";
  if (text.startsWith("\xff\xd8\xff")) return "image/jpeg";
  if (text.startsWith("GIF8")) return "image/gif";
  if (text.startsWith("RIFF") && text.slice(8) === "WEBP") return "image/webp";
  return null;
};

interface Watcher {
  readonly onFrame: (frame: EntityStreamFrame) => void;
}

export interface FakeSpaceMc {
  /** Serve this client's `space.*` calls and streams from this MC. */
  readonly attach: (settings: FakeSettingsMc) => void;
  /** Run a `space.*` method as the given author (an agent's MCP tools write as their thread). */
  readonly run: (method: string, payload: Entity, author?: SpaceAuthor) => any;
  readonly spaceNamed: (name: string) => Entity;
  readonly pageNamed: (title: string) => Entity;
  readonly blockNamed: (text: string) => Entity;
  readonly commentNamed: (body: string) => Entity;
  readonly deckNamed: (title: string) => Entity;
  readonly slideNamed: (title: string) => Entity;
  readonly slides: () => Entity[];
  readonly decksOf: (spaceId: string) => Entity[];
  readonly imageNamed: (name: string) => Entity;
  readonly imagesOf: (spaceId: string) => Entity[];
  /** An image already in the Space, as if uploaded earlier. */
  readonly seedImage: (spaceId: string, name: string) => Entity;
  readonly spaces: () => Entity[];
  readonly pagesOf: (spaceId: string) => Entity[];
  readonly blocksOf: (pageId: string) => Entity[];
  readonly commentsOf: (pageId: string) => Entity[];
  /** What text generation does when a page is made from a thread. */
  generation: FakeGeneration;
  /** The chart the next `space.block.visualize` draws; null when it cannot be answered. */
  chart: Entity | null;
  /** What image generation does. */
  imageGeneration: FakeImageGeneration;
  /** Where each summary was written: the folder of the thread the request named. */
  readonly summaries: Array<{ readonly threadId: string; readonly cwd: string | null }>;
  /** What the MC refused clients, newest last. */
  readonly refusals: string[];
  /** Where a site link points; a loopback address makes it local only. */
  siteAddress: string;
  /** The machine's name on the tailnet, null when Tailscale is not up. */
  tailnetName: string | null;
  /** Whether a site link answers at the moment. */
  readonly siteOpens: (url: string) => boolean;
  /** What a browser opening the link is served: the page's or the deck's site. */
  readonly siteAt: (url: string) => Entity | undefined;
  /** The site a page is published as. */
  readonly siteOf: (title: string) => Entity | undefined;
  /** The changes of the newest `space:<id>` transaction. */
  lastChanges: ReadonlyArray<Change>;
  /** Every watcher gets a fresh snapshot, as after a reconnection. */
  readonly restart: () => void;
  /** Longer than the pause that ends a version: the next edit starts another. */
  readonly aWhilePasses: () => void;
  /** The agent of a page ends by itself, as its thread's turn does on the MC. */
  readonly agentEnds: (
    pageId: string,
    status: "completed" | "failed" | "stopped",
    error?: string,
  ) => void;
  /** The agent of a page comes to name a thread this client does not have. */
  readonly agentThreadGone: (pageId: string) => void;
  /** The next ask is refused, as when another client asked first. */
  readonly refuseNextAsk: () => void;
  /** What each ask the MC took was sent with, oldest first. */
  readonly asks: Entity[];
  /** Stops from now on leave an agent stopping, as a provider that ignores them does. */
  readonly ignoreStops: () => void;
  /** How many stops the MC was asked for. */
  readonly stopsAsked: () => number;
  /** Another device comes to the page, and goes from wherever it is. */
  readonly deviceOn: (pageId: string, device: string) => void;
  readonly deviceGone: (device: string) => void;
  /** The device, on the page already, says it is at this block and whether it types there. */
  readonly deviceAt: (pageId: string, device: string, blockId: string, typing: boolean) => void;
  /** Answers the followers of every page again, as a reconnect's subscribe does. */
  readonly retellViewers: () => void;
  /** An agent, by its thread's title, comes to the page, and goes from wherever it is. */
  readonly agentOn: (pageId: string, title: string) => void;
  readonly agentGone: (title: string) => void;
  /** How many clients are on the page. */
  readonly clientsOn: (pageId: string) => number;
  /** What the project's hal-c2.json says are its Space files. */
  readonly setSpacesSection: (
    projectId: string,
    entries: ReadonlyArray<{ readonly path: string; readonly kind: string }>,
  ) => void;
  /** Writes (null deletes) a file in a project's folder on this MC, as an agent or an editor does. */
  readonly writeProjectFile: (projectId: string, path: string, text: string | null) => void;
  /** A project's files on this MC by relative path, as its folder holds them. */
  readonly projectFilesOf: (projectId: string) => ReadonlyMap<string, string>;
  /** A user's edit of a file-backed page lost to a change of its file: it is a version now. */
  readonly fileWinsOver: (pageId: string) => void;
}

/** One author's run of edits on a page, with what the page held at its end. */
interface FakeVersion {
  readonly version: number;
  at: string;
  readonly author: SpaceAuthor;
  readonly restoredFromAt: string | null;
  /** Which stretch of time it was written in; a later one starts another version. */
  readonly stretch: number;
  title: string;
  blocks: Entity[];
}

const DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz";
const BASE = DIGITS.length;

/** HalC2.Space.Order.between: a key after `low` and before `high` (null: the start or the end). */
export function orderBetween(low: string | null, high: string | null): string {
  const digits = (key: string) => [...key].map((char) => DIGITS.indexOf(char));
  const commonPrefix = (lo: number[], hi: number[]) => {
    const out: number[] = [];
    for (const [index, digit] of hi.entries()) {
      if ((lo[index] ?? 0) !== digit) break;
      out.push(digit);
    }
    return out;
  };
  const midFirst = (lo: number[], hi: number[] | null): number[] => {
    const a = lo[0] ?? 0;
    const b = hi ? hi[0]! : BASE;
    if (b - a > 1) return [Math.floor((a + b) / 2)];
    if (hi !== null && hi.length > 1) return [b];
    return [a, ...mid(lo.slice(1), null)];
  };
  const mid = (lo: number[], hi: number[] | null): number[] => {
    if (hi === null || hi.length === 0) return midFirst(lo, null);
    const prefix = commonPrefix(lo, hi);
    if (prefix.length === 0) return midFirst(lo, hi);
    return [...prefix, ...mid(lo.slice(prefix.length), hi.slice(prefix.length))];
  };
  return mid(digits(low ?? ""), high === null ? null : digits(high))
    .map((digit) => DIGITS[digit])
    .join("");
}

/** HalC2.Space.Markdown.export. */
function exportMarkdown(page: Entity, blocks: Entity[], titleOf: (id: string) => string | null) {
  const chunks: Entity[][] = [];
  for (const block of blocks) {
    const last = chunks.at(-1);
    if (block.kind === "checklist" && last?.[0]?.kind === "checklist") last.push(block);
    else chunks.push([block]);
  }
  const line = (block: Entity) => {
    switch (block.kind) {
      case "heading":
        return `## ${block.text}`;
      case "checklist":
        return `${block.checked ? "- [x] " : "- [ ] "}${block.text}`;
      case "callout":
        return block.text
          .split("\n")
          .map((text: string) => `> ${text}`.trimEnd())
          .join("\n");
      case "subpage_link":
        return `[${titleOf(block.linkedPageId) ?? block.text}](#${block.linkedPageId})`;
      case "code": {
        const fence = block.fence ?? "```";
        return `${fence}${block.language ?? ""}${block.info ?? ""}\n${block.text}\n${fence}`;
      }
      default:
        return block.text;
    }
  };
  return `${[`# ${page.title}`, ...chunks.map((chunk) => chunk.map(line).join("\n"))].join("\n\n")}\n`;
}

/** HalC2.Space.Markdown.parse: the title and the block specs. */
function parseMarkdown(markdown: string): { title: string | null; blocks: Entity[] } {
  const lines = markdown.replace(/\r\n/g, "\n").split("\n");
  const out: Array<Entity | { title: string }> = [];
  const block = (kind: string, text: string, checked = false) => ({
    kind,
    text,
    checked,
    linkedPageId: null,
  });
  const paragraphLine = (line: string) =>
    line.trim() !== "" && !/^(#{1,6}\s|>|```|!\[[^\]]*\]\(\S+\)$|\s*[-*]\s+\[[ xX]\])/.test(line);
  let index = 0;
  while (index < lines.length) {
    const line = lines[index]!;
    let match: RegExpExecArray | null;
    if (line.trim() === "") index += 1;
    else if ((match = /^#\s+(.*)$/.exec(line))) {
      out.push({ title: match[1]!.trim() });
      index += 1;
    } else if ((match = /^#{2,6}\s+(.*)$/.exec(line))) {
      out.push(block("heading", match[1]!.trim()));
      index += 1;
    } else if ((match = /^!\[([^\]]*)\]\((\S+)\)$/.exec(line))) {
      out.push({ ...block("image", match[1]!), url: match[2]! });
      index += 1;
    } else if ((match = /^\s*[-*]\s+\[([ xX])\]\s?(.*)$/.exec(line))) {
      out.push(block("checklist", match[2]!, match[1] !== " "));
      index += 1;
    } else if ((match = /^ {0,3}(`{3,}|~{3,})/.exec(line))) {
      const close = new RegExp(`^ {0,3}\\${match[1]![0]}{${match[1]!.length},}\\s*$`);
      const fenced = [line];
      index += 1;
      while (index < lines.length) {
        fenced.push(lines[index]!);
        index += 1;
        if (close.test(fenced.at(-1)!)) break;
      }
      // A closed fence from the start of the line is a code block, its language the first
      // word after the fence; any other is kept as written, a raw block.
      const open = /^(`{3,}|~{3,})(?:(\S+)(.*))?$/.exec(line);
      if (open && fenced.length > 1 && close.test(fenced.at(-1)!)) {
        out.push({
          ...block("code", fenced.slice(1, -1).join("\n")),
          ...(open[1] !== "```" ? { fence: open[1] } : {}),
          ...(open[2] ? { language: open[2] } : {}),
          ...(open[3] ? { info: open[3] } : {}),
        });
      } else out.push(block("raw", fenced.join("\n")));
    } else if (line.startsWith(">")) {
      const quote: string[] = [];
      while (index < lines.length && lines[index]!.startsWith(">")) {
        quote.push(lines[index]!.slice(1).replace(/^ /, ""));
        index += 1;
      }
      out.push(block("callout", quote.join("\n")));
    } else {
      const paragraph: string[] = [];
      while (index < lines.length && paragraphLine(lines[index]!)) {
        paragraph.push(lines[index]!);
        index += 1;
      }
      if (paragraph.length === 0) {
        paragraph.push(line);
        index += 1;
      }
      out.push(block("paragraph", paragraph.join("\n")));
    }
  }
  const [first, ...rest] = out;
  const untitle = (entry: Entity | { title: string }): Entity =>
    "title" in entry && !("kind" in entry) ? block("heading", entry.title) : (entry as Entity);
  if (first && "title" in first && !("kind" in first)) {
    return { title: first.title, blocks: rest.map(untitle) };
  }
  return { title: null, blocks: out.map(untitle) };
}

/**
 * A fake MC's Spaces. `cwdOf` names the folder a thread's summary is written in
 * (its worktree or its project's), null when the MC has no such thread; `titleOf`
 * names a thread for the history, null when the MC has no such thread.
 */
export function fakeSpaceMc(options: {
  readonly cwdOf: (threadId: string) => string | null;
  readonly titleOf: (threadId: string) => string | null;
  /** The thread an ask on a page runs in; the real MC starts a new one. */
  readonly agentThreadId: () => string;
  /** Where an ask naming no project runs (`space.page.agentTarget`). */
  readonly agentProjectId?: () => string | null;
  /** Whether the MC has the project: one with no files written has an empty folder. */
  readonly hasProject?: (projectId: string) => boolean;
}) {
  const spaces = new Map<string, Entity>();
  // Each project's own Space, where its files' pages are: in the index, never listed.
  const projectSpaces = new Map<string, Entity>();
  // Per Space: its pages, blocks and comments, each in creation order.
  const content = new Map<string, Map<string, Map<string, Entity>>>();
  const seqs = new Map<string, number>();
  // What `attachments.createUploadUrl` signed, and the bytes sent to it; an upload is taken once.
  const uploads = new Map<string, { name: string; mimeType: string; bytes: Uint8Array | null }>();
  const watchers = new Map<string, Set<Watcher>>();
  // Who is on each page, and the clients to tell.
  const devicesOn = new Map<string, Set<string>>();
  const agentsOn = new Map<string, Set<string>>();
  // Where on a page each device said it is, by page and device; its typing is kept until it says else.
  const placesOn = new Map<string, Map<string, { blockId: string; typing: boolean }>>();
  const pageClients = new Map<string, Set<(viewers: ReadonlyArray<SpacePresenceViewer>) => void>>();
  const viewersOf = (pageId: string) => {
    const devices = [...(devicesOn.get(pageId) ?? [])].sort();
    const agents = [...(agentsOn.get(pageId) ?? [])];
    const places = devices.flatMap((device) => {
      const place = placesOn.get(pageId)?.get(device);
      return place
        ? [{ device, blockId: place.blockId, ...(place.typing ? { typing: true } : {}) }]
        : [];
    });
    return [
      ...(devices.length > 0
        ? [{ type: "user", devices, ...(places.length > 0 ? { places } : {}) }]
        : []),
      ...agents.map((title) => ({ type: "agent", threadId: `thread-${title}`, title })),
    ] as unknown as ReadonlyArray<SpacePresenceViewer>;
  };
  const tellPage = (pageId: string) => {
    for (const client of pageClients.get(pageId) ?? []) client(viewersOf(pageId));
  };
  const on = (who: Map<string, Set<string>>, pageId: string, name: string) => {
    let names = who.get(pageId);
    if (!names) who.set(pageId, (names = new Set()));
    names.add(name);
    tellPage(pageId);
  };
  const gone = (who: Map<string, Set<string>>, name: string) => {
    for (const [pageId, names] of who) if (names.delete(name)) tellPage(pageId);
  };
  let ids = 0;
  let clock = Date.parse("2026-07-15T12:00:00.000Z");
  const user: SpaceAuthor = { type: "user" };
  /** A page's update writes as itself, whoever ran it. */
  const update: SpaceAuthor = { type: "schedule" };
  /** What a page reads from its project file is the file's. */
  const fromFile: SpaceAuthor = { type: "file" };
  // Each project's files on this MC, by relative path, and the spaces section a scan wrote.
  const projectFiles = new Map<string, Map<string, string>>();
  const spacesSections = new Map<string, ReadonlyArray<{ path: string; kind: string }>>();
  // Each page's versions, oldest first: what space/history.ex folds from the log.
  const versions = new Map<string, FakeVersion[]>();
  let versionSeq = 0;
  let stretch = 0;

  const now = () => new Date((clock += 1000)).toISOString();
  const nextId = (prefix: string) => `${prefix}-${(ids += 1)}`;

  const kindsOf = (spaceId: string) => {
    let kinds = content.get(spaceId);
    if (!kinds) {
      kinds = new Map([
        ["page", new Map()],
        ["block", new Map()],
        ["comment", new Map()],
        ["pageAgent", new Map()],
        ["deckAgent", new Map()],
        ["deck", new Map()],
        ["slide", new Map()],
        ["site", new Map()],
        ["deckSite", new Map()],
        ["image", new Map()],
      ]);
      content.set(spaceId, kinds);
    }
    return kinds;
  };
  const table = (spaceId: string, kind: string) => kindsOf(spaceId).get(kind)!;

  const streamRows = (stream: string): Array<readonly [string, string, Entity]> => {
    if (stream === "spaces") {
      return [
        ...[...spaces.values()].map((s) => ["space", s.id, { ...s }] as const),
        ...[...projectSpaces.values()].map((s) => ["projectSpace", s.id, { ...s }] as const),
      ];
    }
    const spaceId = stream.slice("space:".length);
    if (!spaces.has(spaceId) && !projectSpaces.has(spaceId)) return [];
    return [...kindsOf(spaceId)].flatMap(([kind, entities]) =>
      [...entities.values()].map((entity) => [kind, entity.id as string, { ...entity }] as const),
    );
  };

  const snapshot = (stream: string): EntityStreamFrame => ({
    type: "snapshot",
    part: 0,
    done: true,
    offset: seqs.get(stream) ?? 0,
    rows: streamRows(stream),
  });

  /** What a site shows of its page. */
  const siteSnapshot = (spaceId: string, entry: Entity) => ({
    title: entry.title,
    blocks: blocksOf(spaceId, entry.id).map(({ kind, text, checked, imageId }) => ({
      kind,
      text,
      checked,
      ...(imageId ? { imageId } : {}),
    })),
  });

  /** What a site shows of its deck. */
  const deckSnapshot = (spaceId: string, entry: Entity) => ({
    title: entry.title,
    slides: slidesOf(spaceId, entry.id).map(({ title, body, imageId }) => ({
      title,
      body,
      ...(imageId ? { imageId } : {}),
    })),
  });

  /** The site's own copies of the images it shows, as they are when it is published. */
  const picturesOf = (spaceId: string, shown: ReadonlyArray<{ imageId?: string }>) =>
    [...new Set(shown.flatMap(({ imageId }) => (imageId ? [imageId] : [])))].flatMap((imageId) => {
      const { mimeType } = table(spaceId, "image").get(imageId) ?? {};
      return mimeType
        ? [{ id: nextId("picture"), imageId, mimeType, width: 640, height: 480 }]
        : [];
    });

  /** Publishes a page or a deck, or brings its site up to date under the same link. */
  const publish = (kind: "site" | "deckSite", of: Entity, snapshot: Entity, input: Entity) => {
    const sites = table(input.spaceId, kind);
    const existing = [...sites.values()].find((site) => (site.pageId ?? site.deckId) === of.id);
    if (input.tailscale && mc.tailnetName === null) {
      refuse("unavailable", "Tailscale cannot publish the site.");
    }
    const address = input.tailscale
      ? `https://${mc.tailnetName}`
      : (input.baseUrl ?? mc.siteAddress);
    const id = existing?.id ?? nextId("token");
    const pictures = picturesOf(input.spaceId, snapshot.blocks ?? snapshot.slides);
    const site = {
      id,
      spaceId: input.spaceId,
      ...(kind === "site" ? { pageId: of.id } : { deckId: of.id }),
      url: `${address}/sites/${input.spaceId}/${id}`,
      localOnly: /\/\/(localhost|127\.)/.test(address),
      publishedAt: now(),
      behind: false,
      snapshot,
      pictures: pictures.length > 0 ? pictures : undefined,
    };
    commit(`space:${input.spaceId}`, [[kind, id, { s: site }]]);
    return { site: sites.get(id) };
  };
  const unpublish = (kind: "site" | "deckSite", spaceId: string, id: string) => {
    const found = [...table(spaceId, kind).values()].find(
      (site) => (site.pageId ?? site.deckId) === id,
    );
    if (found) commit(`space:${spaceId}`, [[kind, found.id, { d: true }]]);
  };

  /** A site whose page or deck left goes down; one whose page or deck changed falls behind. */
  const followSites = (spaceId: string): Change[] => {
    const follow = (kind: "site" | "deckSite", now: (site: Entity) => Entity | null) =>
      [...table(spaceId, kind).values()].flatMap((site): Change[] => {
        const snapshot = now(site);
        if (!snapshot) return [[kind, site.id, { d: true }]];
        const behind = JSON.stringify(site.snapshot) !== JSON.stringify(snapshot);
        return behind === site.behind ? [] : [[kind, site.id, { s: { behind } }]];
      });
    return [
      ...follow("site", ({ pageId }) => {
        const entry = table(spaceId, "page").get(pageId);
        return entry && isLive(spaceId, entry) ? siteSnapshot(spaceId, entry) : null;
      }),
      ...follow("deckSite", ({ deckId }) => {
        const entry = table(spaceId, "deck").get(deckId);
        return entry && entry.trashedAt === null ? deckSnapshot(spaceId, entry) : null;
      }),
    ];
  };

  /** Apply one transaction's changes and send them to the stream's watchers as one frame. */
  const commit = (stream: string, changes: ReadonlyArray<Change>) => {
    if (changes.length === 0) return;
    const spaceId = stream === "spaces" ? null : stream.slice("space:".length);
    const at = Date.now();
    const apply = ([kind, id, patch]: Change) => {
      const entities =
        spaceId !== null ? table(spaceId, kind) : kind === "projectSpace" ? projectSpaces : spaces;
      // A field set to undefined goes, as the MC's `u` names it.
      const unset = Object.keys(patch.s ?? {}).filter((field) => patch.s![field] === undefined);
      const next = { ...entities.get(id), ...patch.s };
      for (const field of unset) delete next[field];
      if (patch.d) entities.delete(id);
      else entities.set(id, next);
      const seq = (seqs.get(stream) ?? 0) + 1;
      seqs.set(stream, seq);
      return [seq, kind, id, unset.length > 0 ? { ...patch, u: unset } : patch, at] as const;
    };
    const events = changes.map(apply);
    // A site follows its page in the same transaction, as HalC2.Space.Sites does.
    if (spaceId !== null) events.push(...followSites(spaceId).map(apply));
    if (spaceId !== null) mc.lastChanges = changes;
    for (const watcher of watchers.get(stream) ?? []) {
      watcher.onFrame({ type: "events", events: events as never });
    }
  };

  // --- reads ---

  const space = (id: unknown): Entity =>
    spaces.get(String(id)) ??
    projectSpaces.get(String(id)) ??
    refuse("not_found", `There is no Space ${String(id)}.`);
  const pages = (spaceId: string) => [...table(spaceId, "page").values()];
  const page = (spaceId: string, id: unknown): Entity =>
    table(spaceId, "page").get(String(id)) ??
    refuse("not_found", `There is no page ${String(id)} in this Space.`);
  const isLive = (spaceId: string, entry: Entity): boolean => {
    let current: Entity | undefined = entry;
    const seen = new Set<string>();
    while (current) {
      if (current.trashedAt !== null) return false;
      if (current.parentPageId === null || seen.has(current.id)) return true;
      seen.add(current.id);
      current = table(spaceId, "page").get(current.parentPageId);
    }
    return true;
  };
  const livePage = (spaceId: string, id: unknown): Entity => {
    const found = page(spaceId, id);
    if (!isLive(spaceId, found)) refuse("trashed", `The page "${found.title}" is in the trash.`);
    return found;
  };
  const blocksOf = (spaceId: string, pageId: string) =>
    [...table(spaceId, "block").values()]
      .filter((block) => block.pageId === pageId)
      .sort((a, b) => (a.order < b.order ? -1 : a.order > b.order ? 1 : 0));
  const block = (spaceId: string, id: unknown): Entity =>
    table(spaceId, "block").get(String(id)) ??
    refuse("not_found", `There is no block ${String(id)} in this Space.`);
  /** A block on a page that is not in the trash. */
  const liveBlock = (spaceId: string, id: unknown) => {
    const found = block(spaceId, id);
    livePage(spaceId, found.pageId);
    return found;
  };
  const image = (spaceId: string, id: unknown): Entity =>
    table(spaceId, "image").get(String(id)) ??
    refuse("not_found", `There is no image ${String(id)} in this Space.`);
  const descendants = (spaceId: string, id: string): string[] => {
    const children = pages(spaceId)
      .filter((entry) => entry.parentPageId === id)
      .map((entry) => entry.id as string);
    return [...children, ...children.flatMap((child) => descendants(spaceId, child))];
  };

  const deck = (spaceId: string, id: unknown): Entity =>
    table(spaceId, "deck").get(String(id)) ??
    refuse("not_found", `There is no deck ${String(id)} in this Space.`);
  const liveDeck = (spaceId: string, id: unknown): Entity => {
    const found = deck(spaceId, id);
    if (found.trashedAt !== null) refuse("trashed", `The deck "${found.title}" is in the trash.`);
    return found;
  };
  const slidesOf = (spaceId: string, deckId: string) =>
    [...table(spaceId, "slide").values()]
      .filter((slide) => slide.deckId === deckId)
      .sort((a, b) => (a.order < b.order ? -1 : a.order > b.order ? 1 : 0));
  /** A slide of a deck that is not in the trash. */
  const liveSlide = (spaceId: string, id: unknown): Entity => {
    const found =
      table(spaceId, "slide").get(String(id)) ??
      refuse("not_found", `There is no slide ${String(id)} in this Space.`);
    liveDeck(spaceId, found.deckId);
    return found;
  };
  /** HalC2.Space.Decks' sections: a slide for each heading, what comes before under the title. */
  const sections = (spaceId: string, entry: Entity) => {
    const line = (block: Entity): string => {
      if (block.kind === "checklist") return `${block.checked ? "- [x] " : "- [ ] "}${block.text}`;
      if (block.kind === "callout") return `> ${block.text}`;
      if (block.kind === "subpage_link") {
        return table(spaceId, "page").get(block.linkedPageId)?.title ?? block.text;
      }
      return block.text;
    };
    const blocks = blocksOf(spaceId, entry.id);
    const first = blocks.findIndex((block) => block.kind === "heading");
    const lead = first < 0 ? blocks : blocks.slice(0, first);
    const out: Array<{ title: string; lines: string[] }> =
      lead.length > 0 || first < 0 ? [{ title: entry.title, lines: lead.map(line) }] : [];
    for (const block of first < 0 ? [] : blocks.slice(first)) {
      if (block.kind === "heading") out.push({ title: block.text, lines: [] });
      else out.at(-1)!.lines.push(line(block));
    }
    return out.map((section) => ({ title: section.title, body: section.lines.join("\n") }));
  };
  /** A new deck and its slides, in one transaction. */
  const newDeck = (spaceId: string, title: string, specs: Entity[], by: Entity) => {
    const at = now();
    const entry = {
      id: nextId("deck"),
      spaceId,
      title,
      trashedAt: null,
      createdAt: at,
      updatedAt: at,
    };
    let previous: string | null = null;
    const changes: Change[] = [["deck", entry.id, { s: entry }]];
    for (const spec of specs) {
      const order = orderBetween(previous, null);
      previous = order;
      const slide = {
        id: nextId("slide"),
        deckId: entry.id,
        ...spec,
        order,
        createdAt: at,
        updatedAt: at,
        createdBy: by,
        updatedBy: by,
      };
      changes.push(["slide", slide.id, { s: slide }]);
    }
    commit(`space:${spaceId}`, changes);
    return { deck: entry };
  };

  const name = (value: unknown, what: string) => {
    const text = typeof value === "string" ? value.trim() : "";
    return text === "" ? refuse("invalid", what) : text;
  };

  /** Where a slide goes: after `after`, first for null, last when undefined. */
  const slideOrderAt = (
    spaceId: string,
    deckId: string,
    after: unknown,
    moving?: string,
  ): string => {
    const slides = slidesOf(spaceId, deckId).filter((entry) => entry.id !== moving);
    if (after === undefined) return orderBetween(slides.at(-1)?.order ?? null, null);
    if (after === null) return orderBetween(null, slides[0]?.order ?? null);
    if (after === moving) refuse("invalid", "A slide cannot go after itself.");
    const index = slides.findIndex((entry) => entry.id === after);
    if (index < 0) refuse("not_found", `There is no slide ${String(after)} in this deck.`);
    return orderBetween(slides[index]!.order, slides[index + 1]?.order ?? null);
  };

  /** Where a block goes: after `after`, first for null, last when undefined. */
  const orderAt = (spaceId: string, pageId: string, after: unknown, moving?: string): string => {
    const blocks = blocksOf(spaceId, pageId).filter((entry) => entry.id !== moving);
    if (after === undefined) return orderBetween(blocks.at(-1)?.order ?? null, null);
    if (after === null) return orderBetween(null, blocks[0]?.order ?? null);
    if (after === moving) refuse("invalid", "A block cannot go after itself.");
    const index = blocks.findIndex((entry) => entry.id === after);
    if (index < 0) refuse("not_found", `There is no block ${String(after)} on this page.`);
    return orderBetween(blocks[index]!.order, blocks[index + 1]?.order ?? null);
  };

  // --- a page's history ---

  /** A page's title and blocks, as a version holds them. */
  const pageContent = (spaceId: string, entry: Entity) => ({
    title: entry.title as string,
    blocks: blocksOf(spaceId, entry.id).map((block) => ({ ...block })),
  });
  /** What makes two versions differ: not who wrote a block, nor when. */
  const sameContent = (a: ReturnType<typeof pageContent>, b: ReturnType<typeof pageContent>) => {
    const authorship = new Set(["updatedBy", "updatedAt", "createdBy", "createdAt"]);
    const words = ({ title, blocks }: ReturnType<typeof pageContent>) =>
      JSON.stringify([title, blocks], (key, value) => (authorship.has(key) ? undefined : value));
    return words(a) === words(b);
  };
  const addVersion = (
    list: FakeVersion[],
    content: ReturnType<typeof pageContent>,
    author: SpaceAuthor,
    restoredFromAt: string | null,
  ) => {
    list.push({
      version: (versionSeq += 1),
      at: now(),
      author,
      restoredFromAt,
      stretch,
      ...content,
    });
  };
  /** After a write: it grows the newest version of each page it changed, or starts another. */
  const noteVersions = (spaceId: string, by: SpaceAuthor) => {
    for (const entry of pages(spaceId)) {
      const list = versions.get(entry.id) ?? [];
      versions.set(entry.id, list);
      const content = pageContent(spaceId, entry);
      const last = list.at(-1);
      if (last && sameContent(last, content)) continue;
      const sameRun =
        last &&
        last.restoredFromAt === null &&
        last.stretch === stretch &&
        JSON.stringify(last.author) === JSON.stringify(by);
      if (sameRun) {
        Object.assign(last, content, { at: now() });
      } else addVersion(list, content, by, null);
    }
  };
  const versionsOf = (input: Entity) => versions.get(page(input.spaceId, input.pageId).id) ?? [];
  const versionOf = (input: Entity) =>
    versionsOf(input).find((entry) => entry.version === input.version) ??
    refuse("not_found", `There is no version ${String(input.version)} of this page.`);

  // --- a page's update ---

  const updatedPage = (spaceId: string, pageId: string) => {
    const found = livePage(spaceId, pageId);
    if (!found.schedule) refuse("not_found", "This page has no update.");
    return found;
  };

  const generatedOf = (spaceId: string, pageId: string) =>
    [...table(spaceId, "block").values()].find(
      (block) => block.pageId === pageId && block.kind === "generated",
    );

  // `schedule` arrives whole, as the MC's does.
  const showUpdate = (spaceId: string, pageId: string, fields: Entity) => {
    const schedule = { ...table(spaceId, "page").get(pageId)?.schedule, ...fields };
    commit(`space:${spaceId}`, [["page", pageId, { s: { schedule } }]]);
  };

  // --- writes ---

  const newPage = (spaceId: string, title: unknown, parent: unknown, extra: Entity = {}) => {
    const parentPageId = parent ?? null;
    if (parentPageId !== null) livePage(spaceId, parentPageId);
    const at = now();
    const entry = {
      id: nextId("page"),
      spaceId,
      title: name(title, "A page needs a title."),
      parentPageId,
      sourceThreadId: null,
      trashedAt: null,
      createdAt: at,
      updatedAt: at,
      ...extra,
    };
    return { entry, change: ["page", entry.id, { s: entry }] as Change };
  };

  const extras = (spec: Entity): Entity => {
    const code = spec.kind === "code";
    const item = ["bullet", "numbered", "checklist"].includes(spec.kind);
    const kept: Array<[string, boolean]> = [
      ["language", code],
      ["fence", code],
      ["info", code],
      ["depth", item && spec.depth !== 0],
      ["indent", item],
      ["marker", ["bullet", "numbered", "divider", "callout", "details"].includes(spec.kind)],
      ["start", spec.kind === "numbered" && spec.start !== 1],
      ["alert", spec.kind === "callout"],
      ["label", spec.kind === "footnote"],
    ];
    return Object.fromEntries(
      kept
        .filter(([field, keep]) => keep && spec[field] != null)
        .map(([field]) => [field, spec[field]]),
    );
  };

  const newBlock = (
    spaceId: string,
    pageId: string,
    spec: Entity,
    order: string,
    by: SpaceAuthor,
  ) => {
    const kinds = [
      "paragraph",
      "heading",
      "checklist",
      "bullet",
      "numbered",
      "callout",
      "divider",
      "subpage_link",
      "image",
      "raw",
      "table",
      "code",
      "footnote",
      "details",
      "details_end",
    ];
    if (!kinds.includes(spec.kind)) refuse("invalid", `A block is one of ${kinds.join(", ")}.`);
    const level = spec.kind === "heading" ? spec.level : undefined;
    if (level !== undefined && !(Number.isInteger(level) && level >= 1 && level <= 6)) {
      refuse("invalid", "A heading's level is 1 to 6.");
    }
    if (spec.kind === "subpage_link" && !table(spaceId, "page").get(spec.linkedPageId)) {
      refuse("invalid", "A subpage link needs a page of this Space.");
    }
    const url = spec.kind === "image" && typeof spec.url === "string" ? spec.url : undefined;
    const placed = spec.kind === "image" && url === undefined ? image(spaceId, spec.imageId) : null;
    if (placed && placed.trashedAt !== null) {
      refuse("trashed", `The image "${placed.name}" is in the trash.`);
    }
    const at = now();
    const entry = {
      id: nextId("block"),
      pageId,
      kind: spec.kind,
      text: spec.text || placed?.name || "",
      checked: spec.kind === "checklist" && spec.checked === true,
      linkedPageId: spec.kind === "subpage_link" ? spec.linkedPageId : null,
      ...(placed ? { imageId: placed.id } : {}),
      ...(url !== undefined ? { url } : {}),
      ...(level !== undefined ? { level } : {}),
      // The fields only some kinds keep, as the MC's `with_extras` keeps them.
      ...extras(spec),
      ...(spec.kind === "table"
        ? { table: readTable(spec.text) ?? refuse("invalid", "A table's text is a table.") }
        : {}),
      revision: 1,
      order,
      createdBy: by,
      updatedBy: by,
      createdAt: at,
      updatedAt: at,
    };
    return entry;
  };

  const newImage = (spaceId: string, spec: Entity, by: SpaceAuthor) => {
    const at = now();
    const entry = {
      id: nextId("image"),
      spaceId,
      width: 1,
      height: 1,
      prompt: null,
      generatedBy: null,
      trashedAt: null,
      createdBy: by,
      createdAt: at,
      updatedAt: at,
      ...spec,
    };
    commit(`space:${spaceId}`, [["image", entry.id, { s: entry }]]);
    return { image: entry };
  };

  const importPage = (
    spaceId: string,
    markdown: string,
    title: string | undefined,
    parent: unknown,
    extra: Entity,
    by: SpaceAuthor,
  ) => {
    space(spaceId);
    const parsed = parseMarkdown(markdown);
    const { entry, change } = newPage(spaceId, title ?? parsed.title ?? "Untitled", parent, extra);
    const changes: Change[] = [change];
    let previous: string | null = null;
    for (const spec of parsed.blocks) {
      const order = orderBetween(previous, null);
      previous = order;
      const added = newBlock(spaceId, entry.id, spec, order, by);
      changes.push(["block", added.id, { s: added }]);
    }
    commit(`space:${spaceId}`, changes);
    return { page: entry };
  };

  const newSpace = (spaceName: string) => {
    const at = now();
    return { id: nextId("space"), name: spaceName, createdAt: at, updatedAt: at };
  };

  /** The project's Space, made the first time one of its files is opened, as the MC does. */
  const projectSpaceOf = (projectId: string): string => {
    const found = [...projectSpaces.values()].find((entry) => entry.projectId === projectId);
    if (found) return found.id as string;
    const entry = { ...newSpace(projectId), projectId };
    commit("spaces", [["projectSpace", entry.id, { s: entry }]]);
    return entry.id;
  };

  // Whoever looks first, by listing or by making a Space, finds Personal there.
  const seeded = (): Change[] => {
    if (spaces.size > 0) return [];
    const personal = newSpace("Personal");
    return [["space", personal.id, { s: personal }]];
  };

  /** Ends the agent of a page or a deck; like the MC, edited says whether its thread wrote to it. */
  const endAgent = (
    kind: "pageAgent" | "deckAgent",
    spaceId: string,
    id: string,
    status: string,
    error: string | null,
  ) => {
    const { threadId } = table(spaceId, kind).get(id)!;
    const parts = kind === "pageAgent" ? blocksOf(spaceId, id) : slidesOf(spaceId, id);
    const edited = parts.some((entry) =>
      [entry.createdBy, entry.updatedBy].some((by) => by?.threadId === threadId),
    );
    commit(`space:${spaceId}`, [[kind, id, { s: { status, edited, error, endedAt: now() } }]]);
    return { agent: table(spaceId, kind).get(id) };
  };

  const hashOf = (text: string) => {
    let hash = 0;
    for (const char of text) hash = (hash * 31 + char.charCodeAt(0)) >>> 0;
    return hash.toString(16);
  };
  const filesOf = (projectId: unknown): Map<string, string> =>
    projectFiles.get(String(projectId)) ??
    (options.hasProject?.(String(projectId)) ? new Map() : undefined) ??
    refuse("notFound", `There is no project ${String(projectId)} on this MC.`);
  const globRegExp = (glob: string) =>
    new RegExp(
      `^${glob
        .split("**/")
        .map((part) =>
          part
            .split("*")
            .map((text) => text.replace(/[.+?^${}()|[\]\\]/g, "\\$&"))
            .join("[^/]*"),
        )
        .join("(?:.*/)?")}$`,
    );
  /** What a file opens as, by the first entry it matches; without a section Markdown is a page. */
  const spaceFileKind = (projectId: string, path: string): string | null => {
    const section = spacesSections.get(projectId);
    if (section) return section.find((entry) => globRegExp(entry.path).test(path))?.kind ?? null;
    return path.toLowerCase().endsWith(".md") ? "page" : null;
  };
  const isSpaceFile = (projectId: string, path: string) =>
    spaceFileKind(projectId, path) === "page";
  /** HalC2.Space.Slides, for plain files: a slide between each `---`, titled by its heading. */
  const slidesIn = (text: string) =>
    text.split(/^---$/m).map((part) => {
      const lines = part.trim().split("\n");
      const heading = /^#+ (.*)$/.exec(lines[0]!);
      return {
        title: heading?.[1] ?? "",
        body: (heading ? lines.slice(1) : lines).join("\n").trim(),
      };
    });
  const entityOfFile = (kind: string, projectId: string, path: string) =>
    all(kind).find((entry) => entry.file?.projectId === projectId && entry.file.path === path);
  const fileIndicator = (projectId: string, path: string, text: string) => ({
    projectId,
    path,
    hash: hashOf(text),
    size: text.length,
    missing: false,
    conflictAt: null,
  });
  const pageOfFile = (projectId: string, path: string) =>
    all("page").find((entry) => entry.file?.projectId === projectId && entry.file.path === path);
  /** The page reads as the file says now: its blocks, and its title when the file has one. */
  const readFile = (spaceId: string, entry: Entity, text: string, file: Entity) => {
    const parsed = parseMarkdown(text);
    const changes: Change[] = blocksOf(spaceId, entry.id).map(
      (block) => ["block", block.id, { d: true }] as Change,
    );
    let previous: string | null = null;
    for (const spec of parsed.blocks) {
      const order = orderBetween(previous, null);
      previous = order;
      const added = newBlock(spaceId, entry.id, spec, order, fromFile);
      changes.push(["block", added.id, { s: added }]);
    }
    changes.push([
      "page",
      entry.id,
      { s: { title: parsed.title ?? entry.title, file, updatedAt: now() } },
    ]);
    commit(`space:${spaceId}`, changes);
  };

  let refusingAsk = false;
  const asks: Entity[] = [];
  let ignoringStops = false;
  let stops = 0;
  const isRunning = (agent: Entity | undefined) => agent !== undefined && agent.endedAt === null;
  const nameOf = (kind: string) => (kind === "pageAgent" ? "page" : "deck");

  /** Asks an agent on a page or a deck, writing `also` with it, or refuses and writes nothing. */
  const askOn = (
    kind: "pageAgent" | "deckAgent",
    input: Entity,
    id: string,
    fields: Entity,
    also: Change[] = [],
  ) => {
    const working = `An agent is already working on this ${nameOf(kind)}.`;
    if (refusingAsk) {
      refusingAsk = false;
      refuse("invalid", working);
    }
    const request = String(input.request)
      .replace(/^@agent\b/i, "")
      .trim();
    if (request === "") refuse("invalid", "Say what the agent should do.");
    if (isRunning(table(input.spaceId, kind).get(id))) refuse("invalid", working);
    const agent = {
      id,
      ...fields,
      threadId: options.agentThreadId(),
      request,
      status: "running",
      edited: false,
      error: null,
      startedAt: now(),
      endedAt: null,
    };
    commit(`space:${input.spaceId}`, [...also, [kind, id, { s: agent }]]);
    asks.push(structuredClone(input));
    return { agent: table(input.spaceId, kind).get(id) };
  };

  /** Whether `ask`, the thread a client says it saw working or done there, is another by now. */
  const isOver = (agent: Entity | undefined, ask: unknown) =>
    ask !== undefined && agent?.threadId !== ask;
  const stopOn = (kind: "pageAgent" | "deckAgent", { spaceId, threadId }: Entity, id: string) => {
    if (isOver(table(spaceId, kind).get(id), threadId)) {
      refuse("invalid", "That agent's work was already over. Nothing was changed.");
    }
    if (!isRunning(table(spaceId, kind).get(id))) {
      refuse("invalid", `No agent is working on this ${nameOf(kind)}.`);
    }
    stops += 1;
    if (!ignoringStops) return endAgent(kind, spaceId, id, "stopped", null);
    commit(`space:${spaceId}`, [[kind, id, { s: { status: "stopping" } }]]);
    return { agent: table(spaceId, kind).get(id) };
  };

  const dismissOn = (
    kind: "pageAgent" | "deckAgent",
    { spaceId, threadId }: Entity,
    id: string,
  ) => {
    if (isOver(table(spaceId, kind).get(id), threadId)) {
      refuse("invalid", "Another agent was asked here since. Nothing was changed.");
    }
    if (isRunning(table(spaceId, kind).get(id))) {
      refuse("invalid", `The agent is still working on this ${nameOf(kind)}.`);
    }
    commit(`space:${spaceId}`, [[kind, id, { d: true }]]);
  };

  const methods: Record<string, (input: Entity, by: SpaceAuthor) => unknown> = {
    "space.page.askAgent": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      // Asked of the page, it answers no comment: the one its last agent answered goes.
      return askOn("pageAgent", input, found.id, { pageId: found.id, commentId: undefined });
    },
    "space.deck.askAgent": (input) => {
      const found = liveDeck(input.spaceId, input.deckId);
      return askOn("deckAgent", input, found.id, { deckId: found.id });
    },
    "space.deck.stopAgent": (input) => stopOn("deckAgent", input, input.deckId),
    "space.deck.dismissAgent": (input) => {
      dismissOn("deckAgent", input, input.deckId);
      return { deckId: input.deckId };
    },
    "space.page.agentTarget": () => ({ projectId: options.agentProjectId?.() ?? null }),
    "space.page.stopAgent": (input) => stopOn("pageAgent", input, input.pageId),
    "space.page.dismissAgent": (input) => {
      dismissOn("pageAgent", input, input.pageId);
      return { pageId: input.pageId };
    },
    "space.files.list": (input) => {
      const files = filesOf(input.projectId);
      return {
        config: spacesSections.has(input.projectId) ? "project" : "default",
        files: [...files.keys()]
          .filter((path) => isSpaceFile(input.projectId, path))
          .sort()
          .map((relativePath) => {
            const entry = pageOfFile(input.projectId, relativePath);
            return {
              relativePath,
              kind: "page",
              page: entry ? { spaceId: entry.spaceId, pageId: entry.id, title: entry.title } : null,
            };
          }),
        ...Object.fromEntries(
          ["deck", "image"].map((kind) => [
            `${kind}s`,
            [...files.keys()]
              .filter((path) => spaceFileKind(input.projectId, path) === kind)
              .sort()
              .map((relativePath) => {
                const entry = entityOfFile(kind, input.projectId, relativePath);
                const { spaceId, id, title, name: called } = entry ?? {};
                const opened =
                  kind === "deck"
                    ? { spaceId, deckId: id, title }
                    : { spaceId, imageId: id, name: called };
                return { relativePath, missing: false, [kind]: entry ? opened : null };
              }),
          ]),
        ),
        missing: all("page")
          .filter(
            (entry) =>
              entry.file?.projectId === input.projectId &&
              entry.trashedAt === null &&
              !files.has(entry.file.path),
          )
          .map((entry) => ({
            relativePath: entry.file.path,
            kind: "page",
            page: { spaceId: entry.spaceId, pageId: entry.id, title: entry.title },
          })),
        spaceId:
          [...projectSpaces.values()].find((entry) => entry.projectId === input.projectId)?.id ??
          null,
      };
    },
    "space.files.scan": (input) => {
      const markdown = [...filesOf(input.projectId).keys()].filter((path) =>
        path.toLowerCase().endsWith(".md"),
      );
      if (markdown.length === 0) return { status: "empty", entries: [] };
      const folders = [...new Set(markdown.map((path) => path.split("/").slice(0, -1).join("/")))];
      const entries = folders
        .sort()
        .map((folder) => ({ path: folder === "" ? "*.md" : `${folder}/*.md`, kind: "page" }));
      const written = spacesSections.get(input.projectId);
      if (written && JSON.stringify(written) === JSON.stringify(entries)) {
        return { status: "current", entries };
      }
      spacesSections.set(input.projectId, entries);
      return { status: "written", entries };
    },
    // An image beside a page's file: only an image of the project, the same words for all else.
    "assets.createUrl": ({ resource }) => {
      if (resource._tag === "space-image") {
        const kept = image(resource.spaceId, resource.imageId);
        return { relativeUrl: `/api/assets/signed/${kept.name}` };
      }
      const page = table(resource.spaceId, "page").get(resource.pageId);
      const folder = page?.file?.path.split("/").slice(0, -1) ?? [];
      const path: string[] = [];
      for (const part of [...folder, ...String(resource.url).split("/")]) {
        if (part === "..") path.pop();
        else if (part !== ".") path.push(part);
      }
      const found = page?.file && filesOf(page.file.projectId).has(path.join("/"));
      if (!found || !/\.(png|jpe?g|gif|webp)$/i.test(path.at(-1)!)) {
        throw new FakeSpaceRefusal(
          "AssetWorkspaceAssetNotFoundError",
          "",
          "There is no image to show there.",
        );
      }
      return { relativeUrl: `/api/assets/signed/${path.join("/")}`, expiresAt: 0 };
    },
    "space.page.openFile": (input) => {
      const files = filesOf(input.projectId);
      const path = String(input.relativePath);
      if (path.startsWith("/") || path.split("/").includes("..")) {
        refuse("invalid", `${path} is outside the project.`);
      }
      if (!isSpaceFile(input.projectId, path)) {
        refuse("notSpaceFile", `${path} is not Space content of this project.`);
      }
      const text = files.get(path) ?? refuse("notFound", `There is no file ${path}.`);
      const existing = pageOfFile(input.projectId, path);
      if (existing) return { spaceId: existing.spaceId, page: existing, created: false };
      const spaceId = projectSpaceOf(input.projectId);
      const { page: entry } = importPage(
        spaceId,
        text,
        undefined,
        null,
        { file: fileIndicator(input.projectId, path, text) },
        fromFile,
      );
      return { spaceId, page: entry, created: true };
    },
    "space.files.open": (input, by) => {
      const { projectId, relativePath: path } = input;
      const kind = spaceFileKind(projectId, path);
      if (kind === "page")
        return { kind, ...(methods["space.page.openFile"]!(input, by) as object) };
      if (kind === null) refuse("notSpaceFile", `${path} is not Space content of this project.`);
      const text = filesOf(projectId).get(path) ?? refuse("notFound", `There is no file ${path}.`);
      const found = entityOfFile(kind!, projectId, path);
      if (found) return { spaceId: found.spaceId, kind, [kind!]: found, created: false };
      const spaceId = projectSpaceOf(projectId);
      const file = fileIndicator(projectId, path, text);
      if (kind === "image") {
        const spec = { name: path.split("/").at(-1), mimeType: "image/png", sizeBytes: 8, file };
        return { spaceId, kind, created: true, ...newImage(spaceId, spec, fromFile) };
      }
      const slides = slidesIn(text);
      const { deck: made } = newDeck(spaceId, slides[0]!.title, slides, fromFile);
      commit(`space:${spaceId}`, [["deck", made.id, { s: { file } }]]);
      return { spaceId, kind, created: true, deck: table(spaceId, "deck").get(made.id) };
    },
    "space.page.syncFile": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      const file = found.file ?? refuse("invalid", "This page is not a project file.");
      const text = projectFiles.get(file.projectId)?.get(file.path);
      if (text === undefined) {
        if (!file.missing) {
          commit(`space:${input.spaceId}`, [
            ["page", found.id, { s: { file: { ...file, missing: true } } }],
          ]);
        }
      } else if (file.missing || hashOf(text) !== file.hash) {
        readFile(input.spaceId, found, text, {
          ...fileIndicator(file.projectId, file.path, text),
          conflictAt: file.conflictAt,
        });
      }
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.list": () => {
      commit("spaces", seeded());
      return { spaces: [...spaces.values()] };
    },
    "space.create": (input) => {
      const entry = newSpace(name(input.name, "A Space needs a name."));
      commit("spaces", [...seeded(), ["space", entry.id, { s: entry }]]);
      return { space: entry };
    },
    "space.rename": (input) => {
      space(input.spaceId);
      const patch = { name: name(input.name, "A Space needs a name."), updatedAt: now() };
      commit("spaces", [["space", input.spaceId, { s: patch }]]);
      return { space: spaces.get(input.spaceId) };
    },
    "space.delete": (input) => {
      space(input.spaceId);
      if (
        pages(input.spaceId).length > 0 ||
        table(input.spaceId, "deck").size > 0 ||
        table(input.spaceId, "image").size > 0
      ) {
        refuse("not_empty", "Empty the Space, trash included, before deleting it.");
      }
      commit("spaces", [["space", input.spaceId, { d: true }]]);
      content.delete(input.spaceId);
      return { spaceId: input.spaceId };
    },
    "space.page.create": (input) => {
      space(input.spaceId);
      const { entry, change } = newPage(input.spaceId, input.title, input.parentPageId);
      commit(`space:${input.spaceId}`, [change]);
      return { page: entry };
    },
    "space.page.copy": (input, by) => {
      const found = livePage(input.spaceId, input.pageId);
      space(input.toSpaceId);
      const { entry, change } = newPage(input.toSpaceId, found.title, null);
      const blocks = blocksOf(input.spaceId, found.id).map((block): Change => {
        const copy = newBlock(input.toSpaceId, entry.id, block, block.order, by);
        return ["block", copy.id, { s: copy }];
      });
      commit(`space:${input.toSpaceId}`, [change, ...blocks]);
      return { page: entry };
    },
    "space.page.rename": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      const patch = { title: name(input.title, "A page needs a title."), updatedAt: now() };
      commit(`space:${input.spaceId}`, [["page", found.id, { s: patch }]]);
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.move": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      const parent = input.parentPageId ?? null;
      if (parent !== null) {
        livePage(input.spaceId, parent);
        if (parent === found.id || descendants(input.spaceId, found.id).includes(parent)) {
          refuse("cycle", "A page cannot move inside itself.");
        }
      }
      commit(`space:${input.spaceId}`, [
        ["page", found.id, { s: { parentPageId: parent, updatedAt: now() } }],
      ]);
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.trash": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      commit(`space:${input.spaceId}`, [["page", found.id, { s: { trashedAt: now() } }]]);
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.restore": (input) => {
      const found = page(input.spaceId, input.pageId);
      if (found.trashedAt === null) {
        refuse("invalid", `The page "${found.title}" is not in the trash.`);
      }
      const parent = found.parentPageId && table(input.spaceId, "page").get(found.parentPageId);
      const keep = parent && isLive(input.spaceId, parent);
      commit(`space:${input.spaceId}`, [
        [
          "page",
          found.id,
          { s: { trashedAt: null, parentPageId: keep ? parent.id : null, updatedAt: now() } },
        ],
      ]);
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.delete": (input) => {
      const found = page(input.spaceId, input.pageId);
      if (found.trashedAt === null) {
        refuse(
          "invalid",
          `Only a page in the trash can be deleted; move "${found.title}" there first.`,
        );
      }
      const gone = new Set([found.id as string, ...descendants(input.spaceId, found.id)]);
      const goneBlocks = new Set(
        [...table(input.spaceId, "block").values()]
          .filter((entry) => gone.has(entry.pageId) || gone.has(entry.linkedPageId))
          .map((entry) => entry.id as string),
      );
      const comments = [...table(input.spaceId, "comment").values()].filter(
        (entry) => gone.has(entry.pageId) || goneBlocks.has(entry.blockId),
      );
      commit(`space:${input.spaceId}`, [
        ...[...gone].map((id) => ["page", id, { d: true }] as Change),
        ...[...goneBlocks].map((id) => ["block", id, { d: true }] as Change),
        ...comments.map((entry) => ["comment", entry.id, { d: true }] as Change),
      ]);
      return { deletedPageIds: [...gone] };
    },
    "space.presence.update": (input) => {
      if (!pageClients.get(input.pageId)?.size) {
        refuse("invalid", "This client does not have that page open.");
      }
      return {};
    },
    "space.page.publish": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      return publish("site", found, siteSnapshot(input.spaceId, found), input);
    },
    "space.page.unpublish": (input) => {
      const found = page(input.spaceId, input.pageId);
      unpublish("site", input.spaceId, found.id);
      return { pageId: found.id };
    },
    "space.deck.publish": (input) => {
      const found = liveDeck(input.spaceId, input.deckId);
      return publish("deckSite", found, deckSnapshot(input.spaceId, found), input);
    },
    "space.deck.unpublish": (input) => {
      const found = deck(input.spaceId, input.deckId);
      unpublish("deckSite", input.spaceId, found.id);
      return { deckId: found.id };
    },
    "space.page.exportMarkdown": (input) => {
      const found = page(input.spaceId, input.pageId);
      const titleOf = (id: string) => table(input.spaceId, "page").get(id)?.title ?? null;
      return { markdown: exportMarkdown(found, blocksOf(input.spaceId, found.id), titleOf) };
    },
    "space.page.importMarkdown": (input, by) => {
      if (typeof input.markdown !== "string") refuse("invalid", "markdown is a string.");
      return importPage(input.spaceId, input.markdown, input.title, input.parentPageId, {}, by);
    },
    "space.page.createFromThread": (input) => {
      space(input.spaceId);
      const cwd = options.cwdOf(input.threadId);
      if (cwd === null) {
        refuse(
          "not_found",
          `There is no thread ${input.threadId} with a project folder on this MC.`,
        );
      }
      mc.summaries.push({ threadId: input.threadId, cwd });
      const generation = mc.generation;
      if (generation.kind !== "available") {
        throw new FakeSpaceRefusal("SpaceTextGenerationError", generation.kind, generation.message);
      }
      const agent: SpaceAuthor = { type: "agent", threadId: input.threadId };
      return importPage(
        input.spaceId,
        generation.markdown,
        generation.title.trim() === "" ? undefined : generation.title,
        input.parentPageId,
        { sourceThreadId: input.threadId },
        agent,
      );
    },
    "space.page.history": (input) => {
      const newestFirst = versionsOf(input).toReversed();
      const from =
        input.before === undefined
          ? newestFirst
          : newestFirst.filter((entry) => entry.version < input.before);
      const stretchOf = from.slice(0, input.limit ?? 30);
      return {
        versions: stretchOf.map(({ version, at, author, restoredFromAt }) => ({
          version,
          at,
          author,
          threadTitle: author.type === "agent" ? options.titleOf(author.threadId) : null,
          restoredFromAt,
        })),
        nextBefore: from.length > stretchOf.length ? stretchOf.at(-1)!.version : null,
      };
    },
    "space.page.version": (input) => {
      const { version, at, title, blocks } = versionOf(input);
      return { version, at, title, blocks };
    },
    "space.page.restoreVersion": (input, by) => {
      const found = livePage(input.spaceId, input.pageId);
      const source = versionOf(input);
      const at = now();
      // HalC2.Space.History.restore/5 never writes a generated part: the page's stays as it
      // is, a page that updates itself takes none of a version's, and any other gets it
      // back as the block it reads as.
      const held = blocksOf(input.spaceId, found.id).filter((block) => block.kind !== "generated");
      const wanted = source.blocks.flatMap((entry) =>
        entry.kind !== "generated"
          ? [entry]
          : found.schedule
            ? []
            : [{ ...entry, kind: "paragraph" }],
      );
      const changes: Change[] = [
        ...(found.title === source.title
          ? []
          : [["page", found.id, { s: { title: source.title, updatedAt: at } }] as Change]),
        ...held
          .filter((block) => !wanted.some((entry) => entry.id === block.id))
          .map((block) => ["block", block.id, { d: true }] as Change),
        ...wanted
          .filter((entry) => {
            const block = held.find((candidate) => candidate.id === entry.id);
            return (
              !block || !sameContent({ title: "", blocks: [block] }, { title: "", blocks: [entry] })
            );
          })
          .map(
            (entry) =>
              ["block", entry.id, { s: { ...entry, updatedBy: by, updatedAt: at } }] as Change,
          ),
      ];
      if (changes.length > 0) {
        commit(`space:${input.spaceId}`, changes);
        addVersion(
          versionsOf(input),
          pageContent(input.spaceId, table(input.spaceId, "page").get(found.id)!),
          by,
          source.at,
        );
      }
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    // A page's update (lib/hal_c2/space/schedule.ex). The fake has no clock to wait on,
    // so a run ends within its `runNow`.
    "space.page.schedule.set": (input) => {
      const found = livePage(input.spaceId, input.pageId);
      const instruction = name(input.instruction, "A page's update needs an instruction.");
      showUpdate(input.spaceId, found.id, {
        instruction,
        cadence: input.cadence,
        enabled: found.schedule?.enabled ?? true,
        nextRunAt: new Date(clock + 3_600_000).toISOString(),
        lastRunStatus: found.schedule?.lastRunStatus ?? "never",
      });
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.schedule.setEnabled": (input) => {
      const found = updatedPage(input.spaceId, input.pageId);
      showUpdate(input.spaceId, found.id, {
        enabled: input.enabled === true,
        nextRunAt: input.enabled === true ? new Date(clock + 3_600_000).toISOString() : null,
      });
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.schedule.runNow": (input) => {
      const found = updatedPage(input.spaceId, input.pageId);
      const generation = mc.generation;
      const at = now();
      if (generation.kind !== "available") {
        showUpdate(input.spaceId, found.id, {
          lastRunAt: at,
          lastRunStatus: "failed",
          lastRunError:
            generation.kind === "failed" ? "the model is overloaded" : generation.message,
        });
        return { page: table(input.spaceId, "page").get(found.id) };
      }
      const held = generatedOf(input.spaceId, found.id);
      const part: Entity = held
        ? { ...held, text: generation.markdown, updatedBy: update, updatedAt: at }
        : {
            ...newBlock(
              input.spaceId,
              found.id,
              { kind: "paragraph", text: generation.markdown },
              orderAt(input.spaceId, found.id, undefined),
              update,
            ),
            kind: "generated",
          };
      commit(`space:${input.spaceId}`, [
        ["block", part.id, { s: part }],
        ["page", found.id, { s: { writtenAt: at } }],
      ]);
      showUpdate(input.spaceId, found.id, {
        lastRunAt: at,
        lastRunStatus: "succeeded",
        lastRunError: null,
      });
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.page.schedule.remove": (input) => {
      const found = updatedPage(input.spaceId, input.pageId);
      const held = generatedOf(input.spaceId, found.id);
      commit(`space:${input.spaceId}`, [
        ...(held ? ([["block", held.id, { s: { kind: "paragraph" } }]] satisfies Change[]) : []),
        ["page", found.id, { s: { schedule: null, writtenAt: null } }],
      ]);
      return { page: table(input.spaceId, "page").get(found.id) };
    },
    "space.block.insert": (input, by) => {
      const target = livePage(input.spaceId, input.pageId);
      const order = orderAt(input.spaceId, target.id, input.afterBlockId);
      const added = newBlock(input.spaceId, target.id, input, order, by);
      commit(`space:${input.spaceId}`, [["block", added.id, { s: added }]]);
      return { block: added };
    },
    // HalC2.Space.Visualize's refusals, and the chart stored whole, in place or as a new block.
    "space.block.visualize": (input, by) => {
      const target = livePage(input.spaceId, input.pageId);
      const words = String(input.request).replace(/^\/visualize\s*/, "");
      const refuseChart = (reason: string, why: string): never => {
        throw new FakeSpaceRefusal("SpaceChartError", reason, `No chart was drawn: ${why}`);
      };
      const generation = mc.generation;
      if (generation.kind !== "available") refuseChart(generation.kind, generation.message);
      const drawn = mc.chart ?? refuseChart("unanswerable", "neither answers that.");
      const chart = { ...drawn, request: words };
      const fields = { text: `${drawn.title} (a chart; ${drawn.source})`, chart };
      if (input.blockId !== undefined) {
        const found = liveBlock(input.spaceId, input.blockId);
        if (found.kind !== "chart") refuse("invalid", "Only a chart can be asked for again.");
        commit(`space:${input.spaceId}`, [
          ["block", found.id, { s: { ...fields, updatedBy: by, updatedAt: now() } }],
        ]);
        return { block: table(input.spaceId, "block").get(found.id) };
      }
      const order = orderAt(input.spaceId, target.id, input.afterBlockId);
      const added = {
        ...newBlock(input.spaceId, target.id, { kind: "paragraph", text: "" }, order, by),
        kind: "chart",
        ...fields,
      };
      commit(`space:${input.spaceId}`, [["block", added.id, { s: added }]]);
      return { block: added };
    },
    "space.block.update": (input, by) => {
      const found = liveBlock(input.spaceId, input.blockId);
      if (found.kind === "generated") {
        refuse("invalid", "What a page's update wrote cannot be edited by hand.");
      }
      // Every change is checked, then all land or none; a conflict lands and is refused.
      const { fields, refusal } = editedBlock(found, input, by, now(), refuse);
      if (Object.keys(fields).length > 0) {
        commit(`space:${input.spaceId}`, [["block", found.id, { s: fields }]]);
      }
      if (refusal) refuse("conflict", refusal);
      return { block: table(input.spaceId, "block").get(found.id) };
    },
    "space.block.editTable": (input, by) => {
      const found = liveBlock(input.spaceId, input.blockId);
      const revision = found.revision ?? 0;
      if (input.baseRevision !== undefined && input.baseRevision !== revision) {
        refuse(
          "conflict",
          `This table changed since revision ${input.baseRevision} (it is at ${revision}), so its rows and columns may be elsewhere and nothing was written. Read it again and make the edit where it belongs now.`,
        );
      }
      const fields = { ...editedTable(found, input.edit, refuse), ...stamp(found, by, now()) };
      commit(`space:${input.spaceId}`, [["block", found.id, { s: fields }]]);
      return { block: table(input.spaceId, "block").get(found.id) };
    },
    "space.block.resolveConflict": (input, by) => {
      const found = liveBlock(input.spaceId, input.blockId);
      if (!found.conflict) refuse("invalid", "This block has no conflict to settle.");
      const fields = {
        text: input.text ?? found.text,
        conflict: undefined,
        ...stamp(found, by, now()),
      };
      commit(`space:${input.spaceId}`, [["block", found.id, { s: fields }]]);
      return { block: table(input.spaceId, "block").get(found.id) };
    },
    "space.block.setChecked": (input, by) => {
      const found = liveBlock(input.spaceId, input.blockId);
      if (found.kind !== "checklist") refuse("invalid", "Only a checklist item can be ticked.");
      commit(`space:${input.spaceId}`, [
        ["block", found.id, { s: { checked: input.checked === true, ...stamp(found, by, now()) } }],
      ]);
      return { block: table(input.spaceId, "block").get(found.id) };
    },
    "space.block.move": (input, by) => {
      const found = liveBlock(input.spaceId, input.blockId);
      const order = orderAt(input.spaceId, found.pageId, input.afterBlockId, found.id);
      commit(`space:${input.spaceId}`, [
        ["block", found.id, { s: { order, ...stamp(found, by, now()) } }],
      ]);
      return { block: table(input.spaceId, "block").get(found.id) };
    },
    "space.block.delete": (input) => {
      const found = liveBlock(input.spaceId, input.blockId);
      const comments = [...table(input.spaceId, "comment").values()].filter(
        (entry) => entry.blockId === found.id,
      );
      commit(`space:${input.spaceId}`, [
        ["block", found.id, { d: true }],
        ...comments.map((entry) => ["comment", entry.id, { d: true }] as Change),
      ]);
      return { blockId: found.id };
    },
    "space.comment.add": (input, by) => {
      const target = livePage(input.spaceId, input.pageId);
      const blockId = input.blockId ?? null;
      if (blockId !== null && block(input.spaceId, blockId).pageId !== target.id) {
        refuse("not_found", `There is no block ${blockId} on this page.`);
      }
      const at = now();
      const entry = {
        id: nextId("comment"),
        pageId: target.id,
        blockId,
        author: by,
        body: name(input.body, "A comment needs a body."),
        resolvedAt: null,
        createdAt: at,
        updatedAt: at,
      };
      const change: Change = ["comment", entry.id, { s: entry }];
      // Like the MC's: the comment and its agent are written together, or neither is.
      if (by.type === "user" && /^\s*@agent\b/i.test(entry.body)) {
        const ask = { spaceId: input.spaceId, request: entry.body };
        const on = { pageId: target.id, commentId: entry.id };
        askOn("pageAgent", ask, target.id, on, [change]);
      } else commit(`space:${input.spaceId}`, [change]);
      return { comment: entry };
    },
    // An agent's tool, not an RPC: what answers a comment is in the thread of the first one.
    "comment.reply": (input, by) => {
      const found = table(input.spaceId, "comment").get(input.commentId)!;
      const first = table(input.spaceId, "comment").get(found.replyTo) ?? found;
      const at = now();
      const entry = {
        ...first,
        id: nextId("comment"),
        author: by,
        body: input.body,
        replyTo: first.id,
        createdAt: at,
        updatedAt: at,
      };
      commit(`space:${input.spaceId}`, [["comment", entry.id, { s: entry }]]);
      return { comment: entry };
    },
    "space.deck.create": (input, by) => {
      space(input.spaceId);
      const title = name(input.title, "A deck needs a title.");
      return newDeck(input.spaceId, title, [{ title: "", body: "" }], by);
    },
    "space.deck.createFromPage": (input, by) => {
      const from = livePage(input.spaceId, input.pageId);
      return newDeck(input.spaceId, from.title, sections(input.spaceId, from), by);
    },
    "space.deck.rename": (input) => {
      const found = liveDeck(input.spaceId, input.deckId);
      const patch = { title: name(input.title, "A deck needs a title."), updatedAt: now() };
      commit(`space:${input.spaceId}`, [["deck", found.id, { s: patch }]]);
      return { deck: table(input.spaceId, "deck").get(found.id) };
    },
    "space.deck.trash": (input) => {
      const found = liveDeck(input.spaceId, input.deckId);
      commit(`space:${input.spaceId}`, [["deck", found.id, { s: { trashedAt: now() } }]]);
      return { deck: table(input.spaceId, "deck").get(found.id) };
    },
    "space.deck.restore": (input) => {
      const found = deck(input.spaceId, input.deckId);
      if (found.trashedAt === null) {
        refuse("invalid", `The deck "${found.title}" is not in the trash.`);
      }
      commit(`space:${input.spaceId}`, [["deck", found.id, { s: { trashedAt: null } }]]);
      return { deck: table(input.spaceId, "deck").get(found.id) };
    },
    "space.deck.delete": (input) => {
      const found = deck(input.spaceId, input.deckId);
      if (found.trashedAt === null) {
        refuse(
          "invalid",
          `Only a deck in the trash can be deleted; move "${found.title}" there first.`,
        );
      }
      commit(`space:${input.spaceId}`, [
        ["deck", found.id, { d: true }],
        ...slidesOf(input.spaceId, found.id).map(
          (slide) => ["slide", slide.id, { d: true }] as Change,
        ),
      ]);
      return { deckId: found.id };
    },
    "space.slide.insert": (input, by) => {
      const target = liveDeck(input.spaceId, input.deckId);
      const at = now();
      const slide = {
        id: nextId("slide"),
        deckId: target.id,
        title: input.title ?? "",
        body: input.body ?? "",
        ...(input.imageId ? { imageId: image(input.spaceId, input.imageId).id } : {}),
        order: slideOrderAt(input.spaceId, target.id, input.afterSlideId),
        createdAt: at,
        updatedAt: at,
        createdBy: by,
        updatedBy: by,
      };
      commit(`space:${input.spaceId}`, [["slide", slide.id, { s: slide }]]);
      return { slide };
    },
    "space.slide.update": (input, by) => {
      const found = liveSlide(input.spaceId, input.slideId);
      const patch = {
        ...(input.title === undefined ? {} : { title: input.title }),
        ...(input.body === undefined ? {} : { body: input.body }),
        ...(input.imageId === undefined
          ? {}
          : { imageId: input.imageId && image(input.spaceId, input.imageId).id }),
        updatedAt: now(),
        updatedBy: by,
      };
      commit(`space:${input.spaceId}`, [["slide", found.id, { s: patch }]]);
      return { slide: table(input.spaceId, "slide").get(found.id) };
    },
    "space.slide.move": (input) => {
      const found = liveSlide(input.spaceId, input.slideId);
      const order = slideOrderAt(input.spaceId, found.deckId, input.afterSlideId, found.id);
      commit(`space:${input.spaceId}`, [["slide", found.id, { s: { order, updatedAt: now() } }]]);
      return { slide: table(input.spaceId, "slide").get(found.id) };
    },
    "space.slide.delete": (input) => {
      const found = liveSlide(input.spaceId, input.slideId);
      commit(`space:${input.spaceId}`, [["slide", found.id, { d: true }]]);
      return { slideId: found.id };
    },
    "attachments.createUploadUrl": (input) => {
      const attachmentId = nextId("attachment");
      uploads.set(attachmentId, { name: input.name, mimeType: input.mimeType, bytes: null });
      return { attachmentId, relativeUrl: `/api/attachments/upload/${attachmentId}` };
    },
    "space.image.add": (input, by) => {
      space(input.spaceId);
      const upload = uploads.get(input.attachmentId);
      if (!upload?.bytes) return refuse("invalid", "That upload is not there.");
      uploads.delete(input.attachmentId);
      const mimeType = imageMime(upload.bytes);
      if (mimeType === null) refuse("invalid", "That file is not an image.");
      return newImage(
        input.spaceId,
        {
          name: name(input.name ?? upload.name, "An image needs a name."),
          mimeType,
          sizeBytes: upload.bytes.length,
        },
        by,
      );
    },
    "space.image.generate": (input, by) => {
      space(input.spaceId);
      const prompt = name(input.prompt, "An image needs a prompt.");
      const generation = mc.imageGeneration;
      if (generation.kind !== "available") {
        throw new FakeSpaceRefusal(
          "SpaceImageGenerationError",
          generation.kind,
          generation.message,
        );
      }
      return newImage(
        input.spaceId,
        {
          name: `${prompt}.png`,
          mimeType: "image/png",
          sizeBytes: 8,
          prompt,
          generatedBy: input.modelSelection ?? { instanceId: "codex", model: "auto" },
        },
        by,
      );
    },
    // The MC's own offer: only the providers that can make an image, with their models.
    "space.image.providers": () => {
      const ready = mc.imageGeneration.kind === "available";
      const provider = (instanceId: string, models: object[]) => ({
        instanceId,
        driver: instanceId,
        status: ready ? "ready" : "unavailable",
        message: ready ? null : `${instanceId} is not enabled or not installed.`,
        models,
      });
      return {
        providers: [
          provider("codex", [
            {
              slug: "auto",
              name: "GPT Image",
              description: "OpenAI picks the model. Codex cannot choose it.",
            },
          ]),
          provider("grok", [
            { slug: "auto", name: "Grok Imagine", description: "Grok picks the model." },
            { slug: "grok-imagine-image-2.0", name: "Grok Imagine Image 2.0", description: null },
            { slug: "grok-imagine-image", name: "Grok Imagine Image", description: null },
          ]),
        ],
        selection: ready ? { instanceId: "codex", model: "auto" } : null,
      };
    },
    "space.image.trash": (input) => {
      const found = image(input.spaceId, input.imageId);
      if (found.trashedAt !== null) refuse("invalid", `"${found.name}" is already in the trash.`);
      commit(`space:${input.spaceId}`, [["image", found.id, { s: { trashedAt: now() } }]]);
      return { image: table(input.spaceId, "image").get(found.id) };
    },
    "space.image.restore": (input) => {
      const found = image(input.spaceId, input.imageId);
      if (found.trashedAt === null) refuse("invalid", `"${found.name}" is not in the trash.`);
      commit(`space:${input.spaceId}`, [["image", found.id, { s: { trashedAt: null } }]]);
      return { image: table(input.spaceId, "image").get(found.id) };
    },
    // Blocks outlive it: a page says the image was deleted.
    "space.image.delete": (input) => {
      const found = image(input.spaceId, input.imageId);
      if (found.trashedAt === null) {
        refuse("invalid", `Only an image in the trash can be deleted; "${found.name}" is not.`);
      }
      commit(`space:${input.spaceId}`, [["image", found.id, { d: true }]]);
      return { imageId: found.id };
    },
    "space.comment.resolve": (input) => resolve(input, now()),
    "space.comment.reopen": (input) => resolve(input, null),
    "space.search": (input) => {
      const spaceId = String(input.spaceId);
      const query = typeof input.query === "string" ? input.query.trim().toLowerCase() : "";
      if (!query) return { results: [] };
      const limit = typeof input.limit === "number" ? input.limit : 50;
      const allPages = pages(spaceId)
        .filter((entry) => isLive(spaceId, entry))
        .sort((a, b) =>
          a.createdAt < b.createdAt
            ? -1
            : a.createdAt > b.createdAt
              ? 1
              : a.id < b.id
                ? -1
                : a.id > b.id
                  ? 1
                  : 0,
        );
      const hits: Array<{ rank: number; createdAt: string; id: string; hit: Entity }> = [];
      for (const entry of allPages) {
        const title = String(entry.title ?? "");
        const titleHit = title.toLowerCase().includes(query);
        const blocks = blocksOf(spaceId, entry.id);
        const bodyBlock = blocks.find((b) =>
          String(b.text ?? "")
            .toLowerCase()
            .includes(query),
        );
        if (!titleHit && !bodyBlock) continue;
        const matchedIn = titleHit && bodyBlock ? "both" : titleHit ? "title" : "body";
        const rank = titleHit ? 0 : 1;
        const snippet = bodyBlock ? String(bodyBlock.text ?? "") : String(blocks[0]?.text ?? "");
        hits.push({
          rank,
          createdAt: String(entry.createdAt ?? ""),
          id: String(entry.id),
          hit: {
            pageId: entry.id,
            title,
            snippet,
            matchedIn,
            blockId: bodyBlock ? bodyBlock.id : null,
          },
        });
      }
      hits.sort(
        (a, b) =>
          a.rank - b.rank ||
          (a.createdAt < b.createdAt ? -1 : a.createdAt > b.createdAt ? 1 : 0) ||
          (a.id < b.id ? -1 : a.id > b.id ? 1 : 0),
      );
      return { results: hits.slice(0, limit).map((entry) => entry.hit) };
    },
    "space.page.links": (input) => {
      const spaceId = String(input.spaceId);
      const pageId = String(input.pageId);
      const allPages = pages(spaceId).sort((a, b) =>
        a.createdAt < b.createdAt
          ? -1
          : a.createdAt > b.createdAt
            ? 1
            : a.id < b.id
              ? -1
              : a.id > b.id
                ? 1
                : 0,
      );
      const outgoing: Entity[] = [];
      for (const entry of blocksOf(spaceId, pageId)) {
        for (const link of extractBlockLinks(entry)) {
          const resolved = resolveFakeLink(spaceId, allPages, link);
          outgoing.push({
            blockId: entry.id,
            kind: link.kind,
            raw: link.raw,
            label: link.label || resolved.targetTitle || link.raw,
            targetPageId: resolved.targetPageId,
            targetTitle: resolved.targetTitle,
            dead: resolved.dead,
            reason: resolved.reason,
          });
        }
      }
      const backlinks: Entity[] = [];
      for (const source of allPages) {
        if (source.id === pageId || !isLive(spaceId, source)) continue;
        for (const entry of blocksOf(spaceId, source.id)) {
          for (const link of extractBlockLinks(entry)) {
            const resolved = resolveFakeLink(spaceId, allPages, link);
            if (!resolved.dead && resolved.targetPageId === pageId) {
              backlinks.push({
                sourcePageId: source.id,
                sourceTitle: source.title,
                blockId: entry.id,
                kind: link.kind,
                label: link.label || link.raw,
                snippet: String(entry.text ?? ""),
              });
            }
          }
        }
      }
      return { pageId, outgoing, backlinks };
    },
    "space.links.dead": (input) => {
      const spaceId = String(input.spaceId);
      const allPages = pages(spaceId).sort((a, b) =>
        a.createdAt < b.createdAt
          ? -1
          : a.createdAt > b.createdAt
            ? 1
            : a.id < b.id
              ? -1
              : a.id > b.id
                ? 1
                : 0,
      );
      const deadLinks: Entity[] = [];
      for (const source of allPages) {
        if (!isLive(spaceId, source)) continue;
        for (const entry of blocksOf(spaceId, source.id)) {
          for (const link of extractBlockLinks(entry)) {
            const resolved = resolveFakeLink(spaceId, allPages, link);
            if (resolved.dead) {
              deadLinks.push({
                sourcePageId: source.id,
                sourceTitle: source.title,
                blockId: entry.id,
                kind: link.kind,
                raw: link.raw,
                label: link.label || resolved.targetTitle || link.raw,
                targetPageId: resolved.targetPageId,
                targetTitle: resolved.targetTitle,
                reason: resolved.reason ?? "missing",
              });
            }
          }
        }
      }
      return { deadLinks };
    },
  };

  interface RawFakeLink {
    kind: "subpage_link" | "wikilink" | "page_link";
    raw: string;
    label: string;
    targetPageId: string;
    targetTitle: string;
  }

  const normTitle = (title: unknown): string => {
    const t = typeof title === "string" ? title.trim().toLowerCase() : "";
    return t === "" ? "untitled" : t;
  };

  const stripInlineCode = (src: string): string => {
    let out = "";
    let i = 0;
    while (i < src.length) {
      if (src[i] === "\\" && i + 1 < src.length) {
        out += "  ";
        i += 2;
        continue;
      }
      if (src[i] === "`") {
        let j = i;
        while (j < src.length && src[j] === "`") j += 1;
        const run = j - i;
        let k = j;
        let closed = -1;
        while (k < src.length) {
          if (src[k] === "`") {
            let m = k;
            while (m < src.length && src[m] === "`") m += 1;
            if (m - k === run) {
              closed = m;
              break;
            }
            k = m;
          } else {
            k += 1;
          }
        }
        if (closed >= 0) {
          out += " ".repeat(closed - i);
          i = closed;
        } else {
          out += src.slice(i, j);
          i = j;
        }
        continue;
      }
      out += src[i]!;
      i += 1;
    }
    return out;
  };

  const extractBlockLinks = (entry: Entity): RawFakeLink[] => {
    if (entry.kind === "code") return [];
    if (entry.kind === "subpage_link") {
      const targetPageId = typeof entry.linkedPageId === "string" ? entry.linkedPageId : "";
      if (!targetPageId) return [];
      return [
        {
          kind: "subpage_link",
          raw: targetPageId,
          label: typeof entry.text === "string" ? entry.text : "",
          targetPageId,
          targetTitle: "",
        },
      ];
    }
    const clean = stripInlineCode(typeof entry.text === "string" ? entry.text : "");
    const links: RawFakeLink[] = [];
    let i = 0;
    while (i < clean.length) {
      if (clean[i] === "[" && clean[i + 1] === "[") {
        const end = clean.indexOf("]]", i + 2);
        if (end >= 0) {
          const inner = clean.slice(i + 2, end);
          if (!inner.includes("[") && !inner.includes("]") && !inner.includes("\n")) {
            const raw = clean.slice(i, end + 2);
            const bar = inner.indexOf("|");
            const target = (bar >= 0 ? inner.slice(0, bar) : inner).trim();
            const label = (bar >= 0 ? inner.slice(bar + 1) : inner).trim() || target;
            if (target) {
              links.push({
                kind: "wikilink",
                raw,
                label,
                targetPageId: "",
                targetTitle: target,
              });
            }
            i = end + 2;
            continue;
          }
        }
      }
      if (clean[i] === "[" && (i === 0 || clean[i - 1] !== "!")) {
        const mid = clean.indexOf("](#", i + 1);
        if (mid >= 0) {
          const label = clean.slice(i + 1, mid);
          const after = mid + 3;
          const end = clean.indexOf(")", after);
          if (end >= 0) {
            const pageId = clean.slice(after, end);
            if (!label.includes("\n") && pageId && !/\s/.test(pageId)) {
              links.push({
                kind: "page_link",
                raw: clean.slice(i, end + 1),
                label: label.trim(),
                targetPageId: pageId,
                targetTitle: "",
              });
              i = end + 1;
              continue;
            }
          }
        }
      }
      i += 1;
    }
    return links;
  };

  const resolveFakeLink = (
    spaceId: string,
    allPages: Entity[],
    link: RawFakeLink,
  ): {
    targetPageId: string | null;
    targetTitle: string | null;
    dead: boolean;
    reason: "missing" | "trashed" | null;
  } => {
    if (link.targetPageId) {
      const hit = allPages.find((entry) => entry.id === link.targetPageId);
      if (hit) {
        if (isLive(spaceId, hit)) {
          return { targetPageId: hit.id, targetTitle: hit.title, dead: false, reason: null };
        }
        return { targetPageId: hit.id, targetTitle: hit.title, dead: true, reason: "trashed" };
      }
      return { targetPageId: null, targetTitle: null, dead: true, reason: "missing" };
    }
    const wanted = normTitle(link.targetTitle);
    const matches = allPages.filter((entry) => normTitle(entry.title) === wanted);
    const liveHit = matches.find((entry) => isLive(spaceId, entry));
    if (liveHit) {
      return { targetPageId: liveHit.id, targetTitle: liveHit.title, dead: false, reason: null };
    }
    const trashedHit = matches[0];
    if (trashedHit) {
      return {
        targetPageId: trashedHit.id,
        targetTitle: trashedHit.title,
        dead: true,
        reason: "trashed",
      };
    }
    return { targetPageId: null, targetTitle: link.targetTitle, dead: true, reason: "missing" };
  };

  const resolve = (input: Entity, resolvedAt: string | null) => {
    const found =
      table(input.spaceId, "comment").get(input.commentId) ??
      refuse("not_found", `There is no comment ${input.commentId} in this Space.`);
    const thread = [...table(input.spaceId, "comment").values()].filter(
      (entry) => entry === found || entry.replyTo === found.id,
    );
    const updatedAt = now();
    commit(
      `space:${input.spaceId}`,
      thread.map((entry): Change => ["comment", entry.id, { s: { resolvedAt, updatedAt } }]),
    );
    return { comment: table(input.spaceId, "comment").get(found.id) };
  };

  const all = (kind: string) =>
    [...content.values()].flatMap((kinds) => [...kinds.get(kind)!.values()]);
  const named = (kind: string, field: string, value: string) => {
    const found = all(kind).find((entry) => entry[field] === value);
    if (!found) throw new Error(`no ${kind} "${value}" on the fake MC`);
    return found;
  };

  const mc: FakeSpaceMc = {
    attach: (settings) => {
      for (const method of Object.keys(methods)) {
        // The MC's replies are JSON: a client never holds the MC's own objects.
        settings.on(method, (payload) => {
          try {
            return structuredClone(mc.run(method, payload));
          } catch (error) {
            if (error instanceof FakeSpaceRefusal) mc.refusals.push(error.message);
            throw error;
          }
        });
      }
      settings.on("upload", (payload) => {
        const { relativeUrl, bytes } = payload as { relativeUrl: string; bytes: Uint8Array };
        const upload = uploads.get(relativeUrl.split("/").at(-1)!);
        if (upload) upload.bytes = bytes;
      });
      settings.streams = (stream, onFrame) => {
        const watcher: Watcher = { onFrame };
        let set = watchers.get(stream);
        if (!set) watchers.set(stream, (set = new Set()));
        set.add(watcher);
        onFrame(snapshot(stream));
        onFrame({ type: "live" });
        return () => {
          set.delete(watcher);
        };
      };
      settings.presence = (pageId, onViewers) => {
        let clients = pageClients.get(pageId);
        if (!clients) pageClients.set(pageId, (clients = new Set()));
        clients.add(onViewers);
        onViewers(viewersOf(pageId));
        return () => {
          clients.delete(onViewers);
        };
      };
    },
    run: (method, payload, author = user) => {
      const handler = methods[method];
      if (!handler) throw new Error("unsupported");
      const result = handler(payload, author);
      const by =
        method === "space.page.schedule.runNow"
          ? update
          : method === "space.page.openFile" || method === "space.page.syncFile"
            ? fromFile
            : author;
      const spaceId = payload.spaceId ?? (result as { spaceId?: unknown } | undefined)?.spaceId;
      if (spaces.has(spaceId) || projectSpaces.has(spaceId)) noteVersions(spaceId, by);
      return result;
    },
    spaceNamed: (value) => {
      const found = [...spaces.values()].find((entry) => entry.name === value);
      if (!found) throw new Error(`no Space "${value}" on the fake MC`);
      return found;
    },
    pageNamed: (title) => named("page", "title", title),
    blockNamed: (text) => named("block", "text", text),
    commentNamed: (body) => named("comment", "body", body),
    deckNamed: (title) => named("deck", "title", title),
    slideNamed: (title) => named("slide", "title", title),
    slides: () => all("slide"),
    decksOf: (spaceId) => [...table(spaceId, "deck").values()],
    imageNamed: (value) => named("image", "name", value),
    imagesOf: (spaceId) => [...table(spaceId, "image").values()],
    seedImage: (spaceId, value) =>
      newImage(spaceId, { name: value, mimeType: "image/png", sizeBytes: 8 }, user).image,
    spaces: () => [...spaces.values()],
    pagesOf: (spaceId) => pages(spaceId),
    blocksOf: (pageId) => {
      const entry = all("page").find((candidate) => candidate.id === pageId);
      return entry ? blocksOf(entry.spaceId, pageId) : [];
    },
    commentsOf: (pageId) => all("comment").filter((entry) => entry.pageId === pageId),
    generation: { kind: "unavailable", message: "No text generation provider is set up." },
    chart: null,
    imageGeneration: { kind: "unavailable", message: "No image generation provider is set up." },
    summaries: [],
    refusals: [],
    siteAddress: "http://192.168.1.20:3773",
    tailnetName: null,
    siteOpens: (url) => mc.siteAt(url) !== undefined,
    siteAt: (url) => [...all("site"), ...all("deckSite")].find((site) => site.url === url),
    siteOf: (title) => {
      const found = named("page", "title", title);
      return all("site").find((site) => site.pageId === found.id);
    },
    lastChanges: [],
    aWhilePasses: () => {
      stretch += 1;
    },
    refuseNextAsk: () => {
      refusingAsk = true;
    },
    asks,
    ignoreStops: () => {
      ignoringStops = true;
    },
    stopsAsked: () => stops,
    agentEnds: (pageId, status, error) => {
      const page = all("page").find((candidate) => candidate.id === pageId);
      const { spaceId } = page ?? all("deck").find((candidate) => candidate.id === pageId)!;
      endAgent(page ? "pageAgent" : "deckAgent", spaceId, pageId, status, error ?? null);
    },
    agentThreadGone: (pageId) => {
      const { spaceId } = all("page").find((candidate) => candidate.id === pageId)!;
      commit(`space:${spaceId}`, [["pageAgent", pageId, { s: { threadId: "gone" } }]]);
    },
    restart: () => {
      for (const [stream, set] of watchers) {
        for (const watcher of set) {
          watcher.onFrame(snapshot(stream));
          watcher.onFrame({ type: "live" });
        }
      }
    },
    deviceOn: (pageId, device) => on(devicesOn, pageId, device),
    deviceGone: (device) => {
      for (const places of placesOn.values()) places.delete(device);
      gone(devicesOn, device);
    },
    deviceAt: (pageId, device, blockId, typing) => {
      if (!devicesOn.get(pageId)?.has(device)) throw new Error(`"${device}" is not on the page`);
      let places = placesOn.get(pageId);
      if (!places) placesOn.set(pageId, (places = new Map()));
      places.set(device, { blockId, typing });
      tellPage(pageId);
    },
    retellViewers: () => {
      for (const pageId of pageClients.keys()) tellPage(pageId);
    },
    agentOn: (pageId, title) => on(agentsOn, pageId, title),
    agentGone: (title) => gone(agentsOn, title),
    clientsOn: (pageId) => pageClients.get(pageId)?.size ?? 0,
    setSpacesSection: (projectId, entries) => void spacesSections.set(projectId, entries),
    writeProjectFile: (projectId, path, text) => {
      let files = projectFiles.get(projectId);
      if (!files) projectFiles.set(projectId, (files = new Map()));
      if (text === null) files.delete(path);
      else files.set(path, text);
    },
    projectFilesOf: (projectId) => projectFiles.get(projectId) ?? new Map(),
    fileWinsOver: (pageId) => {
      const entry = all("page").find((candidate) => candidate.id === pageId)!;
      const { spaceId, file } = entry;
      // The user's edit lands, then the file's change: the file wins and the edit is a version.
      mc.run("space.block.insert", {
        spaceId,
        pageId,
        kind: "paragraph",
        text: "The user's edit.",
      });
      stretch += 1;
      const text = projectFiles.get(file.projectId)!.get(file.path)!;
      readFile(spaceId, entry, text, { ...file, conflictAt: now() });
      noteVersions(spaceId, fromFile);
    },
  };
  return mc;
}
