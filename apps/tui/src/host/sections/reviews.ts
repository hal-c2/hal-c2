import type {
  SectionHost,
  SectionItem,
  SectionPage,
  SettingsSection,
} from "../settingsSections.ts";
import { errorText } from "./shared.ts";

const PLUGIN = "code-review";

/** The states a list shows, in order. */
export const STATUS_ORDER = [
  "running",
  "queued",
  "publishing",
  "waiting",
  "failed",
  "kept",
  "ready",
  "published",
] as const;

interface Comment {
  id: string;
  path: string;
  line: number;
  side?: string;
  severity?: string;
  body: string;
  dismissed?: boolean;
}

export interface Review {
  key: string;
  number: number;
  title: string;
  repository: string;
  author?: string;
  headBranch?: string;
  baseBranch?: string;
  headSha?: string;
  status: string;
  verdict?: string | null;
  version?: number | string | null;
  headline?: string | null;
  untrusted?: string | null;
  approved?: { headSha?: string } | string | null;
  elsewhere?: { status: string; machine: string; away?: boolean } | null;
  limited?: { until?: string; reason?: string } | null;
  error?: string | null;
  publishError?: string | null;
  sandboxed?: boolean;
  url?: string | null;
  summary?: string | null;
  comments?: Comment[];
  general?: string[];
  validation?: {
    blocked?: Array<{ check: string; error: string }>;
    notRun?: Array<{ check: string; reason: string }>;
    ran?: Array<{ command: string; result: string }>;
  } | null;
}

interface Snapshot {
  reviews?: Review[];
  problem?: string | null;
  pausedUntil?: string | null;
  watching?: string[];
}

interface Preview {
  version: number | string | null;
  verdict: string;
  body: string;
  comments: Comment[];
}

const SEVERITY: Record<string, string> = {
  high: "High",
  medium: "Medium",
  low: "Low",
  blocking: "High",
  suggestion: "Medium",
  nit: "Low",
};

