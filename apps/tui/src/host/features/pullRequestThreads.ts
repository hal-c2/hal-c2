import type { PullRequestListEntry, ThreadId, ThreadPullRequestLink } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import { sigil } from "../../linkNames.ts";
import type { PickRequest } from "../composerState.ts";
import { threadKey } from "../sidebarState.ts";
import type { FeatureKit, FeatureWorkspace } from "./kit.ts";
import { linkKey } from "./linkedPullRequests.ts";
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
  const nameOf = (entry: PullRequestListEntry) => `${sigil(entry.url)}${entry.number}`;

  const rowOf = (threadId: string) =>
    kit.store.getState().shell?.threads.find((thread) => thread.id === threadId);

  const linkOf = (threadId: string, entry: PullRequestListEntry) => {
    const { detail } = kit.store.getState();
    const links = (detail?.id === threadId ? detail : rowOf(threadId))?.pullRequests ?? [];
    return links.find(
      (link) => link.source !== "stack-dismissed" && linkKey(link) === linkKey(entry),
    );
  };

  /** The choice to start or end the watch, for the thread open now; none where the MC refuses one. */
  const watchOption = (entry: PullRequestListEntry) => {
    const { selection } = kit.store.getState();
    if (selection?.kind !== "thread") return null;
    const threadId = selection.id as ThreadId;
    const link = linkOf(threadId, entry);
    const watching = link !== undefined && watched(link);
    const row = rowOf(threadId);
    const mayStart =
      row !== undefined &&
      !row.archivedAt &&
      row.settledOverride !== "settled" &&
      row.lineage?.relationshipToParent !== "subagent";
    if (!watching && !mayStart) return null;

    const run = () => {
      const target = {
        host: entry.host,
        repository: entry.repository,
        number: entry.number,
        url: entry.url,
      };
      kit.status(watching ? "Ending the watch…" : "Starting the watch…", "busy");
      void kit.track(
        // It may have been linked, or unlinked, while the menu was open.
        (watching || linkOf(threadId, entry)
          ? kit.client.watchPullRequest(threadId, target, !watching)
          : kit.client.linkPullRequest(threadId, target)
        ).then(
          () =>
            kit.status(
              watching
                ? `No longer watching ${nameOf(entry)}.`
                : `Watching ${nameOf(entry)}: its news wakes this thread.`,
              "success",
            ),
          (error: unknown) => kit.status(printable(reasonText(error)), "error"),
        ),
      );
    };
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
            label: printable(thread.title) || "Untitled thread",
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

  return { watchOption, continueIn };
}
