import type { AssistantCitation, ThreadId } from "@hal-c2/contracts";

import {
  citationOf,
  renderedReply,
  replyParts,
  splitCitations,
  writtenOut,
} from "../../citation.ts";
import { pathLine } from "../../controlCharacters.ts";
import { enteredCheckouts } from "../../enteredCheckouts.ts";
import { clip, oneLine, plainLines } from "../../format.ts";
import { withoutFileLinks } from "../../fileMentions.ts";
import { drawnMessageText } from "../../orchestrationV2Adapter.ts";
import { parseThreadLink, type ThreadLink } from "../../threadLinks.ts";
import { IMAGES_COPIED, onlyImages } from "../copiedImages.ts";
import { threadKey } from "../sidebarState.ts";
import { isImageFile } from "../fileImage.ts";
import { linkedFile, type FileLink } from "../styledText.ts";
import type { Selection } from "../../sidebar.logic.ts";
import { shellSummary } from "../../store.ts";
import { mayShow, NOT_SHOWN } from "../hiddenThreads.ts";
import type { TuiConnectionState, TuiPageState } from "../host.ts";
import { createCommitLinks } from "./commits.ts";
import { payloadField, type Feature, type FeatureKit } from "./kit.ts";
import { openMergeRequestChanges } from "./mergeRequestChanges.ts";

