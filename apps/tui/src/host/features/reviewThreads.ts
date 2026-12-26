import type {
  PullRequestDetail,
  PullRequestListEntry,
  PullRequestOverviewThread,
  PullRequestReviewThread,
} from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import { sigil } from "../../linkNames.ts";
import type { FeatureKit } from "./kit.ts";

type Thread = PullRequestReviewThread | PullRequestOverviewThread;

/** Where a thread sits: on a line, on a whole file (or an image), or on the pull request itself. */
const placeOf = ({ path, line }: Thread) =>
  path === null ? "On the overview" : `${printable(path)}${line === null ? "" : `:${line}`}`;

/** Every remark read, in order, for the space under the list. */
const conversationOf = ({ comments, commentCount }: Thread) => {
  const more = (commentCount ?? 0) - comments.length;
  return [
    ...comments.map(
      ({ author, body }) => `${printable(author?.login ?? "someone")}: ${printable(body)}`,
    ),
    ...(more > 0 ? [`${more} more on the host.`] : []),
  ].join("\n");
};

/** Whether this host's review threads can be read and acted on here at all. */
export const hasReviewThreads = ({ capabilities }: PullRequestDetail) =>
  capabilities.review?.resolve === true || capabilities.review?.reply === true;

/**
 * A pull request's review threads: those on it as a whole first, then those on its files. The
 * chosen one can be resolved, opened again or answered, as far as the host and this viewer
 * allow. The list is read again after each, so it shows what the host holds.
 */
export function reviewThreadsMenu(
  kit: FeatureKit,
  entry: PullRequestListEntry,
  detail: PullRequestDetail,
  reasonText: (error: unknown) => string,
) {
  const { client } = kit;
  const name = `${sigil(entry.url)}${entry.number}`;
  const ref = {
    projectId: entry.projectId,
    host: entry.host,
    repository: entry.repository,
    number: entry.number,
  };
  const { review } = detail.capabilities;
  const mayResolve = review.resolve && detail.viewerPermissions.resolve;
  const mayReply = review.reply && detail.viewerPermissions.comment;

  const change = (thread: Thread, sent: Promise<void>, done: string) => {
    kit.status("Asking the host…", "busy");
    void kit.track(
      sent.then(
        () => list(thread.id, done),
        // The host's own words: it says why, and the thread stays as it was.
        (error: unknown) => kit.status(reasonText(error), "error"),
      ),
    );
  };

  const reply = (thread: Thread) =>
    kit.ask({
      label: `reply · ${placeOf(thread)}`,
      placeholder: "What to answer",
      onSubmit: (body) => {
        if (body === "") return;
        change(
          thread,
          client.replyToThread({ ...ref, threadId: thread.id, body }),
          `Replied on ${name}.`,
        );
      },
    });

  const open = (thread: Thread) => {
    const conversation = conversationOf(thread);
    const options = [
      ...(mayResolve
        ? [
            thread.isResolved
              ? { label: "Unresolve", description: "It is open again.", value: "resolve" }
              : { label: "Resolve", description: "It is settled.", value: "resolve" },
          ]
        : []),
      ...(mayReply
        ? [{ label: "Reply…", description: "Answer in the thread.", value: "reply" }]
        : []),
    ].map((option) => ({ ...option, detail: conversation }));
    if (options.length === 0) {
      kit.status(`You may read the threads of ${name}, not change them.`, "info");
      return;
    }
    kit.menu({
      title: `${name} · ${placeOf(thread)}`,
      options,
      onChoose: (value) => {
        if (value === "reply") return reply(thread);
        const resolved = !thread.isResolved;
        change(
          thread,
          client.setThreadResolution({ ...ref, threadId: thread.id, resolved }),
          resolved ? `Resolved a thread of ${name}.` : `Opened a thread of ${name} again.`,
        );
      },
    });
  };

  /** `asked` is the thread the last change was about, under the cursor again. */
  const list = (asked?: string, told?: string) => {
    kit.status("Reading the review threads…", "busy");
    void kit.track(
      client.pullRequestActivity(ref).then(
        ({ overviewThreads, reviewThreads }) => {
          const threads: Thread[] = [...(overviewThreads ?? []), ...reviewThreads];
          if (threads.length === 0) {
            kit.status(`${name} has no review threads.`, "info");
            return;
          }
          const unresolved = threads.filter((thread) => !thread.isResolved).length;
          const count = `${unresolved} of ${threads.length} unresolved`;
          kit.status(told ?? `Review threads of ${name}: ${count}.`, told ? "success" : "info");
          kit.menu({
            title: `${name} review threads · ${count}`,
            searchable: true,
            index: Math.max(
              0,
              threads.findIndex((thread) => thread.id === asked),
            ),
            options: threads.map((thread) => ({
              label: placeOf(thread),
              description: [
                thread.isResolved ? "resolved" : "open",
                thread.isOutdated ? "outdated" : "",
                printable(thread.comments[0]?.body.split("\n")[0] ?? ""),
              ]
                .filter(Boolean)
                .join(" · "),
              value: thread.id,
              detail: conversationOf(thread),
            })),
            noMatchText: "No thread matches that.",
            onChoose: (id) => {
              const thread = threads.find((candidate) => candidate.id === id);
              if (thread) open(thread);
            },
          });
        },
        (error: unknown) =>
          kit.status(`The review threads could not be read: ${reasonText(error)}`, "error"),
      ),
    );
  };

  list();
}
