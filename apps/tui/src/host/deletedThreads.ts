// A deleted thread takes what this client keeps of it along: its draft, the files staged in it
// and its terminal's tabs. Its side chats go with it.
import type { TuiClient } from "../connection.ts";
import { isSideChat, type TuiThreadShell } from "../orchestrationV2Adapter.ts";

/** `client`, telling `forget` of each thread that is gone once the MC has deleted it. */
export function forgettingDeletedThreads(
  client: TuiClient,
  threads: () => ReadonlyArray<TuiThreadShell>,
  forget: (threadId: string) => void,
): TuiClient {
  /** What goes is read before the deletion: the list may have lost it by its answer. */
  const listed = (goes: (thread: TuiThreadShell) => boolean) =>
    threads()
      .filter(goes)
      .map(({ id }) => id);
  return {
    ...client,
    deleteThread: async (threadId) => {
      const sideChats = listed(
        (thread) => isSideChat(thread) && thread.lineage.parentThreadId === threadId,
      );
      await client.deleteThread(threadId);
      // An archived thread is in no list here: it is named by the call alone.
      for (const id of [threadId, ...sideChats]) forget(id);
    },
    deleteProject: async (projectId) => {
      const gone = listed((thread) => thread.projectId === projectId);
      await client.deleteProject(projectId);
      for (const id of gone) forget(id);
    },
  };
}
