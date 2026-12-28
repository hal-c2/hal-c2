import type { ProjectId, PullRequestListEntry } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";
import type { PullRequestListing } from "../../featureClient.ts";
import { sigil } from "../../linkNames.ts";
import type { PickRequest } from "../composerState.ts";
import type { FeatureKit, FeatureWorkspace } from "./kit.ts";
import { stateOf } from "./linkedPullRequests.ts";

const OLDER = "__older__";
const AGAIN = "__again__";

/** A pull request is one of a machine (its project's), a host, a repository and a number. */
export const pullRequestKey = (
  entry: Pick<PullRequestListEntry, "projectId" | "host" | "repository" | "number">,
) => `${entry.projectId}\n${entry.host}/${entry.repository}#${entry.number}`.toLowerCase();

export const refOf = ({ projectId, host, repository, number }: PullRequestListEntry) => ({
  projectId,
  host,
  repository,
  number,
});

/** How well `entry` answers a search, best first; null when what the list shows does not. */
function matchOf(entry: PullRequestListEntry, query: string): number | null {
  const typed = query.toLowerCase();
  const title = entry.title.toLowerCase();
  if (String(entry.number) === typed.replace(/^[#!]/u, "")) return 0;
  if (`${sigil(entry.url)}${entry.number}`.includes(typed)) return 1;
  if (typed.split(/\s+/u).every((word) => title.includes(word))) return 2;
  return entry.headBranch.toLowerCase().includes(typed) ? 3 : null;
}

/**
 * What a search lists: the rows that show it (`matchOf`), then those only the host found, by a
 * description this client does not hold. Within each, the order the MC gave.
 */
export function searchedPullRequests(
  entries: ReadonlyArray<PullRequestListEntry>,
  query: string,
  onlyHost: ReadonlySet<string>,
): ReadonlyArray<{ readonly entry: PullRequestListEntry; readonly inDescription: boolean }> {
  if (query === "") return entries.map((entry) => ({ entry, inDescription: false }));
  return entries
    .map((entry) => ({ entry, match: matchOf(entry, query) }))
    .filter(({ entry, match }) => match !== null || onlyHost.has(pullRequestKey(entry)))
    .toSorted((a, b) => (a.match ?? 9) - (b.match ?? 9))
    .map(({ entry, match }) => ({ entry, inDescription: match === null }));
}

/** What the MC could not read, with its own reason and advice. */
const unreadOf = ({ errors, providers }: PullRequestListing) =>
  [
    ...errors.map(({ projectTitle, message }) => [`${projectTitle} could not be read`, message]),
    ...providers.map(({ host, detail }) => [`${host} is not set up`, detail ?? ""]),
  ].map(([what, why]) => ({ what: printable(what!), why: printable(why!) }));

const unreadText = (unread: ReturnType<typeof unreadOf>) =>
  unread.map(({ what, why }) => (why ? `${what}: ${why}` : `${what}.`)).join(" ");

/**
 * The project's pull requests: the open ones, the closed and merged behind the last row. What is
 * typed narrows them at once, and the hosts are asked for what the list does not hold.
 */
export function pullRequestList(
  kit: FeatureKit,
  open: (entry: PullRequestListEntry, workspace: FeatureWorkspace) => void,
  reasonText: (error: unknown) => string,
) {
  const list = (workspace: FeatureWorkspace, state: "open" | "all") => {
    const projectId = workspace.projectId as ProjectId;
    kit.status(`Reading the ${state === "open" ? "open " : ""}pull requests…`, "busy");
    void kit.track(
      kit.client.listPullRequests(projectId, { state }).then(
        (listing) => {
          // An unreadable host is never taken for a project with nothing open.
          const unread = unreadOf(listing);
          if (unread.length > 0) kit.status(unreadText(unread), "error");
          else if (listing.entries.length === 0)
            kit.status(state === "open" ? "No open pull requests." : "No pull requests.", "info");
          if (listing.entries.length === 0 && unread.length === 0 && state === "all") return;
          show(workspace, state, listing.entries, unread);
        },
        (error: unknown) =>
          kit.status(`Could not list pull requests: ${reasonText(error)}`, "error"),
      ),
    );
  };

  const show = (
    workspace: FeatureWorkspace,
    state: "open" | "all",
    first: ReadonlyArray<PullRequestListEntry>,
    unread: ReturnType<typeof unreadOf>,
  ) => {
    const known = new Map(first.map((entry) => [pullRequestKey(entry), entry]));
    let typed = "";
    let answered = "";
    let onlyHost: ReadonlySet<string> = new Set();
    let searching = false;

    const options = (): PickRequest["options"] => {
      const several =
        new Set([...known.values()].map((entry) => `${entry.host}/${entry.repository}`)).size > 1;
      const found = answered === typed ? onlyHost : new Set<string>();
      const rows = searchedPullRequests([...known.values()], typed, found).map(
        ({ entry, inDescription }) => ({
          label: printable(`${sigil(entry.url)}${entry.number} ${entry.title}`),
          description: printable(
            [
              inDescription ? "matches in the description" : "",
              `${entry.headBranch} → ${entry.baseBranch}`,
              stateOf(entry).replace(/^open$/u, ""),
              several ? `${entry.host}/${entry.repository}` : "",
            ]
              .filter(Boolean)
              .join(" · "),
          ),
          value: pullRequestKey(entry),
        }),
      );
      if (typed !== "") return rows;
      return [
        ...rows,
        // The status line cuts a long reason; under the list it is read whole.
        ...unread.map(({ what, why }) => ({
          label: what,
          description: "try again",
          detail: why,
          value: AGAIN,
        })),
        ...(state === "all" ? [] : [{ label: "Closed and merged too…", value: OLDER }]),
      ];
    };
    const refresh = () =>
      update({
        options: options(),
        emptyText: searching ? "Looking on the host…" : "No pull request matches that.",
      });

    // One search at a time: what is typed meanwhile is asked for next, and only the last of it.
    const search = async () => {
      if (searching) return;
      searching = true;
      try {
        while (typed !== "" && typed !== answered) {
          const query = typed;
          const listing = await kit.client.listPullRequests(workspace.projectId as ProjectId, {
            state,
            query,
          });
          for (const entry of listing.entries) known.set(pullRequestKey(entry), entry);
          onlyHost = new Set(listing.entries.map(pullRequestKey));
          answered = query;
          const failed = unreadOf(listing);
          if (failed.length > 0 && query === typed) kit.status(unreadText(failed), "error");
        }
      } catch (error) {
        kit.status(`The search on the host failed: ${reasonText(error)}`, "error");
      } finally {
        searching = false;
        refresh();
      }
    };

    const update = kit.menu({
      title: "pull requests",
      searchable: true,
      listsOwn: true,
      options: options(),
      onSearch: (query) => {
        typed = query.trim();
        void kit.track(search());
        refresh();
      },
      // Nobody reads the list any more: the hosts are asked nothing further.
      onClose: () => (typed = ""),
      onChoose: (value) => {
        if (value === OLDER) return list(workspace, "all");
        if (value === AGAIN) return list(workspace, state);
        const entry = known.get(value);
        if (entry) open(entry, workspace);
      },
    });
  };

  return () => {
    const workspace = kit.workspace();
    if (workspace?.projectId) list(workspace, "open");
    else kit.status("Open a project to see its pull requests.", "info");
  };
}
