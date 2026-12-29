import * as Schema from "effect/Schema";

import {
  IsoDateTime,
  NonNegativeInt,
  PositiveInt,
  ProjectId,
  SpaceBlockId,
  SpaceCommentId,
  SpaceDeckId,
  SpaceId,
  SpaceImageId,
  SpacePageId,
  SpaceSlideId,
  ThreadId,
  TrimmedNonEmptyString,
} from "./baseSchemas.ts";
import { ChatAttachment, UploadChatAttachment } from "./chatAttachment.ts";
import { OrchestrationMessageContext } from "./composerContext.ts";
import { ModelSelection } from "./modelSelection.ts";
import { ProviderInteractionMode, RuntimeMode } from "./providerPolicy.ts";
import { ScheduledTaskRunStatus, ScheduledTaskTimedUpsertSchedule } from "./scheduledTask.ts";

/**
 * Spaces hold Pages that people and agents write together, and slide decks. Clients
 * read them from streams, the same subscribe/resume path as projects and threads:
 * `SPACES_STREAM_ID` holds one `space` entity per Space and one `projectSpace` per project
 * whose files were opened as pages (`SpaceProjectSpace`), and `spaceStreamId(id)` holds that
 * Space's `page`, `block`, `comment`, `image`, `site`, `deck`, `slide`, `deckSite`,
 * `pageAgent` and `deckAgent` entities. The RPCs below change them. An image's bytes are never on a stream: fetch them on
 * demand from the address `assets.createUrl` signs for a `space-image`.
 */
export const SPACES_STREAM_ID = "spaces";

export const spaceStreamId = (spaceId: SpaceId) => `space:${spaceId}`;

/**
 * Who wrote something: the user, the agent of a thread, a page's own update, or the
 * project file a page is (what the page took from its file).
 */
export const SpaceAuthor = Schema.Union([
  Schema.Struct({ type: Schema.Literal("user") }),
  Schema.Struct({ type: Schema.Literal("agent"), threadId: ThreadId }),
  Schema.Struct({ type: Schema.Literal("schedule") }),
  Schema.Struct({ type: Schema.Literal("file") }),
]);
export type SpaceAuthor = typeof SpaceAuthor.Type;

