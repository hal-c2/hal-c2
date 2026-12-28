import type { ProjectId } from "@hal-c2/contracts";

import { parseMergeRequestChangesLink } from "../../mergeRequestLinks.ts";
import type { FeatureKit } from "./kit.ts";

/**
 * Opens a link into the changes of a GitLab merge request in the diff viewer, at the file, line
 * or commit it names. False for any other link, for a repository no project here has, and with no
 * thread open to show it in: those are links like any other.
 */
export function openMergeRequestChanges(kit: FeatureKit, url: string): boolean {
  const link = parseMergeRequestChangesLink(url);
  const workspace = kit.workspace();
  if (!link || !workspace) return false;
  const key = `${link.host}/${link.repository}`.toLowerCase();
  const projects = (kit.store.getState().shell?.projects ?? []).filter(
    (project) => project.repositoryIdentity?.canonicalKey === key,
  );
  const project = projects.find((row) => row.id === workspace.projectId) ?? projects[0];
  if (!project) return false;
  const { host, repository, number, commit, file, line } = link;
  kit.showDiff({
    label: [`!${number}`, ...(commit ? [`commit ${commit.slice(0, 8)}`] : [])].join(" · "),
    load: () =>
      kit.client.pullRequestDiff({
        projectId: project.id as ProjectId,
        host,
        repository,
        number,
        ...(commit ? { commit } : {}),
      }),
    ...(file ? { focus: { file, line } } : {}),
  });
  return true;
}
