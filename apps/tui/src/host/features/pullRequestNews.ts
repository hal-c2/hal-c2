import type { ThreadId, ThreadPullRequestLink } from "@hal-c2/contracts";

import type { PullRequestNews } from "../../featureClient.ts";
import type { PickUpdate } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { linkKey } from "./linkedPullRequests.ts";
import type { PullRequestThreads } from "./pullRequestThreads.ts";

type Kind = NonNullable<ThreadPullRequestLink["notify"]>[number];

/** Every kind the MC has (`Wakes.events/0`), and checks that pass each time, which go with checks. */
const KINDS: ReadonlyArray<{
  readonly value: Kind | "passing";
  readonly label: string;
  readonly description: string;
}> = [
  { value: "reviews", label: "Reviews", description: "Someone reviews it." },
  { value: "comments", label: "Comments", description: "Someone else comments." },
  { value: "checks", label: "Checks", description: "They fail, or pass again after failing." },
  {
    value: "passing",
    label: "Checks that pass",
    description: "Each time, not only after failing.",
  },
  { value: "conflicts", label: "Conflicts", description: "It cannot be merged as it is." },
  { value: "merge_queue", label: "Merge queue", description: "It leaves the queue unmerged." },
  { value: "merged", label: "Merged", description: "It is merged." },
  { value: "closed", label: "Closed", description: "It is closed without merging." },
];
const ALL = KINDS.flatMap(({ value }) => (value === "passing" ? [] : [value]));

/** The news that wakes the thread now; none once the MC ended the watch itself. */
export const newsOf = (link: ThreadPullRequestLink): PullRequestNews =>
  link.accessRefused || link.heard?.onlyComments === true
    ? { notify: [], notifyPassing: false }
    : { notify: link.notify ?? ALL, notifyPassing: link.notifyPassing === true };

const wakes = (news: PullRequestNews, value: Kind | "passing") =>
  value === "passing" ? news.notifyPassing : news.notify.includes(value);

/** `news` with one kind on or off. Checks that pass are news only while checks are. */
export function withKind(
  news: PullRequestNews,
  value: Kind | "passing",
  on: boolean,
): PullRequestNews {
  const kinds = new Set(news.notify);
  const kind = value === "passing" ? "checks" : value;
  if (on) kinds.add(kind);
  else if (value !== "passing") kinds.delete(kind);
  return {
    notify: ALL.filter((each) => kinds.has(each)),
    notifyPassing: value === "passing" ? on : news.notifyPassing && kinds.has("checks"),
  };
}

/** The kinds in words, for a row that opens the menu. */
export const newsText = ({ notify }: PullRequestNews): string => {
  if (notify.length === ALL.length) return "All its news wakes this thread.";
  if (notify.length === 0) return "None of its news wakes this thread.";
  const names = KINDS.filter(({ value }) => value !== "passing" && notify.includes(value));
  return `Woken by: ${names.map(({ label }) => label.toLowerCase()).join(", ")}.`;
};

/** The menu of which news of a linked pull request wakes its thread. */
export function pullRequestNews(kit: FeatureKit, threads: PullRequestThreads) {
  /** What the MC took, until the thread's own row brings it: the next choice builds on it. */
  let taken: { readonly on: string; readonly over: string; readonly news: PullRequestNews } | null =
    null;
  let open: { readonly draw: () => void } | null = null;

  const show = (threadId: ThreadId, link: ThreadPullRequestLink, index = 0) => {
    const name = threads.nameOf(link);
    const on = `${threadId}\n${linkKey(link)}`;
    /** As the MC has it now, or null with the pull request no longer linked. */
    const now = () => {
      const held = threads.linkOf(threadId, link);
      if (!held) return null;
      const news = newsOf(held);
      if (taken?.on === on && taken.over === JSON.stringify(news)) return taken.news;
      if (taken?.on === on) taken = null;
      return news;
    };
    let shown = now();
    if (!shown) return kit.status(`${name} is no longer linked.`, "warning");
    const options = (news: PullRequestNews) =>
      KINDS.map(({ value, label, description }) => ({
        label: `${wakes(news, value) ? "[x]" : "[ ]"} ${label}`,
        description,
        value,
      }));
    let update: PickUpdate | null = null;
    const mine = {
      draw: () => {
        const news = now();
        if (!news || JSON.stringify(news) === JSON.stringify(shown)) return;
        shown = news;
        update?.({ options: options(news) });
      },
    };
    update = kit.menu({
      title: `${name} wakes this thread for`,
      verbs: { enter: "turn on or off", escape: "done" },
      index,
      options: options(shown),
      onClose: () => {
        if (open === mine) open = null;
      },
      onChoose: (value) => {
        const at = KINDS.findIndex((each) => each.value === value);
        const kind = KINDS[at]!;
        // The opposite of what was on the screen, over the rest as it is by now.
        const wanted = !wakes(shown!, kind.value);
        const current = now();
        if (!current) return kit.status(`${name} is no longer linked.`, "warning");
        if (wanted && !threads.mayWatch(threadId)) {
          return kit.status("Its news does not wake a thread that is put away.", "warning");
        }
        const news = withKind(current, kind.value, wanted);
        const over = JSON.stringify(newsOf(threads.linkOf(threadId, link)!));
        const resting = kit.mode();
        threads.report(
          kit.client.watchPullRequest(threadId, threads.targetOf(link), news).then(() => {
            taken = { on, over, news };
            // Several are chosen in turn, unless the user has gone on to something else.
            const { selection } = kit.store.getState();
            if (kit.mode() === resting && selection?.id === threadId) show(threadId, link, at);
          }),
          "Changing what wakes this thread…",
          `${name}: ${kind.label.toLowerCase()} ${wanted ? "now wake" : "no longer wake"} this thread.`,
        );
      },
    });
    open = mine;
  };

  return { show, sync: () => open?.draw() };
}
