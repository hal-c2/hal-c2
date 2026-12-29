import type {
  AssistantCitation,
  ChatAttachment,
  ComposerContextRecord,
  KnownComposerContextRecord,
  OrchestrationMessageContext,
  UploadChatImageAttachment,
} from "@hal-c2/contracts";
import {
  collectComposerContextReferences,
  formatComposerContextReference,
  replaceComposerContextReferences,
} from "@hal-c2/shared/composerContextReferences";

import { formatAssistantCitationLink, onlyCitations } from "../citation.ts";
import type { ComposerImageAttachment } from "../composerAttachments.ts";
import { withFileLinks, withoutFileLinks } from "../fileMentions.ts";
import { promptAfter } from "../rewind.ts";
import { threadReference } from "../threadLinks.ts";

// What a prompt holds before it is sent, and how drafts join, load from a queued message
// and go out again. Pure: `composerState.ts` keeps them per thread.

/** A quoted part of a reply, held on the draft until the message is sent. */
export interface DraftCitation {
  readonly id: string;
  readonly citation: AssistantCitation;
}

/** A file the MC already has: a queued message's, loaded into its edit. */
export interface StoredAttachment {
  readonly attachment: ChatAttachment;
  /** The machine that holds the file, when known: a thread that moved on may have left it. */
  readonly heldBy: string | null;
}

/** A file of this machine on its way to the MC; `uploads.ts` knows how far it is. */
export interface DraftFile {
  readonly id: string;
  readonly name: string;
  readonly mimeType: string;
  readonly path: string;
}

export interface DraftContent {
  readonly text: string;
  readonly images: ReadonlyArray<ComposerImageAttachment>;
  /** Files that are no images: uploaded while the draft holds them, sent by the upload's id. */
  readonly files?: ReadonlyArray<DraftFile>;
  /** Files an earlier message already uploaded: sent by their id, ahead of `images`. */
  readonly stored?: ReadonlyArray<StoredAttachment>;
  /** Files picked with "@": each shows as a chip while its `@path` is still in the text. */
  readonly references?: ReadonlyArray<string>;
  /** Context picked elsewhere (terminal output, a note on a diff line), sent with the reply. */
  readonly contexts?: ReadonlyArray<KnownComposerContextRecord>;
  /** What the text itself links to, sent while its link is still there. */
  readonly linked?: ReadonlyArray<ComposerContextRecord>;
  /** Parts of earlier replies to quote: each goes in the message as a citation link. */
  readonly citations?: ReadonlyArray<DraftCitation>;
}

export interface Draft extends DraftContent {
  /** Set while a queued message is edited in the prompt: sending saves it, in its place. */
  readonly editing?: {
    readonly runId: string;
    readonly messageId: string;
    /** The thread's own draft, back once the edit ends. */
    readonly stashed: DraftContent;
    /** The message as queued, to tell an untouched edit from a changed one. */
    readonly original: DraftContent;
    /** Given to the draft while the edit was open; added when it ends. */
    readonly returned?: DraftContent | undefined;
  };
}

export const EMPTY_DRAFT: Draft = { text: "", images: [] };

export const attachmentCount = (draft: DraftContent) =>
  draft.images.length + (draft.stored?.length ?? 0) + (draft.files?.length ?? 0);

/** Whether there is anything to send. */
export const holdsAnything = (draft: DraftContent) =>
  draft.text.trim().length > 0 ||
  attachmentCount(draft) > 0 ||
  !!draft.contexts?.length ||
  !!draft.citations?.length;

/** The draft apart from the edit it stands in: the open edit as it reads now. */
export const contentOf = ({ editing: _editing, ...content }: Draft): DraftContent => content;