export const Space = Schema.Struct({
  id: SpaceId,
  name: TrimmedNonEmptyString,
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type Space = typeof Space.Type;

/**
 * A `projectSpace` entity: the project's own Space, which holds the pages of its files
 * (`space.page.openFile`). It is the project's, not the user's: `space.list` leaves it out,
 * and clients show its pages under the project in the Space sidebar, never as a Space.
 * Its pages are read from `spaceStreamId(id)` like any Space's.
 */
export const SpaceProjectSpace = Schema.Struct({
  id: SpaceId,
  projectId: ProjectId,
  name: TrimmedNonEmptyString,
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceProjectSpace = typeof SpaceProjectSpace.Type;

/**
 * What a page shows of its update: the MC's scheduler keeps it and mirrors it here, so
 * a client changes it through `space.page.schedule.*` and never writes it.
 */
export const SpacePageSchedule = Schema.Struct({
  instruction: TrimmedNonEmptyString,
  cadence: ScheduledTaskTimedUpsertSchedule,
  /** False while the update is paused. */
  enabled: Schema.Boolean,
  /** Null while paused, or while the page is in the trash. */
  nextRunAt: Schema.NullOr(IsoDateTime),
  lastRunAt: Schema.NullOr(IsoDateTime),
  lastRunStatus: ScheduledTaskRunStatus,
  lastRunError: Schema.NullOr(Schema.String),
});
export type SpacePageSchedule = typeof SpacePageSchedule.Type;

/**
 * The project file a page is. The MC that has the project writes the page to the file
 * and takes the file's changes onto the page; clients never touch the file.
 */
export const SpacePageFile = Schema.Struct({
  projectId: ProjectId,
  /** The file's path in the project's own folder, never a thread's worktree. */
  path: TrimmedNonEmptyString,
  /** The SHA-256 of what the page last read or wrote there, in lowercase hex. */
  hash: Schema.String,
  size: NonNegativeInt,
  /** True while the file is gone (deleted, or not on the branch checked out). */
  missing: Schema.Boolean,
  /**
   * True when the page was edited while its file was gone. Should the file come back, it
   * wins over those edits, and `conflictAt` says so. Absent, as on pages opened before
   * it was recorded, means false.
   */
  unwritten: Schema.optional(Schema.Boolean),
  /**
   * When the file last won over an edit on the page, the edit being a version in the
   * page's history; null once an edit reaches the file again.
   */
  conflictAt: Schema.NullOr(IsoDateTime),
});
export type SpacePageFile = typeof SpacePageFile.Type;

/** The project's Markdown file a deck is, its slides the parts between `---` lines. */
export const SpaceDeckFile = Schema.Struct({
  ...SpacePageFile.fields,
  /** What the file has before its first slide and after its last, such as front matter. */
  head: Schema.optional(Schema.String),
  foot: Schema.optional(Schema.String),
});
export type SpaceDeckFile = typeof SpaceDeckFile.Type;

/** The project's image file an image is. The image follows it, and nothing writes it. */
export const SpaceImageFile = Schema.Struct({
  projectId: ProjectId,
  path: TrimmedNonEmptyString,
  /** The SHA-256 of the image as last read, in lowercase hex. */
  hash: Schema.String,
  size: NonNegativeInt,
  /** True while the file is gone; the image shows as it last was. */
  missing: Schema.Boolean,
});
export type SpaceImageFile = typeof SpaceImageFile.Type;

export const SpacePage = Schema.Struct({
  id: SpacePageId,
  spaceId: SpaceId,
  title: TrimmedNonEmptyString,
  parentPageId: Schema.NullOr(SpacePageId),
  /** The thread the page was made from, if any. */
  sourceThreadId: Schema.NullOr(ThreadId),
  /** Set while the page is in the trash. Its subpages are hidden with it. */
  trashedAt: Schema.NullOr(IsoDateTime),
  /** The page's update, if it has one. */
  schedule: Schema.optional(Schema.NullOr(SpacePageSchedule)),
  /** When a run of its update last wrote the page's generated part. */
  writtenAt: Schema.optional(Schema.NullOr(IsoDateTime)),
  /** The project file the page is, if it is one. */
  file: Schema.optional(Schema.NullOr(SpacePageFile)),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpacePage = typeof SpacePage.Type;

/**
 * The kinds of block that can be written by hand. A `raw` block is Markdown a page does
 * not model, kept as its source and shown as written, so a page imported from Markdown
 * exports exactly as it was. A `table`'s text is its Markdown, written by the MC; a
 * `code` block's text is the code; math is code in `math`. Each list item is a block: a
 * `bullet`, a `numbered` item or a `checklist` item. A `divider` has no text. A
 * `footnote`'s text is the note of its `label`. A collapsed section is a `details` block,
 * its text the summary (one line, with no details or summary tags), then the blocks
 * inside it, then a `details_end`, which has no text. Inline formatting is part of a block's text, as written.
 */
export const SpaceWritableBlockKind = Schema.Literals([
  "paragraph",
  "heading",
  "checklist",
  "bullet",
  "numbered",
  "callout",
  "divider",
  "subpage_link",
  "image",
  "table",
  "code",
  "footnote",
  "details",
  "details_end",
  "raw",
]);
export type SpaceWritableBlockKind = typeof SpaceWritableBlockKind.Type;

/**
 * A `generated` block is the marked part of a page that updates itself: at most one on
 * a page, its text is the Markdown of the last run, and only a run writes it. It can be
 * moved, deleted and commented on. A `chart` is only made by `space.block.visualize`.
 */
export const SpaceBlockKind = Schema.Literals([
  ...SpaceWritableBlockKind.literals,
  "chart",
  "generated",
]);
export type SpaceBlockKind = typeof SpaceBlockKind.Type;

/** The limits of a chart, in UTF-8 bytes for text. `HalC2.Space.Chart` enforces them. */
export const SPACE_CHART_LIMITS = {
  labels: 24,
  series: 4,
  titleBytes: 120,
  labelBytes: 40,
  requestBytes: 200,
  sourceBytes: 160,
  value: 1e15,
} as const;

/** Plain text a client shows as it is, and never interprets. */
const SpaceChartText = (maxLength: number) => Schema.String.check(Schema.isMaxLength(maxLength));

/**
 * A chart our own drawing code draws: data only, with no URL, script, QML or formatting.
 * The MC refuses anything else, and clients still treat every field as untrusted text.
 * Values are from zero up, one per label.
 */
export const SpaceChart = Schema.Struct({
  type: Schema.Literals(["bar", "line"]),
  title: SpaceChartText(SPACE_CHART_LIMITS.titleBytes),
  labels: Schema.Array(SpaceChartText(SPACE_CHART_LIMITS.labelBytes)).check(
    Schema.isMaxLength(SPACE_CHART_LIMITS.labels),
  ),
  series: Schema.Array(
    Schema.Struct({
      name: SpaceChartText(SPACE_CHART_LIMITS.labelBytes),
      values: Schema.Array(Schema.Finite).check(Schema.isMaxLength(SPACE_CHART_LIMITS.labels)),
    }),
  ).check(Schema.isMaxLength(SPACE_CHART_LIMITS.series)),
  /** What was asked for, offered again when the user asks again. */
  request: SpaceChartText(SPACE_CHART_LIMITS.requestBytes),
  /** Where the numbers came from, written by the MC and not the model. */
  source: SpaceChartText(SPACE_CHART_LIMITS.sourceBytes),
});
export type SpaceChart = typeof SpaceChart.Type;

export const SpaceHeadingLevel = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 }));

/** How a table's column aligns; null is as the reader likes. */
export const SpaceTableAlign = Schema.NullOr(Schema.Literals(["left", "center", "right"]));
export type SpaceTableAlign = typeof SpaceTableAlign.Type;

/**
 * A table: the header row first in `rows`, every row a cell per column, each cell one
 * line of inline Markdown. `widths` (how wide its Markdown pads each column),
 * `ruleWidths` (how wide its rule row's marks are, when not `widths`) and `tight` (its
 * rule row has no spaces) keep the Markdown as it was written; clients do not show them.
 */
export const SpaceTable = Schema.Struct({
  align: Schema.Array(SpaceTableAlign),
  rows: Schema.Array(Schema.Array(Schema.String)),
  widths: Schema.Array(Schema.Int),
  ruleWidths: Schema.optional(Schema.Array(Schema.Int)),
  tight: Schema.optional(Schema.Boolean),
});
export type SpaceTable = typeof SpaceTable.Type;

/** What `space.block.insert` takes for a table: its cells, and how its columns align. */
export const SpaceTableInput = Schema.Struct({
  rows: Schema.Array(Schema.Array(Schema.String)),
  align: Schema.optional(Schema.Array(SpaceTableAlign)),
});
export type SpaceTableInput = typeof SpaceTableInput.Type;

/** A code block's language: one word, such as `elixir` or `mermaid`. */
export const SpaceCodeLanguage = Schema.String.check(Schema.isPattern(/^\S+$/u));

/** A footnote's label, `[^label]` in text: no spaces or brackets. */
export const SpaceFootnoteLabel = Schema.String.check(Schema.isPattern(/^[^\s[\]]+$/u));

/**
 * The address of an image that is not one of the Space's, as written in Markdown: no
 * spaces, parentheses, angle brackets or backslashes. Nothing fetches it until the user asks.
 */
export const SpaceImageUrl = Schema.String.check(
  Schema.isPattern(/^(?!space-image:)[^\s()<>\\]+$/u),
);

/** How far a list item is nested under the items above it; 0 is not nested. */
export const SpaceListDepth = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

/**
 * The number a `numbered` item that begins a list starts it at. An item that continues a
 * list counts on from the one above it and keeps its start for when it begins one, after
 * the items above it are moved or deleted.
 */
export const SpaceListStart = Schema.Int.check(
  Schema.isBetween({ minimum: 0, maximum: 999_999_999 }),
);

/** The kind of GitHub alert a `callout` is, written `> [!NOTE]` and so on. */
export const SpaceCalloutAlert = Schema.Literals([
  "note",
  "tip",
  "important",
  "warning",
  "caution",
]);
export type SpaceCalloutAlert = typeof SpaceCalloutAlert.Type;

/**
 * A concurrent edit that could not be merged, kept on the block it proposed
 * to change: the refused words beside the words the block kept, who wrote
 * them, and the revisions either side stands on. A person settles it with
 * `space.block.resolveConflict`; the writer is told not to retry.
 */
export const SpaceBlockConflict = Schema.Struct({
  /** The refused words. */
  text: Schema.String,
  /** The words the refused edit was made from; null when it named none. */
  baseText: Schema.NullOr(Schema.String),
  /** The words the block kept. */
  currentText: Schema.String,
  baseRevision: NonNegativeInt,
  currentRevision: NonNegativeInt,
  by: SpaceAuthor,
  /** The refused edit's own summary of itself, when it gave one. */
  summary: Schema.NullOr(Schema.String),
  /** Where the refused edit came from, as its writer named it. */
  origin: Schema.NullOr(Schema.String),
  at: IsoDateTime,
});
export type SpaceBlockConflict = typeof SpaceBlockConflict.Type;

export const SpaceBlock = Schema.Struct({
  id: SpaceBlockId,
  pageId: SpacePageId,
  kind: SpaceBlockKind,
  text: Schema.String,
  /** Ticked; always false for blocks that are not checklist items. */
  checked: Schema.Boolean,
  /** The page a `subpage_link` block points at. */
  linkedPageId: Schema.NullOr(SpacePageId),
  /** A heading's level, 1 to 6 as the number of `#` in Markdown; 2 when left out. */
  level: Schema.optional(SpaceHeadingLevel),
  /**
   * The blank lines above a block imported from Markdown, when they are not the usual
   * one, so its export writes them back. Clients do not show it.
   */
  gap: Schema.optional(Schema.String),
  /** What a `chart` block draws. Its `text` says what it is, for clients that do not draw it. */
  chart: Schema.optional(SpaceChart),
  /** The image an `image` block shows; its `text` is the caption. Only on image blocks. */
  imageId: Schema.optional(SpaceImageId),
  /** The address of an `image` block that is not one of the Space's, in place of `imageId`. */
  url: Schema.optional(SpaceImageUrl),
  /** A `footnote`'s label. */
  label: Schema.optional(SpaceFootnoteLabel),
  /** A `table` block's cells. Its `text` is the table's Markdown. */
  table: Schema.optional(SpaceTable),
  /** A `code` block's language, when it has one. */
  language: Schema.optional(Schema.String),
  /**
   * The fence a `code` block imported from Markdown was written with, when it is not
   * three backticks, and the rest of its line after the language. Clients do not show them.
   */
  fence: Schema.optional(Schema.String),
  info: Schema.optional(Schema.String),
  /** A list item's depth; 0 when left out. */
  depth: Schema.optional(SpaceListDepth),
  /** A `numbered` item's number when it begins a list; 1 when left out. */
  start: Schema.optional(SpaceListStart),
  /**
   * The marker (`*` or `+` for a bullet, `)` for a numbered item, the rule for a divider,
   * such as `***`, `> ` for a quote's blank lines, and a `details` block's opening up to
   * its summary) and indent a block imported from Markdown was written with, when they
   * are not the usual. Clients do not show them.
   */
  marker: Schema.optional(Schema.String),
  indent: Schema.optional(Schema.Int),
  /** A `callout`'s alert, when it is one. */
  alert: Schema.optional(SpaceCalloutAlert),
  /**
   * Sorts the page's blocks: compare as plain strings. A block inserted or moved
   * gets a key between its neighbours', so no other block changes.
   */
  order: Schema.String,
  /**
   * How many edits have changed the block, its creation the first. An edit
   * made from older words names the revision (and words) it started from, so
   * the MC merges it onto these words instead of overwriting them; absent on
   * a block written before revisions, which counts as 0.
   */
  revision: Schema.optional(NonNegativeInt),
  /** Where the last edit came from, as its writer named it (an agent, a client). */
  editOrigin: Schema.optional(Schema.String),
  /** The last edit's short summary of itself, when it gave one. */
  editSummary: Schema.optional(Schema.String),
  /** A concurrent edit that could not be merged, kept for a person to settle. */
  conflict: Schema.optional(Schema.NullOr(SpaceBlockConflict)),
  createdBy: SpaceAuthor,
  updatedBy: SpaceAuthor,
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceBlock = typeof SpaceBlock.Type;

export const SpaceComment = Schema.Struct({
  id: SpaceCommentId,
  pageId: SpacePageId,
  /** The block the comment is on, or null for the page as a whole. */
  blockId: Schema.NullOr(SpaceBlockId),
  author: SpaceAuthor,
  body: TrimmedNonEmptyString,
  /**
   * The comment this one answers, which began the thread; none on that one itself.
   * Resolving or reopening the first comment does the same to its answers.
   */
  replyTo: Schema.optional(SpaceCommentId),
  resolvedAt: Schema.NullOr(IsoDateTime),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceComment = typeof SpaceComment.Type;

export const SpaceDeck = Schema.Struct({
  id: SpaceDeckId,
  spaceId: SpaceId,
  title: TrimmedNonEmptyString,
  /** Set while the deck is in the trash. */
  trashedAt: Schema.NullOr(IsoDateTime),
  /** The project file the deck is, if it is one. */
  file: Schema.optional(Schema.NullOr(SpaceDeckFile)),
  /**
   * Who made the deck, and who last renamed it or deleted a slide of it; its slides name
   * who changed them. None on one from before they were kept.
   */
  createdBy: Schema.optional(SpaceAuthor),
  updatedBy: Schema.optional(SpaceAuthor),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceDeck = typeof SpaceDeck.Type;

export const SpaceSlide = Schema.Struct({
  id: SpaceSlideId,
  deckId: SpaceDeckId,
  /** May be blank: a new slide starts that way. */
  title: Schema.String,
  /** Plain text, its lines apart by line breaks. */
  body: Schema.String,
  /** The Space's image it shows, null or left out for none. It may be in the trash or gone. */
  imageId: Schema.optional(Schema.NullOr(SpaceImageId)),
  /**
   * How a slide of a deck that is a file is written there, where that is not the usual
   * way. The MC's own: a client passes it over.
   */
  form: Schema.optional(Schema.Unknown),
  /** Sorts the deck's slides as `SpaceBlock.order` sorts a page's blocks. */
  order: Schema.String,
  createdBy: Schema.optional(SpaceAuthor),
  updatedBy: Schema.optional(SpaceAuthor),
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceSlide = typeof SpaceSlide.Type;

/**
 * The provider that makes an image, and the image model it is told to use: a `slug` of
 * its `SpaceImageProvider.models`, "auto" (the provider picks) when left out. The agent
 * itself runs on a model for writing text that the MC picks.
 */
const SpaceImageSelection = Schema.Struct({
  instanceId: TrimmedNonEmptyString,
  model: Schema.optional(Schema.String),
});

/**
 * What is known about an image a Space keeps, not its bytes. Any number of blocks may
 * show one image; a block whose image has left says so.
 */
export const SpaceImage = Schema.Struct({
  id: SpaceImageId,
  spaceId: SpaceId,
  name: TrimmedNonEmptyString,
  /** Read from the file's content: image/png, image/jpeg, image/gif or image/webp. */
  mimeType: TrimmedNonEmptyString,
  sizeBytes: Schema.Number,
  width: Schema.Number,
  height: Schema.Number,
  /** What it was generated from; null for an image added from a file. */
  prompt: Schema.NullOr(Schema.String),
  /** The provider and model that made it; null for an image added from a file. */
  generatedBy: Schema.NullOr(SpaceImageSelection),
  /** Set while the image is in the trash. */
  trashedAt: Schema.NullOr(IsoDateTime),
  /** The project file the image is, if it is one. */
  file: Schema.optional(Schema.NullOr(SpaceImageFile)),
  createdBy: SpaceAuthor,
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
});
export type SpaceImage = typeof SpaceImage.Type;

// Spaces

/** Lists the Spaces, making the "Personal" Space first if there are none. */
export const SpaceListInput = Schema.Struct({});
export const SpaceListResult = Schema.Struct({ spaces: Schema.Array(Space) });
export type SpaceListResult = typeof SpaceListResult.Type;

export const SpaceCreateInput = Schema.Struct({ name: TrimmedNonEmptyString });
export type SpaceCreateInput = typeof SpaceCreateInput.Type;

export const SpaceRenameInput = Schema.Struct({ spaceId: SpaceId, name: TrimmedNonEmptyString });
export type SpaceRenameInput = typeof SpaceRenameInput.Type;

/** Deletes a Space that has no pages, decks or images, in the trash or out of it. */
export const SpaceDeleteInput = Schema.Struct({ spaceId: SpaceId });
export type SpaceDeleteInput = typeof SpaceDeleteInput.Type;

export const SpaceResult = Schema.Struct({ space: Space });
export type SpaceResult = typeof SpaceResult.Type;

export const SpaceDeleteResult = Schema.Struct({ spaceId: SpaceId });
export type SpaceDeleteResult = typeof SpaceDeleteResult.Type;

// Pages

export const SpacePageCreateInput = Schema.Struct({
  spaceId: SpaceId,
  title: TrimmedNonEmptyString,
  parentPageId: Schema.optional(Schema.NullOr(SpacePageId)),
});
export type SpacePageCreateInput = typeof SpacePageCreateInput.Type;

export const SpacePageRenameInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  title: TrimmedNonEmptyString,
});
export type SpacePageRenameInput = typeof SpacePageRenameInput.Type;

/** Moves a page under another page, or to the top of the Space with null. Never under itself. */
export const SpacePageMoveInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  parentPageId: Schema.NullOr(SpacePageId),
});
export type SpacePageMoveInput = typeof SpacePageMoveInput.Type;

/**
 * Names one page for `space.page.trash`, `space.page.restore`, `space.page.delete`
 * and `space.page.exportMarkdown`. Restoring a page whose parent is still in the
 * trash, or gone, puts it at the top of the Space. Only a page in the trash can be
 * deleted; its subpages, blocks and comments go with it.
 */
export const SpacePageRef = Schema.Struct({ spaceId: SpaceId, pageId: SpacePageId });
export type SpacePageRef = typeof SpacePageRef.Type;

/** Where a block or slide of a site has its picture from, when it has one. */
const SpaceSitePictureSource = {
  imageId: Schema.optional(SpaceImageId),
  /** An address in the page's own project. */
  url: Schema.optional(Schema.String),
};

/** A block as a published site shows it. A link to another page is only that page's title. */
export const SpaceSiteBlock = Schema.Struct({
  kind: SpaceBlockKind,
  text: Schema.String,
  checked: Schema.optional(Schema.Boolean),
  table: Schema.optional(
    Schema.Struct({ align: SpaceTable.fields.align, rows: SpaceTable.fields.rows }),
  ),
  language: Schema.optional(Schema.String),
  /** A list item's depth, when it is nested, and a `numbered` item's number. */
  depth: Schema.optional(SpaceListDepth),
  number: Schema.optional(Schema.Int),
  alert: Schema.optional(SpaceCalloutAlert),
  label: Schema.optional(SpaceFootnoteLabel),
  ...SpaceSitePictureSource,
});
export type SpaceSiteBlock = typeof SpaceSiteBlock.Type;

/**
 * A picture a site shows, for the blocks and slides naming the same `imageId` or `url`.
 * It is the site's own copy from when it was published, at `<url of the site>/<id>`, so
 * changing or deleting the image does not reach the site.
 */
export const SpaceSitePicture = Schema.Struct({
  id: TrimmedNonEmptyString,
  ...SpaceSitePictureSource,
  mimeType: Schema.String,
  width: Schema.Int,
  height: Schema.Int,
});
export type SpaceSitePicture = typeof SpaceSitePicture.Type;

/**
 * A page published as a site, one per page, in the Space's stream. `id` is the secret in
 * `url`: anyone holding the link reads `snapshot`, the page as it was at `publishedAt`,
 * its `pictures`, left out when it has none, and nothing else. `behind` says the page has
 * changed since. `localOnly` says only the MC's own machine can open `url`.
 */
export const SpaceSite = Schema.Struct({
  id: TrimmedNonEmptyString,
  spaceId: SpaceId,
  pageId: SpacePageId,
  url: TrimmedNonEmptyString,
  localOnly: Schema.Boolean,
  publishedAt: IsoDateTime,
  behind: Schema.Boolean,
  snapshot: Schema.Struct({
    title: TrimmedNonEmptyString,
    blocks: Schema.Array(SpaceSiteBlock),
  }),
  pictures: Schema.optional(Schema.Array(SpaceSitePicture)),
});
export type SpaceSite = typeof SpaceSite.Type;

/** A deck published as a site, as `SpaceSite` is a page: a `deckSite`, one per deck. */
export const SpaceDeckSite = Schema.Struct({
  id: TrimmedNonEmptyString,
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  url: TrimmedNonEmptyString,
  localOnly: Schema.Boolean,
  publishedAt: IsoDateTime,
  behind: Schema.Boolean,
  snapshot: Schema.Struct({
    title: TrimmedNonEmptyString,
    slides: Schema.Array(
      Schema.Struct({
        title: Schema.String,
        body: Schema.String,
        imageId: Schema.optional(SpaceImageId),
      }),
    ),
  }),
  pictures: Schema.optional(Schema.Array(SpaceSitePicture)),
});
export type SpaceDeckSite = typeof SpaceDeckSite.Type;

/**
 * Publishes a live page, or brings its site up to date under the same link. The link is
 * on `baseUrl` when the caller knows an address others reach the MC at, over Tailscale
 * with `tailscale` (which needs `access:write`), else on the address the MC listens on.
 */
export const SpacePagePublishInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  baseUrl: Schema.optional(TrimmedNonEmptyString),
  tailscale: Schema.optional(Schema.Boolean),
});
export type SpacePagePublishInput = typeof SpacePagePublishInput.Type;

export const SpacePagePublishResult = Schema.Struct({ site: SpaceSite });
export type SpacePagePublishResult = typeof SpacePagePublishResult.Type;

/** Takes the page's site down for good: publishing later makes a new link. */
export const SpacePageUnpublishResult = Schema.Struct({ pageId: SpacePageId });
export type SpacePageUnpublishResult = typeof SpacePageUnpublishResult.Type;

export const SpacePageResult = Schema.Struct({ page: SpacePage });
export type SpacePageResult = typeof SpacePageResult.Type;

export const SpacePageDeleteResult = Schema.Struct({
  deletedPageIds: Schema.Array(SpacePageId),
});
export type SpacePageDeleteResult = typeof SpacePageDeleteResult.Type;

export const SpacePageExportMarkdownResult = Schema.Struct({ markdown: Schema.String });
export type SpacePageExportMarkdownResult = typeof SpacePageExportMarkdownResult.Type;

/** A new page from Markdown. Without a title, a leading `# Title` line names it. */
export const SpacePageImportMarkdownInput = Schema.Struct({
  spaceId: SpaceId,
  markdown: Schema.String,
  title: Schema.optional(TrimmedNonEmptyString),
  parentPageId: Schema.optional(Schema.NullOr(SpacePageId)),
});
export type SpacePageImportMarkdownInput = typeof SpacePageImportMarkdownInput.Type;

/**
 * Copies a live page into a Space, its own or another, as an ordinary page: its words and
 * the Space images it shows, not its comments. The copy of a page that is a file is not
 * one, and the file stays as it is.
 */
export const SpacePageCopyInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  toSpaceId: SpaceId,
});
export type SpacePageCopyInput = typeof SpacePageCopyInput.Type;

// Project files as pages, decks and images

/**
 * The page of a project file, made in the project's Space when the file has none, or the
 * page it already is (brought back from the trash and read again). Only files the
 * project's `spaces` section counts as pages open. `relativePath` is in the project's folder.
 */
export const SpacePageOpenFileInput = Schema.Struct({
  projectId: ProjectId,
  relativePath: TrimmedNonEmptyString,
});
export type SpacePageOpenFileInput = typeof SpacePageOpenFileInput.Type;

export const SpacePageOpenFileResult = Schema.Struct({
  /** The project's Space, the page's: a `projectSpace`, never one `space.list` lists. */
  spaceId: SpaceId,
  page: SpacePage,
  created: Schema.Boolean,
});
export type SpacePageOpenFileResult = typeof SpacePageOpenFileResult.Type;

/**
 * `space.files.open`: a project file of any kind, as what the `spaces` section says it is.
 * An older MC does not have it, and opens pages alone (`space.page.openFile`).
 */
export const SpaceFileOpenInput = Schema.Struct({
  projectId: ProjectId,
  relativePath: TrimmedNonEmptyString,
});
export type SpaceFileOpenInput = typeof SpaceFileOpenInput.Type;

/** What the file opened as is under its `kind`: one of `page`, `deck` and `image`. */
export const SpaceFileOpenResult = Schema.Struct({
  /** The project's Space, where it is. */
  spaceId: SpaceId,
  /** `page`, `deck` or `image`; a newer MC may have more. */
  kind: Schema.String,
  created: Schema.Boolean,
  page: Schema.optional(SpacePage),
  deck: Schema.optional(SpaceDeck),
  image: Schema.optional(SpaceImage),
});
export type SpaceFileOpenResult = typeof SpaceFileOpenResult.Type;

/** Which of a project's files are Space content: `space.files.list`, `space.files.scan`. */
export const SpaceFilesProjectInput = Schema.Struct({ projectId: ProjectId });
export type SpaceFilesProjectInput = typeof SpaceFilesProjectInput.Type;

/**
 * The kind of a file in the lists of pages. It stays `page`: a client reads none of an
 * answer with a kind it does not know, so files of other kinds have lists of their own.
 */
export const SpaceFileKind = Schema.Literals(["page"]);
export type SpaceFileKind = typeof SpaceFileKind.Type;

/** A Space file kind the `spaces` section of hal-c2.json can name. */
export const SpaceSectionFileKind = Schema.Literals(["page", "deck", "image"]);
export type SpaceSectionFileKind = typeof SpaceSectionFileKind.Type;

/** One entry of the `spaces` section for pages: a path glob (`*`, `**`, `?`) and its kind. */
export const SpaceFileEntry = Schema.Struct({ path: Schema.String, kind: SpaceFileKind });
export type SpaceFileEntry = typeof SpaceFileEntry.Type;

export const SpaceFilesListResult = Schema.Struct({
  /**
   * Where the entries come from: the project's `spaces` section, the default (every
   * Markdown file a page) when it has none, or a section that does not match the format,
   * which counts no files.
   */
  config: Schema.Literals(["project", "default", "invalid"]),
  files: Schema.Array(
    Schema.Struct({
      relativePath: Schema.String,
      kind: SpaceFileKind,
      page: Schema.NullOr(
        Schema.Struct({ spaceId: SpaceId, pageId: SpacePageId, title: Schema.String }),
      ),
    }),
  ),
  /**
   * The project's pages whose file is gone, apart from `files`, where every row is a file
   * a client may open. Left out by an older MC.
   */
  missing: Schema.optional(
    Schema.Array(
      Schema.Struct({
        relativePath: Schema.String,
        kind: SpaceFileKind,
        page: Schema.Struct({ spaceId: SpaceId, pageId: SpacePageId, title: Schema.String }),
      }),
    ),
  ),
  /**
   * The project's files that are slide decks and images, each with what it opened as, if
   * it was; `missing` when that is still there and its file is gone. `space.files.open`
   * opens the others. Left out by an older MC, which has neither.
   */
  decks: Schema.optional(
    Schema.Array(
      Schema.Struct({
        relativePath: Schema.String,
        missing: Schema.Boolean,
        deck: Schema.NullOr(
          Schema.Struct({ spaceId: SpaceId, deckId: SpaceDeckId, title: Schema.String }),
        ),
      }),
    ),
  ),
  images: Schema.optional(
    Schema.Array(
      Schema.Struct({
        relativePath: Schema.String,
        missing: Schema.Boolean,
        image: Schema.NullOr(
          Schema.Struct({ spaceId: SpaceId, imageId: SpaceImageId, name: Schema.String }),
        ),
      }),
    ),
  ),
  /** The project's Space, where its files are; null before one was opened. */
  spaceId: Schema.NullOr(SpaceId),
});
export type SpaceFilesListResult = typeof SpaceFilesListResult.Type;

export const SpaceFilesScanInput = Schema.Struct({
  projectId: ProjectId,
  /** Write over a `spaces` section someone already wrote. */
  replace: Schema.optional(Schema.Boolean),
});
export type SpaceFilesScanInput = typeof SpaceFilesScanInput.Type;

/**
 * What the scan proposed (`entries`) and did: `written` to hal-c2.json, `current` when
 * the section already says it, `kept` when someone wrote a different one (re-run with
 * `replace`), `empty` when the project has no Markdown and nothing was written.
 */
export const SpaceFilesScanResult = Schema.Struct({
  status: Schema.Literals(["written", "current", "kept", "empty"]),
  entries: Schema.Array(SpaceFileEntry),
  /**
   * The section's own entries for decks and images, which the scan never proposes and
   * leaves above the pages; left out when there are none.
   */
  others: Schema.optional(
    Schema.Array(Schema.Struct({ path: Schema.String, kind: Schema.String })),
  ),
});
export type SpaceFilesScanResult = typeof SpaceFilesScanResult.Type;

/** A new page summarising a thread, written by text generation in the thread's project. */
export const SpacePageCreateFromThreadInput = Schema.Struct({
  spaceId: SpaceId,
  threadId: ThreadId,
  parentPageId: Schema.optional(Schema.NullOr(SpacePageId)),
});
export type SpacePageCreateFromThreadInput = typeof SpacePageCreateFromThreadInput.Type;

// A page's update

/**
 * Gives a live page an instruction and a cadence, or changes them. Each run writes the
 * page's generated part. A paused update stays paused.
 */
export const SpacePageScheduleSetInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  instruction: TrimmedNonEmptyString,
  cadence: ScheduledTaskTimedUpsertSchedule,
});
export type SpacePageScheduleSetInput = typeof SpacePageScheduleSetInput.Type;

/** Pauses or resumes a live page's update. Resuming does not run what was missed. */
export const SpacePageScheduleSetEnabledInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  enabled: Schema.Boolean,
});
export type SpacePageScheduleSetEnabledInput = typeof SpacePageScheduleSetEnabledInput.Type;

