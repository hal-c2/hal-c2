import type { ThreadId, ThreadPullRequestLink } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import { pullRequestAt } from "../../pullRequestAddress.ts";
import type { FeatureKit } from "./kit.ts";
import { linkKey, stateOf } from "./linkedPullRequests.ts";
import { newsOf, newsText, type pullRequestNews } from "./pullRequestNews.ts";
import type { PullRequestThreads } from "./pullRequestThreads.ts";

const LINK = "__link__";

/**
 * The open thread's own pull requests: each with its menu (which news wakes the thread, its
 * address, the way to unlink it), and a way to link another by its address.
 */
export function threadPullRequests(
  kit: FeatureKit,
  threads: PullRequestThreads,
  news: ReturnType<typeof pullRequestNews>,
) {
  /** The thread the user is in; none over a new thread's draft, which has nothing to link to. */
  const here = (): ThreadId | null => {
    const { selection } = kit.store.getState();
    return selection?.kind === "thread" && !kit.state.get("newThread")
      ? (selection.id as ThreadId)
      : null;
  };

  const askAddress = (threadId: ThreadId) =>
    kit.ask({
      label: "pull request",
      placeholder: "its web address",
      onSubmit: (address) => {
        if (address === "") return;
        const target = pullRequestAt(address);
        if (!target) {
          return kit.status("That is not the web address of a pull request.", "warning");
        }
        const row = threads.rowOf(threadId);
        if (!row) return kit.status("That thread is no longer there.", "warning");
        threads.report(
          kit.client.linkPullRequest(threadId, target),
          "Linking…",
          `${threads.nameOf(target)} is linked to ${threads.titleOf(row)}.`,
        );
      },
    });

  const menuOf = (threadId: ThreadId, key: string) => {
    const link = threads.linksOf(threadId).find((each) => linkKey(each) === key);
    if (!link) return kit.status("That pull request is no longer linked.", "warning");
    const name = threads.nameOf(link);
    const waking = newsOf(link);
    kit.menu({
      title: `${name} ${printable(link.snapshot?.title ?? link.repository)}`,
      options: [
        // A merged one has no more news, and a thread that is put away is not woken.
        ...(link.snapshot?.state !== "merged" &&
        (waking.notify.length > 0 || threads.mayWatch(threadId))
          ? [{ label: "What wakes this thread…", description: newsText(waking), value: "news" }]
          : []),
        { label: "Copy its address", description: printable(link.url), value: "copy" },
        {
          label: "Unlink from this thread",
          description: "The thread no longer shows it, and its news wakes nothing.",
          value: "unlink",
        },
      ],
      onChoose: (value) => {
        if (value === "news") return news.show(threadId, link);
        if (value === "copy") {
          return kit.copy(printable(link.url))
            ? kit.status(`${name}'s address is copied.`, "success")
            : kit.status("Clipboard not supported by this terminal.", "warning");
        }
        threads.report(
          kit.client.unlinkPullRequest(threadId, threads.targetOf(link)),
          "Unlinking…",
          `${name} is no longer linked.`,
        );
      },
    });
  };

  const rowOf = (link: ThreadPullRequestLink) => ({
    label: `${threads.nameOf(link)} ${printable(link.snapshot?.title ?? "")}`.trimEnd(),
    description: [
      printable(`${link.host}/${link.repository}`),
      stateOf(link.snapshot) || "not read yet",
    ].join(" · "),
    value: linkKey(link),
  });

  return {
    commands: () =>
      here() === null
        ? []
        : [
            {
              id: "repo.threadPullRequests",
              title: "This thread's pull requests…",
              keywords: "pr linked link address url unlink wake news watch subscribe notify",
              action: "repo.threadPullRequests",
            },
          ],
    /** The list, or the menu of the one `key` names (`linkKey`). */
    open: (key?: string) => {
      const threadId = here();
      if (threadId === null) return kit.status("Open a thread first.", "info");
      if (key !== undefined) return menuOf(threadId, key);
      const links = threads.linksOf(threadId);
      kit.menu({
        title: "This thread's pull requests",
        searchable: links.length > 8,
        options: [
          ...links.map(rowOf),
          {
            label: "Link a pull request…",
            description: "By its web address, from any repository its machine can read.",
            value: LINK,
          },
        ],
        onChoose: (value) => (value === LINK ? askAddress(threadId) : menuOf(threadId, value)),
      });
    },
  };
}
