// Spaces and their pages and decks (^X p, palette → Spaces), host side. The pane takes
// the conversation's place like the file browser, at one of six levels: the Spaces,
// one Space's page tree with its decks and trash, one page's blocks with their comments,
// one deck's slides, one slide being presented, and the Space's images with theirs,
// listed by name and prompt: a terminal draws none.
// Everything shown comes from the MC's streams (`spaces`, `space:<id>`), so an edit
// from another client or an agent shows as it lands; the keys only send `space.*`
// RPCs. A page's history (h) is the exception: it is not on a stream, so it is asked
// for while it is open, again when the Space's stream moves. The SpaceView brick
// paints `space` and dispatches `space.*`. A chart block draws as text (`spaceChart.ts`)
// and is asked for in words. A Mermaid diagram (a `code` block in "mermaid", or, as the
// fallback, a `raw` block that is one Mermaid fence the page keeps as written) shows as
// the MC drew it in characters (`mermaidDiagrams.ts`). A table and any other code
// block are drawn as the chat draws them (`styledText.ts`); math and any other `raw`
// block show as their source, line for line, and are edited as it. An image, the Space's or one by its
// address, is named in words and fetched only when the user asks to see it
// (`spaceImageView.ts`). A heading carries its level's `#` marks, a callout a bar with its
// alert's name, and a collapsed section opens and closes (`spaceSections.ts`). A list item,
// a footnote and math show as the MC writes them (`spaceMarkdown.ts`). An entry taller
// than the pane, as a chart can be, scrolls through itself before the selection moves on.
import * as NodePath from "node:path";

import {
  PROVIDER_SEND_TURN_MAX_IMAGE_BYTES,
  SPACES_STREAM_ID,
  type Space,
  type SpaceAuthor,
  type SpaceDeckAgent,
  type SpaceBlock,
  type SpaceBlockKind,
  type SpaceComment,
  type SpaceDeck,
  type SpaceFileOpenResult,
  type SpaceFilesListResult,
  type SpaceFilesScanResult,
  type SpaceImage,
  type SpaceImageProvidersResult,
  type SpaceListResult,
  type SpacePage,
  type SpacePageAgent,
  type SpacePageAgentTarget,
  type SpacePageHistoryResult,
  type SpacePageOpenFileResult,
  type SpacePageSchedule,
  type SpacePageVersion,
  type SpacePageVersionContent,
  type SpaceDeadLinksResult,
  type SpacePageLinksResult,
  type SpaceSearchResult,
  type SpaceSlide,
  spaceStreamId,
  WS_METHODS,
} from "@hal-c2/contracts";
import {
  EMPTY_STREAM_ENTITIES,
  entitiesOf,
  entityOf,
  foldStreamEntities,
  type StreamEntities,
} from "@hal-c2/client-runtime/state/stream-entities";

import { machineOfProject } from "../clusterClient.ts";
import { pathLine } from "../controlCharacters.ts";
import type { TuiClient } from "../connection.ts";
import { buildFileTree, collectDirPaths, flattenFileTree } from "../fileTree.ts";
import { clip, oneLine } from "../format.ts";
import { linkifyTimelineUrls } from "../timelineLinks.ts";
import type { StatusKind } from "../store.ts";
import { type Palette, THEME } from "../theme.ts";
import type { AskSpec } from "./askState.ts";
import type { ComposerPage, PagePrompt, PickRequest } from "./composerState.ts";
import { memoryMutedThreads, type MutedThreadsStore } from "./mutedThreads.ts";
import { scheduleLabel } from "./sections/scheduledTasks.ts";
import { wrapWords } from "./settingsSections.ts";
import { agentLine, agentWait, type SpaceThread } from "./spaceAgentLine.ts";
import { type AskedOn, createSpaceAgents, namedAsk } from "./spaceAgents.ts";
import { askedNote, commentLines, commentThreads } from "./spaceComments.ts";
import { chartData, chartLines } from "./spaceChart.ts";
import { createCodeColours, type CodeColours } from "./codeColours.ts";
import { createMermaidDiagrams, type MermaidDiagrams } from "./mermaidDiagrams.ts";
import { listItems, markdownFrame, type SpaceListItem } from "./spaceMarkdown.ts";
import { ALERTS, blockVerbs, type SpaceBlockVerb } from "./spaceBlockMenu.ts";
import { createSpaceDeckSaves } from "./spaceDeckSaves.ts";
import type { SpaceDraftStore } from "./spaceDraftStore.ts";
import {
  createSpaceEdits,
  type SpaceDraft,
  type SpacePart,
  type SpaceSaving,
} from "./spaceEdits.ts";
import { escapesLines, type SpaceField } from "./spaceFields.ts";
import {
  keptEntries,
  kindName,
  listedFiles,
  openedFile,
  openedText,
  opensEveryKind,
  type SpaceFileKind,
  unknownKindText,
} from "./spaceFileKinds.ts";
import {
  createGoneFiles,
  type GoneFile,
  goneFileKey,
  goneFileNote,
  goneFileText,
} from "./spaceGoneFiles.ts";
import { createSpaceImageView, pageImageAddress, type TuiSpaceImage } from "./spaceImageView.ts";
import { indentSteps } from "./spaceListIndent.ts";
import { createSpaceMachines, type SpaceClient } from "./spaceMachines.ts";
import { createSpacePageCopy } from "./spacePageCopy.ts";
import { createSpaceSites } from "./spaceSites.ts";
import { createSpaceSlideImages } from "./spaceSlideImage.ts";
import { createSpacePresence } from "./spacePresence.ts";
import { pageSections, type SpaceSection } from "./spaceSections.ts";
import type { CellPixels } from "./timelineState.ts";
import {
  chunk,
  type ChunkStyle,
  inlineMarkdown,
  markdownLines,
  mermaidFenceSource,
  mermaidLines,
  plainText,
  styled,
  type StyledText,
  wrapChunks,
} from "./styledText.ts";
import { keyed, type KeyNameOf } from "../keymap.ts";

/** Rows the pane's border and header take. */
export const SPACE_CHROME_ROWS = 3;

export type TuiSpaceView =
  | "spaces"
  | "pages"
  | "page"
  | "deck"
  | "present"
  | "images"
  | "image"
  | "history"
  | "version"
  | "search"
  | "links";

export interface TuiSpaceRow {
  /**
   * `space:<id>`, `page:<id>`, `trash:<id>`, `deck:<id>`, `decktrash:<id>`, `block:<id>`,
   * `comment:<id>`, `draft:<id>` (typed text the MC refused), `slide:<id>`, `image:<id>`, `imageTrash:<id>`, `version:<n>`,
   * `project:<projectId>`, `file:<projectId>|<path>`, `folder:<projectId>|<path>`,
   * `more:more`; a wrapped block or a slide's body repeats its key.
   */
  readonly key: string;
  readonly kind:
    | "space"
    | "page"
    | "deck"
    | "trashed"
    | "block"
    | "comment"
    | "draft"
    | "slide"
    | "image"
    | "trashedImage"
    | "version"
    | "project"
    | "folder"
    | "searchHit"
    | "link"
    | "backlink"
    | "deadLink"
    | "file"
    | "more"
    | "label";
  /** The row as drawn, plain (steps read it). */
  readonly text: string;
  readonly line: StyledText;
  readonly selected: boolean;
  /** Briefly true when the user jumped to this block from Space search. */
  readonly highlighted?: boolean;
  /** A page's depth in the tree. */
  readonly depth?: number;
  readonly blockKind?: SpaceBlockKind;
  readonly checked?: boolean;
  readonly resolved?: boolean;
  /** The first line of an entry (a wrapped block's later lines are false). */
  readonly first: boolean;
  /** A line the MC writes above a block's text, as an alert's kind; the text follows it. */
  readonly above?: boolean;
}

/** Published under `space`. */
export interface TuiSpaceState {
  readonly open: boolean;
  readonly view: TuiSpaceView;
  /**
   * The header: `spaces`, `space · Research`, `page · Roadmap`, `deck · Pitch`,
   * `present · Pitch · 2 / 3`, `history · Roadmap`, `version · Roadmap · <when>`, in
   * accent; then the keys, dimmed.
   */
  readonly title: string;
  readonly hint: string;
  readonly status: "loading" | "ready" | "error" | "waiting";
  /** Who else is on the open page, "" when nobody is. */
  readonly viewers: string;
  /** The body line when there are no rows (loading, empty, the stream's refusal). */
  readonly message: string;
  /** The rows that fit, windowed around the selection. */
  readonly rows: ReadonlyArray<TuiSpaceRow>;
  /** The image the user asked to see, in the rows' place; null while none is. */
  readonly image: TuiSpaceImage | null;
}

export interface SpaceControllerOptions {
  /** The keys as they are bound now; defaults to none named. */
  readonly keyName?: KeyNameOf;
  readonly client: SpaceClient & Partial<Pick<TuiClient, "machineOf">>;
  /** Whether this terminal draws images; without it none is fetched. */
  readonly drawsImages?: boolean;
  /** Pixel size of a terminal cell, when the terminal reported it. */
  readonly cellPixels?: () => CellPixels | null;
  readonly height: () => number;
  readonly width: () => number;
  readonly palette?: Palette;
  /** The Mermaid drawings the MC sent, shared with the timeline and file viewer. */
  readonly diagrams?: MermaidDiagrams;
  /** Code coloured by its language, shared with the timeline and file viewer. */
  readonly codeColours?: CodeColours;
  readonly setOpen: (open: boolean) => void;
  readonly publish: (state: TuiSpaceState) => void;
  readonly status: (text: string, kind?: StatusKind) => void;
  /** A one-line question in the prompt's place. */
  readonly ask: (spec: AskSpec) => void;
  /** A picker over the pane. */
  readonly menu: (spec: PickRequest) => void;
  /** Put text on the clipboard; false when the terminal cannot. */
  readonly copy?: (text: string) => boolean;
  /** The address this client reached the MC at; a site link is made on it. */
  readonly origin?: string | undefined;
  /** Read a Markdown file on this machine to import it. */
  readonly readLocalText?: (path: string) => Promise<string>;
  /** Read an image file on this machine to add it; rejects saying why when over `maxBytes`. */
  readonly readLocalBytes?: (path: string, maxBytes: number) => Promise<Uint8Array>;
  /** The threads a page can be made from, and whose names show on agents' edits. */
  readonly threads: () => ReadonlyArray<SpaceThread>;
  /** Whether there are threads `threads` lacks, which `openThread` can still open. */
  readonly moreThreads?: () => boolean;
  /** The selected thread, offered first when making a page from a thread. */
  readonly currentThreadId?: () => string | null;
  /** Leave the pane for a thread: the one a page's agent runs in. */
  readonly openThread: (threadId: string) => void;
  /** Every machine's projects, whose files can be opened as pages. */
  readonly projects?: () => ReadonlyArray<{
    readonly id: string;
    readonly title: string;
    readonly archived?: boolean;
  }>;
  /** Where this device keeps the projects whose sections the user expanded (default: this run only). */
  readonly projectSections?: MutedThreadsStore;
  /** Leave the pane for a project's file in the file viewer: a page's file. */
  readonly showFile?: (projectId: string, path: string) => void;
  /** The entries `commands` offers changed without the pane moving. */
  readonly commandsChanged?: () => void;
  /** What `prompt` aims at changed, or whether the prompt has the page's keys. */
  readonly promptChanged?: () => void;
  /** Starts an ask in the page's prompt, keeping what is written there. */
  readonly askInPrompt?: () => void;
  /** The machine of the MC this client is connected to, once known. */
  readonly machineId?: () => string | null;
  /** Where this device keeps the typed text no MC has taken yet (default: this run only). */
  readonly drafts?: SpaceDraftStore;
  readonly nowMs?: () => number;
  /** How long after a machine listed as there did not answer its page is asked for again. */
  readonly machineRetryMs?: number;
  /** How long after a Space stream change an open links view waits to refresh. */
  readonly linksRefreshMs?: number;
}

/** A palette entry; one offered several times is told apart by its payload. */
export interface SpaceCommand {
  readonly title: string;
  readonly keywords?: string;
  readonly action: string;
  readonly payload?: unknown;
}

export interface SpaceController {
  /** Handles a `space.*` action; false when it is not one. */
  readonly dispatch: (action: string, payload: unknown) => boolean;
  readonly close: () => void;
  readonly isOpen: () => boolean;
  /** "pagePrompt" while the open page's prompt has the keys (^P). */
  readonly mode: () => "space" | "pagePrompt";
  /** The open page, for the timeline's prompt to write on; null off a page. */
  readonly prompt: () => ComposerPage | null;
  /** Republish after a resize or a theme change. */
  readonly sync: () => void;
  /** The shell's threads changed: the open page's agent may wait for the user now, or no more. */
  readonly threadsChanged: () => void;
  /** The connection is down: who is on the page is unknown until the MC's next frame. */
  readonly connectionLost: () => void;
  /** The user took the machine out of the cluster: what is remembered of its projects goes. */
  readonly machineRemoved: (environmentId: string) => void;
  readonly commands: () => ReadonlyArray<SpaceCommand>;
  /**
   * What a project's file opens as in its Space, as the MC last said; null when it is not
   * Space content. The first question about a project asks the MC, and `commandsChanged`
   * follows its answer.
   */
  readonly spaceFileKind: (projectId: string, path: string) => SpaceFileKind | null;
  /** Asks the MC again which of a project's files are Space content. */
  readonly refreshSpaceFiles: (projectId: string) => void;
  /** Resolves once the RPCs in flight have answered. */
  readonly settled: () => Promise<void>;
  readonly dispose: () => void;
}

const CLOSED: TuiSpaceState = {
  open: false,
  view: "spaces",
  title: "",
  hint: "",
  status: "loading",
  viewers: "",
  message: "",
  rows: [],
  image: null,
};

const HINTS: Record<TuiSpaceView, string> = {
  spaces: "  ⏎ open · n new · e rename · d delete · esc close",
  pages:
    "  ⏎ open, expand a project · / search · b links · K dead links · n new · s new deck · S deck from page · a subpage · e rename · m move · d trash · r restore · D delete · p present a deck, publish a page · L publish either · i import · t from thread · h history · C copy into a Space · v images · esc back",
  page: "  ⏎ edit, open a section, see an image · . block menu · tab indent · w copy a block · / search · b links · K dead links · n add · g chart · c comment · x tick/resolve · m move · d delete · l link · u update · y copy · C copy into a Space · S deck · p publish · h history · v images · A ask an agent · f its file · esc back",
  deck: "  ⏎ edit · n add · w copy unsaved text · m move · d delete · i its image · p present · L publish · r restore · v images · A ask an agent · f its file · esc back",
  present: "  → next · ← back · pgup/pgdn scroll · esc leave",
  images:
    "  ⏎ see it · n generate · i add a file · d trash · r restore · D delete · f its file · esc back",
  image: "  esc or a click back",
  history: "  ⏎ read · r restore · esc back",
  search: "  ⏎ open page · / search again · esc back",
  links: "  ⏎ open page · b refresh · esc back",
  version: "  ⏎ open a section, see an image · w copy a block · r restore · esc back",
};

/** How many versions a look at the history starts with, and the most a refresh asks for again. */
const HISTORY_STRETCH = 30;
const HISTORY_MOST = 100;
/** How long after the Space's stream moves an open history or links view asks again. */
const HISTORY_REFRESH_MS = 1000;
const LINKS_REFRESH_MS = 1000;

/** The open page's versions, as far back as the user has looked. */
interface PageHistory {
  readonly pageId: string;
  versions: ReadonlyArray<SpacePageVersion>;
  nextBefore: number | null;
  loading: boolean;
  failed: boolean;
}

/** A moment on the machine's clock, to the minute. */
function when(iso: string): string {
  const at = new Date(iso);
  const two = (value: number) => String(value).padStart(2, "0");
  return `${at.getFullYear()}-${two(at.getMonth() + 1)}-${two(at.getDate())} ${two(at.getHours())}:${two(at.getMinutes())}`;
}

const UNTITLED = "(untitled)";

/**
 * A slide's body, or a raw block's Markdown, for the one-line field: a line break is
 * `\n`, a backslash `\\`, all else as written.
 */
const bodyToField = (body: string) => body.replaceAll("\\", "\\\\").replaceAll("\n", "\\n");

/** What `bodyToField` wrote, or typed: a backslash before anything else stays a backslash. */
const bodyFromField = (text: string) =>
  text.replace(/\\([\\n])/g, (_, escaped) => (escaped === "n" ? "\n" : "\\"));