// `space.page.schedule.runNow` starts a run and answers at once; the page shows how it
// goes. `space.page.schedule.remove` ends the update and leaves what it last wrote as
// ordinary blocks. Both take a `SpacePageRef`.

// Blocks

/**
 * Where a block goes on its page: after `afterBlockId`, first with null, or last
 * when it is left out.
 */
const AfterBlockId = Schema.optional(Schema.NullOr(SpaceBlockId));

export const SpaceBlockInsertInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  kind: SpaceWritableBlockKind,
  text: Schema.optional(Schema.String),
  checked: Schema.optional(Schema.Boolean),
  /** Required for `subpage_link`, which shows that page's title. */
  linkedPageId: Schema.optional(SpacePageId),
  /** Required for `image`: an image of this Space not in the trash, or else a `url`. */
  imageId: Schema.optional(SpaceImageId),
  /** For `image` in place of `imageId`: an address, never fetched by the MC. */
  url: Schema.optional(SpaceImageUrl),
  /** Required for `footnote`. */
  label: Schema.optional(SpaceFootnoteLabel),
  /** For `heading`: 1 to 6, 2 when left out. */
  level: Schema.optional(SpaceHeadingLevel),
  /** Required for `table`. Its `text` is written from it. */
  table: Schema.optional(SpaceTableInput),
  /** For `code`. */
  language: Schema.optional(SpaceCodeLanguage),
  /** For a list item: 0 when left out. */
  depth: Schema.optional(SpaceListDepth),
  /** For `numbered`: 1 when left out. */
  start: Schema.optional(SpaceListStart),
  /** For `callout`: a plain quote when left out. */
  alert: Schema.optional(SpaceCalloutAlert),
  /** A short summary of the edit, shown beside the block it wrote. */
  summary: Schema.optional(Schema.String),
  /** Where the edit came from, as its writer names it. */
  origin: Schema.optional(Schema.String),
  afterBlockId: AfterBlockId,
});
export type SpaceBlockInsertInput = typeof SpaceBlockInsertInput.Type;

