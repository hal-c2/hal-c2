import type { TuiClient } from "../connection.ts";

/** The calls that make, move or remove a branch or a worktree of a repository. */
const CHANGES = [
  "createRef",
  "switchRef",
  "createWorktree",
  "removeWorktree",
  "preparePullRequest",
] as const satisfies ReadonlyArray<keyof TuiClient>;

/**
 * `client`, whose `followRefs` also hands over the refs again once a branch or a worktree was
 * changed through it: a list on screen then has the pull request just checked out. Every
 * followed folder is read again, as the worktrees of one repository list the same branches. A
 * read that fails leaves the list as it was, as after a reconnect.
 */
export function withFreshRefs(client: TuiClient): TuiClient {
  const lists = new Set<() => void>();
  const thenRead =
    <Args extends unknown[], Result>(call: (...args: Args) => Promise<Result>) =>
    async (...args: Args): Promise<Result> => {
      const result = await call(...args);
      for (const readAgain of lists) readAgain();
      return result;
    };
  return {
    ...client,
    ...Object.fromEntries(CHANGES.map((name) => [name, thenRead(client[name] as never)])),
    followRefs: (cwd, onListed, projectId) => {
      let newest = 0;
      const unfollow = client.followRefs(
        cwd,
        (listed) => {
          newest += 1;
          onListed(listed);
        },
        projectId,
      );
      const readAgain = () => {
        const read = (newest += 1);
        client.listRefs(cwd, undefined, projectId).then(
          (listed) => {
            // Not over a newer answer, nor to a list that has closed.
            if (read === newest && lists.has(readAgain)) onListed(listed);
          },
          () => {},
        );
      };
      lists.add(readAgain);
      return () => {
        lists.delete(readAgain);
        unfollow();
      };
    },
  };
}
