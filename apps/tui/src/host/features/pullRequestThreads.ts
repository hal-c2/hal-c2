import type { PullRequestListEntry, ThreadId, ThreadPullRequestLink } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import type { PullRequestLinkTarget } from "../../featureClient.ts";
import { sigil } from "../../linkNames.ts";
import { isSideChat, type TuiThreadShell } from "../../orchestrationV2Adapter.ts";
import type { PickRequest } from "../composerState.ts";
import { threadKey } from "../sidebarState.ts";
import type { FeatureKit, FeatureWorkspace } from "./kit.ts";
import { linkKey, type LinkKey } from "./linkedPullRequests.ts";
import { refOf } from "./pullRequestList.ts";

type Option = PickRequest["options"][number];

/** Whether news of the linked pull request still wakes its thread. */
const watched = (link: ThreadPullRequestLink) =>
  link.notify?.length !== 0 && !link.accessRefused && link.heard?.onlyComments !== true;

/**
 * What ties a pull request to threads: watching it from the open one, and going on with it in
 * a thread that works on it or a new one.
 */
export function pullRequestThreads(
  kit: FeatureKit,
  startThreadOn: (workspace: FeatureWorkspace, projectId: string, reference: string) => void,
  reasonText: (error: unknown) => string,
) {
  const nameOf = (entry: Pick<PullRequestLinkTarget, "url" | "number">) =>
    `${sigil(entry.url)}${entry.number}`;

  const rowOf = (threadId: string) =>
    kit.store.getState().shell?.threads.find((thread) => thread.id === threadId);

  /** The pull requests the thread shows: not the layers of a stack the user took off it. */
  const linksOf = (threadId: string) => {
    const { detail } = kit.store.getState();
    const links = (detail?.id === threadId ? detail : rowOf(threadId))?.pullRequests ?? [];
    return links.filter((link) => link.source !== "stack-dismissed");
  };

  const linkOf = (threadId: string, entry: LinkKey) =>
    linksOf(threadId).find((link) => linkKey(link) === linkKey(entry));

  /** Whether news may still wake the thread. */
  const mayWatch = (threadId: string) => {
    const row = rowOf(threadId);
    return (
      row !== undefined &&
      !row.archivedAt &&
      row.settledOverride !== "settled" &&
      row.lineage?.relationshipToParent !== "subagent"
    );
  };

  const targetOf = ({ host, repository, number, url }: PullRequestLinkTarget) => ({
    host,
    repository,
    number,
    url,
  });

  /** Tells the user what a change to a thread's links came to. */
  const report = (change: Promise<void>, busy: string, done: string) => {
    kit.status(busy, "busy");
    void kit.track(
      change.then(
        () => kit.status(done, "success"),
        (error: unknown) => kit.status(printable(reasonText(error)), "error"),
      ),
    );
  };

  const titleOf = (thread: { readonly title: string }) =>
    printable(thread.title).trim() || "Untitled thread";

  /** Threads of the pull request's own machine, the one used last first, to link it to one. */
  const pickThread = (entry: PullRequestListEntry) => {
    const shell = kit.store.getState().shell;
    const projects = new Map(shell?.projects.map((project) => [project.id as string, project]));
    const machine = projects.get(entry.projectId)?.machineId;
    const mayLink = (thread: TuiThreadShell) =>
      !thread.archivedAt &&
      thread.lineage?.relationshipToParent !== "subagent" &&
      !isSideChat(thread);
    kit.menu({
      title: `Link ${nameOf(entry)} to a thread`,
      searchable: true,
      emptyText: "No threads yet.",
      options: (shell?.threads ?? [])
        .filter((row) => mayLink(row) && projects.get(row.projectId)?.machineId === machine)
        .toSorted((a, b) => b.updatedAt.localeCompare(a.updatedAt))
        .map((row) => ({
          label: titleOf(row),
          description: [
            printable(projects.get(row.projectId)?.title ?? ""),
            ...(linkOf(row.id, entry) ? ["linked"] : []),
          ].join(" · "),
          value: row.id,
        })),
      onChoose: (id) => {
        // The list may have changed while the picker was open.
        const row = rowOf(id);
        if (!row || !mayLink(row)) return kit.status("That thread is no longer there.", "warning");
        const done = `${nameOf(entry)} is linked to ${titleOf(row)}.`;
        if (linkOf(id, entry)) return kit.status(done, "info");
        report(kit.client.linkPullRequest(row.id, targetOf(entry)), "Linking…", done);
      },
    });
  };

  /**
   * The choice to link it, or to take the link back. A new thread's draft has nothing to link
   * yet, so there it asks for a thread; an open thread without the link has "Watch for changes".
   */
  const linkOption = (entry: PullRequestListEntry) => {
    if (kit.state.get("newThread")) {
      return {
        label: "Link to this thread",
        description: "This one is not sent yet: choose a thread to link.",
        value: "link",
        run: () => pickThread(entry),
      };
    }
    const { selection } = kit.store.getState();
    if (selection?.kind !== "thread" || !linkOf(selection.id, entry)) return null;
    const threadId = selection.id as ThreadId;
    return {
      label: "Unlink from this thread",
      description: "The thread no longer shows it, and its news wakes nothing.",
      value: "link",
      run: () =>
        report(
          kit.client.unlinkPullRequest(threadId, targetOf(entry)),
          "Unlinking…",
          `${nameOf(entry)} is no longer linked.`,
        ),
    };
  };

  /** The choice to start or end the watch, for the thread open now; none where the MC refuses one. */
  const watchOption = (entry: PullRequestListEntry) => {
    const { selection } = kit.store.getState();
    // Over a new thread's draft the selection is the thread behind it.
    if (selection?.kind !== "thread" || kit.state.get("newThread")) return null;
    const threadId = selection.id as ThreadId;
    const link = linkOf(threadId, entry);
    const watching = link !== undefined && watched(link);
    if (!watching && !mayWatch(threadId)) return null;

    const run = () =>
      report(
        // It may have been linked, or unlinked, while the menu was open.
        watching || linkOf(threadId, entry)
          ? kit.client.watchPullRequest(threadId, targetOf(entry), !watching)
          : kit.client.linkPullRequest(threadId, targetOf(entry)),
        watching ? "Ending the watch…" : "Starting the watch…",
        watching ? `No longer watching ${nameOf(entry)}.` : `Watching ${nameOf(entry)}.`,
      );
    return watching
      ? { label: "Stop watching", description: "Its news wakes this thread.", value: "watch", run }
      : {
          label: "Watch for changes",
          description: "Failed checks, reviews, comments and conflicts wake this thread.",
          value: "watch",
          run,
        };
  };

  const openThread = (id: string) => {
    // A settled thread may be out of the sidebar's page: it is opened all the same.
    kit.dispatch("thread.open", { key: threadKey(id), unlisted: rowOf(id) === undefined });
  };

  /** The threads on it to choose from, settled ones apart; a new one can always be started. */
  const continueIn = (entry: PullRequestListEntry, workspace: FeatureWorkspace) => {
    const name = nameOf(entry);
    kit.status(`Reading the threads on ${name}…`, "busy");
    void kit.track(
      kit.client.linkedThreads(refOf(entry)).then(
        ({ threads }) => {
          const here = threads.filter((thread) => thread.archivedAt === null);
          const live = here.filter((thread) => thread.settled !== true);
          const settled = here.filter((thread) => thread.settled === true);
          const optionOf = (description: string) => (thread: (typeof here)[number]) => ({
            label: titleOf(thread),
            description,
            value: `open:${thread.id}`,
          });
          const NEW: Option = {
            label: "Start a new thread",
            description: `In a worktree of its own, on ${name}.`,
            value: "new",
          };
          const choose = (value: string) => {
            if (value === "new") startThreadOn(workspace, entry.projectId, entry.url);
            else if (value === "settled")
              kit.menu({
                title: `${name} settled threads`,
                options: [...settled.map(optionOf("Settled.")), NEW],
                onChoose: choose,
              });
            else openThread(value.slice("open:".length));
          };
          kit.status(`${name} ${printable(entry.title)}`, "info");
          kit.menu({
            title: `Continue ${name}`,
            options: [
              ...live.map(optionOf("Works on it.")),
              // A lone settled thread is named, never opened without asking.
              ...(live.length === 0 && settled.length === 1
                ? settled.map(optionOf("Settled."))
                : settled.length > 0
                  ? [
                      {
                        label: "Settled threads…",
                        description: `${settled.length} no longer worked on.`,
                        value: "settled",
                      },
                    ]
                  : []),
              NEW,
            ],
            onChoose: choose,
          });
        },
        (error: unknown) =>
          kit.status(
            `The threads on ${name} could not be read: ${printable(reasonText(error))}`,
            "error",
          ),
      ),
    );
  };

  return {
    linkOption,
    watchOption,
    continueIn,
    nameOf,
    titleOf,
    rowOf,
    linksOf,
    linkOf,
    targetOf,
    mayWatch,
    report,
  };
}
export type PullRequestThreads = ReturnType<typeof pullRequestThreads>;