/**
 * Changes what is given in one step, or nothing. A table's `text` is read as a table,
 * kept as written when it is in the table's own form; `level` is a heading's,
 * `language` a code block's (null for none), `depth` a list item's, `start` a numbered
 * item's (null for 1), `alert` a callout's (null for none), `label` a footnote's and
 * `url` an image's that has one. A `details` block's text is one line, and a
 * `details_end` has none.
 */
export const SpaceBlockUpdateInput = Schema.Struct({
  spaceId: SpaceId,
  blockId: SpaceBlockId,
  text: Schema.optional(Schema.String),
  level: Schema.optional(SpaceHeadingLevel),
  language: Schema.optional(Schema.NullOr(SpaceCodeLanguage)),
  depth: Schema.optional(SpaceListDepth),
  start: Schema.optional(Schema.NullOr(SpaceListStart)),
  alert: Schema.optional(Schema.NullOr(SpaceCalloutAlert)),
  label: Schema.optional(SpaceFootnoteLabel),
  url: Schema.optional(SpaceImageUrl),
  /**
   * The block revision this edit was made from, with `baseText` the words it
   * started from. Named, a concurrent edit merges onto the words now there
   * (edits to different words both survive) or is refused as a conflict and
   * kept on the block, never overwriting. Left out, the edit writes as older
   * clients always have, last write wins.
   */
  baseRevision: Schema.optional(NonNegativeInt),
  baseText: Schema.optional(Schema.String),
  /** A short summary of the edit, shown beside the block it wrote. */
  summary: Schema.optional(Schema.String),
  /** Where the edit came from, as its writer names it. */
  origin: Schema.optional(Schema.String),
});
export type SpaceBlockUpdateInput = typeof SpaceBlockUpdateInput.Type;