/** A Markdown link's destination, else a path with an extension standing on its own, and its line. */
const FILE_MENTION =
  /(?:(!)\[[^[\]\n]*)?\]\((?:<([^<>\n]*)>|((?:[^()\s]|\([^()\s]*\))+))(?:\s+"[^"\n]*")?\)|(?<![\w/.:-])((?:\.{1,2}\/)?[\w@.-]+(?:\/[\w@.-]+)*\.[A-Za-z0-9]+)(?::(\d+)|(?![\w/]))/g;

/** The files a message links to, and the paths it writes out, in order. */
const mentions = (text: string) =>
  [...text.matchAll(FILE_MENTION)].flatMap(([, image, angled, url, path, line]) => {
    if (path === undefined) {
      const file = linkedFile({ image, angled, url });
      return file ? [{ ...file, linked: true }] : [];
    }
    const at = line === undefined ? null : Number(line);
    return [{ path: path.replace(/^\.\//, ""), line: at, linked: false }];
  });

/** The file locations a message names, in order, each once: links, and paths with a line. */
export function fileReferences(text: string): FileLink[] {
  const named = mentions(text).filter((file) => file.linked || file.line !== null);
  return [
    ...new Map(named.map(({ path, line }) => [`${path}:${line ?? ""}`, { path, line }])).values(),
  ];
}

/**
 * The relative paths a message names, in order, each once. Words that only look like
 * paths come along too; the MC's list of a project's Space files sifts them.
 */
export const filePaths = (text: string): string[] => [
  ...new Set(
    mentions(text)
      .map((file) => file.path)
      .filter((path) => !/^(?:\.\.\/|[~/\\]|[A-Za-z]:)/.test(path)),
  ),
];

const ARCHIVED = "That thread is archived: open it from the archive.";
const LOOKING = "Looking for the thread…";
/** How long an MC has to say whether it has the thread a link names. */
const LOOK_MS = 10_000;

/**
 * What the user takes out of the conversation: a message's text to the
 * clipboard, a link (copied, since a terminal client cannot open a browser on
 * the user's machine), a thread link (opened here) and a file location, opened
 * in their editor.
 */
export function createConversationFeature(kit: FeatureKit): Feature {
  const messages = () => kit.store.getState().detail?.messages ?? [];
  /** What names files, the newest first: a question the agent waits on, then the messages. */
  const texts = () => {
    const { question } = kit.state.get("userInput") as { question?: string };
    const asked = { text: question ?? "", createdAt: new Date(kit.nowMs()).toISOString() };
    return [asked, ...messages().toReversed()];
  };

  /** What copying gives: the user's own words as they wrote them, a reply as the agent did. */
  const copied = (message: ReturnType<typeof messages>[number]) => {
    const text = drawnMessageText(message);
    return message.role === "user" ? withoutFileLinks(writtenOut(text)).text : text;
  };

  const imagesOf = (message: ReturnType<typeof messages>[number]) =>
    onlyImages(message, copied(message));

  const copyMessage = () => {
    const threadId = kit.store.getState().detail?.id;
    const recent = messages()
      .filter((message) => copied(message).trim() !== "" || imagesOf(message).length > 0)
      .toReversed();
    if (recent.length === 0) {
      kit.status("No message to copy.", "info");
      return;
    }
    kit.menu({
      title: "copy message",
      searchable: true,
      options: recent.map((message) => ({
        label: clip(
          copied(message).trim().split("\n")[0] ||
            imagesOf(message)
              .map(({ name }) => pathLine(name))
              .join(", "),
          120,
        ),
        description: message.role === "user" ? "you" : "agent",
        value: message.id as string,
      })),
      onChoose: (id) => {
        const message = messages().find((candidate) => candidate.id === id);
        if (!message) return;
        const images = imagesOf(message);
        const done =
          images.length > 0 ? kit.copyImages(threadId!, images) : kit.copy(copied(message));
        kit.status(
          done
            ? images.length > 0
              ? IMAGES_COPIED
              : "Message copied."
            : "This terminal has no clipboard access.",
          done ? "success" : "warning",
        );
      },
    });
  };

  /** A sentence of an agent reply, chosen to quote in the next message. */
  const citeReply = () => {
    const replies = messages()
      .filter(
        (message) =>
          message.role === "assistant" && replyParts(renderedReply(message.text)).length > 0,
      )
      .toReversed();
    const detail = kit.store.getState().detail;
    if (!detail || replies.length === 0) {
      kit.status("No reply to quote.", "info");
      return;
    }
    kit.menu({
      title: "quote from reply",
      searchable: true,
      options: replies.map((message) => ({
        label: clip(message.text.trim().split("\n")[0]!, 120),
        value: message.id as string,
      })),
      onChoose: (id) => {
        const reply = replies.find((candidate) => candidate.id === id);
        if (!reply) return;
        const rendered = renderedReply(reply.text);
        const parts = replyParts(rendered);
        kit.menu({
          title: "quote",
          searchable: true,
          options: parts.map((part, at) => ({
            label: clip(part.text, 120),
            value: String(at),
          })),
          onChoose: (at) => {
            const part = parts[Number(at)];
            if (!part) return;
            void kit.track(
              kit.client
                .getServerConfig()
                .then(
                  (config) => config.environment?.environmentId,
                  () => undefined,
                )
                .then((environmentId) => {
                  // The lookup takes a moment: a quote of this thread's reply does not belong
                  // in the prompt of the thread the user has moved to since.
                  if (kit.store.getState().detail?.id !== detail.id) {
                    kit.status("The quote was dropped: the thread changed.", "warning");
                    return;
                  }
                  const added = kit.addCitation(
                    citationOf(
                      {
                        environmentId: environmentId ?? "local",
                        threadId: detail.id as string,
                        messageId: reply.id as string,
                      },
                      rendered,
                      part,
                    ),
                  );
                  if (added)
                    kit.status("Quote added to the prompt. Click it to comment.", "success");
                  else kit.status("Open a thread to quote a reply in its prompt.", "warning");
                }),
            );
          },
        });
      },
    });
  };

  /** The comment on a quote in the prompt: empty clears it. */
  const commentOnCitation = (id: string) => {
    const held = kit.citations().find((entry) => entry.id === id);
    if (!held) return;
    kit.ask({
      label: "comment",
      placeholder: "What about this quote?",
      value: held.citation.comment ?? "",
      onSubmit: (comment) => kit.commentCitation(id, comment),
    });
  };

  /**
   * Opens the thread a link names wherever it lives now: the list is the whole
   * cluster's, and a thread that moved is listed under its new machine only
   * (clusterClient.ts), so its id is all a link needs. Like the desktop's
   * `located`, the machine the link names is where it lived, not where to look.
   * One that moved to a machine this terminal cannot reach is not listed, but
   * the cluster knows where it went (`movedAway`), and the user is told; one on a
   * machine still loading its list is not listed yet either, and says so. Any other
   * thread the list does not have may be just made, by another client too: its MC is
   * asked, for as long as `LOOK_MS`, and the open thread stays until it is found. With the
   * MC out of reach the link opens at once. A link opens no archived thread; the archive does.
   */
  let look: { readonly from: string; readonly end: () => void } | null = null;
  /** What the user has open: a thread, a project or a new thread's draft. */
  const here = () => {
    const { selection } = kit.store.getState();
    const page = kit.state.get("page") as TuiPageState;
    return `${selection?.kind}:${selection?.id}:${page.kind === "draft" ? page.draftId : ""}`;
  };
  /** The user went elsewhere, or followed another link: no answer moves them now. */
  const stopLooking = () => {
    if (!look) return;
    look.end();
    const { shell, status, projectScopeIds } = kit.store.getState();
    if (status === LOOKING) kit.status(shell ? shellSummary(shell, projectScopeIds) : "");
  };
  const lookForThread = async (link: ThreadLink) => {
    const asking = new AbortController();
    const cancel = kit.after(LOOK_MS, () => asking.abort());
    const mine = {
      from: here(),
      end: () => {
        look = null;
        cancel();
        asking.abort();
      },
    };
    look = mine;
    kit.status(LOOKING, "busy");
    const found = await kit.client
      .findThread(link.threadId as ThreadId, link.environmentId, asking.signal)
      .catch(() => "unanswered" as const);
    if (look !== mine) return;
    if (here() !== mine.from) return stopLooking();
    mine.end();
    if (found === "unanswered")
      return kit.status("No answer about that thread. Open the link again to retry.", "warning");
    if (found === "archived") return kit.status(ARCHIVED, "warning");
    if (found === "missing") return kit.status("Thread no longer available.", "warning");
    kit.dispatch("thread.open", { key: threadKey(link.threadId), unlisted: true });
    kit.status("Thread opened.", "success");
  };

  /**
   * A thread opened while nobody could say where it is: once its MC is back and says there is
   * no such thread, the user is taken back to what they had open, unless they left it already.
   */
  const leaveIfMissing = async (link: ThreadLink, back: Selection | null) => {
    const asking = new AbortController();
    const mine = {
      from: here(),
      end: () => {
        look = null;
        asking.abort();
      },
    };
    look = mine;
    const found = await kit.client
      .findThread(link.threadId as ThreadId, link.environmentId, asking.signal)
      .catch(() => "unanswered" as const);
    if (look !== mine) return;
    mine.end();
    // A draft begun meanwhile is somewhere else too.
    if (found !== "missing" || here() !== mine.from) return;
    kit.store.leaveMissing(back);
    kit.status("Thread no longer available.", "warning");
  };

  const openThreadLink = (url: string): boolean => {
    const link = parseThreadLink(url);
    if (!link) return false;
    const shell = kit.store.getState().shell;
    const listed = shell?.threads.find((row) => row.id === link.threadId);
    const away = shell?.movedAway?.find((row) => row.id === link.threadId)?.movedTo;
    stopLooking();
    if (listed?.archivedAt) kit.status(ARCHIVED, "warning");
    else if (listed) kit.dispatch("thread.open", { key: threadKey(link.threadId) });
    else if (away) {
      // A machine that is connected but has sent no list yet will list it in a moment.
      const loading = shell?.machines?.some(
        (machine) => machine.id === away.environmentId && machine.online,
      );
      kit.status(
        loading
          ? `Thread on another machine: ${away.label} is still loading, try again in a moment.`
          : `Thread on another machine: ${away.label} can't be reached from here.`,
        "warning",
      );
    } else if (!mayShow(shell, link.threadId)) kit.status(NOT_SHOWN, "warning");
    else if ((kit.state.get("connection") as TuiConnectionState).state === "reconnecting") {
      // Nobody can say where it is now: it opens with what is held of it, and loads later.
      const back = kit.store.getState().selection;
      kit.dispatch("thread.open", { key: threadKey(link.threadId), unlisted: true });
      // Not tracked: the answer is as far away as the connection.
      void leaveIfMissing(link, back);
    } else void kit.track(lookForThread(link));
    return true;
  };

  /** The changes of a merge request are elsewhere too: a thread still looked for stays away. */
  const openChangesLink = (url: string): boolean => {
    if (!openMergeRequestChanges(kit, url)) return false;
    stopLooking();
    return true;
  };

  const askForThreadLink = () =>
    kit.ask({
      label: "thread link",
      placeholder: "hal-c2://thread/… or a merge request's changes",
      onSubmit: (text) => {
        kit.dispatch("citation.cancel");
        if (text !== "" && !openThreadLink(text) && !openChangesLink(text))
          kit.status("That is not a thread link.", "warning");
      },
    });

  /** What this client does with a link of the web, after what kept it from opening here. */
  const openElsewhere = (url: string, reason = "") => {
    const said = (text: string) => [reason, text].filter(Boolean).join(" ");
    if (kit.copy(url)) {
      const copied = said("Link copied: open it in your browser.");
      kit.status(copied, reason ? "warning" : "success");
    }
    // No clipboard either: the status line shows the link to copy by hand.
    else kit.status(said(url), reason ? "warning" : "info");
  };
  const commitLinks = createCommitLinks(kit, openElsewhere);

  /** `browser`: asked for there, so a commit is not shown here. */
  const openLink = (url: string, browser: boolean) => {
    // The user is going elsewhere: a quote still waiting for its reply is dropped.
    kit.dispatch("citation.cancel");
    commitLinks.leave();
    if (openThreadLink(url) || openChangesLink(url)) return;
    if (!browser && commitLinks.follow(url)) return stopLooking();
    openElsewhere(url);
  };

  /** The quotes the user's sent messages carry, newest first. */
  const sentQuotes = () =>
    messages()
      .toReversed()
      .filter((message) => message.role === "user")
      .flatMap((message) =>
        splitCitations(message.text).citations.map((citation, index) => ({
          messageId: message.id as string,
          index,
          citation,
        })),
      );

  /** Shows the passage a quote was taken from, in the reply it sits in. */
  const followQuote = (citation: AssistantCitation) => {
    if (kit.store.getState().detail?.id !== citation.threadId) {
      openThreadLink(
        `hal-c2://thread/${encodeURIComponent(citation.environmentId)}/${encodeURIComponent(citation.threadId)}`,
      );
    }
    kit.dispatch("citation.follow", { citation });
  };

  /** A sent quote in full, with the user's comment, and the way to the reply it came from. */
  const showQuote = (citation: AssistantCitation) =>
    kit.menu({
      title: "quote",
      options: [
        {
          label: "Go to the quoted reply",
          value: "go",
          description: "",
          detail: [`“${plainLines(citation.text)}”`, plainLines(citation.comment?.trim() ?? "")]
            .filter(Boolean)
            .join("\n\n"),
        },
      ],
      onChoose: () => followQuote(citation),
    });

  /**
   * Goes to the passage of the quote a row of the conversation names; from the palette, opens
   * one of all of them.
   */
  const openQuote = (messageId: unknown, index: unknown) => {
    const quotes = sentQuotes();
    const clicked = quotes.find((quote) => quote.messageId === messageId && quote.index === index);
    if (clicked) followQuote(clicked.citation);
    else if (quotes.length === 1) showQuote(quotes[0]!.citation);
    else if (quotes.length === 0) kit.status("No quote to open.", "info");
    else
      kit.menu({
        title: "open a quote",
        searchable: true,
        options: quotes.map((quote, at) => ({
          label: clip(oneLine(plainLines(quote.citation.comment || quote.citation.text)), 120),
          value: String(at),
        })),
        onChoose: (at) => {
          const quote = quotes[Number(at)];
          if (quote) showQuote(quote.citation);
        },
      });
  };

  const openReference = () => {
    const activities = kit.store.getState().detail?.activities ?? [];
    const cwd = kit.workspace()?.cwd;
    const entered = cwd ? enteredCheckouts(activities, cwd) : () => [];
    const references = texts().flatMap((message) =>
      fileReferences(message.text).map((reference) => ({
        ...reference,
        // The agent names files as seen from the checkout it entered.
        checkouts: entered(message.createdAt),
      })),
    );
    type Reference = (typeof references)[number];
    const named = (one: Reference, other: Reference) =>
      one.path === other.path && one.line === other.line;
    // The same name cited from two checkouts can be two files.
    const unique = references.filter(
      (reference, index) =>
        references.findIndex(
          (other) => named(other, reference) && other.checkouts[0] === reference.checkouts[0],
        ) === index,
    );
    if (unique.length === 0) {
      kit.status("The conversation names no file location.", "info");
      return;
    }
    kit.menu({
      title: "open in editor",
      searchable: true,
      options: unique.map((reference, at) => ({
        label: reference.line === null ? reference.path : `${reference.path}:${reference.line}`,
        value: String(at),
        ...(unique.some((other) => other !== reference && named(other, reference))
          ? { description: `Cited from ${reference.checkouts[0] ?? cwd}` }
          : {}),
      })),
      onChoose: (at) => {
        const chosen = unique[Number(at)];
        if (!chosen) return;
        const { path, line, checkouts } = chosen;
        // No editor of theirs draws an image: the file viewer does.
        if (isImageFile(path)) kit.dispatch("files.view", { path, line, linked: true });
        else kit.dispatch("file.edit", { path, line, checkouts });
      },
    });
  };

  // Another machine's files open in its own Spaces, which the Space pane does not follow (#860).
  const homeProject = () => {
    const workspace = kit.workspace();
    return workspace?.home ? workspace.projectId : null;
  };

  /** A file the conversation names, opened as a page of a Space (the newest first). */
  const openInSpace = () => {
    const projectId = homeProject();
    const paths = [...new Set(texts().flatMap((message) => filePaths(message.text)))];
    if (projectId === null) {
      kit.status(
        "This thread's project is on another machine: its files are edited as pages there.",
        "info",
      );
    } else if (paths.length === 0) {
      kit.status("The conversation names no file.", "info");
    } else kit.dispatch("space.openProjectFile", { projectId, paths });
  };

  return {
    commands: () => [
      {
        id: "threadLink.open",
        title: "Open a thread link…",
        keywords: "hal-c2 url paste follow go to",
        action: "threadLink.open",
      },
      ...(kit.store.getState().detail
        ? [
            {
              id: "message.copy",
              title: "Copy a message…",
              keywords: "clipboard reply text",
              action: "message.copy",
            },
            {
              id: "reply.cite",
              title: "Quote part of a reply in the prompt…",
              keywords: "cite citation selection comment",
              action: "reply.cite",
            },
            ...(sentQuotes().length === 0
              ? []
              : [
                  {
                    id: "citation.open",
                    title: "Open a quote in the conversation…",
                    keywords: "cite citation source reply follow",
                    action: "citation.open",
                  },
                ]),
            // The quote chips' click targets, for the keyboard: they act on the last chip.
            ...(kit.citations().length === 0
              ? []
              : [
                  {
                    id: "citation.comment",
                    title: "Comment on the last quote…",
                    keywords: "cite citation chip words",
                    action: "citation.comment",
                  },
                  {
                    id: "citation.remove",
                    title: "Remove last quote",
                    keywords: "cite citation chip",
                    action: "composer.citation.remove",
                  },
                ]),
            {
              id: "reference.open",
              title: "Open a file reference in $EDITOR…",
              keywords: "file location line editor",
              action: "reference.open",
            },
            ...(homeProject() === null
              ? []
              : [
                  {
                    id: "reference.space",
                    // A page follows the project's copy of a file, not the worktree's.
                    title: kit.workspace()?.worktree
                      ? "Edit the project's copy of a file the conversation names as a page…"
                      : "Edit a file the conversation names as a page…",
                    keywords: "page link markdown spaces",
                    action: "reference.space",
                  },
                ]),
          ]
        : []),
    ],
    dispatch: (action, payload) => {
      switch (action) {
        case "message.copy":
          copyMessage();
          return true;
        case "reply.cite":
          citeReply();
          return true;
        case "citation.comment": {
          // A palette run has no id: it means the last chip.
          const id = payloadField(payload, "id") ?? kit.citations().at(-1)?.id;
          if (typeof id === "string") commentOnCitation(id);
          return true;
        }
        case "citation.open":
          openQuote(payloadField(payload, "messageId"), payloadField(payload, "index"));
          return true;
        case "reference.open":
          openReference();
          return true;
        case "threadLink.open":
          askForThreadLink();
          return true;
        case "reference.space":
          openInSpace();
          return true;
        case "link.open": {
          const url = payloadField(payload, "url");
          if (typeof url === "string") openLink(url, payloadField(payload, "browser") === true);
          return true;
        }
        default:
          return false;
      }
    },
    sync: () => {
      if (look && here() !== look.from) stopLooking();
      commitLinks.sync();
    },
    dispose: () => {
      look?.end();
      commitLinks.leave();
    },
  };
}