/** Every word of the query must match: `#N` the number, a bare number the number or the text. */
export function matchesQuery(review: Review, query: string): boolean {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  const text = [
    review.title,
    review.repository,
    review.author,
    review.headBranch,
    review.baseBranch,
  ]
    .filter(Boolean)
    .join(" ")
    .toLowerCase();
  return words.every((word) => {
    if (/^#\d+$/.test(word)) return String(review.number) === word.slice(1);
    if (/^\d+$/.test(word)) return String(review.number) === word || text.includes(word);
    return text.includes(word);
  });
}

export const approvedHead = (review: Review): string | null =>
  typeof review.approved === "string" ? review.approved : (review.approved?.headSha ?? null);

const BUSY = new Set(["running", "queued", "publishing"]);
const busyNow = (review: Review) => review.status === "running" || review.status === "publishing";

/** A pull request HAL-C2 does not trust is held until the user approves its commit. */
export const gated = (review: Review): boolean =>
  !!review.untrusted &&
  approvedHead(review) !== (review.headSha ?? null) &&
  !BUSY.has(review.status);

const elsewhereText = (review: Review): string | null => {
  const found = review.elsewhere;
  if (!found) return null;
  const verb: Record<string, string> = {
    running: "Reviewing on",
    queued: "Queued on",
    failed: "Failed on",
  };
  return `${verb[found.status] ?? "Reviewed on"} ${found.machine}${found.away ? ", out of reach" : ""}`;
};

const retryLabel = (review: Review): string =>
  review.status === "queued"
    ? "Review now"
    : review.status === "ready"
      ? "Review"
      : review.status === "failed"
        ? "Try again"
        : "Review again";

/**
 * The code-review plugin's Reviews page on one machine (`section.open` with its
 * `environmentId`): the reviews its `reviews` topic lists by state, each one's findings,
 * and what the user can do with it (approve, review, publish after a preview, stop). The
 * page is plain text; links in what the agent wrote are never opened.
 */
export function reviewsSection(host: SectionHost): SettingsSection {
  let environment: string | undefined;
  let machine = "";
  let snapshot: Snapshot | null = null;
  let query = "";
  let open: string | null = null;
  // What the user saw of the open review when they opened it, which an approval is bound to.
  let seen: { headSha: string | undefined; baseBranch: string | undefined } | null = null;
  let detail: Review | null = null;
  let preview: { for: string; value: Preview | null; error: string | null } | null = null;
  let unwatch: (() => void) | null = null;
  let generation = 0;

  const call = (method: string, input: Record<string, unknown>) =>
    host.track(
      host.client.mcCall<unknown>("plugins.call", { id: PLUGIN, method, input }, environment),
    );
  const reviews = () => snapshot?.reviews ?? [];
  const current = (): Review | null => {
    const listed = reviews().find((each) => each.key === open);
    return listed ? { ...detail, ...listed } : null;
  };

  /** Run a call and say what it refused in the MC's words. */
  const act = (method: string, input: Record<string, unknown>, then?: () => void) => {
    const asked = generation;
    void call(method, input).then(
      () => {
        if (asked === generation) then?.();
      },
      (error: unknown) => {
        if (asked === generation) host.status(errorText(error), "error");
      },
    );
  };

  const readDetail = (key: string) => {
    const asked = generation;
    void call("review", { key }).then(
      (result) => {
        if (asked !== generation || open !== key) return;
        detail = result as Review;
        host.refresh();
      },
      (error: unknown) => {
        if (asked === generation) host.status(errorText(error), "error");
      },
    );
  };

  const readPreview = (key: string) => {
    const asked = generation;
    preview = { for: key, value: null, error: null };
    void call("preview", { key }).then(
      (result) => {
        if (asked !== generation || preview?.for !== key) return;
        preview = { for: key, value: result as Preview, error: null };
        host.refresh();
      },
      (error: unknown) => {
        if (asked !== generation || preview?.for !== key) return;
        preview = { for: key, value: null, error: errorText(error) };
        host.refresh();
      },
    );
  };

  const openReview = (review: Review) => {
    open = review.key;
    seen = { headSha: review.headSha, baseBranch: review.baseBranch };
    detail = null;
    preview = null;
    readDetail(review.key);
    host.refresh();
  };

  const title = (text: string) => (machine === "" ? text : `${text} · ${machine}`);

  const listPage = (): SectionPage => {
    const items: SectionItem[] = [{ kind: "heading", text: "Reviews" }];
    if (snapshot === null) {
      items.push({ kind: "note", text: "Reading the reviews…" });
      return { title: title("Reviews"), items };
    }
    if (snapshot.problem) items.push({ kind: "note", text: snapshot.problem, tone: "error" });
    if (snapshot.pausedUntil) {
      const when = new Date(snapshot.pausedUntil).toLocaleString();
      items.push({
        kind: "note",
        text: `Reviews are paused: they start again at ${when}.`,
        tone: "warning",
      });
      items.push({
        kind: "row",
        id: "resume",
        label: "Resume now",
        run: () => act("resume", {}),
      });
    }
    items.push({ kind: "row", id: "look", label: "Look now", run: () => act("refresh", {}) });
    items.push({
      kind: "row",
      id: "start",
      label: "Start a review…",
      run: () => {
        const repositories = snapshot?.watching ?? [];
        host.ask(
          {
            label: "Pull request (owner/name#12" + (repositories.length === 1 ? ", or #12)" : ")"),
            placeholder: repositories.length === 1 ? `${repositories[0]}#12` : "owner/name#12",
          },
          (text) => {
            const found = /^(?:(.+?)#)?#?(\d+)$/.exec(text);
            const repository = found?.[1] || repositories[0];
            if (!found || !repository) {
              host.status("Say which pull request: owner/name#12.", "error");
              return;
            }
            act("start", { repository, number: Number(found[2]) });
          },
        );
      },
    });
    items.push({
      kind: "row",
      id: "search",
      label: "Search",
      value: query === "" ? "all pull requests" : query,
      run: () =>
        host.ask(
          { label: "Search pull requests", value: query, placeholder: "#12, title, branch" },
          (text) => {
            query = text;
            host.refresh();
          },
        ),
    });
    const shown = reviews().filter((review) => matchesQuery(review, query));
    if (shown.length === 0)
      items.push({
        kind: "note",
        text:
          reviews().length === 0
            ? "No reviews yet. Pick repositories to watch in the plugin's settings, or start a review above."
            : `No pull request matches ${query.trim()}.`,
      });
    for (const status of STATUS_ORDER) {
      const group = shown.filter((review) => review.status === status);
      if (group.length === 0) continue;
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: status[0]!.toUpperCase() + status.slice(1) });
      for (const review of group)
        items.push({
          kind: "row",
          id: `review:${review.key}`,
          label: `#${review.number} ${review.title}`,
          value: [review.status, review.verdict ?? "", elsewhereText(review) ?? ""]
            .filter(Boolean)
            .join(" · "),
          tone: review.status === "failed" ? "error" : "text",
          clip: true,
          run: () => openReview(review),
        });
    }
    return { title: title("Reviews"), items };
  };

  const previewPage = (review: Review): SectionPage => {
    const items: SectionItem[] = [];
    const shown = preview?.value;
    if (preview?.error) items.push({ kind: "note", text: preview.error, tone: "error" });
    else if (!shown) items.push({ kind: "note", text: "Reading what will be posted…" });
    else {
      items.push({ kind: "heading", text: `Posted as: ${shown.verdict}` });
      if (shown.body) items.push({ kind: "note", text: shown.body });
      for (const comment of shown.comments)
        items.push({
          kind: "note",
          text: `${comment.path}:${comment.line}  ${comment.body}`,
          indent: 2,
        });
      items.push({ kind: "blank" });
      items.push({
        kind: "row",
        id: "publish",
        label: "Publish",
        tone: "accent",
        run: () => {
          const sent = preview?.value;
          if (!sent) return;
          act("publish", { key: review.key, version: sent.version, verdict: sent.verdict }, () => {
            preview = null;
            host.refresh();
          });
        },
      });
    }
    items.push({
      kind: "row",
      id: "cancel",
      label: "Cancel",
      run: () => {
        preview = null;
        host.select("preview");
        host.refresh();
      },
    });
    return { title: `Publish #${review.number}`, items };
  };

  const detailPage = (review: Review): SectionPage => {
    if (preview) return previewPage(review);
    const items: SectionItem[] = [];
    const by = [review.repository, review.author].filter(Boolean).join(" · ");
    items.push({ kind: "heading", text: `#${review.number} ${review.title}` });
    items.push({
      kind: "note",
      text: `${by}${review.headBranch ? ` · ${review.headBranch} into ${review.baseBranch ?? "?"}` : ""}`,
    });
    items.push({
      kind: "note",
      text: `${review.status[0]!.toUpperCase()}${review.status.slice(1)}${review.verdict ? ` · ${review.verdict}` : ""}`,
    });
    const where = elsewhereText(review);
    if (where) items.push({ kind: "note", text: where, tone: "warning" });
    if (review.sandboxed) items.push({ kind: "note", text: "In a sandbox", tone: "accent" });
    if (review.error) items.push({ kind: "note", text: review.error, tone: "error" });
    if (review.publishError) items.push({ kind: "note", text: review.publishError, tone: "error" });
    if (review.limited?.reason)
      items.push({ kind: "note", text: review.limited.reason, tone: "warning" });

    // An approval is bound to the commit and base the user saw: a push or retarget
    // since they opened the review has to be taken in first.
    const pushed = seen !== null && review.headSha !== seen.headSha;
    const retargeted = seen !== null && review.baseBranch !== seen.baseBranch;
    const gate = gated(review);
    if (gate) {
      items.push({ kind: "blank" });
      items.push({
        kind: "note",
        text: `${review.untrusted} Approve it to review this commit.`,
        tone: "warning",
      });
      if (pushed)
        items.push({
          kind: "note",
          text: `Pushed since you opened it: now at ${review.headSha?.slice(0, 7)}, not ${seen?.headSha?.slice(0, 7)}.`,
          tone: "warning",
        });
      if (retargeted)
        items.push({
          kind: "note",
          text: `Retargeted since you opened it: now into ${review.baseBranch}, not ${seen?.baseBranch}.`,
          tone: "warning",
        });
      items.push({
        kind: "row",
        id: "approve",
        label: pushed
          ? "Show the new commit"
          : retargeted
            ? "Show the new base"
            : "Approve and review",
        tone: "accent",
        run: () => {
          if (pushed || retargeted) {
            seen = { headSha: review.headSha, baseBranch: review.baseBranch };
            host.refresh();
            return;
          }
          act("approve", { key: review.key, headSha: seen?.headSha, baseBranch: seen?.baseBranch });
        },
      });
    }
    if (review.untrusted && approvedHead(review) && !busyNow(review))
      items.push({
        kind: "row",
        id: "unapprove",
        label: "Withdraw approval",
        run: () => act("unapprove", { key: review.key }),
      });
    // A machine out of reach can no longer finish what it was doing: it may be reviewed here.
    const hidden = review.elsewhere ? !review.elsewhere.away : gate || busyNow(review);
    if (!hidden)
      items.push({
        kind: "row",
        id: "retry",
        label: retryLabel(review),
        run: () => act("retry", { key: review.key }),
      });
    if (review.status === "waiting" || review.status === "ready")
      items.push({
        kind: "row",
        id: "preview",
        label: "Preview and publish…",
        run: () => {
          readPreview(review.key);
          host.refresh();
        },
      });
    if (review.url)
      items.push({
        kind: "row",
        id: "copy",
        label: "Copy the pull request's address",
        value: review.url,
        clip: true,
        run: () => host.status(host.copyToClipboard(review.url!) ? "Copied." : "Could not copy."),
      });
    if (review.status === "running" || review.status === "queued")
      items.push({
        kind: "row",
        id: "stop",
        label: review.sandboxed ? "Stop and delete the sandbox" : "Stop",
        run: () => act("stop", { key: review.key }),
      });
    items.push({
      kind: "row",
      id: "discard",
      label: "Discard",
      run: () =>
        host.confirm(`Discard the review of #${review.number}?`, () =>
          act("discard", { key: review.key }, () => {
            open = null;
            host.refresh();
          }),
        ),
    });

    const validation = review.validation;
    if (validation?.blocked?.length) {
      items.push({ kind: "blank" });
      items.push({
        kind: "note",
        text: "The agent could not run these on the MC's machine. Fix them there and review again:",
        tone: "warning",
      });
      for (const each of validation.blocked)
        items.push({ kind: "note", text: `• ${each.check}: ${each.error}`, indent: 2 });
    }
    if (review.summary) {
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "Summary" });
      items.push({ kind: "note", text: review.summary });
    }
    for (const general of review.general ?? []) items.push({ kind: "note", text: general });
    const comments = review.comments ?? [];
    if (comments.length > 0) {
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "Comments" });
    }
    for (const comment of comments) {
      const severity = comment.severity
        ? ` · ${SEVERITY[comment.severity] ?? comment.severity}`
        : "";
      const side = comment.side === "old" ? " (removed)" : "";
      const text = `${comment.path}:${comment.line}${side}${severity}${comment.dismissed ? " · dismissed" : ""}`;
      // A comment is dismissed or kept only while the review waits to be published.
      if (review.status === "waiting")
        items.push({
          kind: "row",
          id: `comment:${comment.id}`,
          label: text,
          value: comment.dismissed ? "Keep" : "Dismiss",
          run: () =>
            act(
              "dismiss",
              { key: review.key, commentId: comment.id, dismissed: !comment.dismissed },
              () => readDetail(review.key),
            ),
        });
      else items.push({ kind: "note", text });
      items.push({ kind: "note", text: comment.body, indent: 2 });
    }
    if (validation?.notRun?.length) {
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "Not run" });
      for (const each of validation.notRun)
        items.push({ kind: "note", text: `${each.check}: ${each.reason}`, indent: 2 });
    }
    if (validation?.ran?.length) {
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "Ran" });
      for (const each of validation.ran)
        items.push({ kind: "note", text: `${each.command}: ${each.result}`, indent: 2 });
    }
    return { title: `#${review.number}`, items };
  };

  const stop = () => {
    generation += 1;
    unwatch?.();
    unwatch = null;
  };

  return {
    id: "reviews",
    open: (payload) => {
      stop();
      const given =
        typeof payload === "object" && payload !== null ? (payload as Record<string, unknown>) : {};
      environment = typeof given.environmentId === "string" ? given.environmentId : undefined;
      machine = typeof given.machine === "string" ? given.machine : "";
      snapshot = null;
      query = "";
      open = null;
      seen = null;
      detail = null;
      preview = null;
      const asked = generation;
      unwatch = host.client.subscribePluginTopic(
        PLUGIN,
        "reviews",
        (value) => {
          if (asked !== generation) return;
          snapshot = (value as Snapshot | null) ?? { reviews: [] };
          // The review changed under a preview: read what will be posted again.
          const now = current();
          if (preview && now && preview.value && now.version !== preview.value.version)
            readPreview(now.key);
          else if (now && now.version !== detail?.version && detail) readDetail(now.key);
          host.refresh();
        },
        environment,
      );
    },
    close: stop,
    back: () => {
      if (preview) {
        preview = null;
        host.select("preview");
        return true;
      }
      if (open) {
        const key = open;
        open = null;
        host.select(`review:${key}`);
        return true;
      }
      return false;
    },
    page: () => {
      const review = open ? current() : null;
      if (open && !review) {
        open = null;
        preview = null;
      }
      return review ? detailPage(review) : listPage();
    },
  };
}