/**
 * Settles a block's conflict: with `text`, those words are the block's;
 * without, the words it has stay. The conflict is gone either way.
 */
export const SpaceBlockResolveConflictInput = Schema.Struct({
  spaceId: SpaceId,
  blockId: SpaceBlockId,
  text: Schema.optional(Schema.String),
  summary: Schema.optional(Schema.String),
  origin: Schema.optional(Schema.String),
});
export type SpaceBlockResolveConflictInput = typeof SpaceBlockResolveConflictInput.Type;

/**
 * One edit of a table, where it stands. Rows count from the header, row 0, which stays;
 * `insertRow` puts a blank row at `at`, 1 or more. A table keeps one column at least.
 */
export const SpaceTableEdit = Schema.Union([
  Schema.Struct({
    type: Schema.Literal("setCell"),
    row: Schema.Int,
    column: Schema.Int,
    text: Schema.String,
  }),
  Schema.Struct({ type: Schema.Literal("insertRow"), at: Schema.Int }),
  Schema.Struct({ type: Schema.Literal("deleteRow"), row: Schema.Int }),
  Schema.Struct({
    type: Schema.Literal("insertColumn"),
    at: Schema.Int,
    align: Schema.optional(SpaceTableAlign),
  }),
  Schema.Struct({ type: Schema.Literal("deleteColumn"), column: Schema.Int }),
  Schema.Struct({ type: Schema.Literal("setAlign"), column: Schema.Int, align: SpaceTableAlign }),
]);
export type SpaceTableEdit = typeof SpaceTableEdit.Type;

/** Edits a `table` block's cells; its `text` is written again, only the rows it changes. */
export const SpaceBlockEditTableInput = Schema.Struct({
  spaceId: SpaceId,
  blockId: SpaceBlockId,
  edit: SpaceTableEdit,
  /**
   * The block revision the edit's row and column were read from. Named, an edit of a
   * table that changed since is refused as a `conflict`, for its rows and columns may be
   * elsewhere. Left out, it edits the table as it is.
   */
  baseRevision: Schema.optional(NonNegativeInt),
});
export type SpaceBlockEditTableInput = typeof SpaceBlockEditTableInput.Type;

/** Ticks or unticks a checklist item. */
export const SpaceBlockSetCheckedInput = Schema.Struct({
  spaceId: SpaceId,
  blockId: SpaceBlockId,
  checked: Schema.Boolean,
});
export type SpaceBlockSetCheckedInput = typeof SpaceBlockSetCheckedInput.Type;

export const SpaceBlockMoveInput = Schema.Struct({
  spaceId: SpaceId,
  blockId: SpaceBlockId,
  afterBlockId: AfterBlockId,
});
export type SpaceBlockMoveInput = typeof SpaceBlockMoveInput.Type;

