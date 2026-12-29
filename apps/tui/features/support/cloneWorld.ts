// A project whose repository the MC is still cloning, as its clients see it: the project is
// listed at once, its folder is no repository yet, and `subscribeProjectClones` tells how far
// git is (apps/server-ex/lib/hal_c2/project_clones.ex).
import type { ProjectCloneSnapshot, VcsRef } from "@hal-c2/contracts";

import type { fakeClient } from "./fakeClient.ts";

export const listRefsResult = (isRepo: boolean, refs: ReadonlyArray<VcsRef>) => ({
  refs,
  isRepo,
  hasPrimaryRemote: isRepo,
  nextCursor: null,
  totalCount: refs.length,
});

export const ref = (name: string, fields: Partial<VcsRef> = {}): VcsRef => ({
  name,
  current: false,
  isDefault: false,
  worktreePath: null,
  ...fields,
});

/** Has the MC clone the project `projectId` into `cwd`, until `end` says how it went. */
export function cloning(fake: ReturnType<typeof fakeClient>, projectId: string, cwd: string) {
  const watchers = new Set<(clones: ReadonlyArray<ProjectCloneSnapshot>) => void>();
  let refs: ReadonlyArray<VcsRef> | null = null;
  let snapshot = {
    projectId,
    remoteUrl: "https://example.com/web.git",
    destinationPath: cwd,
    repository: null,
    phase: "running",
    stage: "receiving",
    percent: 40,
    detail: null,
    error: null,
    startedAt: "2026-07-13T00:00:00.000Z",
    endedAt: null,
    sequence: 1,
  } as unknown as ProjectCloneSnapshot;
  fake.override("listRefs", async (asked) =>
    asked === cwd ? listRefsResult(refs !== null, refs ?? []) : listRefsResult(false, []),
  );
  fake.override("subscribeProjectClones", (_cwd, onClones) => {
    watchers.add(onClones);
    // The list comes over the socket, after the folder was already read.
    queueMicrotask(() => onClones([snapshot]));
    return () => {
      watchers.delete(onClones);
    };
  });
  return {
    watchers,
    /** `branches` is what the clone found, or null when git failed and its files went. */
    end(phase: "done" | "failed", branches: ReadonlyArray<VcsRef> | null) {
      refs = branches;
      snapshot = { ...snapshot, phase, sequence: snapshot.sequence + 1 };
      for (const watcher of watchers) watcher([snapshot]);
    },
    /** The user has the MC clone it again. */
    retry() {
      snapshot = { ...snapshot, phase: "running", sequence: snapshot.sequence + 1 };
      for (const watcher of watchers) watcher([snapshot]);
    },
  };
}