/** Two drafts of one prompt as one, `first` above `second`, with what both carry. */
export function mergeDrafts(first: DraftContent, second: DraftContent): DraftContent {
  const both = <T>(pick: (draft: DraftContent) => ReadonlyArray<T> | undefined) => [
    ...new Set([...(pick(first) ?? []), ...(pick(second) ?? [])]),
  ];
  return {
    text: promptAfter(first.text, second.text),
    images: both((draft) => draft.images),
    files: both((draft) => draft.files),
    stored: both((draft) => draft.stored),
    references: both((draft) => draft.references),
    contexts: both((draft) => draft.contexts),
    linked: both((draft) => draft.linked),
    citations: both((draft) => draft.citations),
  };
}

/** The draft an ended edit leaves: `content`, then what was given to the draft meanwhile. */
export const afterEdit = ({ editing }: Draft, content: DraftContent): Draft =>
  editing?.returned ? mergeDrafts(content, editing.returned) : content;

/** Adds what came from elsewhere to the thread's draft: out of an open edit, until it ends. */
export function giveTo(draft: Draft, given: DraftContent): Draft {
  const { editing } = draft;
  if (!editing) return mergeDrafts(draft, given);
  return {
    ...draft,
    editing: { ...editing, returned: mergeDrafts(editing.returned ?? EMPTY_DRAFT, given) },
  };
}

/** What is left once `sent` went out: everything written or attached while it was sending. */
export function withoutSent(draft: Draft, sent: DraftContent): Draft {
  // An edit opened meanwhile holds another message; what was sent is in the draft under it.
  if (draft.editing) {
    const { editing } = draft;
    return { ...draft, editing: { ...editing, stashed: withoutSent(editing.stashed, sent) } };
  }
  const rest = <T>(now: ReadonlyArray<T> | undefined, gone: ReadonlyArray<T> | undefined) =>
    (now ?? []).filter((entry) => !gone?.includes(entry));
  return {
    ...draft,
    text: draft.text.startsWith(sent.text)
      ? draft.text.slice(sent.text.length).replace(/^\s+/, "")
      : draft.text,
    images: rest(draft.images, sent.images),
    files: rest(draft.files, sent.files),
    stored: rest(draft.stored, sent.stored),
    contexts: rest(draft.contexts, sent.contexts),
    citations: rest(draft.citations, sent.citations),
  };
}

/** Without one attachment (the last when none is named), nor the text's links to it. */
export function withoutAttachment(draft: Draft, id?: string): Draft {
  const gone =
    id ??
    draft.files?.at(-1)?.id ??
    draft.images.at(-1)?.relativePath ??
    (draft.stored?.at(-1)?.attachment.id as string);
  const links = new Set<string>(
    (draft.linked ?? []).flatMap((record) =>
      "attachmentId" in record && record.attachmentId === gone ? [record.contextId as string] : [],
    ),
  );
  return {
    ...draft,
    text:
      links.size === 0
        ? draft.text
        : replaceComposerContextReferences(draft.text, (link) =>
            links.has(link.contextId) ? "" : link.source,
          ),
    images: draft.images.filter((image) => image.relativePath !== gone),
    ...(draft.files ? { files: draft.files.filter((file) => file.id !== gone) } : {}),
    ...(draft.stored
      ? { stored: draft.stored.filter(({ attachment }) => attachment.id !== gone) }
      : {}),
  };
}

/** The threads a draft references that are not on `machine`, whose agent reads only its own. */
export const threadsElsewhere = (draft: DraftContent, machine: string | null) =>
  (draft.contexts ?? []).flatMap((record) =>
    record.kind === "thread" && record.environmentId !== machine ? [record] : [],
  );

export interface DraftMessage {
  readonly text: string;
  readonly attachments: ReadonlyArray<ChatAttachment | UploadChatImageAttachment>;
  readonly context: OrchestrationMessageContext | undefined;
}

/**
 * The draft as the message the MC takes. Each context record is named in the text by its
 * reference link, after what was typed; the record itself (the terminal output, the diff
 * lines and the note) rides on the message. A quoted reply is only a link, which holds all
 * of it (the desktop's way), and so is a picked file. `uploaded` are the draft's files as the MC has them.
 * A thread that is not on `machine`, where the message goes, is only its link too: an MC
 * from before it could read other machines' threads would send the agent on a search.
 */