/** Deletes a block and the comments on it. */
export const SpaceBlockDeleteInput = Schema.Struct({ spaceId: SpaceId, blockId: SpaceBlockId });
export type SpaceBlockDeleteInput = typeof SpaceBlockDeleteInput.Type;

export const SpaceBlockResult = Schema.Struct({ block: SpaceBlock });
export type SpaceBlockResult = typeof SpaceBlockResult.Type;

export const SpaceBlockDeleteResult = Schema.Struct({ blockId: SpaceBlockId });
export type SpaceBlockDeleteResult = typeof SpaceBlockDeleteResult.Type;

// Comments

/**
 * A `body` that starts with `@agent` also asks an agent to do what it says, as the page's
 * prompt does: it runs like an ask that chose nothing, and answers in the comment's thread.
 * Refused, with no comment written, while another agent works on the page.
 */
export const SpaceCommentAddInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  blockId: Schema.optional(Schema.NullOr(SpaceBlockId)),
  body: TrimmedNonEmptyString,
});
export type SpaceCommentAddInput = typeof SpaceCommentAddInput.Type;

/** Names one comment for `space.comment.resolve` and `space.comment.reopen`. */
export const SpaceCommentRef = Schema.Struct({ spaceId: SpaceId, commentId: SpaceCommentId });
export type SpaceCommentRef = typeof SpaceCommentRef.Type;

export const SpaceCommentResult = Schema.Struct({ comment: SpaceComment });
export type SpaceCommentResult = typeof SpaceCommentResult.Type;

// The agent asked from inside a page

/** An agent's state on its page: `stopping` until the runs it was stopped in have ended. */
export const SpacePageAgentStatus = Schema.Literals([
  "running",
  "stopping",
  "completed",
  "failed",
  "stopped",
]);
export type SpacePageAgentStatus = typeof SpacePageAgentStatus.Type;

// What a page and a deck say of their agent alike. While it waits for the user its status
// stays `running`, and its thread's row carries the question (`pendingRuntimeRequest`).
const spaceAgentFields = {
  /** An ordinary thread, which the page links to. */
  threadId: ThreadId,
  request: Schema.String,
  status: SpacePageAgentStatus,
  /** Why it failed, or why it stopped when the user did not stop it. */
  error: Schema.NullOr(Schema.String),
  startedAt: IsoDateTime,
  endedAt: Schema.NullOr(IsoDateTime),
  /** Which start of its MC took the ask; none on one from before there were tokens. */
  boot: Schema.optional(Schema.NullOr(Schema.String)),
};

/** A `pageAgent` entity, keyed by its page: the agent asked last on that page. */
export const SpacePageAgent = Schema.Struct({
  id: SpacePageId,
  pageId: SpacePageId,
  /** The comment that asked it, whose thread it answers in; none when the page's prompt did. */
  commentId: Schema.optional(SpaceCommentId),
  /** Set when the agent ends: whether page history holds an edit of its thread. */
  edited: Schema.Boolean,
  ...spaceAgentFields,
});
export type SpacePageAgent = typeof SpacePageAgent.Type;

/** A `deckAgent` entity, keyed by its deck: the agent asked last on that deck. */
export const SpaceDeckAgent = Schema.Struct({
  id: SpaceDeckId,
  deckId: SpaceDeckId,
  /** Whether its thread changed the deck, set as it does. */
  edited: Schema.Boolean,
  ...spaceAgentFields,
});
export type SpaceDeckAgent = typeof SpaceDeckAgent.Type;

/**
 * An ask from a page's prompt, which is the timeline's prompt: what it may choose is what a
 * thread's first turn may. Each choice left out is made as for an older client, which sends
 * none: the project `space.page.agentTarget` names and the model a new thread there would use.
 */
const spaceAskFields = {
  /** What the agent should do; a leading `@agent` is not part of it. */
  request: Schema.String,
  /** The project the agent's thread runs in, at its own checkout. */
  projectId: Schema.optional(ProjectId),
  /** The model and its options, such as effort. One whose provider cannot run is refused. */
  modelSelection: Schema.optional(ModelSelection),
  runtimeMode: Schema.optional(RuntimeMode),
  interactionMode: Schema.optional(ProviderInteractionMode),
  /** As a turn's: images inline, or what the MC already holds, such as an uploaded file. */
  attachments: Schema.optional(Schema.Array(Schema.Union([UploadChatAttachment, ChatAttachment]))),
  /** As a turn's message carries them: mentions, skills and the other context records. */
  context: Schema.optional(OrchestrationMessageContext),
};

export const SpacePageAskAgentInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  ...spaceAskFields,
});
export type SpacePageAskAgentInput = typeof SpacePageAskAgentInput.Type;

/** `space.deck.askAgent`: an ask on a slide deck, as `space.page.askAgent` is on a page. */
export const SpaceDeckAskAgentInput = Schema.Struct({
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  ...spaceAskFields,
});
export type SpaceDeckAskAgentInput = typeof SpaceDeckAskAgentInput.Type;

export const SpaceDeckAgentResult = Schema.Struct({ agent: SpaceDeckAgent });
export type SpaceDeckAgentResult = typeof SpaceDeckAgentResult.Type;

/** `space.page.agentTarget`: where an ask that picks no project would run, for the prompt to show. */
export const SpacePageAgentTargetInput = Schema.Struct({});
export type SpacePageAgentTargetInput = typeof SpacePageAgentTargetInput.Type;

export const SpacePageAgentTarget = Schema.Struct({
  /** The project the user last worked in; null when this MC has none to run in. */
  projectId: Schema.NullOr(ProjectId),
});
export type SpacePageAgentTarget = typeof SpacePageAgentTarget.Type;

// The ask a stop or a dismissal means, as the `threadId` of the agent the user saw. Once
// that ask is over the MC refuses and leaves the agent there now alone. Left out, or on an
// older MC, whichever ask is there is meant.
const namedAsk = { threadId: Schema.optional(ThreadId) };

/** Names a page for `space.page.stopAgent` and `space.page.dismissAgent`. */
export const SpacePageAgentRef = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  ...namedAsk,
});
export type SpacePageAgentRef = typeof SpacePageAgentRef.Type;

/** Names a deck for `space.deck.stopAgent` and `space.deck.dismissAgent`. */
export const SpaceDeckAgentRef = Schema.Struct({
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  ...namedAsk,
});
export type SpaceDeckAgentRef = typeof SpaceDeckAgentRef.Type;

export const SpacePageAgentResult = Schema.Struct({ agent: SpacePageAgent });
export type SpacePageAgentResult = typeof SpacePageAgentResult.Type;

export const SpacePageDismissAgentResult = Schema.Struct({ pageId: SpacePageId });
export type SpacePageDismissAgentResult = typeof SpacePageDismissAgentResult.Type;

// A page's history (read on demand; never on the stream)

/**
 * Names a version: the event-log position of its last edit. Any position reads the
 * page as it stood there, so a name stays good when its run of edits grows.
 */
export const SpacePageVersionId = NonNegativeInt;
export type SpacePageVersionId = typeof SpacePageVersionId.Type;

/** For `space.page.history`: from the newest version, or `before` the one given. */
export const SpacePageHistoryInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  before: Schema.optional(SpacePageVersionId),
  /** How many versions to send; the MC caps it. */
  limit: Schema.optional(PositiveInt),
});
export type SpacePageHistoryInput = typeof SpacePageHistoryInput.Type;

/** One author's run of edits on a page. */
export const SpacePageVersion = Schema.Struct({
  version: SpacePageVersionId,
  /** When its last edit was written. */
  at: IsoDateTime,
  author: SpaceAuthor,
  /** The title of the agent's thread, while it still exists. */
  threadTitle: Schema.NullOr(Schema.String),
  /** When the version this one restored was written, if it is a restore. */
  restoredFromAt: Schema.NullOr(IsoDateTime),
});
export type SpacePageVersion = typeof SpacePageVersion.Type;

export const SpacePageHistoryResult = Schema.Struct({
  /** Newest first. */
  versions: Schema.Array(SpacePageVersion),
  /** What to pass as `before` for the next stretch; null at the oldest. */
  nextBefore: Schema.NullOr(SpacePageVersionId),
});
export type SpacePageHistoryResult = typeof SpacePageHistoryResult.Type;

