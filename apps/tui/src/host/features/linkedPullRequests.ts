import type { PullRequestAction, ThreadPullRequestLink } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import { clip } from "../../format.ts";
import { SOURCE_CONTROL_PANEL_WIDTH } from "../../layout.ts";
import { sigil } from "../../linkNames.ts";
import type { FeatureKit } from "./kit.ts";

/** The rows a short panel has room for beside its actions. */
const ROWS = 4;
/** The panel inside its border and padding. */
const ROOM = SOURCE_CONTROL_PANEL_WIDTH - 4;

export interface LinkedPullRequestRow {
  /** What names it to `repo.threadPullRequests` (`linkKey`). */
  readonly key: string;
  readonly name: string;
  readonly state: string;
  readonly tone: "open" | "merged" | "pending" | "other";
  readonly title: string;
  readonly url: string;
}

export interface LinkedPullRequests {
  readonly rows: ReadonlyArray<LinkedPullRequestRow>;
  /** "+2 more", or empty. */
  readonly more: string;
}

const NONE: LinkedPullRequests = { rows: [], more: "" };

const underWay: Partial<Record<PullRequestAction, string>> = {
  merge: "merging…",
  ready: "marking ready…",
  draft: "returning to draft…",
  close: "closing…",
  reopen: "reopening…",
  "update-branch": "updating…",
  "enable-auto-merge": "turning auto-merge on…",
  "disable-auto-merge": "turning auto-merge off…",
};

export type LinkKey = Pick<ThreadPullRequestLink, "host" | "repository" | "number">;
export const linkKey = ({ host, repository, number }: LinkKey) =>
  `${host}/${repository}#${number}`.toLowerCase();

type State = Pick<
  NonNullable<ThreadPullRequestLink["snapshot"]>,
  "state" | "isDraft" | "autoMergeEnabled"
> &
  Partial<Pick<NonNullable<ThreadPullRequestLink["snapshot"]>, "mergeQueue">>;
/** Where a pull request stands, in the words every place that lists one uses. */
export const stateOf = (snapshot: State | null): string => {
  if (snapshot === null) return "";
  if (snapshot.state !== "open") return snapshot.state;
  if (snapshot.isDraft) return "draft";
  if (snapshot.mergeQueue) return "in the merge queue";
  return snapshot.autoMergeEnabled ? "auto-merge on" : "open";
};

const CHECKS = { passing: "checks ✓", failing: "checks ✗", pending: "checks …" } as const;

function rowOf(link: ThreadPullRequestLink, pending: PullRequestAction | undefined) {
  const name = `◰ PR ${sigil(link.url)}${link.number}`;
  const checks = link.snapshot?.state === "open" ? link.snapshot.checksState : null;
  const settled = [stateOf(link.snapshot), checks ? CHECKS[checks] : ""].filter(Boolean).join(" ");
  const state = pending ? (underWay[pending] ?? "working…") : settled;
  const title = printable(link.snapshot?.title ?? "");
  return {
    key: linkKey(link),
    name,
    state,
    tone: pending
      ? "pending"
      : link.snapshot?.state === "merged"
        ? "merged"
        : link.snapshot?.state === "open"
          ? "open"
          : "other",
    title: clip(title, Math.max(0, ROOM - name.length - state.length - 2)),
    url: /^https?:\/\//iu.test(link.url) ? link.url : "",
  } satisfies LinkedPullRequestRow;
}

/**
 * The open thread's linked pull requests for the source-control panel (`Shell.state`'s
 * `pullRequests`). An action under way is kept by the pull request it was started on, so it
 * shows there and nowhere else, whichever thread is open when the host answers.
 */
export function linkedPullRequests(kit: Pick<FeatureKit, "store" | "state" | "hostPluginOff">): {
  readonly sync: () => void;
  /** Marks the action as under way; the returned function ends that. */
  readonly begin: (on: LinkKey, action: PullRequestAction) => () => void;
} {
  /** The actions under way on each pull request, the one started last at the end. */
  const pending = new Map<string, ReadonlyArray<{ readonly action: PullRequestAction }>>();
  let shown = JSON.stringify(NONE);
  kit.state.set("pullRequests", NONE);

  const linked = (): ReadonlyArray<ThreadPullRequestLink> => {
    const { selection, detail, shell } = kit.store.getState();
    if (selection?.kind !== "thread" || kit.hostPluginOff()) return [];
    const open =
      detail?.id === selection.id
        ? detail
        : shell?.threads.find((thread) => thread.id === selection.id);
    // A layer the user took off a stack is kept only so that it stays off.
    return (open?.pullRequests ?? []).filter((link) => link.source !== "stack-dismissed");
  };

  const sync = () => {
    const links = linked();
    const next: LinkedPullRequests =
      links.length === 0
        ? NONE
        : {
            rows: links
              .slice(0, ROWS)
              .map((link) => rowOf(link, pending.get(linkKey(link))?.at(-1)?.action)),
            more: links.length > ROWS ? `+${links.length - ROWS} more` : "",
          };
    const text = JSON.stringify(next);
    if (text === shown) return;
    shown = text;
    kit.state.set("pullRequests", next);
  };

  return {
    sync,
    begin: (on, action) => {
      const key = linkKey(on);
      const mine = { action };
      pending.set(key, [...(pending.get(key) ?? []), mine]);
      sync();
      return () => {
        const others = (pending.get(key) ?? []).filter((each) => each !== mine);
        if (others.length > 0) pending.set(key, others);
        else pending.delete(key);
        sync();
      };
    },
  };
}