/** Code in a fence longer than any fence inside it, as the desktop draws a code block. */
const fenced = (code: string, language: string) => {
  let ticks = 3;
  for (const line of code.split("\n")) {
    const inner = /^ {0,3}(`{3,})/.exec(line);
    if (inner) ticks = Math.max(ticks, inner[1]!.length + 1);
  }
  const fence = "`".repeat(ticks);
  return `${fence}${language}\n${code}\n${fence}`;
};

/** What sets a raw block's source apart from the page's own blocks. */
const RAW_GUTTER = "│ ";

/** A source line with its tabs as spaces to the next stop of four, as Markdown reads them. */
const expandTabs = (line: string) => {
  const [first = "", ...rest] = line.split("\t");
  let out = first;
  for (const part of rest) out += `${" ".repeat(4 - (Bun.stringWidth(out) % 4))}${part}`;
  return out;
};

const BLOCK_KINDS: ReadonlyArray<{ readonly kind: SpaceBlockKind; readonly label: string }> = [
  { kind: "paragraph", label: "Paragraph" },
  { kind: "heading", label: "Heading" },
  { kind: "checklist", label: "Checklist item" },
  { kind: "callout", label: "Callout" },
  { kind: "subpage_link", label: "Link to a subpage" },
  { kind: "chart", label: "Chart" },
  { kind: "image", label: "Image" },
];

/** What the add menu offers beside those: the prompt writes a list or code as Markdown does. */
const ADD_KINDS: typeof BLOCK_KINDS = [
  ...BLOCK_KINDS,
  { kind: "bullet", label: "Bulleted item" },
  { kind: "numbered", label: "Numbered item" },
  { kind: "code", label: "Code" },
  { kind: "divider", label: "Divider" },
];

/** What "/" in a page's prompt offers: a chart is asked for in words, so it is "Visualize". */
const PROMPT_KINDS = BLOCK_KINDS.map((entry) =>
  entry.kind === "chart"
    ? { label: "Visualize", value: entry.kind }
    : { label: entry.label, value: entry.kind },
);

/** What a page's prompt writes from plain words, after "/" chose it. */
const PROMPT_WRITES: Partial<Record<SpaceBlockKind, string>> = {
  paragraph: "writes a paragraph",
  heading: "writes a heading",
  checklist: "writes a checklist item",
  callout: "writes a callout",
};

/** An ask in a page's prompt starts with the word @agent; the MC is sent what follows. */
const ASK_PREFIX = /^@agent(?:\s+|$)/i;
const VISUALIZE_PREFIX = /^\/visualize(?:\s+|$)/i;

const HOUR_MS = 3_600_000;

/** How often a page's update runs. */
function cadenceText(cadence: SpacePageSchedule["cadence"]): string {
  if (cadence.type === "interval" && cadence.everyMs % HOUR_MS === 0) {
    const hours = cadence.everyMs / HOUR_MS;
    return hours === 1 ? "Every hour" : `Every ${hours} hours`;
  }
  return scheduleLabel(cadence);
}

/** The clock's time, not "5m ago", so a row nobody redraws does not go stale. */
const clockText = (iso: string) =>
  new Date(iso).toLocaleString(undefined, { dateStyle: "short", timeStyle: "short" });

/** The contract error a refused RPC carries, wherever the client put it. */
function refusal(error: unknown): {
  readonly tag: string | null;
  readonly reason: string | null;
  readonly message: string;
} {
  type Detail = { readonly _tag?: unknown; readonly reason?: unknown; readonly message?: unknown };
  const failure = error as {
    readonly detail?: Detail;
    readonly cause?: { readonly detail?: Detail };
  };
  const detail = failure?.detail ?? failure?.cause?.detail;
  const message =
    typeof detail?.message === "string"
      ? detail.message
      : error instanceof Error
        ? error.message
        : String(error);
  return {
    tag: typeof detail?._tag === "string" ? detail._tag : null,
    reason: typeof detail?.reason === "string" ? detail.reason : null,
    message,
  };
}

/** What the status line says when a page could not be written from a thread. */
export function refusalText(error: unknown): string {
  const { tag, reason, message } = refusal(error);
  if (tag === "SpaceTextGenerationError") {
    return reason === "unavailable"
      ? `Text generation is unavailable, so no page was made: ${message}`
      : `Text generation failed, so no page was made: ${message}`;
  }
  if (tag === "SpaceImageGenerationError") {
    if (reason === "unavailable") {
      return `Image generation is unavailable, so no image was made: ${message}`;
    }
    if (reason === "failed") return `Image generation failed, so no image was made: ${message}`;
  }
  return message;
}

/**
 * What kind of image these bytes start like, null when none the MC keeps. The MC
 * decides for good; this saves sending a file only for it to be refused.
 */
export function imageTypeOf(bytes: Uint8Array): string | null {
  const ascii = (from: number, to: number) => String.fromCharCode(...bytes.subarray(from, to));
  if (bytes[0] === 0x89 && ascii(1, 4) === "PNG") return "image/png";
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "image/jpeg";
  if (ascii(0, 4) === "GIF8") return "image/gif";
  if (ascii(0, 4) === "RIFF" && ascii(8, 12) === "WEBP") return "image/webp";
  return null;
}

const byOrder = (a: { readonly order: string }, b: { readonly order: string }) =>
  a.order < b.order ? -1 : a.order > b.order ? 1 : 0;

export function createSpaceController(options: SpaceControllerOptions): SpaceController {
  const { client } = options;
  const palette = options.palette ?? THEME;
  const diagrams = options.diagrams ?? createMermaidDiagrams(client);
  const codeColours = options.codeColours ?? createCodeColours();
  let open = false;
  let view: TuiSpaceView = "spaces";
  let spaces: StreamEntities = EMPTY_STREAM_ENTITIES;
  let spacesError: string | null = null;
  let unsubscribeSpaces: (() => void) | null = null;
  let spaceId: string | null = null;
  let space: StreamEntities = EMPTY_STREAM_ENTITIES;
  let spaceError: string | null = null;
  // The open Space's machine, another one, does not answer: what it last said stays on show.
  let spaceAway = false;
  let unsubscribeSpace: (() => void) | null = null;
  let pageId: string | null = null;
  let pendingReveal: {
    readonly pageId: string;
    readonly blockId: string;
    readonly title: string;
  } | null = null;
  let highlightedBlockId: string | null = null;
  let centerReveal = false;
  // The collapsed sections the user opened or closed, by Space and block; the rest are as written.
  const chosenIn = new Map<string | null, Map<string, boolean>>();
  const chosenSections = () => {
    const chosen = chosenIn.get(spaceId) ?? new Map<string, boolean>();
    chosenIn.set(spaceId, chosen);
    return chosen;
  };
  const presence = createSpacePresence({
    nowMs: options.nowMs ?? Date.now,
    changed: () => publish(),
  });
  // The rows the last publish had room for, which a move or a page up or down steps within.
  let rowsOnShow = 1;
  /** The body line as last published. */
  let messageShown = "";
  let deckId: string | null = null;
  // The slide on show, by id so a move elsewhere keeps it; its index for when it goes.
  let shownSlideId: string | null = null;
  let shownIndex = 0;
  // The level the images were opened from, where Esc goes back to.
  let imagesFrom: "pages" | "page" | "deck" | "file" = "pages";
  // The image that was opened as a project's file, which Esc goes back to in its section.
  let openedImage: { readonly id: string; readonly projectId: string; path: string } | null = null;
  // An image to select once its Space's stream has it.
  let imageToSelect: string | null = null;
  // The Space's image on show, and which bytes of its file: a file replaced is shown anew.
  let imageOnShow: { readonly id: string; readonly hash: string | undefined } | null = null;
  // The level an image was asked for on, where Esc goes back to.
  let imageFrom: "page" | "version" | "images" | "deck" | "present" = "page";
  const imageView = createSpaceImageView({
    load: (url) => machines.of(spaceId ?? "").client.getAttachmentImage(url, url),
    explain: (error) => oneLine(refusalText(error)),
    cellPixels: () => options.cellPixels?.() ?? null,
    changed: () => publish(),
  });
  // The selected entry per level, by row key, so the selection stays put as rows come and go.
  const selected: Record<TuiSpaceView, string | null> = {
    spaces: null,
    pages: null,
    page: null,
    deck: null,
    present: null,
    images: null,
    image: null,
    history: null,
    version: null,
    search: null,
    links: null,
  };
  // The last selected index per level: where the selection lands when its row goes away.
  const selectedIndex: Record<TuiSpaceView, number> = {
    spaces: 0,
    pages: 0,
    page: 0,
    deck: 0,
    present: 0,
    images: 0,
    image: 0,
    history: 0,
    version: 0,
    search: 0,
    links: 0,
  };
  let top = 0;
  // Bumped whenever the open Space or page changes (or the pane closes): a reply
  // that would navigate only does so while its generation is current.
  let generation = 0;
  const pending = new Set<Promise<unknown>>();
  let history: PageHistory | null = null;
  let reading: SpacePageVersionContent | null = null;
  // Bumped when the history closes, and when a read is superseded: a late reply is dropped.
  let historyAsked = 0;
  let readAsked = 0;
  // One history request at a time; a refresh asked for meanwhile goes after it.
  let askAgain = false;
  let historyTimer: ReturnType<typeof setTimeout> | null = null;

  interface SpaceSearchState {
    query: string;
    results: SpaceSearchResult["results"];
    loading: boolean;
    failed: boolean;
    from: "pages" | "page";
  }
  interface SpaceLinksState {
    pageId: string | null;
    deadOnly: boolean;
    outgoing: SpacePageLinksResult["outgoing"];
    backlinks: SpacePageLinksResult["backlinks"];
    deadLinks: SpaceDeadLinksResult["deadLinks"];
    loading: boolean;
    failed: boolean;
    from: "pages" | "page";
  }
  let searchState: SpaceSearchState | null = null;
  let searchAsked = 0;
  let linksState: SpaceLinksState | null = null;
  let linksAsked = 0;
  let linksRefreshing = false;
  let linksRefreshAgain = false;
  let linksTimer: ReturnType<typeof setTimeout> | null = null;
  const linksRefreshMs = options.linksRefreshMs ?? LINKS_REFRESH_MS;
  // The open page's prompt: whether it has the keys, what its plain words write (as "/"
  // chose), where an ask naming no project runs (as the MC last said), and what it
  // last published, so the prompt is told only when that changes.
  let prompting = false;
  let nextKind: SpaceBlockKind = "paragraph";
  let agentTarget: string | null = null;
  let promptSignature = "";
  let pagePrompt: ComposerPage | null = null;
  // Which files of each project the MC counts as Space content and what each opens as, as it
  // last said; null while first asked. A Space's pages end with a section for each project
  // that has any.
  const spaceFiles = new Map<string, ReadonlyMap<string, SpaceFileKind> | null>();
  // The projects whose machine opens decks and images too, not pages alone.
  const everyKind = new Set<string>();
  const goneFiles = createGoneFiles();
  const sectionStore = options.projectSections ?? memoryMutedThreads();
  // The projects whose sections the user expanded, and their folders as `<projectId>|<path>`;
  // the rest are collapsed.
  const expandedSections = new Set(sectionStore.load());
  // The user's Space the pages go back to from a project file's page, which is served
  // from the project's own Space: that one is in no list.
  let homeSpaceId: string | null = null;
  // What the Spaces of other machines are called, as last asked: no stream here lists them.
  const namesElsewhere = new Map<string, string>();
  // The projects whose machine answered when their files were last asked for.
  const reached = new Set<string>();

  const track = <T>(promise: Promise<T>): Promise<T> => {
    pending.add(promise);
    const done = () => pending.delete(promise);
    promise.then(done, done);
    return promise;
  };

  const machines = createSpaceMachines(client, options.machineRetryMs);
  /** Asks the machine that has what `payload` names, else the one `near` is on (`SpaceMachines`). */
  const call = <T>(method: string, payload: unknown, near?: string | null): Promise<T> =>
    track(machines.call<T>(method, payload, near));

  // --- what the streams hold ---

  /** What the machine of the open Space is called when it is another one, else null. */
  const elsewhere = () => (spaceId === null ? null : (machines.of(spaceId).machine?.label ?? null));
  const spaceList = (): Space[] => entitiesOf(spaces, "space") as unknown as Space[];
  // The open Space: one of the user's, or a project's own (its files' pages), which the
  // index holds as a `projectSpace` and the list of Spaces leaves out.
  const currentSpace = (): Space | undefined =>
    [...spaceList(), ...(entitiesOf(spaces, "projectSpace") as unknown as Space[])].find(
      (s) => s.id === spaceId,
    );
  const blockById = (id: string) =>
    entityOf(space, "block", id) as unknown as SpaceBlock | undefined;
  const slideById = (id: string | undefined) =>
    id === undefined
      ? undefined
      : (entityOf(space, "slide", id) as unknown as SpaceSlide | undefined);
  const partById = (id: string | null) =>
    id === null ? undefined : (blockById(id) ?? slideById(id));
  const machine = () => options.machineId?.() ?? null;
  const draftStore = options.drafts && machines.drafts(options.drafts, machine);
  const edits = createSpaceEdits({
    call: (_machine, method, payload) => {
      const { spaceId: of, slideId } = payload as { spaceId: string; slideId?: string };
      const deck = of === spaceId ? slideById(slideId)?.deckId : undefined;
      const write = () => call<{ slide: SpaceSlide }>(method, payload);
      return deck === undefined ? write() : deckSaves.save(of, deck, write);
    },
    stored: (id, of) => (of === spaceId ? partById(id) : undefined),
    things: (typed) => {
      if (spaceId !== typed.spaceId || !space.ready) return undefined;
      const { pageId: at } = typed;
      return [...blocksOf(at), ...slidesOf(at), ...commentsOf(at)];
    },
    space: () => ({ machineId: machine(), spaceId }),
    store: draftStore,
    nowMs: options.nowMs ?? Date.now,
    refused: (why) => options.status(why, "error"),
    reason: refusalText,
    changed: () => publish(),
  });
  const pages = (): SpacePage[] => entitiesOf(space, "page") as unknown as SpacePage[];
  const pageById = (id: string | null) => pages().find((page) => page.id === id);
  const blocksOf = (id: string): SpaceBlock[] =>
    (entitiesOf(space, "block") as unknown as SpaceBlock[])
      .filter((block) => block.pageId === id)
      .toSorted(byOrder);
  /** The site a page is published as, if it is. */
  const commentsOf = (id: string): SpaceComment[] =>
    (entitiesOf(space, "comment") as unknown as SpaceComment[]).filter(
      (comment) => comment.pageId === id,
    );

  const decks = (): SpaceDeck[] => entitiesOf(space, "deck") as unknown as SpaceDeck[];
  const deckById = (id: string | null) => decks().find((deck) => deck.id === id);
  /** Whether the Space still has the page or deck, in its trash or not. */
  const isKept = (id: string) => pageById(id) !== undefined || deckById(id) !== undefined;
  const deckSaves = createSpaceDeckSaves((of, id) =>
    of !== spaceId || !space.ready
      ? null
      : {
          deck: deckById(id),
          slide: slideById,
        },
  );
  const slidesOf = (id: string | null): SpaceSlide[] =>
    (entitiesOf(space, "slide") as unknown as SpaceSlide[])
      .filter((slide) => slide.deckId === id)
      .toSorted(byOrder);

  /** Neither the page nor a page above it is in the trash. */
  const isLive = (page: SpacePage): boolean => {
    const seen = new Set<string>();
    let current: SpacePage | undefined = page;
    while (current) {
      if (current.trashedAt !== null) return false;
      if (current.parentPageId === null || seen.has(current.parentPageId)) return true;
      seen.add(current.id);
      current = pageById(current.parentPageId);
    }
    return true;
  };

  /** The live pages depth first, each with its depth. */
  const liveTree = (): Array<{ readonly page: SpacePage; readonly depth: number }> => {
    const live = pages().filter(isLive);
    const ids = new Set(live.map((page) => page.id));
    const out: Array<{ page: SpacePage; depth: number }> = [];
    const walk = (parent: string | null, depth: number) => {
      for (const page of live) {
        const atTop = page.parentPageId === null || !ids.has(page.parentPageId);
        if (parent === null ? atTop : page.parentPageId === parent) {
          out.push({ page, depth });
          walk(page.id, depth + 1);
        }
      }
    };
    walk(null, 0);
    return out;
  };

  const trashed = (): SpacePage[] => pages().filter((page) => page.trashedAt !== null);

  const agentOfPage = (id: string | null) =>
    (entitiesOf(space, "pageAgent") as unknown as SpacePageAgent[]).find(
      (agent) => agent.pageId === id,
    );

  /** What an agent is asked about here: the open page, or the open deck. */
  const askedOn = (): AskedOn | null => {
    if (spaceId === null) return null;
    if (view === "page" && pageId !== null) {
      return { on: "page", spaceId, id: pageId, agent: agentOfPage(pageId) };
    }
    if (view !== "deck" || deckId === null) return null;
    const asked = entitiesOf(space, "deckAgent") as unknown as SpaceDeckAgent[];
    return { on: "deck", spaceId, id: deckId, agent: asked.find(({ id }) => id === deckId) };
  };

  const images = (): SpaceImage[] => entitiesOf(space, "image") as unknown as SpaceImage[];
  const imageById = (id: string | undefined) => images().find((image) => image.id === id);
  const liveImages = () => images().filter((image) => image.trashedAt === null);
  const trashedImages = () => images().filter((image) => image.trashedAt !== null);

  const threadTitle = (threadId: string) =>
    options.threads().find((thread) => thread.id === threadId)?.title ?? "an agent";

  /** The agent that wrote a block or a slide, by its thread's title. */
  const agentOf = (part: SpaceBlock | SpaceSlide): string | null => {
    const author: SpaceAuthor | undefined =
      part.updatedBy?.type === "agent" ? part.updatedBy : part.createdBy;
    return author?.type === "agent" ? threadTitle(author.threadId) : null;
  };

  // --- rows ---

  const width = () => Math.max(10, options.width() - 4);

  const marker = (active: boolean) => (active ? "▸ " : "  ");

  const entryRow = (
    key: string,
    kind: TuiSpaceRow["kind"],
    text: string,
    extra: Partial<TuiSpaceRow> = {},
    fg = palette.text,
  ): TuiSpaceRow => {
    const active = selected[view] === key;
    const drawn = clip(`${marker(active)}${text}`, width());
    const bg = active ? { bg: palette.selectedBg } : {};
    return {
      key,
      kind,
      text: drawn,
      line: styled(chunk(drawn, { fg: active ? palette.text : fg, ...bg, ...extra.line })),
      selected: active,
      first: true,
      ...extra,
    } as TuiSpaceRow;
  };

  const label = (text: string): TuiSpaceRow => ({
    key: `label:${text}`,
    kind: "label",
    text,
    line: styled(chunk(text, { fg: palette.accent, bold: true })),
    selected: false,
    first: true,
  });

  /** Its title, its plot with the numbers, and where the numbers came from. */
  const chartRows = (
    block: SpaceBlock,
    chart: NonNullable<ReturnType<typeof chartData>>,
  ): TuiSpaceRow[] => {
    const key = `block:${block.id}`;
    const active = selected.page === key;
    const bg = active ? { bg: palette.selectedBg } : {};
    const room = width() - 2;
    const row = (lead: string, line: StyledText, text: string, first = false): TuiSpaceRow => ({
      key,
      kind: "block",
      text: `${lead}${text}`,
      line,
      selected: active,
      blockKind: block.kind,
      first,
    });
    const agent = agentOf(block);
    const sources = wrapWords(chart.source === "" ? " " : chart.source, room);
    return [
      ...wrapWords(chart.title === "" ? " " : chart.title, room).map((text, index) => {
        const lead = index === 0 ? marker(active) : "  ";
        return row(
          lead,
          styled(
            chunk(lead, { fg: palette.dim, ...bg }),
            chunk(text, { fg: palette.text, bold: true, ...bg }),
          ),
          text,
          index === 0,
        );
      }),
      ...chartLines(chart, room).map(({ words, bar, number, header }) =>
        row(
          "  ",
          styled(
            chunk("  ", bg),
            chunk(words, { fg: header ? palette.dim : palette.text, ...bg }),
            bar !== "" && chunk(bar, { fg: palette.accent, ...bg }),
            number !== "" && chunk(number, { fg: palette.text, ...bg }),
          ),
          `${words}${bar}${number}`,
        ),
      ),
      ...sources.map((text, index) => {
        const by = index === sources.length - 1 && agent ? `  · ${agent}` : "";
        return row(
          "  ",
          styled(
            chunk("  ", bg),
            chunk(text, { fg: palette.dim, ...bg }),
            by !== "" && chunk(by, { fg: palette.faint, ...bg }),
          ),
          `${text}${by}`,
        );
      }),
    ];
  };

  /**
   * A diagram's source: a code block in "mermaid", or a Mermaid fence the page keeps as
   * written (indented, or with a space before its language).
   */
  const mermaidSource = (block: SpaceBlock) =>
    block.kind === "code" && block.language?.toLowerCase() === "mermaid"
      ? block.text
      : block.kind === "raw"
        ? mermaidFenceSource(block.text)
        : null;

  /** A Mermaid diagram: drawn in characters by the MC, or its source. */
  const diagramRows = (block: SpaceBlock, source: string): TuiSpaceRow[] =>
    linesRows(block, mermaidLines(source, diagrams.get(source), palette, width() - 2).lines);

  /**
   * A table or a code block drawn as the chat draws them (#854): a table boxed with its
   * cells' Markdown, code in the code colour under its language. Math is code the MC
   * fences in `$$`, shown as its source.
   */
  const drawnBlock = (block: SpaceBlock) =>
    block.kind === "table" || (block.kind === "code" && block.language !== "math");

  const drawnBlockRows = (block: SpaceBlock): TuiSpaceRow[] => {
    const room = width() - 2;
    if (block.kind === "table") return linesRows(block, markdownLines(block.text, palette, room));
    const language = block.language ?? "";
    const label = language === "" ? [] : [styled(chunk(language, { fg: palette.dim }))];
    return linesRows(block, [
      ...label,
      ...markdownLines(fenced(block.text, language), palette, room, undefined, codeColours.lines),
    ]);
  };

  /** A block drawn as lines that fit the pane; a line of plain text is cut to it. */
  const linesRows = (block: SpaceBlock, drawn: ReadonlyArray<StyledText>): TuiSpaceRow[] => {
    const key = `block:${block.id}`;
    const active = selected[view] === key;
    const bg = active ? { bg: palette.selectedBg } : {};
    const room = width() - 2;
    const agent = agentOf(block);
    // An empty block still has its row, to select it by.
    const lines = drawn.length > 0 ? drawn : [styled(chunk(" "))];
    return lines.map((line, index) => {
      const first = index === 0;
      const lead = first ? marker(active) : "  ";
      const by = index === lines.length - 1 && agent ? `  · ${agent}` : "";
      // A drawing or a table fits the pane; a line of code or a reason is cut to it, as
      // raw text is.
      const parts =
        line.chunks.length === 1
          ? [{ ...line.chunks[0]!, text: clip(expandTabs(line.chunks[0]!.text), room) }]
          : line.chunks;
      const text = parts.map((part) => part.text).join("");
      return {
        key,
        kind: "block",
        text: `${lead}${text}${by}`,
        line: styled(
          chunk(lead, { fg: palette.dim, ...bg }),
          ...parts.map((part) => ({ ...part, ...bg })),
          by !== "" && chunk(by, { fg: palette.faint, ...bg }),
        ),
        selected: active,
        blockKind: block.kind,
        first,
      } satisfies TuiSpaceRow;
    });
  };

  /**
   * A placed image in words. Its caption names it once the image is gone from the stream.
   * An image by its address is never fetched: its caption and where it is.
   */
  const imagePlaceholder = (block: SpaceBlock): string => {
    if (block.url) return `[image${block.text ? `: ${block.text}` : ""}] ${block.url}`;
    const image = imageById(block.imageId);
    if (!image) return `[image: ${block.text} was deleted]`;
    if (image.trashedAt !== null) return `[image: ${image.name} is in the trash]`;
    const caption = block.text === image.name ? "" : ` ${block.text}`;
    return `[image: ${image.name}]${caption}`;
  };

  /** A listed image: its name, and what it was generated from. */
  const imageText = (image: SpaceImage) =>
    [image.name, image.prompt, image.file && fileText(image.file)].filter(Boolean).join("  · ");

  /**
   * Markdown the page keeps as written: a row per source line behind a gutter, with
   * its leading spaces and never wrapped, so a table or code lines up as in the file.
   * A line wider than the pane is cut short; the block's text stays whole. Math shows
   * this way too.
   */
  const rawRows = (block: SpaceBlock): TuiSpaceRow[] => {
    const key = `block:${block.id}`;
    const active = selected[view] === key;
    const bg = active ? { bg: palette.selectedBg } : {};
    const agent = agentOf(block);
    const room = width() - 2 - Bun.stringWidth(RAW_GUTTER);
    // Math is shown with the fences the MC writes around it.
    const { above, below } = markdownFrame(block, null);
    const lines = [
      ...(above ? [above] : []),
      ...block.text.split("\n").map(expandTabs),
      ...(below ? [below] : []),
    ];
    return lines.map((source, index) => {
      const first = index === 0;
      const lead = `${first ? marker(active) : "  "}${RAW_GUTTER}`;
      const text = clip(source, room);
      const by = index === lines.length - 1 && agent ? `  · ${agent}` : "";
      return {
        key,
        kind: "block",
        text: `${lead}${text}${by}`,
        line: styled(
          chunk(lead, { fg: palette.faint, ...bg }),
          chunk(text === "" ? " " : text, { fg: palette.text, ...bg }),
          by !== "" && chunk(by, { fg: palette.faint, ...bg }),
        ),
        selected: active,
        blockKind: block.kind,
        first,
        ...(first && above ? { above: true } : {}),
      } satisfies TuiSpaceRow;
    });
  };

  // Text drawn as inline Markdown. A section's summary and an image's caption sit inside Markdown the MC writes.
  const drawnKind = (block: SpaceBlock) =>
    !["subpage_link", "image", "details", "details_end", "divider", "generated"].includes(
      block.kind,
    );

  // A block's text drawn, kept by its look and text: rows are built again on every move
  // of the selection, and a page can hold hundreds of blocks.
  const drawnCache = new Map<string, ReturnType<typeof inlineMarkdown>>();
  const drawnText = (text: string, style: ChunkStyle, look: string) => {
    const key = `${look}\u0000${text}`;
    const cached = drawnCache.get(key);
    if (cached) {
      drawnCache.delete(key);
      drawnCache.set(key, cached);
      return cached;
    }
    const drawn = inlineMarkdown(linkifyTimelineUrls(text), palette, style);
    if (drawnCache.size >= 1000) drawnCache.delete(drawnCache.keys().next().value!);
    drawnCache.set(key, drawn);
    return drawn;
  };

  /**
   * What the last edit said of itself, and a concurrent edit that could not be merged,
   * under the words the block kept for the reader to settle (e on the block).
   */
  const belowRows = (block: SpaceBlock): TuiSpaceRow[] => {
    const key = `block:${block.id}`;
    const active = selected[view] === key;
    const bg = active ? { bg: palette.selectedBg } : {};
    const row = (text: string, fg: typeof palette.text): TuiSpaceRow => {
      const drawn = clip(text, width());
      return {
        key,
        kind: "block",
        text: drawn,
        line: styled(chunk(drawn, { fg, ...bg })),
        selected: active,
        blockKind: block.kind,
        checked: block.checked,
        first: false,
      };
    };
    const rows = block.editSummary ? [row(`    ${oneLine(block.editSummary)}`, palette.faint)] : [];
    if (block.conflict) {
      const summary = block.conflict.summary ? ` (${block.conflict.summary})` : "";
      const other = `⚠ not merged${summary}: ${block.conflict.text}`;
      rows.push(
        ...wrapWords(other, width() - 4).map((line, index) =>
          row(`${index === 0 ? "  " : "    "}${line}`, palette.warning),
        ),
        row("    e settles this conflict", palette.faint),
      );
    }
    return rows;
  };

  /** A block's rows with who else is there after its last one, or below when that is full. */
  const markedRows = (rows: TuiSpaceRow[], others: string | undefined): TuiSpaceRow[] => {
    const last = rows.at(-1);
    if (!others || !last) return rows;
    const bg = last.selected ? { bg: palette.selectedBg } : {};
    const beside = `  ◂ ${others}`;
    const fits = Bun.stringWidth(last.text) + Bun.stringWidth(beside) <= width();
    const said = fits ? beside : clip(`  ${beside}`, width());
    const mark = chunk(said, { fg: palette.accent, ...bg });
    return fits
      ? [
          ...rows.slice(0, -1),
          { ...last, text: `${last.text}${said}`, line: { chunks: [...last.line.chunks, mark] } },
        ]
      : [...rows, { ...last, text: said, line: styled(mark), first: false, above: false }];
  };

  /**
   * A block's rows. `item` is where the block sits in its list, from `listItems` over the
   * page's blocks, and `section` the collapsed section it opens or ends (`pageSections`).
   */
  const blockRows = (
    block: SpaceBlock,
    item: SpaceListItem | null = null,
    section?: SpaceSection,
  ): TuiSpaceRow[] => [...drawnRows(block, item, section), ...belowRows(block)];

  const drawnRows = (
    block: SpaceBlock,
    item: SpaceListItem | null,
    section?: SpaceSection,
  ): TuiSpaceRow[] => {
    // A chart this client cannot read shows what it says of itself, as any block does.
    const chart = block.kind === "chart" ? chartData(block.chart) : null;
    if (chart) return chartRows(block, chart);
    const diagram = mermaidSource(block);
    if (diagram !== null) return diagramRows(block, diagram);
    if (drawnBlock(block)) return drawnBlockRows(block);
    if (block.kind === "raw" || block.kind === "code") return rawRows(block);
    const key = `block:${block.id}`;
    const active = selected[view] === key;
    const linked = block.kind === "subpage_link" ? pageById(block.linkedPageId) : undefined;
    const level = block.kind === "heading" ? (block.level ?? 2) : 0;
    const alert = block.kind === "callout" && block.alert ? ALERTS[block.alert] : null;
    const prefix =
      block.kind === "heading"
        ? `${"#".repeat(level)} `
        : block.kind === "callout"
          ? "▌ "
          : block.kind === "subpage_link"
            ? "↳ "
            : block.kind === "details"
              ? section?.open === false
                ? "▸ "
                : "▾ "
              : markdownFrame(block, item).lead;
    const body =
      block.kind === "subpage_link"
        ? (linked?.title ?? (block.text || "(a deleted page)"))
        : block.kind === "image"
          ? imagePlaceholder(block)
          : block.kind === "divider"
            ? "─".repeat(width() - 2)
            : block.kind === "details_end"
              ? section
                ? `└ end of ${section.summary}`
                : "└ end of a section that has no start"
              : block.text;
    const agent = block.kind === "generated" ? "written by its update" : agentOf(block);
    const room = width() - 2 - Bun.stringWidth(prefix);
    // A terminal has one size of type, so a heading's weight steps down with its level.
    const fg =
      block.kind === "heading"
        ? level <= 2
          ? palette.accent
          : level <= 4
            ? palette.text
            : palette.dim
        : block.kind === "subpage_link"
          ? palette.accent
          : block.kind === "divider" || block.kind === "details_end"
            ? palette.faint
            : (block.kind === "checklist" && block.checked) || block.kind === "image"
              ? palette.dim
              : palette.text;
    const style: ChunkStyle = {
      fg,
      bold: block.kind === "heading" || block.kind === "details",
      underline: level === 1,
      strikethrough: block.kind === "checklist" && block.checked,
    };
    const lines = drawnKind(block)
      ? wrapChunks(drawnText(block.text, style, `${block.kind}.${level}.${block.checked}`), room)
      : wrapWords(body === "" ? " " : body, room).map((text) => [chunk(text, style)]);
    const bg = active ? { bg: palette.selectedBg } : {};
    // An alert's kind stands above its text, behind the same bar.
    const bar = alert ? palette[alert.colour] : palette.dim;
    const aboveLead = `${marker(active)}▌ `;
    const aboveRows: TuiSpaceRow[] = alert
      ? [
          {
            key,
            kind: "block",
            text: `${aboveLead}${alert.label}`,
            line: styled(
              chunk(aboveLead, { fg: bar, ...bg }),
              chunk(alert.label, { fg: bar, bold: true, ...bg }),
            ),
            selected: active,
            blockKind: block.kind,
            checked: block.checked,
            first: true,
            above: true,
          },
        ]
      : [];
    // A list item's marker is drawn as the chat draws one, after the indent that nests it.
    const listLead = item != null;
    const indent = listLead ? prefix.length - prefix.trimStart().length : prefix.length;
    const textRows = lines.map((parts, index) => {
      const first = index === 0 && aboveRows.length === 0;
      const last = index === lines.length - 1;
      const lead =
        index === 0 || block.kind === "callout"
          ? `${first ? marker(active) : "  "}${prefix}`
          : `  ${" ".repeat(Bun.stringWidth(prefix))}`;
      const by = last && agent ? `  · ${agent}` : "";
      const words = parts.length === 0 ? [chunk(" ", style)] : parts;
      const cut = index === 0 && listLead ? lead.length - prefix.length + indent : lead.length;
      return {
        key,
        kind: "block",
        text: `${lead}${plainText({ chunks: parts })}${by}`,
        line: styled(
          chunk(lead.slice(0, cut), { fg: bar, ...bg }),
          cut < lead.length && chunk(lead.slice(cut), { fg: palette.accent, bold: true, ...bg }),
          ...words.map((part) => ({ ...part, ...bg })),
          by !== "" && chunk(by, { fg: palette.faint, ...bg }),
        ),
        selected: active,
        blockKind: block.kind,
        checked: block.checked,
        first,
      } satisfies TuiSpaceRow;
    });
    return [...aboveRows, ...textRows];
  };

  const drafts = () => edits.drafts(machine(), spaceId ?? "");
  /**
   * Typed text the MC refused, by the blocks of `page`, or the slides of that deck, it was
   * for; "" holds the rest.
   */
  const draftRows = (page: string, shown: ReadonlySet<string>) =>
    Map.groupBy(
      drafts().filter((draft) => draft.pageId === page),
      (draft) => (draft.blockId !== null && shown.has(draft.blockId) ? draft.blockId : ""),
    );
  const draftRow = (draft: SpaceDraft) =>
    entryRow(
      `draft:${draft.id}`,
      "draft",
      `✎ not saved · e retry · w copy · d drop: ${oneLine(draft.text)}`,
      {},
      palette.warning,
    );

  /** A note above a page's blocks, wrapped. Not selectable. */
  const noteRows = (key: string, text: string, fg: typeof palette.text): TuiSpaceRow[] =>
    wrapWords(text, width() - 2).map((line, index) => {
      const drawn = `  ${line}`;
      return {
        key: `label:${key}`,
        kind: "label",
        text: drawn,
        line: styled(chunk(drawn, { fg })),
        selected: false,
        first: index === 0,
      };
    });

  /** What a project is called, with its machine when that is another one. */
  const projectTitle = (projectId: string, on = " on ") => {
    const label = machines.of(projectId).machine?.label;
    const known = options.projects?.().find((project) => project.id === projectId);
    return `${known?.title ?? "its project"}${label ? `${on}${label}` : ""}`;
  };
  /** The project of a file something in the open Space is, as the list of projects names it. */
  const fileProject = (file: { readonly projectId: string }) =>
    machines.keyNear(spaceId ?? "", file.projectId);

  /** The file an image is, beside its name. */
  const fileText = (file: NonNullable<SpaceImage["file"]>) =>
    `the file ${pathLine(file.path)} of ${projectTitle(fileProject(file))}${file.missing ? ", gone: it shows as it last was" : ""}`;

  /**
   * The project file the open page or deck is: its path, that it is gone, and what the file won
   * over. A deck has no history, so what it won over is kept only as text that was not saved.
   */
  const fileRows = ({ file }: SpacePage | SpaceDeck): TuiSpaceRow[] => {
    if (!file) return [];
    const deck = view === "deck";
    return [
      ...noteRows(
        "file:path",
        `File: ${pathLine(file.path)} of ${projectTitle(fileProject(file))} · f opens it`,
        palette.dim,
      ),
      ...(file.missing
        ? noteRows(
            "file:missing",
            deck
              ? "The file is gone: the deck keeps what it said, and takes the file as it is when it comes back. A deck has no history, so edits made until then are not kept."
              : "The file is gone: the page keeps what it said, and follows the file when it comes back. · C makes an ordinary page of it in a Space · y copies it",
            palette.warning,
          )
        : []),
      ...(file.conflictAt
        ? noteRows(
            "file:conflict",
            deck
              ? `The file changed under an edit (${clockText(file.conflictAt)}), and the deck took the file. A deck has no history: what you typed here stays below as not saved.`
              : `The file changed under your edit (${clockText(file.conflictAt)}): what you typed is a version in the page's history · h`,
            palette.warning,
          )
        : []),
    ];
  };

  /** What the open page's update is and how it last went, above its blocks. Not selectable. */
  const updateRows = (page: SpacePage): TuiSpaceRow[] => {
    const update = page.schedule;
    if (!update) return [];
    const note = (key: string, text: string, fg: typeof palette.text) =>
      noteRows(`update:${key}`, text, fg);
    const cadence = cadenceText(update.cadence);
    const when = !isLive(page)
      ? `${cadence} · stopped while this page is in the trash`
      : !update.enabled
        ? `${cadence} · paused`
        : update.nextRunAt
          ? `${cadence} · next run ${clockText(update.nextRunAt)}`
          : cadence;
    const written =
      update.lastRunStatus === "running"
        ? "Writing now…"
        : page.writtenAt
          ? `Last written ${clockText(page.writtenAt)}`
          : "Not written yet";
    return [
      ...note("instruction", `⟳ ${update.instruction}`, palette.text),
      ...note("when", when, palette.dim),
      ...note("written", written, palette.dim),
      ...(update.lastRunStatus === "failed"
        ? note(
            "failed",
            `Last run failed: ${update.lastRunError ?? "unknown error"}`,
            palette.error,
          )
        : []),
    ];
  };

  /** The comments' rows, each thread together; `where` is said of every comment that starts one. */
  const commentRows = (
    comments: ReadonlyArray<SpaceComment>,
    agent: SpacePageAgent | undefined,
    where = "",
  ): TuiSpaceRow[] =>
    commentThreads(comments).flatMap(({ comment, answer }) => {
      const key = `comment:${comment.id}`;
      const active = selected.page === key;
      const resolved = comment.resolvedAt !== null;
      const { author } = comment;
      const bg = active ? { bg: palette.selectedBg } : {};
      return commentLines({
        comment,
        answer,
        author: author.type === "agent" ? threadTitle(author.threadId) : null,
        note: `${answer ? "" : where}${askedNote(comment, agent, options.threads())}`,
        marker: marker(active),
        width: width(),
      }).map((text, index): TuiSpaceRow => ({
        key,
        kind: "comment",
        text,
        line: styled(chunk(text, { fg: resolved ? palette.faint : palette.dim, ...bg })),
        selected: active,
        resolved,
        first: index === 0,
      }));
    });

  /** The path of the file the page in the history is, for its versions read from it. */
  const fileOfHistory = () => {
    const path = pageById(pageId)?.file?.path;
    return path ? ` ${path}` : "";
  };

  const versionRow = (entry: SpacePageVersion, newest: boolean): TuiSpaceRow => {
    const by =
      entry.author.type === "agent"
        ? (entry.threadTitle ?? "an agent")
        : entry.author.type === "schedule"
          ? "The page's update"
          : entry.author.type === "file"
            ? `The project file${fileOfHistory()}`
            : "You";
    const current = newest ? " · current" : "";
    const source = entry.restoredFromAt ? ` · restored from ${when(entry.restoredFromAt)}` : "";
    return entryRow(
      `version:${entry.version}`,
      "version",
      `${when(entry.at)}  ${by}${current}${source}`,
    );
  };

  /** A slide in its deck: its number and title, then its body. */
  const slideRows = (slide: SpaceSlide, index: number): TuiSpaceRow[] => {
    const key = `slide:${slide.id}`;
    const active = selected.deck === key;
    const bg = active ? { bg: palette.selectedBg } : {};
    const agent = agentOf(slide);
    const by = agent === null ? "" : clip(`  · ${agent}`, Math.floor(width() / 2));
    const titled = `${marker(active)}${index + 1}. ${slide.title || UNTITLED}`;
    const head = clip(titled, width() - Bun.stringWidth(by));
    const lead = "     ";
    const room = width() - lead.length;
    const body =
      slide.body === ""
        ? []
        : slide.body.split("\n").flatMap((line) => wrapWords(line === "" ? " " : line, room));
    const image = slideImages.text(slide);
    if (image !== null) body.push(...wrapWords(image, room));
    return [
      {
        key,
        kind: "slide",
        text: `${head}${by}`,
        line: styled(
          chunk(head, { fg: slide.title === "" ? palette.dim : palette.text, bold: true, ...bg }),
          by !== "" && chunk(by, { fg: palette.faint, ...bg }),
        ),
        selected: active,
        first: true,
      },
      ...body.map((line): TuiSpaceRow => ({
        key,
        kind: "slide",
        text: `${lead}${line}`,
        line: styled(chunk(`${lead}${line}`, { fg: palette.dim, ...bg })),
        selected: active,
        first: false,
      })),
    ];
  };

  /** The slide on show as text: its title, then its body. Nothing here is selected. */
  const presenterRows = (): TuiSpaceRow[] => {
    const slide = slidesOf(deckId)[shownIndex];
    if (!slide) return [];
    const row = (text: string, style: Parameters<typeof chunk>[1]): TuiSpaceRow => ({
      key: `label:${text}`,
      kind: "label",
      text,
      line: styled(chunk(text, style)),
      selected: false,
      first: true,
    });
    const lines = slide.body === "" ? [] : slide.body.split("\n");
    const image = slideImages.text(slide);
    return [
      row(slide.title || UNTITLED, { fg: palette.accent, bold: true }),
      row(" ", { fg: palette.text }),
      ...lines
        .flatMap((line) => wrapWords(line === "" ? " " : line, width()))
        .map((line) => row(line, { fg: palette.text })),
      ...(image === null
        ? []
        : wrapWords(`${image} · v shows it`, width()).map((line) =>
            row(line, { fg: palette.dim }),
          )),
    ];
  };

  /**
   * A section for each of this MC's projects with Space files, after the Space's own
   * entries; an expanded one lists its files by folder, an expanded folder its own.
   */
  const projectSectionRows = (): TuiSpaceRow[] =>
    (options.projects?.() ?? []).flatMap((project) => {
      const paths = spaceFiles.get(project.id);
      const gone = goneFiles.of(project.id);
      if (!paths || (paths.size === 0 && gone.length === 0)) return [];
      const expanded = expandedSections.has(project.id);
      const head = `${expanded ? "▾" : "▸"} ${projectTitle(project.id, " · ")}`;
      const rows = [entryRow(`project:${project.id}`, "project", head, {}, palette.accent)];
      if (!expanded) return rows;
      const tree = buildFileTree(
        [...paths.keys()].map((path) => ({ path, additions: 0, deletions: 0 })),
      );
      const collapsed = new Set(
        collectDirPaths(tree).filter((path) => !expandedSections.has(`${project.id}|${path}`)),
      );
      for (const node of flattenFileTree(tree, collapsed)) {
        if (node.kind === "file") {
          const kind = paths.get(node.path) ?? "page";
          const is = kind === "page" ? "" : `  · ${kindName(kind)}`;
          const text = `${"  ".repeat(node.depth + 1)}${pathLine(node.name)}${is}`;
          rows.push(entryRow(`file:${project.id}|${node.path}`, "file", text));
        } else {
          // The arrow in the indent, so a folder's name lines up with its siblings' files.
          const head = `${"  ".repeat(node.depth)}${node.collapsed ? "▸" : "▾"} ${node.name}/`;
          rows.push(entryRow(`folder:${project.id}|${node.path}`, "folder", head, {}, palette.dim));
        }
      }
      for (const file of gone) {
        const text = `  ${goneFileText(file)}`;
        rows.push(entryRow(goneFileKey(project.id, file), "file", text, {}, palette.warning));
      }
      return rows;
    });

  /** Every row of the open level, before the selection is applied. */
  const allRows = (): TuiSpaceRow[] => {
    if (view === "spaces") {
      return spaceList().map((entry) => entryRow(`space:${entry.id}`, "space", entry.name));
    }
    if (view === "pages") {
      const rows = liveTree().map(({ page, depth }) =>
        entryRow(`page:${page.id}`, "page", `${"  ".repeat(depth)}${page.title}`, { depth }),
      );
      const liveDecks = decks().filter((deck) => deck.trashedAt === null);
      if (liveDecks.length > 0) {
        rows.push(label("Decks"));
        for (const deck of liveDecks) rows.push(entryRow(`deck:${deck.id}`, "deck", deck.title));
      }
      rows.push(...projectSectionRows());
      const bin = trashed();
      const deckBin = decks().filter((deck) => deck.trashedAt !== null);
      if (bin.length > 0 || deckBin.length > 0) {
        rows.push(label("Trash"));
        for (const page of bin) {
          rows.push(entryRow(`trash:${page.id}`, "trashed", page.title, {}, palette.dim));
        }
        for (const deck of deckBin) {
          rows.push(entryRow(`decktrash:${deck.id}`, "trashed", deck.title, {}, palette.dim));
        }
      }
      // Under its page or deck, but for those of one deleted for good.
      const homeless = space.ready ? drafts().filter((draft) => !isKept(draft.pageId)) : [];
      if (homeless.length > 0) rows.push(label("Typed on a page that is gone"));
      for (const draft of homeless) rows.push(draftRow(draft));
      return rows;
    }
    if (view === "history") {
      const rows = (history?.versions ?? []).map((entry, index) => versionRow(entry, index === 0));
      if (history?.nextBefore != null) rows.push(entryRow("more:more", "more", "Load more…"));
      return rows;
    }
    if (view === "search") {
      return (searchState?.results ?? []).map((hit) => {
        const suffix = hit.snippet ? ` — ${clip(hit.snippet.replace(/\s+/g, " "), 80)}` : "";
        return entryRow(`searchHit:${hit.pageId}`, "searchHit", `${hit.title}${suffix}`);
      });
    }
    if (view === "links") {
      const rows: TuiSpaceRow[] = [];
      if (!linksState?.deadOnly) {
        if ((linksState?.outgoing.length ?? 0) > 0) {
          rows.push(label("Outgoing links"));
          for (const [i, item] of (linksState?.outgoing ?? []).entries()) {
            const title = item.targetTitle ?? item.label ?? item.raw;
            const status = item.dead
              ? ` [dead: ${item.reason === "trashed" ? "in trash" : "missing"}]`
              : "";
            // Keyed by position: one page can link to the same target twice.
            const key = item.dead || !item.targetPageId ? `linkDead:${i}` : `link:${i}`;
            rows.push(
              entryRow(key, "link", `${title}${status}`, {}, item.dead ? palette.dim : undefined),
            );
          }
        }
        if ((linksState?.backlinks.length ?? 0) > 0) {
          rows.push(label("Backlinks"));
          for (const [i, item] of (linksState?.backlinks ?? []).entries()) {
            const snippet = item.snippet ? ` — ${clip(item.snippet.replace(/\s+/g, " "), 70)}` : "";
            rows.push(
              entryRow(
                `backlink:${item.sourcePageId}|${i}`,
                "backlink",
                `${item.sourceTitle}${snippet}`,
              ),
            );
          }
        }
      }
      if ((linksState?.deadLinks.length ?? 0) > 0) {
        rows.push(label("Dead links in Space"));
        for (const [i, item] of (linksState?.deadLinks ?? []).entries()) {
          const target = item.targetTitle ?? item.label ?? item.raw;
          const why = item.reason === "trashed" ? "in trash" : "missing";
          rows.push(
            entryRow(
              `deadLink:${item.sourcePageId}|${i}`,
              "deadLink",
              `${item.sourceTitle} → ${target} (${why})`,
              {},
              palette.dim,
            ),
          );
        }
      }
      return rows;
    }
    if (view === "version") {
      const read = reading?.blocks ?? [];
      const items = listItems(read);
      const sections = pageSections(read, chosenSections());
      return read.flatMap((block, index) =>
        sections.hidden.has(block.id)
          ? []
          : blockRows(block, items[index], sections.at.get(block.id)),
      );
    }
    if (view === "deck") {
      const slides = slidesOf(deckId);
      const unsaved = draftRows(deckId ?? "", new Set(slides.map((slide) => slide.id)));
      const deck = deckById(deckId);
      return [
        ...(deck ? fileRows(deck) : []),
        ...sites.lines("deck", deckId).map(label),
        ...slides.flatMap((slide, index) => [
          ...slideRows(slide, index),
          ...(unsaved.get(slide.id) ?? []).map(draftRow),
        ]),
        ...(unsaved.get("") ?? []).map(draftRow),
      ];
    }
    if (view === "present") return presenterRows();
    if (view === "image") return [];
    if (view === "images") {
      const rows = liveImages().map((image) =>
        entryRow(`image:${image.id}`, "image", imageText(image)),
      );
      const bin = trashedImages();
      if (bin.length > 0) {
        rows.push(label("Trash"));
        for (const image of bin) {
          rows.push(
            entryRow(`imageTrash:${image.id}`, "trashedImage", imageText(image), {}, palette.dim),
          );
        }
      }
      return rows;
    }
    const id = pageId;
    if (id === null) return [];
    const comments = commentsOf(id);
    const blocks = blocksOf(id);
    const open = pageById(id);
    const rows: TuiSpaceRow[] = [
      ...(open ? fileRows(open) : []),
      ...(open ? updateRows(open) : []),
      ...sites.lines("page", id).map(label),
    ];
    const decorateHighlighted = (blockRowList: TuiSpaceRow[], blockId: string): TuiSpaceRow[] => {
      if (highlightedBlockId !== blockId) return blockRowList;
      return blockRowList.map((row) => ({
        ...row,
        highlighted: true,
        line: {
          chunks: row.line.chunks.map((part, idx) =>
            idx === 0
              ? { ...part, fg: palette.accent, bg: palette.selectedBg }
              : { ...part, bg: palette.selectedBg },
          ),
        },
      }));
    };
    const items = listItems(blocks);
    const sections = pageSections(blocks, chosenSections());
    const said = Map.groupBy(comments, (comment) => comment.blockId);
    const unsaved = draftRows(
      id,
      new Set(blocks.flatMap((block) => (sections.hidden.has(block.id) ? [] : [block.id]))),
    );
    const agent = agentOfPage(pageId);
    const others = presence.marks(blocks, sections.hidden);
    for (const [index, block] of blocks.entries()) {
      if (sections.hidden.has(block.id)) continue;
      const drawn = markedRows(
        blockRows(block, items[index], sections.at.get(block.id)),
        others.get(block.id),
      );
      rows.push(...decorateHighlighted(drawn, block.id));
      for (const draft of unsaved.get(block.id) ?? []) rows.push(draftRow(draft));
      rows.push(...commentRows(said.get(block.id) ?? [], agent));
    }
    for (const draft of unsaved.get("") ?? []) rows.push(draftRow(draft));
    const onPage = comments.filter((comment) => comment.blockId === null);
    // A restore can take a block away and leave its comments, until it comes back.
    const here = new Set<string | null>(blocks.map((block) => block.id));
    const orphaned = comments.filter(
      (comment) => comment.blockId !== null && !here.has(comment.blockId),
    );
    if (onPage.length + orphaned.length > 0) {
      rows.push(label("Comments"));
      rows.push(...commentRows(onPage, agent));
      rows.push(...commentRows(orphaned, agent, " · on a block no longer on this page"));
    }
    return rows;
  };

  /** The keys that can be selected, in order. */
  const entryKeys = (rows: ReadonlyArray<TuiSpaceRow>): string[] =>
    rows.filter((row) => row.kind !== "label" && row.first).map((row) => row.key);

  /** Keep the selection on an entry that exists: its own, else the one at its last index. */
  const settleSelection = () => {
    const keys = entryKeys(allRows());
    const current = selected[view];
    const index = current === null ? -1 : keys.indexOf(current);
    if (index >= 0) {
      selectedIndex[view] = index;
      return;
    }
    selected[view] = keys[Math.min(selectedIndex[view], keys.length - 1)] ?? null;
    selectedIndex[view] = Math.max(0, keys.indexOf(selected[view] ?? ""));
  };

  const selectedEntry = (): { readonly kind: string; readonly id: string } | null => {
    const key = selected[view];
    if (key === null) return null;
    const at = key.indexOf(":");
    return { kind: key.slice(0, at), id: key.slice(at + 1) };
  };

  // --- publishing ---

  const titleText = (): string => {
    if (view === "spaces") return "spaces";
    const on =
      elsewhere() === null ? "" : ` · on ${elsewhere()}${spaceAway ? ", out of reach" : ""}`;
    const name = `${currentSpace()?.name ?? namesElsewhere.get(spaceId ?? "") ?? ""}${on}`;
    if (view === "pages") return `space · ${name}`;
    if (view === "deck" || view === "present") {
      const deck = deckById(deckId);
      if (view === "present") {
        const position = `${shownIndex + 1} / ${slidesOf(deckId).length}`;
        return `present · ${deck?.title ?? ""} · ${position}`;
      }
      return `deck · ${deck?.title ?? ""}${deck?.trashedAt ? " · in the trash" : ""}${sites.titled("deck", deckId)}${on}`;
    }
    if (view === "images") return `images · ${name}`;
    if (view === "image") {
      const file = imageById(imageOnShow?.id)?.file;
      return `image · ${oneLine(imageView.name())}${file ? ` · ${fileText(file)}` : ""}`;
    }
    const page = pageById(pageId);
    if (view === "history") return `history · ${page?.title ?? ""}`;
    if (view === "search") return `search · ${name} · ${searchState?.query ?? ""}`;
    if (view === "links")
      return linksState?.deadOnly ? `dead links · ${name}` : `links · ${page?.title ?? name}`;
    if (view === "version") {
      return `version · ${reading?.title ?? ""} · ${reading ? when(reading.at) : ""}`;
    }
    const from = page?.sourceThreadId ? ` · from ${threadTitle(page.sourceThreadId)}` : "";
    const bin = page && !isLive(page) ? " · in the trash" : "";
    return `page · ${page?.title ?? ""}${from}${bin}${sites.titled("page", pageId)}${on}`;
  };

  const feedState = (): { status: TuiSpaceState["status"]; message: string } => {
    const error = view === "spaces" ? spacesError : spaceError;
    if (error !== null) return { status: "error", message: error };
    const feed = view === "spaces" ? spaces : space;
    if (!feed.ready && spaceAway && view !== "spaces") {
      return { status: "error", message: `${elsewhere()} cannot be reached.` };
    }
    if (!feed.ready) return { status: "loading", message: "Loading…" };
    return { status: "ready", message: "" };
  };

  // A search hit's mark stays until the reader moves the selection (which also covers paging) or
  // another page or view opens; the reveal that sets it never clears it.
  const clearHighlight = () => {
    highlightedBlockId = null;
  };

  const markHighlighted = (blockId: string) => {
    highlightedBlockId = blockId;
  };

  const settlePendingReveal = () => {
    if (!pendingReveal) return;
    if (view !== "page" || pageId !== pendingReveal.pageId) {
      pendingReveal = null;
      return;
    }
    const target = pendingReveal.blockId;
    // A deferred link can settle on a page trashed in the meantime: say so, mark nothing.
    const opened = pageById(pageId);
    if (opened && !isLive(opened)) {
      const label = pendingReveal.title.trim() || opened.title.trim();
      pendingReveal = null;
      options.status(
        label ? `"${label}" is in the trash.` : "Linked page is in the trash.",
        "info",
      );
      return;
    }
    const blocks = blocksOf(pageId);
    if (blocks.some((block) => block.id === target)) {
      pendingReveal = null;
      for (const section of pageSections(blocks, chosenSections()).around(target)) {
        chosenSections().set(section.id, true);
      }
      selected.page = `block:${target}`;
      centerReveal = true;
      markHighlighted(target);
      return;
    }
    if (space.ready) {
      pendingReveal = null;
      selected.page = null;
      selectedIndex.page = 0;
      top = 0;
    }
  };

  const publish = () => {
    followViewers();
    syncPrompt();
    if (!open) {
      options.publish(CLOSED);
      return;
    }
    settlePendingReveal();
    if (imageToSelect !== null && imageById(imageToSelect)) {
      selected.images = `image:${imageToSelect}`;
      imageToSelect = null;
    }
    settleSelection();
    if (view === "page" && space.ready) presence.at(anchorBlock());
    const rows = allRows();
    const viewers = presence.viewers();
    let { status, message } = feedState();
    if (status === "ready" && view === "search") {
      if (searchState?.failed) {
        status = "error";
        message = "Search failed · / tries again";
      } else if (rows.length === 0) {
        message = searchState?.loading
          ? "Searching…"
          : `No pages match “${searchState?.query ?? ""}”`;
      }
    } else if (status === "ready" && view === "links") {
      if (linksState?.failed) {
        status = "error";
        message = "Links could not be loaded · b tries again";
      } else if (rows.length === 0) {
        message = linksState?.loading
          ? "Loading links…"
          : linksState?.deadOnly
            ? "No dead links in this Space"
            : "No links or backlinks for this page yet";
      }
    } else if (status === "ready" && view === "history") {
      const page = pageById(pageId);
      if (history?.failed) {
        status = "error";
        message = "The history could not be loaded · h tries again";
      } else if (rows.length === 0) {
        message = history?.loading ? "Loading…" : "This page has no versions yet";
      } else if (page && !isLive(page)) {
        message = "This page is in the trash: restore it to bring back a version.";
      }
    } else if (status === "ready" && rows.length === 0) {
      message =
        view === "spaces"
          ? "No Spaces yet · n makes one"
          : view === "pages"
            ? "No pages yet · n makes one · s makes a deck · i imports Markdown · t writes one from a thread"
            : view === "version"
              ? "This version has no blocks"
              : view === "deck"
                ? "This deck has no slides · n adds one"
                : view === "images"
                  ? "No images yet · n generates one · i adds one from a file"
                  : "An empty page · n adds a block";
    }
    if (view === "image") message = imageView.message();
    if (status === "ready") {
      const agent = askedOn()?.agent;
      if (agent) {
        const threads = options.threads();
        message = agentLine(agent, threads);
        if (agent.status === "failed") status = "error";
        else if (agentWait(agent, threads)) status = "waiting";
      }
    }
    // Window the rows around the selection, under a message that may wrap and who else is here.
    const messageRows = message === "" ? 0 : wrapWords(message, width()).length;
    const room = Math.max(
      1,
      options.height() - SPACE_CHROME_ROWS - messageRows - (viewers === "" ? 0 : 1),
    );
    const first = rows.findIndex((row) => row.selected);
    const last = rows.findLastIndex((row) => row.selected);
    if (centerReveal && first >= 0) {
      centerReveal = false;
      const span = last - first + 1;
      top = span >= room ? first : Math.max(0, Math.floor((first + last) / 2 - room / 2));
    } else if (first >= 0 && last - first + 1 > room) {
      top = Math.max(first, Math.min(top, last - room + 1));
    } else if (first >= 0) {
      if (first < top) top = first;
      if (last >= top + room) top = Math.max(0, Math.min(first, last - room + 1));
    }
    top = Math.max(0, Math.min(top, Math.max(0, rows.length - room)));
    rowsOnShow = room;
    messageShown = message;
    options.publish({
      open: true,
      view,
      title: titleText(),
      hint:
        view === "page"
          ? (keyed(options.keyName?.("space.prompt", "space") ?? null, "write")
              .map((part) => `  ${part} · ${HINTS.page.trimStart()}`)
              .at(0) ?? HINTS.page)
          : HINTS[view],
      status,
      viewers,
      message,
      rows: rows.slice(top, top + room),
      image: view === "image" ? imageView.fitted(width(), room) : null,
    });
  };
  const stopDiagrams = diagrams.listen(() => {
    if (open) publish();
  });
  const stopCodeColours = codeColours.listen(() => {
    if (open) publish();
  });

  // --- streams ---

  // Being subscribed is being on the page, so only while the page shows.
  const followViewers = () => {
    const page = open && view === "page" && spaceId !== null && !spaceAway ? pageId : null;
    presence.follow(page === null ? null : JSON.stringify([spaceId, page]), () => {
      const at = machines.of(spaceId ?? "");
      return { client: at.client, spaceId: at.id, pageId: page ?? "" };
    });
  };

  const followSpaces = () => {
    if (unsubscribeSpaces) return;
    spaces = EMPTY_STREAM_ENTITIES;
    spacesError = null;
    let live = true;
    const stop = client.subscribeMcStream(
      SPACES_STREAM_ID,
      (frame) => {
        if (!live) return;
        spaces = foldStreamEntities(spaces, frame);
        onSpacesChanged();
      },
      (message) => {
        if (!live) return;
        spacesError = message;
        publish();
      },
    );
    unsubscribeSpaces = () => {
      live = false;
      stop();
    };
  };

  const followSpace = (id: string) => {
    stopSpace();
    edits.reload();
    unsubscribeSpace = machines.follow(id, {
      stream: spaceStreamId,
      frame: (frame) => {
        space = foldStreamEntities(space, frame);
        deckSaves.changed();
        onSpaceChanged();
      },
      failed: (message) => {
        spaceError = message;
        publish();
      },
      // What it last said stays, and what is typed is kept by `edits` until it answers.
      away: (away) => {
        spaceAway = away;
        const kept = "the page stays as it was, and what you type is kept";
        options.status(
          away ? `${elsewhere()} cannot be reached: ${kept}.` : `${elsewhere()} is back.`,
          "info",
        );
        publish();
      },
    });
  };

  const stopSpace = () => {
    unsubscribeSpace?.();
    unsubscribeSpace = null;
    space = EMPTY_STREAM_ENTITIES;
    spaceError = null;
    spaceAway = false;
  };

  // The open Space went away (deleted here or elsewhere): back to the Spaces.
  const onSpacesChanged = () => {
    // This machine's list says nothing about a Space on another one.
    if (spaceId !== null && elsewhere() === null && spaces.ready && !currentSpace()) {
      options.status(`The Space was deleted.`, "info");
      leaveSpace();
    }
    publish();
  };

  // The open page went away (deleted for good): back to the tree.
  const onSpaceChanged = () => {
    const showingPageLinks = view === "links" && linksState !== null && !linksState.deadOnly;
    const onPage =
      view === "page" ||
      view === "history" ||
      view === "version" ||
      (view === "image" && (imageFrom === "page" || imageFrom === "version")) ||
      showingPageLinks;
    const watchedPageId = showingPageLinks ? (linksState?.pageId ?? null) : pageId;
    if (onPage && space.ready && !pageById(watchedPageId)) {
      closeHistory();
      closeSearch();
      closeLinks();
      pageId = null;
      // A project's own Space has no pages to show but its files'.
      if (!spaceList().some((entry) => entry.id === spaceId)) {
        goHome(null);
        return;
      }
      generation += 1;
      view = "pages";
      top = 0;
    }
    // Any edit in the Space may be one to this page; the stream does not carry versions.
    if (history && historyTimer === null) {
      historyTimer = setTimeout(() => {
        historyTimer = null;
        askHistory();
      }, HISTORY_REFRESH_MS);
    }
    // Any edit, rename, trash or restore in the Space can add, change or break links.
    if (view === "links" && linksState) {
      if (linksRefreshing) {
        linksRefreshAgain = true;
      } else if (linksTimer === null) {
        linksTimer = setTimeout(() => {
          linksTimer = null;
          refreshLinks();
        }, linksRefreshMs);
      }
    }
    const deckLevel = view === "image" ? imageFrom : view;
    if ((deckLevel === "deck" || deckLevel === "present") && space.ready && !deckById(deckId)) {
      deckId = null;
      // As for a page: a project's own Space has nothing else to show.
      if (!spaceList().some((entry) => entry.id === spaceId)) {
        goHome(null);
        return;
      }
      generation += 1;
      view = "pages";
      top = 0;
    } else if (deckLevel === "present") followShownSlide();
    if (view === "image" && imageOnShow) {
      const image = imageById(imageOnShow.id);
      if (image?.file && image.file.hash !== imageOnShow.hash) drawSpaceImage(image);
    }
    publish();
  };

  /** Stays on the slide on show, or the one at its place if it went; a deck that went stops it. */
  const followShownSlide = () => {
    const slides = slidesOf(deckId);
    if (slides.length === 0 || deckById(deckId)?.trashedAt) {
      view = "deck";
      top = 0;
      return;
    }
    const at = slides.findIndex((slide) => slide.id === shownSlideId);
    shownIndex = at >= 0 ? at : Math.min(shownIndex, slides.length - 1);
    shownSlideId = slides[shownIndex]!.id;
  };

  // --- navigation ---

  /** Opens a Space at `then`, its pages' selection on `select` when given. */
  const openSpace = (id: string, then: TuiSpaceView = "pages", select: string | null = null) => {
    generation += 1;
    imageToSelect = null;
    if (spaceList().some((entry) => entry.id === id)) homeSpaceId = id;
    if (spaceId !== id) {
      closeHistory();
      closeSearch();
      closeLinks();
      spaceId = id;
      selected.pages = null;
      selectedIndex.pages = 0;
      selected.images = null;
      selectedIndex.images = 0;
      followSpace(id);
    }
    if (select !== null) selected.pages = select;
    view = then;
    top = 0;
    publish();
  };

  /** Opens a page; `key` is its row in the tree (a trashed page's is `trash:<id>`). */
  const openPage = (
    id: string,
    key = `page:${id}`,
    blockId: string | null = null,
    title = "",
    resetSelection = false,
  ) => {
    generation += 1;
    clearHighlight();
    pendingReveal = blockId && blockId.length > 0 ? { pageId: id, blockId, title } : null;
    // A search hit without a block lands at the page top even when that page is already open.
    if (pageId !== id || (resetSelection && !pendingReveal)) {
      selected.page = null;
      selectedIndex.page = 0;
      nextKind = "paragraph";
    }
    pageId = id;
    prompting = false;
    selected.pages = key;
    view = "page";
    top = 0;
    publish();
    askTarget();
    // A file may have changed with nothing watching it (an editor, a pull): read it again.
    // What it brings shows on the stream; a refusal leaves the page as it was.
    if (pageById(id)?.file && spaceId !== null) {
      call(WS_METHODS.spacePageSyncFile, { spaceId, pageId: id }).catch(() => {});
    }
  };

  /** Opens a deck; `key` is its row in the list (a trashed deck's is `decktrash:<id>`). */
  const openDeck = (id: string, key = `deck:${id}`) => {
    generation += 1;
    clearHighlight();
    pendingReveal = null;
    if (deckId !== id) {
      selected.deck = null;
      selectedIndex.deck = 0;
    }
    deckId = id;
    selected.pages = key;
    prompting = false;
    view = "deck";
    top = 0;
    publish();
    askTarget();
  };

  /** Shows a deck's first slide, or says why it cannot. */
  /** The open deck, or the one selected in the tree. */
  const deckInView = (): string | null => {
    if (view === "deck") return deckId;
    const entry = selectedEntry();
    return entry?.kind === "deck" || entry?.kind === "decktrash" ? entry.id : null;
  };

  const present = () => {
    const id = deckInView();
    if (id === null) {
      options.status("Select a deck to present it.", "info");
      return;
    }
    const slides = slidesOf(id);
    if (deckById(id)?.trashedAt) {
      options.status("Restore this deck from the trash to present it.", "info");
    } else if (slides.length === 0) {
      options.status("This deck has no slides to present.", "info");
    } else {
      if (view !== "deck") openDeck(id);
      shownSlideId = slides[0]!.id;
      shownIndex = 0;
      view = "present";
      top = 0;
      publish();
    }
  };

  /** One slide on or back; stops at either end. */
  const stepSlide = (by: number) => {
    const slides = slidesOf(deckId);
    const next = Math.max(0, Math.min(slides.length - 1, shownIndex + by));
    if (next === shownIndex) return;
    shownIndex = next;
    shownSlideId = slides[next]!.id;
    top = 0;
    publish();
  };

  const leavePresenter = () => {
    view = "deck";
    top = 0;
    publish();
  };

  /** Gives an image the pane, or says why this terminal cannot. */
  const canShowImage = (): boolean => {
    if (!["page", "version", "images", "deck", "present"].includes(view)) return false;
    if (!options.drawsImages) {
      options.status(
        "This terminal cannot draw images; the desktop and the phone show them.",
        "info",
      );
      return false;
    }
    imageFrom = view as typeof imageFrom;
    view = "image";
    return true;
  };

  /** Shows an image, asked for by the user: nothing on a page is fetched before that. */
  const showImage = (name: string, url: () => Promise<string>) => {
    if (!canShowImage()) return;
    imageOnShow = null;
    imageView.show(name, url);
    publish();
  };

  /** The address the MC signs for an image it keeps or finds. */
  const signedAddress = async (resource: { readonly _tag: string } & Record<string, unknown>) => {
    const input = { resource };
    const { relativeUrl } = await call<{ relativeUrl: string }>(WS_METHODS.assetsCreateUrl, input);
    return new URL(relativeUrl, options.origin).href;
  };

  /** Fetches the Space's image as it is now, in the place of the one on show. */
  const drawSpaceImage = (image: SpaceImage) => {
    imageOnShow = { id: image.id, hash: image.file?.hash };
    const resource = { _tag: "space-image", spaceId, imageId: image.id };
    imageView.show(image.name, () => signedAddress(resource));
  };

  const showSpaceImage = (image: SpaceImage | undefined) => {
    if (!image) options.status("This image was deleted.", "info");
    else if (canShowImage()) {
      drawSpaceImage(image);
      publish();
    }
  };

  const showBlockImage = (block: SpaceBlock) => {
    if (!block.url) {
      showSpaceImage(imageById(block.imageId));
      return;
    }
    const address = pageImageAddress(block.url, Boolean(pageById(pageId)?.file));
    const name = block.text || block.url;
    if ("web" in address) showImage(name, async () => address.web);
    else if ("refused" in address) options.status(address.refused, "info");
    else {
      const resource = { _tag: "space-page-image", spaceId, pageId, url: address.beside };
      showImage(name, () => signedAddress(resource));
    }
  };

  const showImages = () => {
    if (
      view === "images" ||
      view === "image" ||
      view === "present" ||
      view === "history" ||
      view === "version" ||
      view === "search" ||
      view === "links"
    )
      return;
    if (view === "spaces") {
      options.status("Open a Space to see its images.", "info");
      return;
    }
    imagesFrom = view;
    view = "images";
    top = 0;
    publish();
  };

  /** To the user's Space the pages were last on (else their first), on `select` there. */
  const goHome = (select: string | null) => {
    const home = spaceList().find((entry) => entry.id === homeSpaceId) ?? spaceList()[0];
    if (home) openSpace(home.id, "pages", select);
    else {
      leaveSpace();
      publish();
    }
  };

  const leaveSpace = () => {
    generation += 1;
    clearHighlight();
    pendingReveal = null;
    closeHistory();
    closeSearch();
    closeLinks();
    stopSpace();
    spaceId = null;
    pageId = null;
    deckId = null;
    prompting = false;
    view = "spaces";
    top = 0;
  };

  /** Asks for the files of each project that is new here, or whose machine is back. */
  const lookAtProjects = () => {
    const ids = (options.projects?.() ?? []).map((project) => project.id);
    const there = new Set(ids.filter((id) => machines.of(id).machine?.online ?? true));
    for (const id of reached) if (!there.has(id)) reached.delete(id);
    for (const id of there) {
      if (reached.has(id)) continue;
      reached.add(id);
      refreshSpaceFiles(id);
    }
  };

  const show = () => {
    if (!open) {
      open = true;
      options.setOpen(true);
      // The projects' sections: what each has may have changed while the pane was shut.
      reached.clear();
      lookAtProjects();
    }
    followSpaces();
    // Listing makes the Personal Space on the first look; the stream shows it.
    void call(WS_METHODS.spaceList, {}).catch((error: unknown) =>
      options.status(refusalText(error), "error"),
    );
    publish();
  };

  const close = () => {
    if (!open) return;
    open = false;
    generation += 1;
    unsubscribeSpaces?.();
    unsubscribeSpaces = null;
    spaces = EMPTY_STREAM_ENTITIES;
    leaveSpace();
    options.setOpen(false);
    publish();
  };

  /** From what a project's file is, back to the user's Space, on the file in its section. */
  const leaveFile = (
    kind: SpaceFileKind,
    id: string,
    projectId: string,
    file: { readonly path: string; readonly missing: boolean },
  ) => {
    const gone = goneFiles.keyOf(projectId, kind, id);
    // It went or came back while it was open: the list is behind, and `knowSpaceFiles` takes
    // the selection along to the row it has in the new one.
    if (file.missing !== (gone !== null)) refreshSpaceFiles(projectId);
    goHome(gone ?? `file:${projectId}|${file.path}`);
  };

  /** Esc and ←: up a level; closes from the Spaces. */
  const back = () => {
    if (view === "image") {
      imageView.close();
      imageOnShow = null;
      view = imageFrom;
      publish();
    } else if (view === "images" && imagesFrom === "file" && openedImage) {
      const { id, projectId } = openedImage;
      const file = imageById(id)?.file ?? { path: openedImage.path, missing: false };
      leaveFile("image", id, projectId, file);
    } else if (view === "images") {
      view =
        imagesFrom === "page" && pageById(pageId)
          ? "page"
          : imagesFrom === "deck" && deckById(deckId)
            ? "deck"
            : "pages";
      top = 0;
      publish();
    } else if (view === "version") {
      readAsked += 1;
      reading = null;
      view = "history";
      top = 0;
      publish();
    } else if (view === "history") {
      closeHistory();
      view = "page";
      top = 0;
      publish();
    } else if (view === "search") {
      const target = searchState?.from === "page" && pageById(pageId) ? "page" : "pages";
      closeSearch();
      view = target;
      top = 0;
      publish();
    } else if (view === "links") {
      const target = linksState?.from === "page" && pageById(pageId) ? "page" : "pages";
      closeLinks();
      view = target;
      top = 0;
      publish();
    } else if (view === "page" && pageById(pageId)?.file) {
      const file = pageById(pageId)!.file!;
      leaveFile("page", pageId!, fileProject(file), file);
    } else if (view === "deck" && deckById(deckId)?.file) {
      const file = deckById(deckId)!.file!;
      leaveFile("deck", deckId!, fileProject(file), file);
    } else if ((view === "page" || view === "deck") && elsewhere() !== null && !space.ready) {
      // Its machine never told the page: there is no tree of that Space to go up to.
      goHome(null);
    } else if (view === "page" || view === "deck") {
      generation += 1;
      view = "pages";
      top = 0;
      publish();
    } else if (view === "pages") {
      const id = spaceId;
      leaveSpace();
      selected.spaces = id === null ? selected.spaces : `space:${id}`;
      publish();
    } else close();
  };

  const move = (delta: number) => {
    clearHighlight();
    const rows = allRows();
    const keys = entryKeys(rows);
    if (keys.length === 0) return;
    // The rest of an entry taller than the pane comes before the next entry.
    const first = rows.findIndex((row) => row.selected);
    const last = rows.findLastIndex((row) => row.selected);
    if (first >= 0 && last - first + 1 > rowsOnShow) {
      const within = Math.max(first, Math.min(last - rowsOnShow + 1, top + delta));
      if (within !== top) {
        top = within;
        publish();
        return;
      }
    }
    const index = keys.indexOf(selected[view] ?? "");
    const next = Math.max(0, Math.min(keys.length - 1, (index < 0 ? 0 : index) + delta));
    selected[view] = keys[next] ?? null;
    selectedIndex[view] = next;
    publish();
  };

  // --- what the keys do ---

  /** Runs an RPC; a refusal goes to the status line. Resolves to null when refused. */
  const send = async <T>(
    method: string,
    payload: unknown,
    near?: string | null,
  ): Promise<T | null> => {
    try {
      return await call<T>(method, payload, near);
    } catch (error) {
      options.status(refusalText(error), "error");
      return null;
    }
  };

  // --- a page's history ---

  /** Forgets the history and anything still being asked of it; the caller picks the view. */
  const closeHistory = () => {
    historyAsked += 1;
    readAsked += 1;
    history = null;
    reading = null;
    askAgain = false;
    if (historyTimer !== null) clearTimeout(historyTimer);
    historyTimer = null;
  };

  /**
   * Asks for the versions again as far back as the user has looked, or with `more`
   * for the stretch before those. One request at a time, and a late reply is dropped.
   */
  const askHistory = (more = false) => {
    const current = history;
    if (!current) return;
    if (current.loading) {
      askAgain ||= !more;
      return;
    }
    const asked = historyAsked;
    const seen = current.versions.length;
    current.loading = true;
    current.failed = false;
    publish();
    void track(
      call<SpacePageHistoryResult>(WS_METHODS.spacePageHistory, {
        spaceId,
        pageId: current.pageId,
        ...(more
          ? { before: current.nextBefore, limit: HISTORY_STRETCH }
          : { limit: Math.max(HISTORY_STRETCH, Math.min(seen, HISTORY_MOST)) }),
      }).then(
        (result) => {
          if (asked !== historyAsked) return;
          // A refresh that stopped at a row already held joins up with the older rows;
          // one that stopped short of them leaves a gap, so they go.
          const joined = current.versions.findIndex((row) => row.version === result.nextBefore);
          const older = joined >= 0 ? current.versions.slice(joined + 1) : [];
          if (more) {
            current.versions = [...current.versions, ...result.versions];
            current.nextBefore = result.nextBefore;
          } else if (older.length > 0) {
            current.versions = [...result.versions, ...older];
          } else {
            current.versions = result.versions;
            current.nextBefore = result.nextBefore;
          }
          settleHistory(current);
        },
        () => {
          if (asked !== historyAsked) return;
          current.failed = true;
          settleHistory(current);
        },
      ),
    );
  };

  const settleHistory = (current: PageHistory) => {
    current.loading = false;
    const again = askAgain;
    askAgain = false;
    if (again) askHistory();
    else publish();
  };

  /** h: the open or selected page's versions; in the history, asks for them again. */
  const showHistory = () => {
    if (view === "history") {
      askHistory();
      return;
    }
    if (view === "version") return;
    const id = view === "spaces" ? null : pageInView();
    if (id === null) {
      options.status("Open or select a page to see its history.", "info");
      return;
    }
    // Through the page, so that going back from the history lands on it.
    if (view === "pages") openPage(id, selected.pages ?? `page:${id}`);
    closeHistory();
    history = { pageId: id, versions: [], nextBefore: null, loading: false, failed: false };
    selected.history = null;
    selectedIndex.history = 0;
    view = "history";
    top = 0;
    askHistory();
  };

  const readVersion = (version: number) => {
    const current = history;
    if (!current) return;
    readAsked += 1;
    const asked = readAsked;
    void send<SpacePageVersionContent>(WS_METHODS.spacePageVersion, {
      spaceId,
      pageId: current.pageId,
      version,
    }).then((result) => {
      if (!result || asked !== readAsked) return;
      reading = result;
      selected.version = null;
      selectedIndex.version = 0;
      view = "version";
      top = 0;
      publish();
    });
  };

  /** The selected version, or the one being read, back onto the page as a new edit. */
  const restoreVersion = () => {
    const current = history;
    const entry = selectedEntry();
    const version =
      view === "version"
        ? reading?.version
        : entry?.kind === "version"
          ? Number(entry.id)
          : undefined;
    if (!current || version === undefined) return;
    if (current.versions[0]?.version === version) {
      options.status("This version is the page as it is.", "info");
      return;
    }
    const page = pageById(current.pageId);
    if (page && !isLive(page)) {
      options.status("This page is in the trash: restore it to bring back a version.", "info");
      return;
    }
    const asked = historyAsked;
    void send(WS_METHODS.spacePageRestoreVersion, {
      spaceId,
      pageId: current.pageId,
      version,
    }).then((result) => {
      if (!result) return;
      options.status("Version restored: restore the one before it to undo.", "info");
      if (asked !== historyAsked) return;
      readAsked += 1;
      reading = null;
      selected.history = null;
      selectedIndex.history = 0;
      view = "history";
      top = 0;
      askHistory();
    });
  };

  // --- Space search and links ---

  const closeSearch = () => {
    searchAsked += 1;
    searchState = null;
  };

  const cancelLinksTimer = () => {
    if (linksTimer !== null) clearTimeout(linksTimer);
    linksTimer = null;
  };

  const closeLinks = () => {
    linksAsked += 1;
    linksState = null;
    linksRefreshing = false;
    linksRefreshAgain = false;
    cancelLinksTimer();
  };

  /** Opens a linked page only if it and every ancestor are live; otherwise says why. */
  const openLinkedPage = (
    targetPageId: string | null | undefined,
    title?: string,
    beforeOpen?: () => void,
    blockId?: string | null,
    fromSearch = false,
  ) => {
    const target = pageById(targetPageId ?? null);
    if (target && isLive(target)) {
      beforeOpen?.();
      openPage(target.id, `page:${target.id}`, blockId ?? null, title ?? "", fromSearch);
      return;
    }
    if (!target && !space.ready && targetPageId) {
      beforeOpen?.();
      openPage(targetPageId, `page:${targetPageId}`, blockId ?? null, title ?? "", fromSearch);
      return;
    }
    if (target) {
      const label = title?.trim() || target.title.trim();
      options.status(
        label ? `"${label}" is in the trash.` : "Linked page is in the trash.",
        "info",
      );
      return;
    }
    const label = title?.trim() ?? "";
    options.status(label ? `"${label}" could not be found.` : "Linked page not found.", "info");
  };

  const runSearch = (query: string) => {
    const id = spaceId;
    const trimmed = query.trim();
    if (!id || trimmed === "") {
      options.status("Enter a search query.", "info");
      return;
    }
    const from: "pages" | "page" =
      view === "search" ? (searchState?.from ?? "pages") : view === "page" ? "page" : "pages";
    searchAsked += 1;
    const asked = searchAsked;
    searchState = { query: trimmed, results: [], loading: true, failed: false, from };
    selected.search = null;
    selectedIndex.search = 0;
    view = "search";
    top = 0;
    publish();
    void track(
      call<SpaceSearchResult>(WS_METHODS.spaceSearch, {
        spaceId: id,
        query: trimmed,
        limit: 30,
      }).then(
        (result) => {
          if (asked !== searchAsked || !searchState) return;
          searchState.results = result.results;
          searchState.loading = false;
          searchState.failed = false;
          publish();
        },
        () => {
          if (asked !== searchAsked || !searchState) return;
          searchState.loading = false;
          searchState.failed = true;
          publish();
        },
      ),
    );
  };

  const showSearch = () => {
    if (spaceId === null || view === "spaces") {
      options.status("Open a Space to search its pages.", "info");
      return;
    }
    options.ask({
      label: "search Space",
      placeholder: "query",
      value: searchState?.query ?? "",
      returnMode: "space",
      onSubmit: (query) => runSearch(query),
    });
  };

  const fetchLinks = (deadOnly: boolean) => {
    const id = spaceId;
    if (!id || view === "spaces") {
      options.status("Open a Space to inspect links.", "info");
      return;
    }
    // A refresh inside the links view keeps the page it shows.
    const targetPage = deadOnly
      ? null
      : view === "links"
        ? (linksState?.pageId ?? null)
        : pageInView();
    if (!deadOnly && targetPage === null) {
      options.status("Open or select a page to see its links.", "info");
      return;
    }
    const from: "pages" | "page" =
      view === "links" ? (linksState?.from ?? "pages") : view === "page" ? "page" : "pages";
    if (!deadOnly && view === "pages" && targetPage) {
      openPage(targetPage, selected.pages ?? `page:${targetPage}`);
    }
    cancelLinksTimer();
    // What an earlier ask answers is dropped; this view asks afresh.
    linksAsked += 1;
    linksRefreshing = false;
    linksState = {
      pageId: targetPage,
      deadOnly,
      outgoing: [],
      backlinks: [],
      deadLinks: [],
      loading: true,
      failed: false,
      from: !deadOnly ? "page" : from,
    };
    selected.links = null;
    selectedIndex.links = 0;
    view = "links";
    top = 0;
    publish();
    refreshLinks();
  };

  /** Refreshes an open links view in place, keeping its rows and selection until new data arrives. */
  const refreshLinks = () => {
    const id = spaceId;
    const current = linksState;
    if (view !== "links" || !current || !id) return;
    if (linksRefreshing) {
      linksRefreshAgain = true;
      return;
    }
    const asked = linksAsked;
    linksRefreshing = true;
    linksRefreshAgain = false;
    const pageReq =
      !current.deadOnly && current.pageId
        ? call<SpacePageLinksResult>(WS_METHODS.spacePageLinks, {
            spaceId: id,
            pageId: current.pageId,
          })
        : Promise.resolve<SpacePageLinksResult | null>(null);
    const deadReq = call<SpaceDeadLinksResult>(WS_METHODS.spaceLinksDead, { spaceId: id });
    void track(
      Promise.all([pageReq, deadReq]).then(
        ([pageRes, deadRes]) => {
          if (asked !== linksAsked || linksState !== current || spaceId !== id) return;
          linksRefreshing = false;
          current.outgoing = pageRes?.outgoing ?? [];
          current.backlinks = pageRes?.backlinks ?? [];
          current.deadLinks = deadRes.deadLinks;
          current.loading = false;
          current.failed = false;
          publish();
          if (linksRefreshAgain) {
            linksRefreshAgain = false;
            refreshLinks();
          }
        },
        () => {
          if (asked !== linksAsked || linksState !== current || spaceId !== id) return;
          linksRefreshing = false;
          linksRefreshAgain = false;
          current.loading = false;
          current.failed = true;
          publish();
        },
      ),
    );
  };

  const showLinks = () => {
    if (view === "links") {
      fetchLinks(linksState?.deadOnly ?? false);
      return;
    }
    fetchLinks(false);
  };

  const showDeadLinks = () => {
    fetchLinks(true);
  };

  /** The selected block, of the page or of the version being read. */
  const selectedBlock = (): SpaceBlock | undefined => {
    const entry = selectedEntry();
    if (entry?.kind !== "block") return undefined;
    const blocks = view === "version" ? (reading?.blocks ?? []) : blocksOf(pageId ?? "");
    return blocks.find((block) => block.id === entry.id);
  };

  const selectedDraft = () => {
    const entry = selectedEntry();
    if (entry?.kind !== "draft") return undefined;
    return drafts().find((draft) => draft.id === entry.id);
  };

  /** Opens or closes the collapsed section `block` starts or ends; false when it does neither. */
  const toggleBlockSection = (block: SpaceBlock): boolean => {
    if (block.kind !== "details" && block.kind !== "details_end") return false;
    const blocks = view === "version" ? (reading?.blocks ?? []) : blocksOf(pageId ?? "");
    const section = pageSections(blocks, chosenSections()).at.get(block.id);
    if (!section) {
      options.status("This section's other end is not on the page, so it stays open.", "info");
      return true;
    }
    chosenSections().set(section.id, !section.open);
    selected[view] = `block:${section.id}`;
    publish();
    return true;
  };

  const selectedComment = (): SpaceComment | undefined => {
    const entry = selectedEntry();
    if (view !== "page" || entry?.kind !== "comment") return undefined;
    return commentsOf(pageId ?? "").find((comment) => comment.id === entry.id);
  };

  /** Copies the selected block's or comment's text: code without its fence. */
  const copyBlock = () => {
    const draft = selectedDraft();
    if (draft) {
      if (options.copy?.(draft.text) === true) options.status("Copied what was typed.", "info");
      else options.status("This terminal cannot reach the clipboard.", "warning");
      return;
    }
    const said = selectedComment();
    if (said) {
      if (options.copy?.(said.body) === true) options.status("Copied the comment.", "info");
      else options.status("This terminal cannot reach the clipboard.", "warning");
      return;
    }
    const block = selectedBlock();
    if (!block) {
      options.status("Select a block to copy it.", "info");
      return;
    }
    const text = block.kind === "subpage_link" ? pageById(block.linkedPageId)?.title : block.text;
    if (!text) options.status("This block has no text to copy.", "info");
    else if (options.copy?.(text) === true) {
      options.status(`Copied the ${block.kind === "code" ? "code" : "block"}.`, "info");
    } else options.status("This terminal cannot reach the clipboard.", "warning");
  };

  /**
   * A click on a row: it is selected, a section opens or closes, and a second click opens
   * what is listed. An image is shown the same way, so that no image is fetched by a click
   * that only looked at it.
   */
  const pressKey = (key: unknown) => {
    const before = selected[view];
    selectKey(key);
    if (selected[view] !== key) return;
    if ((view === "images" || view === "pages") && before === key) activate();
    if (view === "deck" && before === key && selectedSlide()?.imageId) {
      slideImages.see(selectedSlide());
    }
    if (view !== "page" && view !== "version") return;
    const block = selectedBlock();
    if (!block || toggleBlockSection(block)) return;
    if (block.kind === "image" && before === key) showBlockImage(block);
  };

  const activate = () => {
    const entry = selectedEntry();
    if (view === "version" || view === "page") {
      const block = selectedBlock();
      if (block && toggleBlockSection(block)) return;
      if (block?.kind === "image") showBlockImage(block);
      if (block?.kind === "image" || view === "version") return;
    }
    if (view === "history") {
      if (entry?.kind === "version") readVersion(Number(entry.id));
      else if (entry?.kind === "more") askHistory(true);
      else askHistory();
      return;
    }
    if (view === "search") {
      if (entry?.kind === "searchHit") {
        const hit = searchState?.results.find((item) => item.pageId === entry.id);
        openLinkedPage(entry.id, hit?.title, closeSearch, hit?.blockId ?? null, true);
      }
      return;
    }
    if (view === "links") {
      if (!entry) return;
      if (entry.kind === "link" || entry.kind === "linkDead") {
        const item = linksState?.outgoing[Number(entry.id)];
        const label = item?.targetTitle?.trim() || item?.label?.trim() || item?.raw || "";
        if (item?.dead) {
          options.status(
            item.reason === "trashed"
              ? label
                ? `"${label}" is in the trash.`
                : "Linked page is in the trash."
              : label
                ? `"${label}" could not be found.`
                : "Linked page not found.",
            "info",
          );
          return;
        }
        openLinkedPage(item?.targetPageId, label, closeLinks);
      } else if (entry.kind === "backlink" || entry.kind === "deadLink") {
        const at = entry.id.indexOf("|");
        const sourceId = at >= 0 ? entry.id.slice(0, at) : entry.id;
        const index = at >= 0 ? Number(entry.id.slice(at + 1)) : -1;
        const title =
          entry.kind === "backlink"
            ? linksState?.backlinks[index]?.sourceTitle
            : linksState?.deadLinks[index]?.sourceTitle;
        openLinkedPage(sourceId, title, closeLinks);
      }
      return;
    }
    if (!entry) return;
    if (entry.kind === "space") openSpace(entry.id);
    else if (entry.kind === "page") openPage(entry.id);
    else if (entry.kind === "project" || entry.kind === "folder") toggleSection(entry.id);
    else if (entry.kind === "file") {
      const at = entry.id.indexOf("|");
      openProjectFile(entry.id.slice(0, at), entry.id.slice(at + 1));
    } else if (entry.kind === "gone") openGoneFile(goneFiles.at(entry.id));
    else if (entry.kind === "deck") openDeck(entry.id);
    else if (entry.kind === "draft") edit();
    else if (entry.kind === "decktrash") {
      openDeck(entry.id, `decktrash:${entry.id}`);
      options.status("This deck is in the trash: r restores it.", "info");
    } else if (entry.kind === "slide") edit();
    else if (entry.kind === "trash") {
      // To read it: the MC refuses edits to a page in the trash, and r restores it from here.
      openPage(entry.id, `trash:${entry.id}`);
      options.status("This page is in the trash: r restores it.", "info");
    } else if (entry.kind === "block") {
      const block = blocksOf(pageId ?? "").find((candidate) => candidate.id === entry.id);
      if (block?.kind === "subpage_link" && block.linkedPageId) {
        openLinkedPage(block.linkedPageId, block.text);
      } else edit();
    } else if (entry.kind === "image" || entry.kind === "imageTrash") {
      showSpaceImage(imageById(entry.id));
    }
  };

  const newEntry = () => {
    if (view === "spaces") {
      options.ask({
        label: "new Space",
        placeholder: "name",
        returnMode: "compose",
        onSubmit: (name) => {
          void send(WS_METHODS.spaceCreate, { name });
        },
      });
    } else if (view === "pages") newPage(null);
    else if (view === "deck") addSlide();
    else if (view === "images") askGenerateImage();
    else addBlock();
  };

  const newDeck = () => {
    const id = spaceId;
    if (view !== "pages" || id === null) {
      options.status("Open a Space to make a deck in it.", "info");
      return;
    }
    const asked = generation;
    options.ask({
      label: "new deck",
      placeholder: "title",
      onSubmit: (title) => {
        void send<{ deck: SpaceDeck }>(WS_METHODS.spaceDeckCreate, { spaceId: id, title }).then(
          (result) => {
            if (result && asked === generation && spaceId === id) openDeck(result.deck.id);
          },
        );
      },
    });
  };

  /** A deck copied from the open page or the one selected; the MC refuses one in the trash. */
  const deckFromPage = () => {
    const id = spaceId;
    const page = pageInView();
    if (id === null || page === null) {
      options.status("Open or select a page to make a deck from it.", "info");
      return;
    }
    const asked = generation;
    void send<{ deck: SpaceDeck }>(WS_METHODS.spaceDeckCreateFromPage, {
      spaceId: id,
      pageId: page,
    }).then((result) => {
      if (result && asked === generation && spaceId === id) openDeck(result.deck.id);
    });
  };

  /** A new slide after the selected one, or last with none selected. */
  const addSlide = () => {
    const id = spaceId;
    const deck = deckId;
    if (id === null || deck === null) return;
    const entry = selectedEntry();
    const after =
      entry?.kind === "slide"
        ? entry.id
        : entry?.kind === "draft"
          ? (selectedDraft()?.blockId ?? null)
          : null;
    askField({
      ...typedIn(id, deck, after),
      field: { type: "slide", part: "title" },
      text: "",
    });
  };

  /** Adds a slide with what was typed for one, and selects it; rejects with the refusal. */
  const placeSlide = async (typed: SpaceSaving, part: "title" | "body") => {
    const { spaceId: id, pageId: deck, blockId } = typed;
    const asked = generation;
    const near = id === spaceId && slidesOf(deck).some((slide) => slide.id === blockId);
    const after = near ? blockId : null;
    const input = {
      spaceId: id,
      deckId: deck,
      title: "",
      body: "",
      [part]: typed.text,
      ...(after === null ? {} : { afterSlideId: after }),
    };
    const result = await deckSaves.save(id, deck, () =>
      call<{ slide: SpaceSlide }>(WS_METHODS.spaceSlideInsert, input),
    );
    if (asked === generation && deckId === deck) {
      selected.deck = `slide:${result.slide.id}`;
      publish();
    }
  };

  /** Its title, then its body on one line; Esc at the body keeps the new title. */
  const editSlide = (id: string) => {
    const slide = slidesOf(deckId).find((candidate) => candidate.id === id);
    if (!slide) return;
    const typed = typedIn(spaceId ?? "", slide.deckId, id);
    const { title, body } = slide;
    askField({ ...typed, field: { type: "title", was: title }, text: title }, slide, () =>
      askField({ ...typed, field: { type: "body", was: body }, text: body }, slide),
    );
  };

  const newPage = (parentPageId: string | null) => {
    const id = spaceId;
    if (id === null) return;
    const parent = parentPageId === null ? undefined : pageById(parentPageId);
    const asked = generation;
    options.ask({
      label: parent ? `new page in ${parent.title}` : "new page",
      placeholder: "title",
      onSubmit: (title) => {
        void send<{ page: SpacePage }>(WS_METHODS.spacePageCreate, {
          spaceId: id,
          title,
          ...(parentPageId === null ? {} : { parentPageId }),
        }).then((result) => {
          if (result && asked === generation && spaceId === id) {
            selected.pages = `page:${result.page.id}`;
            publish();
          }
        });
      },
    });
  };

  const newSubpage = () => {
    const entry = selectedEntry();
    if (view !== "pages" || entry?.kind !== "page") {
      options.status("Select a page in the Space to make a page inside it.", "info");
      return;
    }
    newPage(entry.id);
  };

  /** Where a new block goes: after the selected block, or after the block a comment is on. */
  const anchorBlock = (): string | null => {
    const entry = selectedEntry();
    if (!entry) return null;
    if (entry.kind === "block") return entry.id;
    if (entry.kind === "draft") {
      const after = selectedDraft()?.blockId ?? null;
      return after !== null && blockById(after)?.pageId === pageId ? after : null;
    }
    if (entry.kind === "comment") {
      const comment = commentsOf(pageId ?? "").find((candidate) => candidate.id === entry.id);
      const onPage = blocksOf(pageId ?? "").some((block) => block.id === comment?.blockId);
      return onPage ? (comment?.blockId ?? null) : null;
    }
    return null;
  };

  const typedIn = (id: string, page: string, blockId: string | null) => ({
    machineId: machine(),
    spaceId: id,
    pageId: page,
    blockId,
  });

  /**
   * Adds a block where a new one goes, or after the one `at` names while the page has it, and
   * selects it; rejects with the MC's refusal.
   */
  const placeBlock = async (
    input: Record<string, unknown>,
    at?: Omit<SpaceSaving, "field" | "text">,
  ) => {
    const id = at?.spaceId ?? spaceId;
    const page = at?.pageId ?? pageId;
    if (id === null || page === null) return;
    const blocks = id === spaceId ? blocksOf(page) : [];
    const named = blocks.some((block) => block.id === at?.blockId);
    const onShow = id === spaceId && page === pageId;
    const anchor = named ? (at?.blockId ?? null) : onShow ? anchorBlock() : null;
    // A closed section is one thing to the reader, so what goes after it goes after its end.
    const section = pageSections(blocks, chosenSections()).at.get(anchor ?? "");
    const after = section && !section.open ? section.endId : anchor;
    const asked = generation;
    const result = await call<{ block: SpaceBlock }>(WS_METHODS.spaceBlockInsert, {
      spaceId: id,
      pageId: page,
      ...input,
      ...(after === null ? {} : { afterBlockId: after }),
    });
    if (asked === generation && pageId === page) {
      selected.page = `block:${result.block.id}`;
      publish();
    }
  };

  const insertBlock = (input: Record<string, unknown>) => {
    placeBlock(input).catch((error: unknown) => options.status(refusalText(error), "error"));
  };

  /** How a field is asked for. */
  const fieldSpec = ({ field, blockId }: SpaceSaving): Pick<AskSpec, "label" | "placeholder"> => {
    switch (field.type) {
      case "text":
        return { label: escapesLines(field) ? "edit Markdown, \\n for a new line" : "edit block" };
      case "language":
        return { label: "language", placeholder: "empty for none" };
      case "cell":
        return { label: "cell" };
      case "block": {
        const name = ADD_KINDS.find((entry) => entry.kind === field.kind)?.label ?? "Block";
        const lines = escapesLines(field) ? ", \\n for a new line" : "";
        return { label: `${name.toLowerCase()}${lines}`, placeholder: "text" };
      }
      case "title":
        return { label: "slide title" };
      case "slide":
        if (field.part === "title") return { label: "new slide", placeholder: "title" };
        return { label: "slide body, \\n for a new line" };
      case "body":
        return { label: "slide body, \\n for a new line" };
      case "comment":
        return {
          label: blockId === null ? "comment on the page" : "comment",
          placeholder: "what to say",
        };
    }
  };

  /**
   * Asks for a field's text, starting from `typed.text`, and saves the answer; one the MC
   * refuses is a draft of its page. `shown` is the block or slide as it opened.
   */
  const askField = (typed: SpaceSaving, shown?: SpacePart, then?: () => void) => {
    const escaped = escapesLines(typed.field);
    options.ask({
      ...fieldSpec(typed),
      value: escaped ? bodyToField(typed.text) : typed.text,
      // As written, spaces and all: a source line's indent is part of its Markdown.
      untrimmed: escaped,
      onEdit: () => {
        if (typed.blockId !== null && typed.pageId === pageId) presence.typed(typed.blockId);
      },
      onClose: presence.typedLast,
      onSubmit: (answer) => {
        saveField({ ...typed, text: escaped ? bodyFromField(answer) : answer }, shown);
        then?.();
      },
    });
  };

  /**
   * Saves what was typed where it was typed. The words and revision an edit starts from go
   * with it, so words written meanwhile merge instead of being overwritten; a block deleted
   * meanwhile is written anew, as a slide is once its text was refused.
   */
  const saveField = (typed: SpaceSaving, shown?: SpacePart) => {
    const { field, text, blockId, id } = typed;
    const was =
      field.type === "text"
        ? field.baseText
        : field.type === "title" || field.type === "body"
          ? field.was
          : null;
    if (text === was) {
      if (id !== undefined) edits.drop(id);
      return;
    }
    const here = spaceId === typed.spaceId && space.ready;
    const gone = here && partById(blockId) === undefined;
    if (field.type === "block") {
      const depth = field.depth > 0 ? { depth: field.depth } : {};
      edits.add(typed, () => placeBlock({ kind: field.kind, text, ...depth }, typed));
    } else if (field.type === "text" && gone) {
      edits.add(typed, () => placeBlock({ kind: field.kind, text }, typed));
    } else if (field.type === "slide") {
      edits.add(typed, () => placeSlide(typed, field.part));
    } else if ((field.type === "title" || field.type === "body") && gone && id !== undefined) {
      edits.add(typed, () => placeSlide(typed, field.type));
    } else if (field.type === "comment") {
      // Said about the page once its block is gone, and looked for there from then on.
      const saving =
        gone && blockId !== null ? { ...typed, blockId: null, before: undefined } : typed;
      const at = { spaceId: typed.spaceId, pageId: typed.pageId, blockId: saving.blockId };
      const add = () => call(WS_METHODS.spaceCommentAdd, { ...at, body: text });
      // The MC refuses a blank one, which is nothing to keep.
      if (text === "") add().catch((error) => options.status(refusalText(error), "error"));
      else edits.add(saving, add);
    } else edits.save(typed, shown);
  };

  /** Opens what the MC refused as it was typed, to save it again. */
  const retryDraft = (draft: SpaceDraft) => {
    if (space.ready && !isKept(draft.pageId)) {
      options.status("Its page is gone: w copies the text, d drops it.", "info");
      return;
    }
    const { field } = draft;
    const now = partById(draft.blockId);
    // Asked for with the slide as it is now in view, so this save may write over it.
    const over =
      (field.type === "title" || field.type === "body") && now && "deckId" in now
        ? { ...field, was: now[field.type] }
        : field;
    askField({ ...draft, field: over }, now);
  };

  const isItem = (kind: SpaceBlockKind) => ["bullet", "numbered", "checklist"].includes(kind);

  // One move behind the other: the next starts from where the one before left the items.
  let indenting: Promise<unknown> | null = null;

  /** Tab and Shift+Tab: moves a list item, with all nested under it, one level in or out. */
  const indent = (by: 1 | -1) => {
    const block = selectedBlock();
    if (!block || !isItem(block.kind)) {
      options.status("Only a list item can be indented.", "info");
      return;
    }
    const at = { machineId: machine(), spaceId };
    const shown = blocksOf(block.pageId);
    const run = async () => {
      const blocks = spaceId === at.spaceId && space.ready ? blocksOf(block.pageId) : shown;
      const steps = indentSteps(
        blocks.map((item) => edits.latest(item, at.spaceId)),
        block.id,
        by,
      );
      if (typeof steps === "string") {
        options.status(steps, "error");
        return;
      }
      for (const [step, { block: item, depth }] of steps.entries()) {
        const update = { method: WS_METHODS.spaceBlockUpdate, input: { depth } };
        if (await edits.change(item, () => update, at)) continue;
        if (step > 0) {
          options.status("The item moved, but the MC refused to move all under it.", "error");
        }
        return;
      }
    };
    const move = track(indenting ? indenting.then(run) : run());
    indenting = move;
    void move.then(() => {
      if (indenting === move) indenting = null;
    });
  };

  /** Asks for a line about `block`; a save the MC refuses is kept to try again. */
  const askChange = (block: SpaceBlock, field: SpaceField, text: string) =>
    askField({ ...typedIn(spaceId ?? "", block.pageId, block.id), field, text }, block);

  /** What the selected block can be made into or have done to it. */
  const blockMenu = () => {
    const block = selectedBlock();
    if (!block) {
      options.status("Select a block for its menu.", "info");
      return;
    }
    const at = { machineId: machine(), spaceId };
    const change: typeof edits.change = (part, make) => edits.change(part, make, at);
    const verbs: SpaceBlockVerb[] = [
      ...blockVerbs(block, { menu: options.menu, ask: askChange, change }),
      ...(isItem(block.kind)
        ? [
            { label: "Indent", run: () => indent(1) },
            { label: "Outdent", run: () => indent(-1) },
          ]
        : []),
      ...(pageSections(blocksOf(block.pageId), chosenSections()).at.has(block.id)
        ? [{ label: "Open or close the section", run: () => void toggleBlockSection(block) }]
        : []),
      ...(block.kind === "image" ? [{ label: "See it", run: () => showBlockImage(block) }] : []),
      { label: "Edit", run: edit },
      { label: "Copy", run: copyBlock },
      { label: "Add a block after it", run: addBlock },
      { label: "Delete", run: remove },
    ];
    options.menu({
      title: "This block",
      options: verbs.map(({ label, description }, index) => ({
        label,
        ...(description ? { description } : {}),
        value: String(index),
      })),
      onChoose: (value) => verbs[Number(value)]!.run(),
    });
  };

  const addBlock = () => {
    options.menu({
      title: "Add a block",
      options: [
        ...ADD_KINDS.map((entry) => ({ label: entry.label, value: entry.kind })),
        { label: "Ask an agent", description: "about this page, in the prompt", value: "ask" },
      ],
      onChoose: (value) => {
        if (value === "ask") {
          agents.ask();
          return;
        }
        const kind = value as SpaceBlockKind;
        if (kind === "subpage_link") {
          link();
          return;
        }
        if (kind === "chart") {
          visualize(false);
          return;
        }
        if (kind === "image") {
          placeImage();
          return;
        }
        if (kind === "divider") {
          insertBlock({ kind });
          return;
        }
        if (spaceId === null || pageId === null) return;
        // An item added on an item is beside it.
        const anchor = anchorBlock();
        const blocks = blocksOf(pageId);
        const on = blocks.findIndex((block) => block.id === anchor);
        const depth = isItem(kind) ? (listItems(blocks)[on]?.depth ?? 0) : 0;
        askField({
          ...typedIn(spaceId, pageId, anchor),
          field: { type: "block", kind, depth },
          text: "",
        });
      },
    });
  };

  /**
   * Asks the MC for a chart in the user's words. On a chart it asks again, starting from
   * the words that chart was asked for in, and replaces it; elsewhere a new chart goes
   * where a new block would, as it always does from the add menu (`again` false). The MC
   * draws it or says why not, and the stream shows it.
   */
  const visualize = (again = true) => {
    const id = spaceId;
    const page = pageId;
    if (view !== "page" || id === null || page === null) {
      options.status("Open a page to ask for a chart.", "info");
      return;
    }
    const entry = selectedEntry();
    const replacing =
      again && entry?.kind === "block"
        ? blocksOf(page).find((block) => block.id === entry.id && block.kind === "chart")
        : undefined;
    const asked = generation;
    options.ask({
      label: replacing ? "ask again" : "chart",
      placeholder: "what should it show?",
      ...(replacing ? { value: chartData(replacing.chart)?.request ?? "" } : {}),
      onSubmit: (request) => startChart(id, page, request, replacing?.id ?? null, asked),
    });
  };

  /**
   * Draws a chart without waiting on it: a model draws it, so nothing holds the keys
   * meanwhile. The status line says when it is drawn, or why it was not.
   */
  const startChart = (...args: Parameters<typeof drawChart>) => {
    drawChart(...args).catch((error: unknown) => options.status(refusalText(error), "error"));
  };

  /** Asks the MC for a chart in `request`, replacing `blockId`'s; rejects with its refusal. */
  const drawChart = async (
    id: string,
    page: string,
    request: string,
    blockId: string | null,
    asked: number,
  ) => {
    const after = blockId === null ? anchorBlock() : null;
    options.status("Drawing a chart…", "info");
    const result = await call<{ block: SpaceBlock }>(WS_METHODS.spaceBlockVisualize, {
      spaceId: id,
      pageId: page,
      request,
      ...(blockId === null ? {} : { blockId }),
      ...(after === null ? {} : { afterBlockId: after }),
    });
    options.status(`Drew “${chartData(result.block.chart)?.title ?? "a chart"}”.`, "info");
    if (asked === generation && pageId === page) {
      selected.page = `block:${result.block.id}`;
      publish();
    }
  };

  /** Value of the link menu's "New subpage…" option; page ids never look like it. */
  const NEW_SUBPAGE = "new-subpage";

  /**
   * Links a subpage of the open page, or makes one from the menu's last option and links it
   * straight away: the page is made inside this one, then a link block to it is added.
   */
  const link = () => {
    const parent = pageId;
    if (view !== "page" || parent === null) return;
    const children = pages().filter((page) => page.parentPageId === parent && isLive(page));
    options.menu({
      title: "Link a subpage",
      options: [
        ...children.map((page) => ({ label: page.title, value: page.id })),
        { label: "New subpage…", value: NEW_SUBPAGE },
      ],
      onChoose: (linkedPageId) => {
        if (linkedPageId !== NEW_SUBPAGE) {
          insertBlock({ kind: "subpage_link", linkedPageId });
          return;
        }
        const id = spaceId;
        if (id === null) return;
        options.ask({
          label: "new subpage",
          placeholder: "title",
          onSubmit: (title) => {
            void send<{ page: SpacePage }>(WS_METHODS.spacePageCreate, {
              spaceId: id,
              title,
              parentPageId: parent,
            }).then((result) => {
              if (result && pageId === parent && spaceId === id) {
                insertBlock({ kind: "subpage_link", linkedPageId: result.page.id });
              }
            });
          },
        });
      },
    });
  };

  /** Every image: the MC refuses one in the trash, and says why. */
  const placeImage = () => {
    if (images().length === 0) {
      options.status("This Space has no images yet: v shows them, to add one.", "info");
      return;
    }
    options.menu({
      title: "Place an image",
      searchable: true,
      options: [
        ...liveImages().map((image) => ({ label: image.name, value: image.id })),
        ...trashedImages().map((image) => ({
          label: `${image.name} (in the trash)`,
          value: image.id,
        })),
      ],
      onChoose: (imageId) => insertBlock({ kind: "image", imageId }),
    });
  };

  const askText = (block: SpaceBlock) => {
    const { kind, text } = block;
    const field = {
      type: "text",
      kind,
      baseRevision: block.revision ?? 0,
      baseText: text,
    } as const;
    askChange(block, field, text);
  };

  const edit = () => {
    const entry = selectedEntry();
    if (!entry) return;
    if (entry.kind === "space") {
      const current = spaceList().find((candidate) => candidate.id === entry.id);
      options.ask({
        label: "rename Space",
        value: current?.name ?? "",
        onSubmit: (name) => {
          void send(WS_METHODS.spaceRename, { spaceId: entry.id, name });
        },
      });
    } else if (entry.kind === "page" || entry.kind === "trash") {
      const id = spaceId;
      options.ask({
        label: "rename page",
        value: pageById(entry.id)?.title ?? "",
        onSubmit: (title) => {
          void send(WS_METHODS.spacePageRename, { spaceId: id, pageId: entry.id, title });
        },
      });
    } else if (entry.kind === "deck" || entry.kind === "decktrash") {
      options.ask({
        label: "rename deck",
        value: deckById(entry.id)?.title ?? "",
        onSubmit: (title) => {
          void send(WS_METHODS.spaceDeckRename, { spaceId, deckId: entry.id, title });
        },
      });
    } else if (entry.kind === "slide") {
      editSlide(entry.id);
    } else if (entry.kind === "block") {
      const id = spaceId;
      const block = blocksOf(pageId ?? "").find((candidate) => candidate.id === entry.id);
      if (block?.kind === "subpage_link") {
        options.status("A link shows its page's title: rename the page instead.", "info");
        return;
      }
      if (block?.kind === "generated") {
        options.status(
          "A page's update wrote this, so it cannot be edited: removing the update (u) keeps it to edit.",
          "info",
        );
        return;
      }
      if (block?.kind === "chart") {
        visualize();
        return;
      }
      if (!block) return;
      if (block.kind === "divider" || block.kind === "details_end") {
        options.status("There are no words here to edit.", "info");
        return;
      }
      const askEdit = () => askText(block);
      if (block.conflict) {
        const conflict = block.conflict;
        options.menu({
          title: "Settle the conflict on this block",
          options: [
            { label: "Keep the block's words", value: "keep" },
            { label: "Take the other edit", description: conflict.text, value: "take" },
            { label: "Edit the block", value: "edit" },
          ],
          onChoose: (value) => {
            if (value === "keep") {
              void send(WS_METHODS.spaceBlockResolveConflict, { spaceId: id, blockId: entry.id });
            } else if (value === "take") {
              void send(WS_METHODS.spaceBlockResolveConflict, {
                spaceId: id,
                blockId: entry.id,
                text: conflict.text,
              });
            } else {
              askEdit();
            }
          },
        });
        return;
      }
      askEdit();
    } else if (entry.kind === "draft") {
      const draft = selectedDraft();
      if (draft) retryDraft(draft);
    }
  };

  const remove = () => {
    const entry = selectedEntry();
    const id = spaceId;
    if (!entry) return;
    if (entry.kind === "space") {
      void send(WS_METHODS.spaceDelete, { spaceId: entry.id });
    } else if (entry.kind === "page") {
      void send(WS_METHODS.spacePageTrash, { spaceId: id, pageId: entry.id }).then((result) => {
        if (result) options.status("Moved to the trash: r restores it.", "info");
      });
    } else if (entry.kind === "deck") {
      void send(WS_METHODS.spaceDeckTrash, { spaceId: id, deckId: entry.id }).then((result) => {
        if (result) options.status("Moved to the trash: r restores it.", "info");
      });
    } else if (entry.kind === "trash" || entry.kind === "decktrash") {
      deleteForGood();
    } else if (entry.kind === "slide") {
      void send(WS_METHODS.spaceSlideDelete, { spaceId: id, slideId: entry.id });
    } else if (entry.kind === "block") {
      void send(WS_METHODS.spaceBlockDelete, { spaceId: id, blockId: entry.id });
    } else if (entry.kind === "draft") {
      edits.drop(entry.id);
    } else if (entry.kind === "comment") {
      options.status("Comments are resolved, not deleted: x resolves or reopens.", "info");
    } else if (entry.kind === "image") {
      const file = imageById(entry.id)?.file ? " Its file stays in the project." : "";
      void send(WS_METHODS.spaceImageTrash, { spaceId: id, imageId: entry.id }).then((result) => {
        if (result) options.status(`Moved to the trash: r restores it.${file}`, "info");
      });
    } else if (entry.kind === "imageTrash") {
      deleteForGood();
    }
  };

  /**
   * Deletes the selected page and its subpages for good, once confirmed. Only a page
   * in the trash can go; the MC says so for one that is not.
   */
  const deleteForGood = () => {
    const entry = selectedEntry();
    const id = spaceId;
    if (view === "pages" && (entry?.kind === "deck" || entry?.kind === "decktrash")) {
      options.menu({
        title: `Delete “${deckById(entry.id)?.title ?? "this deck"}” for good, with its slides?`,
        options: [
          { label: entry.kind === "decktrash" ? "Keep it in the trash" : "Keep it", value: "keep" },
          { label: "Delete for good", value: "delete" },
        ],
        onChoose: (value) => {
          if (value === "delete") {
            void send(WS_METHODS.spaceDeckDelete, { spaceId: id, deckId: entry.id });
          }
        },
      });
      return;
    }
    if (view === "images") {
      if (entry) deleteImageForGood(entry);
      return;
    }
    if (view !== "pages" || (entry?.kind !== "page" && entry?.kind !== "trash")) {
      options.status("Select a page in the trash to delete it for good.", "info");
      return;
    }
    const title = pageById(entry.id)?.title ?? "this page";
    options.menu({
      title: `Delete “${title}” for good, with its subpages?`,
      options: [
        { label: entry.kind === "trash" ? "Keep it in the trash" : "Keep it", value: "keep" },
        { label: "Delete for good", value: "delete" },
      ],
      onChoose: (value) => {
        if (value === "delete") {
          void send(WS_METHODS.spacePageDelete, { spaceId: id, pageId: entry.id });
        }
      },
    });
  };

  /** Once confirmed. Only an image in the trash can go; the MC says so for one that is not. */
  const deleteImageForGood = (entry: { readonly kind: string; readonly id: string }) => {
    const id = spaceId;
    const name = imageById(entry.id)?.name ?? "this image";
    options.menu({
      title: `Delete “${name}” for good? Pages showing it will say it was deleted.`,
      options: [
        { label: entry.kind === "imageTrash" ? "Keep it in the trash" : "Keep it", value: "keep" },
        { label: "Delete for good", value: "delete" },
      ],
      onChoose: (value) => {
        if (value === "delete") {
          void send(WS_METHODS.spaceImageDelete, { spaceId: id, imageId: entry.id });
        }
      },
    });
  };

  const restore = () => {
    if (view === "history" || view === "version") {
      restoreVersion();
      return;
    }
    const entry = selectedEntry();
    if (view === "images") {
      if (entry?.kind === "imageTrash") {
        void send(WS_METHODS.spaceImageRestore, { spaceId, imageId: entry.id });
      } else options.status("Only an image in the trash can be restored.", "info");
    } else if (entry?.kind === "trash") {
      void send(WS_METHODS.spacePageRestore, { spaceId, pageId: entry.id });
    } else if (entry?.kind === "decktrash") {
      void send(WS_METHODS.spaceDeckRestore, { spaceId, deckId: entry.id });
    } else if (view === "deck") {
      if (deckById(deckId)?.trashedAt) {
        void send(WS_METHODS.spaceDeckRestore, { spaceId, deckId });
      } else options.status("Only a deck in the trash can be restored.", "info");
    } else if (view === "page" && pageId !== null && !isLive(pageById(pageId)!)) {
      void send(WS_METHODS.spacePageRestore, { spaceId, pageId });
    } else options.status("Only a page in the trash can be restored.", "info");
  };

  /** Ticks or unticks a checklist item; resolves or reopens a comment. */
  const toggle = () => {
    const entry = selectedEntry();
    if (entry?.kind === "block") {
      const block = selectedBlock();
      if (block && toggleBlockSection(block)) return;
      if (block?.kind !== "checklist") {
        options.status("Only a checklist item can be ticked.", "info");
        return;
      }
      void send(WS_METHODS.spaceBlockSetChecked, {
        spaceId,
        blockId: entry.id,
        checked: !block.checked,
      });
    } else if (entry?.kind === "comment") {
      const said = selectedComment();
      // A thread is resolved as one, from whichever of its comments is selected.
      const first = commentsOf(pageId ?? "").find((candidate) => candidate.id === said?.replyTo);
      const thread = first ?? said;
      if (!thread) return;
      void send(
        thread.resolvedAt ? WS_METHODS.spaceCommentReopen : WS_METHODS.spaceCommentResolve,
        { spaceId, commentId: thread.id },
      );
    }
  };

  const agents = createSpaceAgents({
    here: askedOn,
    call: (method, input) => call(method, input),
    send: (method, input) => send(method, input),
    status: options.status,
    threads: options.threads,
    moreThreads: () => options.moreThreads?.() ?? false,
    openThread: options.openThread,
    prompt: () => {
      focusPrompt(true);
      options.askInPrompt?.();
    },
  });

  const comment = () => {
    const page = pageId;
    if (view !== "page" || page === null) return;
    const blockId = anchorBlock();
    askField({ ...typedIn(spaceId ?? "", page, blockId), field: { type: "comment" }, text: "" });
  };

  const moveEntry = () => {
    const entry = selectedEntry();
    if (!entry) return;
    if (entry.kind === "page") {
      const page = pageById(entry.id);
      if (!page) return;
      options.menu({
        title: `Move “${page.title}” to`,
        searchable: true,
        options: [
          { label: "The top of the Space", value: "" },
          // Every page: the MC refuses a move into the page itself or one inside it.
          ...liveTree().map((row) => ({ label: row.page.title, value: row.page.id })),
        ],
        onChoose: (parent) => {
          void send(WS_METHODS.spacePageMove, {
            spaceId,
            pageId: page.id,
            parentPageId: parent === "" ? null : parent,
          });
        },
      });
    } else if (entry.kind === "block") {
      const blocks = blocksOf(pageId ?? "");
      const block = blocks.find((candidate) => candidate.id === entry.id);
      if (!block) return;
      const others = blocks.filter((candidate) => candidate.id !== block.id);
      const name = (target: SpaceBlock) =>
        target.kind === "subpage_link"
          ? (pageById(target.linkedPageId)?.title ?? "a link")
          : target.kind === "image"
            ? imagePlaceholder(target)
            : target.text;
      options.menu({
        title: `Move “${name(block)}”`,
        options: [
          ...others.map((target) => ({ label: `Before “${name(target)}”`, value: target.id })),
          { label: "To the end", value: "" },
        ],
        onChoose: (before) => {
          // Before a block is after the one ahead of it, first when there is none.
          const index = others.findIndex((target) => target.id === before);
          const afterBlockId =
            before === "" ? (others.at(-1)?.id ?? null) : index > 0 ? others[index - 1]!.id : null;
          void send(WS_METHODS.spaceBlockMove, { spaceId, blockId: block.id, afterBlockId });
        },
      });
    } else if (entry.kind === "slide") {
      const slides = slidesOf(deckId);
      const slide = slides.find((candidate) => candidate.id === entry.id);
      if (!slide) return;
      const others = slides.filter((candidate) => candidate.id !== slide.id);
      options.menu({
        title: `Move “${slide.title || UNTITLED}”`,
        options: [
          ...others.map((target) => ({
            label: `Before “${target.title || UNTITLED}”`,
            value: target.id,
          })),
          { label: "To the end", value: "" },
        ],
        onChoose: (before) => {
          // Before a slide is after the one ahead of it, first when there is none.
          const index = others.findIndex((target) => target.id === before);
          const afterSlideId =
            before === "" ? (others.at(-1)?.id ?? null) : index > 0 ? others[index - 1]!.id : null;
          void send(WS_METHODS.spaceSlideMove, { spaceId, slideId: slide.id, afterSlideId });
        },
      });
    }
  };

  /** The page to export: the open one, or the one selected in the tree. */
  const pageInView = (): string | null => {
    if (view === "page") return pageId;
    const entry = selectedEntry();
    return entry?.kind === "page" || entry?.kind === "trash" ? entry.id : null;
  };

  const exportMarkdown = () => {
    const page = pageInView();
    if (page === null) {
      options.status("Open or select a page to copy it as Markdown.", "info");
      return;
    }
    const title = pageById(page)?.title ?? "the page";
    void send<{ markdown: string }>(WS_METHODS.spacePageExportMarkdown, {
      spaceId,
      pageId: page,
    }).then((result) => {
      if (!result) return;
      if (options.copy?.(result.markdown) === true) {
        options.status(`Copied “${title}” as Markdown.`, "info");
      } else options.status("This terminal cannot reach the clipboard.", "warning");
    });
  };

  const pageCopy = createSpacePageCopy({
    spaces: (near) => {
      const label = machines.of(near).machine?.label;
      if (label === undefined) return spaceList();
      // The MC makes the page, so it goes in a Space of the machine it is on.
      const asked = generation;
      return send<SpaceListResult>(WS_METHODS.spaceList, {}, near).then((result) => {
        const there = (result?.spaces ?? []).map((space) => ({
          id: machines.keyNear(near, space.id),
          name: space.name,
        }));
        for (const { id, name } of there) namesElsewhere.set(id, name);
        return result && asked === generation
          ? there.map(({ id, name }) => ({ id, name: `${name} · ${label}` }))
          : null;
      });
    },
    menu: options.menu,
    status: options.status,
    send,
    open: (id, page) => {
      if (machines.of(id).machine === null && !spaceList().some((entry) => entry.id === id)) {
        options.status("The Space it was made in is gone.", "info");
        return;
      }
      openSpace(id);
      openPage(page);
    },
    openKey: () => options.keyName?.("space.openMadePage", "space") ?? "O",
    changed: () => options.commandsChanged?.(),
  });

  const onlyPages = (path: string, kind: SpaceFileKind) =>
    options.status(
      `${pathLine(path)} is ${kind === "image" ? "an" : "a"} ${kindName(kind)}: only a page can be made an ordinary page of.`,
      "info",
    );

  /** Makes an ordinary page of the open or selected one, or of the selected project file. */
  const copyPage = () => {
    const entry = view === "pages" ? selectedEntry() : null;
    if (entry?.kind === "gone") {
      const gone = goneFiles.at(entry.id);
      if (gone && gone.kind !== "page") onlyPages(gone.relativePath, gone.kind);
      else if (gone) {
        const from = machines.keyNear(gone.projectId, gone.spaceId);
        pageCopy.copy({ spaceId: from, pageId: gone.id, title: gone.title });
      }
      return;
    }
    if (entry?.kind === "file") {
      const at = entry.id.indexOf("|");
      const relativePath = entry.id.slice(at + 1);
      const asked = generation;
      const projectId = entry.id.slice(0, at);
      const kind = spaceFiles.get(projectId)?.get(relativePath) ?? "page";
      if (kind !== "page") {
        onlyPages(relativePath, kind);
        return;
      }
      call<SpacePageOpenFileResult>(WS_METHODS.spacePageOpenFile, {
        projectId,
        relativePath,
      }).then(
        ({ spaceId: id, page }) => {
          // The user went elsewhere, if only to the images or a search: no menu opens over
          // what they do there.
          if (asked !== generation || view !== "pages") return;
          const from = machines.keyNear(projectId, id);
          pageCopy.copy({ spaceId: from, pageId: page.id, title: page.title });
        },
        (error: unknown) => options.status(fileRefusalText(error, relativePath), "error"),
      );
      return;
    }
    const page = pageById(pageInView());
    if (!page || spaceId === null) {
      options.status("Open or select a page to make another of it.", "info");
      return;
    }
    pageCopy.copy({ spaceId, pageId: page.id, title: page.title || UNTITLED });
  };

  const selectedSlide = (): SpaceSlide | undefined => {
    const entry = selectedEntry();
    return entry?.kind === "slide"
      ? slidesOf(deckId).find((slide) => slide.id === entry.id)
      : undefined;
  };

  const slideImages = createSpaceSlideImages({
    images,
    show: showSpaceImage,
    now: (slide) => slidesOf(slide.deckId).find((candidate) => candidate.id === slide.id),
    spaceId: () => spaceId,
    send,
    status: (text, kind) => options.status(text, kind),
    menu: options.menu,
  });

  const sites = createSpaceSites({
    spaceId: () => spaceId,
    entities: (kind) => entitiesOf(space, kind),
    inView: () => {
      const page = pageInView();
      if (page !== null)
        return { kind: "page", id: page, title: pageById(page)?.title ?? "the page" };
      const deck = deckInView();
      return deck === null
        ? null
        : { kind: "deck", id: deck, title: deckById(deck)?.title ?? "the deck" };
    },
    origin: () => (elsewhere() === null ? (options.origin ?? "") : ""),
    send,
    status: (text, kind) => options.status(text, kind),
    copy: (text) => options.copy?.(text) === true,
  });

  /** `p`: presents the deck in view or selected, and publishes a page. */
  const presentOrPublish = () => {
    const kind = selectedEntry()?.kind;
    if (view === "page" || (view === "pages" && kind !== "deck" && kind !== "decktrash")) {
      sites.publish(false);
    } else {
      present();
    }
  };

  const addImageFile = () => {
    const id = spaceId;
    const read = options.readLocalBytes;
    if (id === null) return;
    if (!read) {
      options.status("Images cannot be read on this device.", "error");
      return;
    }
    const asked = generation;
    options.ask({
      label: "add image file",
      placeholder: "path on this machine",
      onSubmit: (path) => {
        void track(uploadImage(id, path, read, asked));
      },
    });
  };

  const uploadImage = async (
    id: string,
    path: string,
    read: NonNullable<SpaceControllerOptions["readLocalBytes"]>,
    asked: number,
  ) => {
    const name = NodePath.basename(path);
    let bytes: Uint8Array;
    try {
      bytes = await read(path, PROVIDER_SEND_TURN_MAX_IMAGE_BYTES);
    } catch (error) {
      options.status(
        `Could not read ${path}: ${error instanceof Error ? error.message : String(error)}`,
        "error",
      );
      return;
    }
    const mimeType = imageTypeOf(bytes);
    if (mimeType === null) {
      options.status(`${name} is not a PNG, JPEG, GIF or WebP image.`, "error");
      return;
    }
    options.status(`Adding “${name}”…`, "info");
    let attachmentId: string;
    try {
      const upload = await call<{ attachmentId: string; relativeUrl: string }>(
        WS_METHODS.attachmentsCreateUploadUrl,
        { name, mimeType, sizeBytes: bytes.length },
        id,
      );
      await machines.of(id).client.uploadToMc(upload.relativeUrl, bytes, mimeType);
      attachmentId = upload.attachmentId;
    } catch (error) {
      options.status(refusalText(error), "error");
      return;
    }
    const result = await send<{ image: SpaceImage }>(WS_METHODS.spaceImageAdd, {
      spaceId: id,
      attachmentId,
      name,
    });
    if (!result) return;
    options.status(`Added “${result.image.name}”.`, "info");
    selectNewImage(result.image, asked, id);
  };

  const selectNewImage = (image: SpaceImage, asked: number, id: string) => {
    if (asked === generation && spaceId === id && view === "images") {
      selected.images = `image:${image.id}`;
      publish();
    }
  };

  const askGenerateImage = () => {
    const id = spaceId;
    if (id === null) return;
    options.ask({
      label: "generate an image",
      placeholder: "what should it show?",
      onSubmit: (prompt) => {
        void chooseImageProvider(id, prompt);
      },
    });
  };

  /**
   * With a choice, asks which image model draws it: each model of each provider that can
   * make an image, the ones not ready now saying why. Without one the MC picks, or says
   * why it cannot.
   */
  const chooseImageProvider = async (id: string, prompt: string) => {
    const offer = await send<SpaceImageProvidersResult>(WS_METHODS.spaceImageProviders, {}, id);
    if (!offer) return;
    const choices = offer.providers.flatMap((provider) =>
      provider.models.map((model) => ({ provider, model })),
    );
    if (choices.filter(({ provider }) => provider.status === "ready").length < 2) {
      generateImage(id, prompt);
      return;
    }
    const chosen = offer.selection;
    options.menu({
      title: "Which image model?",
      index: Math.max(
        0,
        choices.findIndex(
          ({ provider, model }) =>
            provider.instanceId === chosen?.instanceId && model.slug === (chosen?.model ?? "auto"),
        ),
      ),
      options: choices.map(({ provider, model }, index) => ({
        label: `${provider.instanceId} · ${model.name}`,
        value: String(index),
        disabled: provider.status !== "ready",
        description:
          provider.status === "ready"
            ? (model.description ?? "")
            : (provider.message ?? "unavailable"),
      })),
      onChoose: (index) => {
        const choice = choices[Number(index)];
        if (!choice) return;
        generateImage(id, prompt, {
          instanceId: choice.provider.instanceId,
          model: choice.model.slug,
        });
      },
    });
  };

  const generateImage = (id: string, prompt: string, modelSelection?: object) => {
    const asked = generation;
    options.status("Generating an image…", "info");
    void send<{ image: SpaceImage }>(WS_METHODS.spaceImageGenerate, {
      spaceId: id,
      prompt,
      ...(modelSelection ? { modelSelection } : {}),
    }).then((result) => {
      if (!result) return;
      options.status(`Generated “${result.image.name}”.`, "info");
      selectNewImage(result.image, asked, id);
    });
  };

  const importMarkdown = () => {
    const id = spaceId;
    if (view === "images") {
      addImageFile();
      return;
    }
    if (view === "deck") {
      slideImages.choose(selectedSlide());
      return;
    }
    if (view !== "pages" || id === null) return;
    const read = options.readLocalText;
    if (!read) {
      options.status("Markdown cannot be read on this device.", "error");
      return;
    }
    const asked = generation;
    options.ask({
      label: "import Markdown file",
      placeholder: "path on this machine",
      onSubmit: (path) => {
        void track(
          read(path).then(
            async (markdown) => {
              const result = await send<{ page: SpacePage }>(WS_METHODS.spacePageImportMarkdown, {
                spaceId: id,
                markdown,
              });
              if (result && asked === generation && spaceId === id) openPage(result.page.id);
            },
            (error: unknown) =>
              options.status(
                `Could not read ${path}: ${error instanceof Error ? error.message : String(error)}`,
                "error",
              ),
          ),
        );
      },
    });
  };

  const fromThread = () => {
    const id = spaceId;
    if (view !== "pages" || id === null) {
      options.status("Open a Space to write a page from a thread.", "info");
      return;
    }
    const current = options.currentThreadId?.() ?? null;
    const threads = options.threads();
    if (threads.length === 0) {
      options.status("There are no threads to write a page from.", "info");
      return;
    }
    const asked = generation;
    options.menu({
      title: "Write a page from the thread",
      searchable: true,
      index: Math.max(
        0,
        threads.findIndex((thread) => thread.id === current),
      ),
      options: threads.map((thread) => ({ label: thread.title, value: thread.id })),
      onChoose: (threadId) => {
        options.status(`Writing a page from “${threadTitle(threadId)}”…`, "info");
        void send<{ page: SpacePage }>(WS_METHODS.spacePageCreateFromThread, {
          spaceId: id,
          threadId,
        }).then((result) => {
          if (!result) return;
          options.status(`Wrote “${result.page.title}”.`, "info");
          if (asked === generation && spaceId === id) openPage(result.page.id);
        });
      },
    });
  };

  const setUpdate = (id: string, instruction: string, cadence: unknown) => {
    void send(WS_METHODS.spacePageScheduleSet, { spaceId, pageId: id, instruction, cadence });
  };

  /** The instruction, then the cadence. A time the MC cannot read comes back as its refusal. */
  const askUpdate = (id: string, update: SpacePageSchedule | null | undefined) => {
    options.ask({
      label: update ? "change the update" : "have this page update itself",
      placeholder: "Summarise yesterday's threads",
      value: update?.instruction ?? "",
      onSubmit: (instruction) => {
        options.menu({
          title: "How often?",
          options: [
            ...(update ? [{ label: `Keep: ${cadenceText(update.cadence)}`, value: "keep" }] : []),
            ...[1, 2, 6, 12].map((hours) => ({
              label: cadenceText({ type: "interval", everyMs: hours * HOUR_MS }),
              value: String(hours),
            })),
            { label: "At a time of day…", value: "time" },
          ],
          onChoose: (choice) => {
            const held = update?.cadence;
            if (choice === "keep") setUpdate(id, instruction, held);
            else if (choice === "time") {
              const fixed = held?.type === "fixed_time" ? held : undefined;
              options.ask({
                label: "time of day",
                placeholder: "09:00",
                value: fixed?.timeOfDay ?? "09:00",
                onSubmit: (timeOfDay) =>
                  setUpdate(id, instruction, {
                    type: "fixed_time",
                    timeOfDay,
                    weekdays: fixed?.weekdays ?? [],
                  }),
              });
            } else
              setUpdate(id, instruction, { type: "interval", everyMs: Number(choice) * HOUR_MS });
          },
        });
      },
    });
  };

  /** The open page's update: gives it one, or what can be done with the one it has. */
  const pageUpdate = () => {
    const open = view === "page" ? pageById(pageId) : undefined;
    if (!open) {
      options.status("Open a page to have it update itself.", "info");
      return;
    }
    if (!isLive(open)) {
      options.status("This page is in the trash: r restores it.", "info");
      return;
    }
    const update = open.schedule;
    if (!update) {
      askUpdate(open.id, update);
      return;
    }
    const target = { spaceId, pageId: open.id };
    options.menu({
      title: "This page's update",
      options: [
        { label: "Run it now", value: "run" },
        { label: update.enabled ? "Pause it" : "Resume it", value: "pause" },
        { label: "Change it…", value: "change" },
        { label: "Remove it, keeping what it wrote", value: "remove" },
      ],
      onChoose: (choice) => {
        if (choice === "change") askUpdate(open.id, update);
        else if (choice === "pause") {
          void send(WS_METHODS.spacePageScheduleSetEnabled, {
            ...target,
            enabled: !update.enabled,
          });
        } else if (choice === "remove") void send(WS_METHODS.spacePageScheduleRemove, target);
        else if (update.lastRunStatus === "running") {
          options.status("This page's update is running already.", "info");
        } else void send(WS_METHODS.spacePageScheduleRunNow, target);
      },
    });
  };

  // --- project files ---

  const knowSpaceFiles = (projectId: string, result: SpaceFilesListResult) => {
    const files = listedFiles(result);
    const paths = [...files.keys()];
    spaceFiles.set(projectId, files);
    if (opensEveryKind(result)) everyKind.add(projectId);
    else everyKind.delete(projectId);
    const wasGone = goneFiles.of(projectId);
    goneFiles.know(projectId, result);
    followSelectedFile(projectId, wasGone);
    options.commandsChanged?.();
    if (forgetGoneFolders(projectId, paths)) sectionStore.save([...expandedSections]);
    if (open) publish();
  };

  /** Keeps the selection on a file whose row changed: it went (`wasGone` before), or came back. */
  const followSelectedFile = (projectId: string, wasGone: ReadonlyArray<GoneFile>) => {
    const rowOf = (path: string) => `file:${projectId}|${path}`;
    const went = goneFiles
      .of(projectId)
      .find((gone) => rowOf(gone.relativePath) === selected.pages);
    const back = wasGone.find((gone) => goneFileKey(projectId, gone) === selected.pages);
    if (went) selected.pages = goneFileKey(projectId, went);
    else if (back && !goneFiles.keyOf(projectId, back.kind, back.id)) {
      selected.pages = rowOf(back.relativePath);
    }
  };

  /**
   * Forgets the project's expanded folders none of its listed files are in. An empty
   * list (no section, or a scan still to come) forgets nothing.
   */
  const forgetGoneFolders = (projectId: string, paths: readonly string[]) => {
    if (paths.length === 0) return false;
    const folders = new Set(
      paths.flatMap((path) => {
        const parts = path.split("/").filter(Boolean);
        return parts.slice(0, -1).map((_, at) => parts.slice(0, at + 1).join("/"));
      }),
    );
    const prefix = `${projectId}|`;
    const gone = [...expandedSections].filter(
      (id) => id.startsWith(prefix) && !folders.has(id.slice(prefix.length)),
    );
    for (const id of gone) expandedSections.delete(id);
    return gone.length > 0;
  };

  /** Asks the MC for the project's Space files; what it last said stands meanwhile. */
  const refreshSpaceFiles = (projectId: string) => {
    if (!spaceFiles.has(projectId)) spaceFiles.set(projectId, null);
    call<SpaceFilesListResult>(WS_METHODS.spaceFilesList, { projectId }).then(
      (result) => knowSpaceFiles(projectId, result),
      // Not known, so the next look asks again.
      () => {
        if (!spaceFiles.get(projectId)) spaceFiles.delete(projectId);
      },
    );
  };

  /** Why a file did not open, in words. */
  const fileRefusalText = (error: unknown, path: string): string => {
    const { tag, reason } = refusal(error);
    if (tag !== "SpaceError") return refusalText(error);
    const name = pathLine(path);
    if (reason === "notSpaceFile") {
      return `${name} is not Space content: the spaces section of the project's hal-c2.json does not name it.`;
    }
    if (reason === "notFound") return `${name} is not in the project.`;
    // The rest says itself what is wrong: a path out of the project, a file that is no image.
    return refusalText(error);
  };

  /**
   * Opens a project's file in the project's own Space, as the page, deck or image the MC says
   * it is, and shows it.
   */
  const openProjectFile = (projectId: string, path: string) => {
    const input = { projectId, relativePath: path };
    const ask = async (): Promise<SpaceFileOpenResult> =>
      everyKind.has(projectId)
        ? call<SpaceFileOpenResult>(WS_METHODS.spaceFilesOpen, input)
        : {
            kind: "page",
            ...(await call<SpacePageOpenFileResult>(WS_METHODS.spacePageOpenFile, input)),
          };
    void track(
      ask().then(
        (result) => {
          const opened = openedFile(result);
          if (!opened) {
            options.status(unknownKindText(path, result.kind), "warning");
            return;
          }
          closeHistory();
          show();
          // Back from it lands on the file, in its folders in its project's section.
          revealFile(projectId, path);
          const id = machines.keyNear(projectId, opened.spaceId);
          if (opened.kind === "image") openImageFile(id, projectId, path, opened.thing.id);
          else openSpace(id);
          if (opened.kind === "page") openPage(opened.thing.id);
          else if (opened.kind === "deck") openDeck(opened.thing.id);
          // Among the Space's images it says which file it is; a terminal that can shows it.
          else if (options.drawsImages) showSpaceImage(opened.thing);
          options.status(openedText(path, opened), "info");
        },
        (error: unknown) => options.status(fileRefusalText(error, path), "error"),
      ),
    );
  };

  /** Shows the images of a project's Space, on the one a file is. */
  const openImageFile = (id: string, projectId: string, path: string, imageId: string) => {
    openSpace(id, "images");
    imagesFrom = "file";
    openedImage = { id: imageId, projectId, path };
    imageToSelect = imageId;
    publish();
  };

  /** Opens what a file left behind, as it last read. */
  const openGoneFile = (gone: GoneFile | undefined) => {
    if (!gone) return;
    const { projectId, relativePath } = gone;
    const id = machines.keyNear(projectId, gone.spaceId);
    if (gone.kind === "image") openImageFile(id, projectId, relativePath, gone.id);
    else openSpace(id);
    if (gone.kind === "page") openPage(gone.id);
    else if (gone.kind === "deck") openDeck(gone.id);
    // `openPage` asks only for a page it knows, and this one's Space is still loading: the
    // MC looks at the file now, so what is open says it is gone, or shows what came back.
    (gone.kind === "page"
      ? call(WS_METHODS.spacePageSyncFile, { spaceId: id, pageId: gone.id })
      : call(WS_METHODS.spaceFilesOpen, { projectId, relativePath })
    ).catch(() => {});
  };

  /** Remembers the expanded sections and folders, of projects still here or on another machine. */
  const rememberSections = () => {
    const known = new Set((options.projects?.() ?? []).map((project) => project.id));
    for (const id of expandedSections) {
      const at = id.indexOf("|");
      const projectId = at < 0 ? id : id.slice(0, at);
      // Another machine's are listed only while it can be reached.
      if (!known.has(projectId) && machineOfProject(projectId) === "") expandedSections.delete(id);
    }
    sectionStore.save([...expandedSections]);
    publish();
  };

  const machineRemoved = (environmentId: string) => {
    // "" is this machine, which has none taken out.
    const gone = [...expandedSections].filter(
      (id) => environmentId !== "" && machineOfProject(id) === environmentId,
    );
    if (gone.length === 0) return;
    for (const id of gone) expandedSections.delete(id);
    rememberSections();
  };

  /** Expands or collapses a project's section, or a folder in it (`<projectId>|<path>`). */
  const toggleSection = (id: string) => {
    if (!expandedSections.delete(id)) expandedSections.add(id);
    rememberSections();
  };

  /** Expands a file's section and the folders it is in, so its row shows. */
  const revealFile = (projectId: string, path: string) => {
    const parts = path.replace(/^\.\//, "").split("/").filter(Boolean);
    const ids = [
      projectId,
      ...parts.slice(0, -1).map((_, at) => `${projectId}|${parts.slice(0, at + 1).join("/")}`),
    ];
    if (ids.every((id) => expandedSections.has(id))) return;
    for (const id of ids) expandedSections.add(id);
    rememberSections();
  };

  /** Picks one of the projects; one alone is picked without asking. */
  const pickProject = (title: string, then: (projectId: string) => void) => {
    const projects = (options.projects?.() ?? []).filter((project) => !project.archived);
    if (projects.length === 0) {
      options.status("There are no projects yet.", "info");
    } else if (projects.length === 1) {
      then(projects[0]!.id);
    } else {
      options.menu({
        title,
        searchable: true,
        options: projects.map(({ id }) => ({ label: projectTitle(id, " · "), value: id })),
        onChoose: then,
      });
    }
  };

  /**
   * Picks a project's Space file and opens it, among `only` when given (the paths a
   * message names, one of which opens without asking).
   */
  const pickFile = (projectId: string, only?: ReadonlyArray<string>) => {
    void send<SpaceFilesListResult>(WS_METHODS.spaceFilesList, { projectId }).then((result) => {
      if (!result) return;
      knowSpaceFiles(projectId, result);
      const titles = new Map([
        ...result.files.map((file) => [file.relativePath, file.page?.title] as const),
        ...(result.decks ?? []).map((file) => [file.relativePath, file.deck?.title] as const),
      ]);
      const files = [...listedFiles(result)].filter(([path]) => !only || only.includes(path));
      const onlyPagesHere = files.every(([, kind]) => kind === "page");
      const gone = only ? [] : goneFiles.of(projectId);
      const name = projectTitle(projectId);
      if (files.length === 0 && gone.length === 0) {
        options.status(
          only
            ? `None of the files it names is Space content in ${name}.`
            : result.config === "invalid"
              ? `The spaces section of ${name}'s hal-c2.json does not match the format, so no file is Space content.`
              : `${name} has no Space files.`,
          "info",
        );
      } else if (only && files.length === 1) {
        openProjectFile(projectId, files[0]![0]);
      } else {
        options.menu({
          title: onlyPagesHere ? `Edit a file of ${name} as a page` : `Open a file of ${name}`,
          searchable: true,
          options: [
            ...files.map(([path, kind]) => {
              const title = titles.get(path);
              return {
                label: pathLine(path),
                value: `file:${path}`,
                ...(title
                  ? { description: `the ${kindName(kind)} “${oneLine(title)}”` }
                  : kind === "page"
                    ? {}
                    : { description: kindName(kind) }),
              };
            }),
            ...gone.map((file) => ({
              label: pathLine(file.relativePath),
              value: goneFileKey(projectId, file),
              description: goneFileNote(file),
            })),
          ],
          onChoose: (value) => {
            if (value.startsWith("file:")) openProjectFile(projectId, value.slice(5));
            else {
              closeHistory();
              show();
              openGoneFile(gone.find((file) => goneFileKey(projectId, file) === value));
            }
          },
        });
      }
    });
  };

  /** `space.openProjectFile {projectId?, path?, paths?}`: opens it, or asks what's missing. */
  const openFileFrom = (payload: unknown) => {
    const { projectId, path, paths } = (payload ?? {}) as {
      readonly projectId?: unknown;
      readonly path?: unknown;
      readonly paths?: unknown;
    };
    const only = Array.isArray(paths)
      ? paths.filter((entry): entry is string => typeof entry === "string")
      : undefined;
    const then = (id: string) => {
      if (typeof path === "string") openProjectFile(id, path);
      else pickFile(id, only);
    };
    if (typeof projectId !== "string") pickProject("Edit a file of which project as a page?", then);
    else if ((options.projects?.() ?? []).some((project) => project.id === projectId)) {
      then(projectId);
    } else options.status("That project is on no machine this client reaches now.", "info");
  };

  /** What `f` goes to the file of: the open page or deck, or the selected image. */
  const fileInView = (): {
    readonly on: string;
    readonly file: SpacePage["file"] | SpaceImage["file"];
  } | null => {
    if (view === "page") return { on: "page", file: pageById(pageId)?.file };
    if (view === "deck") return { on: "deck", file: deckById(deckId)?.file };
    const entry = view === "images" ? selectedEntry() : null;
    return entry ? { on: "image", file: imageById(entry.id)?.file } : null;
  };

  /** From a page, a deck or an image to its file, in the file viewer. */
  const showItsFile = () => {
    const shown = fileInView();
    if (!shown) return;
    const { on, file } = shown;
    if (!file) {
      options.status(`This ${on} is not a project file.`, "info");
    } else if (file.missing) {
      options.status(`${pathLine(file.path)} is gone from the project.`, "info");
    } else options.showFile?.(fileProject(file), file.path);
  };

  /** Proposes the project's spaces section and writes it, or offers replacing one someone wrote. */
  const scanFiles = (projectId: string, replace = false) => {
    const name = projectTitle(projectId);
    void send<SpaceFilesScanResult>(WS_METHODS.spaceFilesScan, {
      projectId,
      ...(replace ? { replace: true } : {}),
    }).then((result) => {
      if (!result) return;
      refreshSpaceFiles(projectId);
      const entries = clip(result.entries.map((entry) => entry.path).join(", "), 120);
      const others = keptEntries(result);
      const kept = others === "" ? "" : ` Its decks and images stay as they are: ${others}.`;
      if (result.status === "written") {
        options.status(
          `Wrote the spaces section of ${name}'s hal-c2.json: ${entries}.${kept}`,
          "success",
        );
      } else if (result.status === "current") {
        options.status(
          `The spaces section of ${name}'s hal-c2.json already says ${entries}.${kept}`,
          "info",
        );
      } else if (result.status === "empty") {
        options.status(
          `${name} has no Markdown to count as pages, so nothing was written.${kept}`,
          "info",
        );
      } else {
        options.menu({
          title: `${name}'s hal-c2.json has a spaces section someone wrote`,
          options: [
            { label: "Keep it", value: "keep" },
            {
              label: `Replace ${kept === "" ? "it" : "its pages"} with the scan's: ${entries}`,
              value: "replace",
              ...(kept === "" ? {} : { description: kept.trim() }),
            },
          ],
          onChoose: (choice) => {
            if (choice === "replace") scanFiles(projectId, true);
          },
        });
      }
    });
  };

  const scanFrom = (payload: unknown) => {
    const { projectId } = (payload ?? {}) as { readonly projectId?: unknown };
    if (typeof projectId === "string") scanFiles(projectId);
    else pickProject("Scan which project for Space files?", (id) => scanFiles(id));
  };

  const selectKey = (key: unknown) => {
    if (typeof key !== "string") return;
    const keys = entryKeys(allRows());
    const index = keys.indexOf(key);
    if (index < 0) return;
    if (key !== selected[view]) clearHighlight();
    selected[view] = key;
    selectedIndex[view] = index;
    publish();
  };

  const page = (delta: number) => move(delta * rowsOnShow);

  /** A slide longer than the pane scrolls; `publish` keeps it in range. */
  const scrollSlide = (delta: number) => {
    top = Math.max(0, top + delta * Math.max(1, options.height() - SPACE_CHROME_ROWS));
    publish();
  };

  // The keys while a slide is on show. Those not here do nothing until the user leaves.
  const presenterActions: Record<string, () => void> = {
    "space.next": () => stepSlide(1),
    "space.activate": () => stepSlide(1),
    "space.tick": () => stepSlide(1),
    "space.previous": () => stepSlide(-1),
    "space.back": () => stepSlide(-1),
    "space.pageUp": () => scrollSlide(-1),
    "space.pageDown": () => scrollSlide(1),
    "space.images": () => slideImages.see(slidesOf(deckId)[shownIndex]),
    "space.leave": leavePresenter,
  };

  // --- the page's prompt ---

  const focusPrompt = (on: boolean) => {
    if (prompting === on) return;
    prompting = on;
    publish();
  };

  /** Where the MC would run an ask that names no project; the prompt shows it. */
  const askTarget = () => {
    const near = spaceId ?? "";
    // One named by another machine is no answer about this one.
    if (agentTarget !== null && !machines.sameMachine(agentTarget, near)) agentTarget = null;
    void call<SpacePageAgentTarget>(WS_METHODS.spacePageAgentTarget, {}, near).then(
      ({ projectId }) => {
        const target = projectId === null ? null : machines.keyNear(near, projectId);
        if (target === agentTarget || !machines.sameMachine(near, spaceId ?? "")) return;
        agentTarget = target;
        publish();
      },
      () => {},
    );
  };

  /** What "/" chose: the words that start the prompt, or null when a menu takes over. */
  const chooseKind = (value: string): string | null => {
    const kind = value as SpaceBlockKind;
    if (kind === "chart") return "/visualize ";
    if (kind === "subpage_link") {
      link();
      return null;
    }
    if (kind === "image") {
      placeImage();
      return null;
    }
    if (nextKind !== kind) {
      nextKind = kind;
      publish();
    }
    return "";
  };

  /**
   * What the prompt sent: `@agent …` asks an agent with the prompt's choices, `/visualize …`
   * asks for a chart, anything else is a block of the kind "/" chose. Resolves to why the
   * page refused it, or null once it is written; the prompt keeps a refused draft.
   */
  const submitPrompt = async (page: string, input: PagePrompt): Promise<string | null> => {
    const id = spaceId;
    if (id === null || pageId !== page) return "The page is no longer open.";
    try {
      const ask = ASK_PREFIX.exec(input.text);
      if (ask) return await agents.submit(input.text.slice(ask[0].length), input);
      if (input.attachments.length > 0 || input.mentions) {
        return "Files and threads go with an ask: start the prompt with @agent.";
      }
      const chart = VISUALIZE_PREFIX.exec(input.text);
      if (chart) {
        startChart(id, page, input.text.slice(chart[0].length), null, generation);
        return null;
      }
      const kind = nextKind;
      await placeBlock({ kind, text: input.text });
      // A heading or a callout is one block; a paragraph or a checklist goes on.
      if (kind === "heading" || kind === "callout") {
        nextKind = "paragraph";
        publish();
      }
      return null;
    } catch (error) {
      return refusalText(error);
    }
  };

  /** A deck's prompt only asks: `@agent` may start it, as on a page, or be left out. */
  const submitDeckPrompt = async (deck: string, input: PagePrompt): Promise<string | null> => {
    if (view !== "deck" || deckId !== deck) return "The deck is no longer open.";
    try {
      return await agents.submit(input.text.replace(ASK_PREFIX, ""), input);
    } catch (error) {
      return refusalText(error);
    }
  };

  /** Rebuilds `pagePrompt`, telling the prompt when what it aims at changed. */
  const syncPrompt = () => {
    const on = open ? askedOn()?.on : undefined;
    const page = on === "page" ? pageById(pageId) : on === "deck" ? deckById(deckId) : undefined;
    const agentActive = agents.active();
    const signature = page
      ? [spaceId, page.id, page.title, nextKind, agentTarget, agentActive, prompting].join("\u0000")
      : "";
    if (signature === promptSignature) return;
    promptSignature = signature;
    const shared = {
      title: page?.title || UNTITLED,
      machineId: machines.of(spaceId ?? "").machine?.id ?? null,
      agentActive,
      defaultProjectId: agentTarget,
      // The page's machine runs the ask, in a project of its own.
      projects: () =>
        (options.projects?.() ?? []).filter(({ id }) => machines.sameMachine(id, spaceId ?? "")),
      stop: () => agents.stop(),
      leave: () => focusPrompt(false),
    };
    pagePrompt = !page
      ? null
      : on === "deck"
        ? {
            ...shared,
            on,
            key: `deck:${spaceId}:${page.id}`,
            writes: "asks an agent",
            kinds: [{ label: "Ask an agent", value: "agent" }],
            chooseKind: () => "@agent ",
            submit: (input) => submitDeckPrompt(page.id, input),
          }
        : {
            ...shared,
            on: "page",
            key: `page:${spaceId}:${page.id}`,
            writes: PROMPT_WRITES[nextKind] ?? "writes a paragraph",
            kinds: PROMPT_KINDS,
            chooseKind,
            submit: (input) => submitPrompt(page.id, input),
          };
    options.promptChanged?.();
  };

  /** The actions that need the pane open on a level. */
  const inView = (fn: () => void) => () => {
    if (open) fn();
    return open;
  };

  /** Editing keys: a page's history is only read, and restored from. */
  const onPages = (fn: () => void) =>
    inView(() => {
      if (!["history", "version", "search", "links", "image"].includes(view)) fn();
    });

  const actions: Record<string, (payload: unknown) => boolean> = {
    "space.open": () => {
      show();
      return true;
    },
    "space.toggle": () => {
      if (open) close();
      else show();
      return true;
    },
    "space.close": () => {
      close();
      return true;
    },
    // ^P: on a page its prompt takes the keys, and gives them back; elsewhere it closes.
    "space.prompt": inView(() => (pagePrompt ? focusPrompt(true) : close())),
    "space.focus": inView(() => focusPrompt(false)),
    "space.previous": inView(() => move(-1)),
    "space.next": inView(() => move(1)),
    "space.pageUp": inView(() => page(-1)),
    "space.pageDown": inView(() => page(1)),
    "space.activate": inView(activate),
    "space.back": inView(back),
    "space.leave": inView(back),
    "space.new": onPages(newEntry),
    "space.newInside": onPages(newSubpage),
    "space.edit": onPages(edit),
    "space.delete": onPages(remove),
    "space.deleteForGood": onPages(deleteForGood),
    "space.restore": inView(restore),
    "space.history": inView(showHistory),
    "space.search": inView(showSearch),
    "space.links": inView(showLinks),
    "space.deadLinks": inView(showDeadLinks),
    "space.tick": onPages(toggle),
    "space.comment": onPages(comment),
    "space.askAgent": onPages(agents.ask),
    "space.stopAgent": (payload) => onPages(() => agents.stop(namedAsk(payload)))(),
    "space.newDeckOrStopAgent": onPages(() => (askedOn() ? agents.stop() : newDeck())),
    "space.dismissAgent": (payload) => onPages(() => agents.dismiss(namedAsk(payload)))(),
    "space.openAgentThread": onPages(agents.openThread),
    // A click on what the page says: its agent's line goes where `o` does.
    "space.pressMessage": onPages(() => {
      if (askedOn()?.agent) agents.openThread();
    }),
    "space.move": onPages(moveEntry),
    "space.link": onPages(link),
    "space.export": onPages(exportMarkdown),
    "space.copyPage": onPages(copyPage),
    "space.openMadePage": onPages(pageCopy.openMade),
    "space.publish": onPages(() => sites.publish(false)),
    "space.publishTailscale": onPages(() => sites.publish(true)),
    "space.copySiteLink": onPages(sites.copyLink),
    "space.unpublish": onPages(sites.unpublish),
    "space.import": onPages(importMarkdown),
    "space.fromThread": onPages(fromThread),
    "space.update": onPages(pageUpdate),
    "space.visualize": onPages(visualize),
    "space.newDeck": onPages(newDeck),
    "space.deckFromPage": onPages(deckFromPage),
    "space.present": onPages(present),
    "space.presentOrPublish": onPages(presentOrPublish),
    "space.images": onPages(showImages),
    "space.files": onPages(showItsFile),
    // From anywhere: the palette, the file browser and viewer, a message's links.
    "space.openProjectFile": (payload) => {
      openFileFrom(payload);
      return true;
    },
    "space.scanFiles": (payload) => {
      scanFrom(payload);
      return true;
    },
    "space.copyBlock": inView(copyBlock),
    "space.blockMenu": onPages(blockMenu),
    "space.blockMenuAt": (payload) => {
      if (!open) return false;
      selectKey((payload as { key?: unknown } | null)?.key);
      if (view === "page") blockMenu();
      return true;
    },
    "space.indent": onPages(() => indent(1)),
    "space.outdent": onPages(() => indent(-1)),
    "space.press": (payload) => {
      if (open) pressKey((payload as { key?: unknown } | null)?.key);
      return open;
    },
    "space.select": (payload) => {
      if (!open) return false;
      selectKey(
        typeof payload === "object" && payload !== null
          ? (payload as { key?: unknown }).key
          : undefined,
      );
      return true;
    },
  };

  options.publish(CLOSED);

  return {
    dispatch: (action, payload) => {
      if (open && view === "present" && !["space.close", "space.toggle"].includes(action)) {
        const run = presenterActions[action];
        if (run) run();
        if (run || action in actions) return true;
      }
      return actions[action]?.(payload) ?? false;
    },
    close,
    isOpen: () => open,
    mode: () => (prompting && pagePrompt ? "pagePrompt" : "space"),
    prompt: () => pagePrompt,
    sync: () => {
      if (open) publish();
    },
    threadsChanged: () => {
      machines.changed();
      if (open) lookAtProjects();
      const agent = open ? askedOn()?.agent : undefined;
      if (agent && agentLine(agent, options.threads()) !== messageShown) publish();
    },
    connectionLost: () => {
      const known = presence.viewers() !== "";
      presence.lost();
      if (known) publish();
    },
    machineRemoved,
    commands: () => {
      const entries: SpaceCommand[] = [
        {
          title: open ? "Close Spaces" : "Open Space",
          ...(open ? {} : { keywords: "spaces" }),
          action: open ? "space.close" : "space.open",
        },
      ];
      if ((options.projects?.() ?? []).length > 0) {
        entries.push(
          {
            title: "Edit a project file as a page",
            keywords: "open slide deck image",
            action: "space.openProjectFile",
          },
          { title: "Scan project for Space files", action: "space.scanFiles" },
        );
      }
      if (!open) return entries;
      if (pageCopy.made()) {
        entries.push({
          title: `Open the page made in “${pageCopy.made()!.spaceName}”`,
          action: "space.openMadePage",
        });
      }
      if (view === "spaces") {
        entries.push(
          { title: "New Space", action: "space.new" },
          { title: "Rename Space", action: "space.edit" },
          { title: "Delete Space", action: "space.delete" },
        );
      } else if (view === "pages") {
        entries.push(
          { title: "New page", action: "space.new" },
          { title: "New page inside the selected page", action: "space.newInside" },
          { title: "Rename page", action: "space.edit" },
          { title: "Move page", action: "space.move" },
          { title: "Move page to the trash", action: "space.delete" },
          { title: "Delete page for good", action: "space.deleteForGood" },
          { title: "Restore page from the trash", action: "space.restore" },
          { title: "Import a Markdown file as a page", action: "space.import" },
          { title: "Create page from thread", keywords: "write", action: "space.fromThread" },
          { title: "Copy page as Markdown", action: "space.export" },
          {
            title: "Make an ordinary page of this one in a Space",
            keywords: "copy duplicate",
            action: "space.copyPage",
          },
          { title: "Show page history", action: "space.history" },
          { title: "Search Space", action: "space.search" },
          { title: "Page links & backlinks", action: "space.links" },
          { title: "Dead links in Space", action: "space.deadLinks" },
          { title: "New deck", action: "space.newDeck" },
          { title: "Make a deck from page", action: "space.deckFromPage" },
          { title: "Present deck", action: "space.present" },
          ...sites.commands(),
          { title: "Images in this Space", action: "space.images" },
        );
      } else if (view === "deck") {
        entries.push(
          { title: "Add a slide", action: "space.new" },
          { title: "Edit slide", action: "space.edit" },
          { title: "Move slide", action: "space.move" },
          { title: "Delete slide", action: "space.delete" },
          { title: "Slide's image", keywords: "picture put see", action: "space.import" },
          { title: "Present deck", action: "space.present" },
          { title: "Restore deck from the trash", action: "space.restore" },
          ...sites.commands(),
          { title: "Images in this Space", action: "space.images" },
          ...agents.commands(),
        );
      } else if (view === "present") {
        entries.push(
          { title: "Next slide", action: "space.next" },
          { title: "Previous slide", action: "space.previous" },
          { title: "See the slide's image", action: "space.images" },
          { title: "Leave the presenter", action: "space.leave" },
        );
      } else if (view === "images") {
        entries.push(
          { title: "See image", action: "space.activate" },
          { title: "Generate an image", action: "space.new" },
          { title: "Add an image from a file", action: "space.import" },
          { title: "Move image to the trash", action: "space.delete" },
          { title: "Restore image from the trash", action: "space.restore" },
          { title: "Delete image for good", action: "space.deleteForGood" },
        );
      } else if (view === "history") {
        entries.push(
          { title: "Read version", action: "space.activate" },
          { title: "Restore version", action: "space.restore" },
        );
      } else if (view === "version") {
        entries.push(
          { title: "Restore this version", action: "space.restore" },
          { title: "Copy block", action: "space.copyBlock" },
        );
      } else if (view === "image") {
        entries.push({ title: "Leave the image", action: "space.back" });
      } else if (view === "search" || view === "links") {
        // Results are only read: Enter opens a page, the rest ask again.
        entries.push(
          { title: "Open the selected page", action: "space.activate" },
          { title: "Search Space", action: "space.search" },
          ...(view === "links" ? [{ title: "Refresh links", action: "space.links" }] : []),
          { title: "Dead links in Space", action: "space.deadLinks" },
        );
      } else {
        entries.push(
          { title: "Add a block", action: "space.new" },
          {
            title: "Ask for a chart, or ask again for the selected one",
            action: "space.visualize",
          },
          { title: "Edit block", action: "space.edit" },
          {
            title: "Block menu",
            keywords: "level alert language table",
            action: "space.blockMenu",
          },
          { title: "Indent list item", action: "space.indent" },
          { title: "Outdent list item", action: "space.outdent" },
          { title: "Copy block", keywords: "code", action: "space.copyBlock" },
          { title: "Move block", action: "space.move" },
          { title: "Delete block", action: "space.delete" },
          { title: "Tick / untick, resolve / reopen", action: "space.tick" },
          { title: "Comment on the block", action: "space.comment" },
          { title: "Link a subpage", action: "space.link" },
          { title: "This page's update", action: "space.update" },
          { title: "Copy page as Markdown", action: "space.export" },
          {
            title: "Make an ordinary page of this one in a Space",
            keywords: "copy duplicate",
            action: "space.copyPage",
          },
          { title: "Make a deck from page", action: "space.deckFromPage" },
          { title: "Restore page from the trash", action: "space.restore" },
          { title: "Show page history", action: "space.history" },
          { title: "Search Space", action: "space.search" },
          { title: "Page links & backlinks", action: "space.links" },
          { title: "Dead links in Space", action: "space.deadLinks" },
          ...sites.commands(),
          { title: "Images in this Space", action: "space.images" },
        );
        entries.push(...agents.commands());
      }
      const shown = fileInView();
      if (shown?.file)
        entries.push({ title: `Show the ${shown.on}'s file`, action: "space.files" });
      return entries;
    },
    spaceFileKind: (projectId, path) => {
      const online = machines.of(projectId).machine?.online ?? true;
      if (online && !spaceFiles.has(projectId)) refreshSpaceFiles(projectId);
      return spaceFiles.get(projectId)?.get(path) ?? null;
    },
    refreshSpaceFiles,
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
      await diagrams.settled();
      await codeColours.settled();
    },
    dispose: () => {
      stopDiagrams();
      stopCodeColours();
      presence.follow(null, () => ({ client, spaceId: "", pageId: "" }));
      unsubscribeSpaces?.();
      unsubscribeSpaces = null;
      clearHighlight();
      pendingReveal = null;
      closeHistory();
      closeSearch();
      closeLinks();
      stopSpace();
    },
  };
}