/** Names one version for `space.page.version` and `space.page.restoreVersion`. */
export const SpacePageVersionRef = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  version: SpacePageVersionId,
});
export type SpacePageVersionRef = typeof SpacePageVersionRef.Type;

/** A version's title and blocks, without its comments, which are not versioned. */
export const SpacePageVersionContent = Schema.Struct({
  version: SpacePageVersionId,
  at: IsoDateTime,
  title: Schema.String,
  blocks: Schema.Array(SpaceBlock),
});
export type SpacePageVersionContent = typeof SpacePageVersionContent.Type;

// Search, backlinks and dead links, read from the Space when asked

/** Where a Space search match landed on a page. */
export const SpaceSearchMatchLocation = Schema.Literals(["title", "body", "both"]);
export type SpaceSearchMatchLocation = typeof SpaceSearchMatchLocation.Type;

export const SpaceSearchInput = Schema.Struct({
  spaceId: SpaceId,
  query: Schema.String,
  limit: Schema.optional(PositiveInt),
});
export type SpaceSearchInput = typeof SpaceSearchInput.Type;

export const SpaceSearchHit = Schema.Struct({
  pageId: SpacePageId,
  title: Schema.String,
  snippet: Schema.String,
  matchedIn: SpaceSearchMatchLocation,
  blockId: Schema.NullOr(SpaceBlockId),
});
export type SpaceSearchHit = typeof SpaceSearchHit.Type;

export const SpaceSearchResult = Schema.Struct({
  results: Schema.Array(SpaceSearchHit),
});
export type SpaceSearchResult = typeof SpaceSearchResult.Type;

/** How one Space page links to another. */
export const SpaceLinkKind = Schema.Literals(["subpage_link", "wikilink", "page_link"]);
export type SpaceLinkKind = typeof SpaceLinkKind.Type;

/** Why a link does not resolve to a live page. */
export const SpaceDeadLinkReason = Schema.Literals(["missing", "trashed"]);
export type SpaceDeadLinkReason = typeof SpaceDeadLinkReason.Type;

export const SpaceOutgoingLink = Schema.Struct({
  blockId: SpaceBlockId,
  kind: SpaceLinkKind,
  raw: Schema.String,
  label: Schema.String,
  targetPageId: Schema.NullOr(SpacePageId),
  targetTitle: Schema.NullOr(Schema.String),
  dead: Schema.Boolean,
  reason: Schema.NullOr(SpaceDeadLinkReason),
});
export type SpaceOutgoingLink = typeof SpaceOutgoingLink.Type;

export const SpaceBacklink = Schema.Struct({
  sourcePageId: SpacePageId,
  sourceTitle: Schema.String,
  blockId: SpaceBlockId,
  kind: SpaceLinkKind,
  label: Schema.String,
  snippet: Schema.String,
});
export type SpaceBacklink = typeof SpaceBacklink.Type;

export const SpacePageLinksResult = Schema.Struct({
  pageId: SpacePageId,
  outgoing: Schema.Array(SpaceOutgoingLink),
  backlinks: Schema.Array(SpaceBacklink),
});
export type SpacePageLinksResult = typeof SpacePageLinksResult.Type;

export const SpaceDeadLink = Schema.Struct({
  sourcePageId: SpacePageId,
  sourceTitle: Schema.String,
  blockId: SpaceBlockId,
  kind: SpaceLinkKind,
  raw: Schema.String,
  label: Schema.String,
  targetPageId: Schema.NullOr(SpacePageId),
  targetTitle: Schema.NullOr(Schema.String),
  reason: SpaceDeadLinkReason,
});
export type SpaceDeadLink = typeof SpaceDeadLink.Type;

export const SpaceDeadLinksInput = Schema.Struct({
  spaceId: SpaceId,
});
export type SpaceDeadLinksInput = typeof SpaceDeadLinksInput.Type;

export const SpaceDeadLinksResult = Schema.Struct({
  deadLinks: Schema.Array(SpaceDeadLink),
});
export type SpaceDeadLinksResult = typeof SpaceDeadLinksResult.Type;

// Decks

/** A new deck with one blank slide. */
export const SpaceDeckCreateInput = Schema.Struct({
  spaceId: SpaceId,
  title: TrimmedNonEmptyString,
});
export type SpaceDeckCreateInput = typeof SpaceDeckCreateInput.Type;

/**
 * A new deck copied from a live page, named after it: one slide per heading and what
 * follows it, with anything before the first heading on a slide under the page's title.
 * Later edits of the page do not reach the deck.
 */
export const SpaceDeckCreateFromPageInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
});
export type SpaceDeckCreateFromPageInput = typeof SpaceDeckCreateFromPageInput.Type;

export const SpaceDeckRenameInput = Schema.Struct({
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  title: TrimmedNonEmptyString,
});
export type SpaceDeckRenameInput = typeof SpaceDeckRenameInput.Type;

/**
 * Names one deck for `space.deck.trash`, `space.deck.restore`, `space.deck.delete` and
 * `space.deck.unpublish`. Only a deck in the trash can be deleted; its slides go with it.
 */
export const SpaceDeckRef = Schema.Struct({ spaceId: SpaceId, deckId: SpaceDeckId });
export type SpaceDeckRef = typeof SpaceDeckRef.Type;

/**
 * True when the deck is a project's file that had changed and won over this very edit: the
 * deck reads as the file, what was sent is nowhere in it, and a deck keeps no versions. The
 * result beside it is then what was asked for, not what is there. Left out for every edit
 * that was made, and by an older MC, which does not tell.
 */
const wonOver = { fileWon: Schema.optional(Schema.Boolean) };

/** `fileWon` is an answer to `space.deck.rename` alone. */
export const SpaceDeckResult = Schema.Struct({ deck: SpaceDeck, ...wonOver });
export type SpaceDeckResult = typeof SpaceDeckResult.Type;

export const SpaceDeckDeleteResult = Schema.Struct({ deckId: SpaceDeckId });
export type SpaceDeckDeleteResult = typeof SpaceDeckDeleteResult.Type;

/** Publishes a live deck, or brings its site up to date, as `space.page.publish` does a page. */
export const SpaceDeckPublishInput = Schema.Struct({
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  baseUrl: Schema.optional(TrimmedNonEmptyString),
  tailscale: Schema.optional(Schema.Boolean),
});
export type SpaceDeckPublishInput = typeof SpaceDeckPublishInput.Type;

export const SpaceDeckPublishResult = Schema.Struct({ site: SpaceDeckSite });
export type SpaceDeckPublishResult = typeof SpaceDeckPublishResult.Type;

/** Takes the deck's site down for good: publishing later makes a new link. */
export const SpaceDeckUnpublishResult = Schema.Struct({ deckId: SpaceDeckId });
export type SpaceDeckUnpublishResult = typeof SpaceDeckUnpublishResult.Type;

// Slides

/**
 * Where a slide goes in its deck: after `afterSlideId`, first with null, or last when
 * it is left out.
 */
const AfterSlideId = Schema.optional(Schema.NullOr(SpaceSlideId));

/** The live image of the Space a slide shows, or null for none. */
const SlideImageId = Schema.optional(Schema.NullOr(SpaceImageId));

export const SpaceSlideInsertInput = Schema.Struct({
  spaceId: SpaceId,
  deckId: SpaceDeckId,
  title: Schema.optional(Schema.String),
  body: Schema.optional(Schema.String),
  imageId: SlideImageId,
  afterSlideId: AfterSlideId,
});
export type SpaceSlideInsertInput = typeof SpaceSlideInsertInput.Type;

/** Changes what is given of a slide's title, body and image. */
export const SpaceSlideUpdateInput = Schema.Struct({
  spaceId: SpaceId,
  slideId: SpaceSlideId,
  title: Schema.optional(Schema.String),
  body: Schema.optional(Schema.String),
  imageId: SlideImageId,
});
export type SpaceSlideUpdateInput = typeof SpaceSlideUpdateInput.Type;

export const SpaceSlideMoveInput = Schema.Struct({
  spaceId: SpaceId,
  slideId: SpaceSlideId,
  afterSlideId: AfterSlideId,
});
export type SpaceSlideMoveInput = typeof SpaceSlideMoveInput.Type;

