// The code-review plugin's threads in the terminal: where each review is, shown in the thread
// list's mark and in the header above the conversation. The desktop and the phone draw these
// with the plugin's own parts (plugins/code-review/ui/ReviewRowMark.ljos, ReviewHeader.qml),
// which use Ljós bricks the terminal cannot build, so this follows the plugin's `threads`
// topic itself, in the same words (as plannerThreads.ts does for the planner). Held apart from
// `pluginParts.ts`, which hands it the topic, the plugin's calls and the thread now open.

/** One thread's review as the plugin's `threads` topic has it, by thread id. */
export interface ThreadReview {
  readonly key: string;
  readonly repository?: string;
  readonly number: number;
  readonly title?: string | null;
  readonly url?: string | null;
  readonly headBranch?: string | null;
  readonly baseBranch?: string | null;
  readonly status?: string;
  readonly verdict?: string | null;
  readonly error?: string | null;
  readonly publishError?: string | null;
  readonly sandboxed?: boolean;
  readonly carried?: { readonly from?: string } | null;
}

/** Published under `reviewHeader` while the open thread is a review's. */
export interface TuiReviewHeader {
  readonly title: string;
  /** "Approve", "Request changes" or "Comment"; empty until the agent has a verdict. */
  readonly verdict: string;
  /** The repository, branches, where the review is, and whether it runs in a sandbox. */
  readonly status: string;
  /** The publish action's label; empty unless the review waits to be published. */
  readonly publish: string;
  /** The stop action's label; empty unless the agent is reviewing. */
  readonly stop: string;
  readonly problem: string;
}

export interface ReviewThreadsPort {
  /** Follow a topic of the plugin on this MC; returns how to stop. */
  readonly watch: (topic: string, onValue: (value: unknown) => void) => () => void;
  readonly call: (method: string, input: unknown, done: (error: string | null) => void) => void;
  /** Show what publishing the review `key` would post, for the user to confirm. */
  readonly openPreview: (key: string) => void;
  /** The marks of the rows changed. */
  readonly marksChanged: () => void;
  /** The header is what `header` says now (null for none). */
  readonly headerChanged: (header: TuiReviewHeader | null) => void;
}

const VERDICT: Record<string, string> = {
  approve: "Approve",
  "request-changes": "Request changes",
  comment: "Comment",
};

const verdictText = (review: ThreadReview) => VERDICT[review.verdict ?? ""] ?? "";

/** The row's mark: where the review is, or its verdict once the agent has one. */
export function reviewMark(review: ThreadReview | undefined): string {
  const label = (() => {
    switch (review?.status ?? "") {
      case "queued":
        return "Queued";
      case "running":
        return "Reviewing";
      case "failed":
        return "Failed";
      case "waiting":
      case "publishing":
      case "kept":
      case "published":
        return review?.verdict === "approve"
          ? "Approve"
          : review?.verdict === "request-changes"
            ? "Changes"
            : "Comment";
      default:
        return "Review";
    }
  })();
  return review?.sandboxed === true ? `${label} · sandbox` : label;
}

function statusText(status: string | undefined): string {
  switch (status) {
    case "queued":
      return "Waiting for a free reviewer";
    case "running":
      return "The agent is reviewing";
    case "failed":
      return "Failed";
    case "waiting":
      return "Not published yet";
    case "publishing":
      return "Publishing";
    case "kept":
      return "Kept in HAL-C2";
    case "published":
      return "Published";
    default:
      return "";
  }
}

export function createReviewThreads(port: ReviewThreadsPort) {
  let reviews: Readonly<Record<string, ThreadReview>> = {};
  let open: string | null = null;
  let stopping: string | null = null;
  /** Why the last stop of a review failed, until the review changes. */
  const refusals = new Map<string, string>();
  let published = "null";
  // A disposed follower no longer owns the shared header.
  let disposed = false;

  const review = () => (open === null ? undefined : reviews[open]);

  const header = (): TuiReviewHeader | null => {
    const current = review();
    if (!current) return null;
    const where =
      current.headBranch && current.baseBranch
        ? `${current.headBranch} into ${current.baseBranch}`
        : "";
    const carried = current.carried
      ? `carried over from ${(current.carried.from ?? "").slice(0, 7)}, as the push only rebased it`
      : "";
    const failed = current.status === "failed" ? (current.error ?? "") : "";
    return {
      title: `Review of #${current.number} ${current.title ?? ""}`.trimEnd(),
      verdict: verdictText(current),
      status: [
        current.repository,
        where,
        statusText(current.status),
        current.sandboxed ? "in a sandbox" : "",
        carried,
      ]
        .filter((part) => part && part.length > 0)
        .join(" · "),
      publish:
        current.status === "waiting"
          ? "Publish"
          : current.status === "publishing"
            ? "Publishing…"
            : "",
      stop:
        current.status === "running" && stopping !== current.key
          ? current.sandboxed
            ? "Stop and delete the sandbox"
            : "Stop"
          : "",
      problem: refusals.get(current.key) || current.publishError || failed,
    };
  };

  const publish = () => {
    if (disposed) return;
    const next = header();
    const json = JSON.stringify(next);
    if (json === published) return;
    published = json;
    port.headerChanged(next);
  };

  const stopThreads = port.watch("threads", (value) => {
    const before = review();
    reviews = (value ?? {}) as Record<string, ThreadReview>;
    const now = review();
    // A review that moved on has no old refusal to show.
    if (before && before.status !== now?.status) refusals.delete(before.key);
    port.marksChanged();
    publish();
  });

  return {
    markOf: (threadId: string) => reviewMark(reviews[threadId]),
    /** The thread now open (null for none, or not a review's): its header follows. */
    show: (threadId: string | null) => {
      open = threadId;
      publish();
    },
    /** Show what publishing the open review posts; false when it is not waiting. */
    publish: () => {
      const current = review();
      if (current?.status !== "waiting") return false;
      port.openPreview(current.key);
      return true;
    },
    /** Stop the open review; false when the agent is not reviewing. */
    stop: () => {
      const current = review();
      if (current?.status !== "running") return false;
      if (stopping === current.key) return true;
      const key = current.key;
      stopping = key;
      refusals.delete(key);
      publish();
      port.call("stop", { key }, (error) => {
        if (stopping === key) stopping = null;
        if (error) refusals.set(key, error);
        publish();
      });
      return true;
    },
    canPublish: () => review()?.status === "waiting",
    canStop: () => review()?.status === "running" && stopping !== review()?.key,
    dispose: () => {
      disposed = true;
      stopThreads();
    },
  };
}
