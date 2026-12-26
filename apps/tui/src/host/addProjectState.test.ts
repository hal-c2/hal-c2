import { describe, expect, it } from "bun:test";

import type { Store } from "../store.ts";
import { createAddProjectController, type AddProjectControllerOptions } from "./addProjectState.ts";

/** The flow at its Local folder step, on a machine with `folders` beside each other in /work. */
async function localFolder(
  folders: ReadonlyArray<string>,
  createProject: (path: string) => Promise<string>,
) {
  const created: string[] = [];
  const drafts: string[] = [];
  const statuses: string[] = [];
  const store = {
    getState: () => ({
      shell: { projects: [{ id: "p-notes", title: "notes", workspaceRoot: "/work/notes" }] },
      projectScopeId: null,
    }),
    setProjectScope: () => {},
    setStatus: (text: string) => statuses.push(text),
  } as unknown as Store;
  const controller = createAddProjectController({
    client: {
      hostPlatform: "linux",
      browseFilesystem: async () => ({
        parentPath: "/work",
        entries: folders.map((name) => ({ name, fullPath: `/work/${name}` })),
      }),
      discoverSourceControl: async () => ({
        versionControlSystems: [],
        sourceControlProviders: [],
      }),
      createProject: (path: string) => {
        created.push(path);
        return createProject(path);
      },
    } as unknown as AddProjectControllerOptions["client"],
    store,
    currentProjectCwd: () => null,
    baseDirectory: () => "/work",
    viewport: () => ({ width: 80, maxRows: 20 }),
    setOpen: () => {},
    openDraft: (projectId) => drafts.push(projectId),
    publish: () => {},
  });
  controller.dispatch("project.add", null);
  await controller.settled();
  controller.dispatch("project.add.select", { index: 0 });
  await controller.settled();
  const add = async (text: string) => {
    controller.dispatch("project.add.input", { text });
    await controller.settled();
    controller.dispatch("project.add.action", null);
    await controller.settled();
  };
  return { add, created, drafts, statuses };
}

describe("adding a local folder", () => {
  it("adds the folder whose name ends in a space, not the project beside it", async () => {
    const flow = await localFolder(["notes", "notes "], async () => "p-new");

    await flow.add("/work/notes ");

    expect(flow.created).toEqual(["/work/notes "]);
    expect(flow.drafts).toEqual([]);
  });

  it("opens the project a path pasted with a space after it turns out to be", async () => {
    const flow = await localFolder(["notes"], async () => {
      throw Object.assign(new Error("already a project"), {
        cause: { detail: { _tag: "WorkspaceInUse", projectId: "p-notes" } },
      });
    });

    await flow.add("/work/notes ");

    expect(flow.created).toEqual(["/work/notes "]);
    expect(flow.drafts).toEqual(["p-notes"]);
    expect(flow.statuses.at(-1)).toBe("Project already added. What should we build?");
  });

  it("says why a folder was refused for anything else", async () => {
    const flow = await localFolder([], async () => {
      throw new Error("not a folder");
    });

    await flow.add("/work/file");

    expect(flow.drafts).toEqual([]);
    expect(flow.statuses.at(-1)).toBe("add project failed: not a folder");
  });
});