export const SpaceSlideDeleteInput = Schema.Struct({ spaceId: SpaceId, slideId: SpaceSlideId });
export type SpaceSlideDeleteInput = typeof SpaceSlideDeleteInput.Type;

export const SpaceSlideResult = Schema.Struct({ slide: SpaceSlide, ...wonOver });
export type SpaceSlideResult = typeof SpaceSlideResult.Type;

export const SpaceSlideDeleteResult = Schema.Struct({ slideId: SpaceSlideId, ...wonOver });
export type SpaceSlideDeleteResult = typeof SpaceSlideDeleteResult.Type;

// Images

/**
 * Keeps an upload as an image, if its content is a PNG, JPEG, GIF or WebP. Upload with
 * `attachments.createUploadUrl` first; the upload is used up whatever the answer.
 */
export const SpaceImageAddInput = Schema.Struct({
  spaceId: SpaceId,
  attachmentId: TrimmedNonEmptyString,
  name: TrimmedNonEmptyString,
});
export type SpaceImageAddInput = typeof SpaceImageAddInput.Type;

/**
 * An image from a prompt, made by the coding agent of `modelSelection`, or of the
 * selection `space.image.providers` names when it is left out. Takes as long as the
 * agent does, up to 5 minutes.
 */
export const SpaceImageGenerateInput = Schema.Struct({
  spaceId: SpaceId,
  prompt: TrimmedNonEmptyString,
  modelSelection: Schema.optional(SpaceImageSelection),
});
export type SpaceImageGenerateInput = typeof SpaceImageGenerateInput.Type;

/**
 * Names one image for `space.image.trash`, `space.image.restore` and
 * `space.image.delete`. Only an image in the trash can be deleted; its file goes with it.
 */
export const SpaceImageRef = Schema.Struct({ spaceId: SpaceId, imageId: SpaceImageId });
export type SpaceImageRef = typeof SpaceImageRef.Type;

export const SpaceImageResult = Schema.Struct({ image: SpaceImage });
export type SpaceImageResult = typeof SpaceImageResult.Type;

export const SpaceImageDeleteResult = Schema.Struct({ imageId: SpaceImageId });
export type SpaceImageDeleteResult = typeof SpaceImageDeleteResult.Type;

/**
 * An image model a provider's image tool can be told to use. "auto" leaves the choice to
 * the provider, and is the only one Codex has: its tool cannot be told which to use.
 */
export const SpaceImageModel = Schema.Struct({
  slug: TrimmedNonEmptyString,
  name: TrimmedNonEmptyString,
  description: Schema.NullOr(Schema.String),
});
export type SpaceImageModel = typeof SpaceImageModel.Type;

/** A provider whose agent can make an image; those that cannot are not offered. */
export const SpaceImageProvider = Schema.Struct({
  instanceId: TrimmedNonEmptyString,
  driver: TrimmedNonEmptyString,
  status: Schema.Literals(["ready", "unavailable"]),
  /** Why it cannot make an image now; null when it can. */
  message: Schema.NullOr(Schema.String),
  models: Schema.Array(SpaceImageModel),
});
export type SpaceImageProvider = typeof SpaceImageProvider.Type;

/** The providers that can make an image, and the selection used when the user does not choose. */
export const SpaceImageProvidersResult = Schema.Struct({
  providers: Schema.Array(SpaceImageProvider),
  selection: Schema.NullOr(SpaceImageSelection),
});
export type SpaceImageProvidersResult = typeof SpaceImageProvidersResult.Type;

// Errors

/** A Space request the MC refused: something missing, a page in the trash, a move into itself. */
export class SpaceError extends Schema.TaggedError<SpaceError>()("SpaceError", {
  message: Schema.String,
  reason: Schema.Literals([
    "invalid",
    "notFound",
    "trashed",
    "notEmpty",
    "cycle",
    /** Also: a page's file could not be read or written, so the edit was not made. */
    "unavailable",
    /** The project's `spaces` section does not count the file. */
    "notSpaceFile",
    /** What a page that is a file cannot have: a chart, an update of its own. */
    "fileBacked",
    /** A concurrent edit that cannot merge; its words stay on the block to settle. */
    "conflict",
  ]),
}) {}

/**
 * A chart from `request` ("weekly turns"), drawn from what the MC counts or what the page
 * says, or refused. A new block goes where `afterBlockId` says; with `blockId` the chart
 * in that block is replaced where it is, and stays as it was if this fails.
 */
export const SpaceBlockVisualizeInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  request: Schema.String.check(Schema.isMaxLength(SPACE_CHART_LIMITS.requestBytes)),
  blockId: Schema.optional(SpaceBlockId),
  afterBlockId: AfterBlockId,
});
export type SpaceBlockVisualizeInput = typeof SpaceBlockVisualizeInput.Type;

/**
 * No chart was drawn: no text generation provider (`unavailable`), it failed or its answer
 * was refused (`failed`), or real data cannot answer the request (`unanswerable`).
 */
export class SpaceChartError extends Schema.TaggedError<SpaceChartError>()("SpaceChartError", {
  message: Schema.String,
  reason: Schema.Literals(["unavailable", "failed", "unanswerable"]),
}) {}

/** A page could not be written from a thread: no text generation provider, or it failed. */
export class SpaceTextGenerationError extends Schema.TaggedError<SpaceTextGenerationError>()(
  "SpaceTextGenerationError",
  {
    message: Schema.String,
    reason: Schema.Literals(["unavailable", "failed"]),
  },
) {}

/**
 * An image could not be generated: this provider cannot, none is available, or the
 * agent failed or left no image.
 */
export class SpaceImageGenerationError extends Schema.TaggedError<SpaceImageGenerationError>()(
  "SpaceImageGenerationError",
  {
    message: Schema.String,
    reason: Schema.Literals(["unsupported", "unavailable", "failed"]),
  },
) {}

// Presence

/**
 * Follows who else has a page open (the `spacePresence` shape). Subscribing is what
 * puts this client on the page; it leaves by unsubscribing or by its connection going.
 * Nothing about it is stored, and it sends only when the viewers of this page change.
 */
export const SpacePresenceSubscribeInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
});
export type SpacePresenceSubscribeInput = typeof SpacePresenceSubscribeInput.Type;

/**
 * Says which block of a page this client has open it is at, and whether the user is typing
 * there; `blockId` null is at none. It holds for this connection's own subscription, so say
 * it again after following the page anew. Typing lapses 6 seconds after it was last said:
 * while the user types, say it again every 3 seconds or so, not for every key. An MC from
 * before this answers `not served by this MC yet`, and a client goes without.
 */
export const SpacePresenceUpdateInput = Schema.Struct({
  spaceId: SpaceId,
  pageId: SpacePageId,
  blockId: Schema.NullOr(SpaceBlockId),
  typing: Schema.optional(Schema.Boolean),
});
export type SpacePresenceUpdateInput = typeof SpacePresenceUpdateInput.Type;

export const SpacePresenceUpdateResult = Schema.Struct({});
export type SpacePresenceUpdateResult = typeof SpacePresenceUpdateResult.Type;

/** A block one of the user's other devices is at, and whether they type there. */
export const SpacePresencePlace = Schema.Struct({
  device: TrimmedNonEmptyString,
  blockId: SpaceBlockId,
  typing: Schema.optional(Schema.Boolean),
});
export type SpacePresencePlace = typeof SpacePresencePlace.Type;

/**
 * Someone else on the page. HAL-C2 has no accounts, so every paired device is the one
 * user: `devices` names the user's other devices on the page, and there is at most one
 * such viewer. `places` says where those of them that said so are; left out when none
 * did, and by an MC from before it. An agent is on the page it last read or wrote while
 * its turn runs.
 */
export const SpacePresenceViewer = Schema.Union([
  Schema.Struct({
    type: Schema.Literal("user"),
    devices: Schema.Array(TrimmedNonEmptyString),
    places: Schema.optional(Schema.Array(SpacePresencePlace)),
  }),
  Schema.Struct({
    type: Schema.Literal("agent"),
    threadId: ThreadId,
    title: TrimmedNonEmptyString,
  }),
]);
export type SpacePresenceViewer = typeof SpacePresenceViewer.Type;

export const SpacePresenceStreamEvent = Schema.Struct({
  viewers: Schema.Array(SpacePresenceViewer),
});
export type SpacePresenceStreamEvent = typeof SpacePresenceStreamEvent.Type;
