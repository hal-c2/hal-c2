// A project the user removed is gone once the MC says yes: its row in the list may follow later,
// and nothing (the selection, a new thread) may land in it meanwhile.
import type { TuiClient } from "../connection.ts";

type ShellListener = Parameters<TuiClient["subscribeShell"]>[0];
type Shell = Parameters<ShellListener>[0];

/** `client`, with every project it removed left out of the lists, with what is in it. */
export function leavingOutRemovedProjects(client: TuiClient): TuiClient {
  const removed = new Set<string>();
  // Those the MC's list still has.
  const lagging = new Set<string>();
  const listeners = new Map<ShellListener, Shell>();

  const without = (shell: Shell): Shell => {
    if (lagging.size === 0) return shell;
    const kept = ({ projectId }: { readonly projectId: string }) => !lagging.has(projectId);
    return {
      ...shell,
      projects: shell.projects.filter((project) => !lagging.has(project.id)),
      threads: shell.threads.filter(kept),
      ...(shell.settledLeftOut ? { settledLeftOut: shell.settledLeftOut.filter(kept) } : {}),
    };
  };

  return {
    ...client,
    deleteProject: async (projectId) => {
      await client.deleteProject(projectId);
      removed.add(projectId);
      for (const [listener, shell] of listeners) {
        if (!shell.projects.some((project) => project.id === projectId)) continue;
        lagging.add(projectId);
        listener(without(shell));
      }
    },
    subscribeShell: (listener) => {
      const stop = client.subscribeShell((shell) => {
        listeners.set(listener, shell);
        for (const id of removed) {
          if (shell.projects.some((project) => project.id === id)) lagging.add(id);
          else lagging.delete(id);
        }
        listener(without(shell));
      });
      return () => {
        listeners.delete(listener);
        stop();
      };
    },
    // One on its way while its project went (placed, uploading its files) is not made.
    createThread: async (input) => {
      if (removed.has(input.projectId)) throw new Error("its project was removed");
      return client.createThread(input);
    },
  };
}