export function messageOf(
  draft: DraftContent,
  uploaded: ReadonlyArray<ChatAttachment> = [],
  machine?: string | null,
): DraftMessage {
  const typed = withFileLinks(draft.text.trim(), draft.references);
  const elsewhere = machine === undefined ? [] : threadsElsewhere(draft, machine);
  const contexts = (draft.contexts ?? []).filter(
    (record) => !elsewhere.some((away) => away === record),
  );
  const inText = new Set(
    draft.linked?.length ? collectComposerContextReferences(typed).map((l) => l.contextId) : [],
  );
  // One record an id: the MC refuses a message that names one twice.
  const records = [
    ...new Map(
      [...(draft.linked ?? []).filter((record) => inText.has(record.contextId)), ...contexts].map(
        (record) => [record.contextId as string, record],
      ),
    ).values(),
  ];
  return {
    text: [
      typed,
      elsewhere
        .map(({ title, environmentId, threadId }) =>
          threadReference(title, environmentId, threadId),
        )
        .join(" "),
      contexts.map((record) => formatComposerContextReference(record)).join(" "),
      (draft.citations ?? []).map((c) => formatAssistantCitationLink(c.citation)).join(" "),
    ]
      .filter((part) => part.length > 0)
      .join("\n\n"),
    attachments: [
      ...(draft.stored ?? []).map(({ attachment }) => attachment),
      ...draft.images.map((image) => image.upload),
      ...uploaded,
    ],
    context: records.length > 0 ? { version: 1, records } : undefined,
  };
}

const lastParagraph = (text: string) => {
  const at = text.lastIndexOf("\n\n");
  return at < 0
    ? { before: "", last: text }
    : { before: text.slice(0, at), last: text.slice(at + 2) };
};

/**
 * A message as the draft that sends it again (`messageOf` the other way): the quotes and
 * context it ends with are chips once more, and what its sentences link to stays in them.
 */
export function draftOfMessage(
  message: {
    readonly text: string;
    readonly attachments?: ReadonlyArray<ChatAttachment> | undefined;
    readonly context?: OrchestrationMessageContext | undefined;
  },
  heldBy: string | null,
  citationId: () => string,
): DraftContent {
  let text = message.text;
  const records = new Map(
    (message.context?.records ?? []).map((record) => [record.contextId as string, record]),
  );
  const quoted = lastParagraph(text);
  const citations = onlyCitations(quoted.last);
  if (citations) text = quoted.before;
  const linked = lastParagraph(text);
  const links = collectComposerContextReferences(linked.last);
  // A file's link stays in the text: its chip is the attachment's.
  const contexts = links.flatMap((link) => {
    const record = records.get(link.contextId);
    return record && !("payload" in record) && !("attachmentId" in record) ? [record] : [];
  });
  const onlyLinks =
    links.length > 0 &&
    contexts.length === links.length &&
    replaceComposerContextReferences(linked.last, () => "").trim() === "";
  if (onlyLinks) {
    text = linked.before;
    for (const record of contexts) records.delete(record.contextId);
  }
  const typed = withoutFileLinks(text);
  return {
    text: typed.text,
    images: [],
    stored: (message.attachments ?? []).map((attachment) => ({ attachment, heldBy })),
    references: typed.references,
    contexts: onlyLinks ? contexts : [],
    linked: [...records.values()],
    citations: (citations ?? []).map((citation) => ({ id: citationId(), citation })),
  };
}

/** Whether an edit changed the message it opened with, in any of its parts. */
export function editChanges(
  edit: DraftContent,
  original: DraftContent,
): { readonly text: boolean; readonly parts: boolean } {
  const now = messageOf(edit);
  const then = messageOf(original);
  const ids = (message: DraftMessage) =>
    JSON.stringify([
      message.attachments.map((file) => ("id" in file ? file.id : file.dataUrl)),
      (message.context?.records ?? []).map((record) => record.contextId),
    ]);
  return {
    text: now.text !== then.text,
    parts: ids(now) !== ids(then) || !!edit.files?.length,
  };
}
