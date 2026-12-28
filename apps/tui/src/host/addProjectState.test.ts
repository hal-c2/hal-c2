import { describe, expect, it } from "bun:test";

import type { Store } from "../store.ts";
import {
  createAddProjectController,
  type AddProjectControllerOptions,
  type TuiAddProjectState,
} from "./addProjectState.ts";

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
      projectScopeIds: [],
    }),
    followProject: () => {},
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
    machines: () => [{ id: null, label: "" }],
    openConnections: () => {},
    currentProject: () => null,
    baseDirectory: () => "/work",
    foldsCase: () => false,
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

/** The flow on a machine with `tree` (folder to its folders), at the step `at`. */
async function browsing(
  tree: Readonly<Record<string, ReadonlyArray<string>>>,
  at: "local" | "clone",
  foldsCase = false,
) {
  let state!: TuiAddProjectState;
  const controller = createAddProjectController({
    client: {
      hostPlatform: "linux",
      browseFilesystem: async (path: string) => ({
        parentPath: path.slice(0, -1),
        entries: (tree[path] ?? []).map((name) => ({ name, fullPath: `${path}${name}` })),
      }),
      discoverSourceControl: async () => ({
        versionControlSystems: [],
        sourceControlProviders: [],
      }),
    } as unknown as AddProjectControllerOptions["client"],
    store: {
      getState: () => ({ shell: { projects: [] }, projectScopeIds: [] }),
      setStatus: () => {},
    } as unknown as Store,
    machines: () => [{ id: null, label: "" }],
    openConnections: () => {},
    currentProject: () => null,
    baseDirectory: () => "/work",
    foldsCase: () => foldsCase,
    viewport: () => ({ width: 80, maxRows: 40 }),
    setOpen: () => {},
    openDraft: () => {},
    publish: (next) => (state = next),
  });
  const send = async (action: string, payload: unknown = null) => {
    controller.dispatch(action, payload);
    await controller.settled();
  };
  await send("project.add");
  await send("project.add.select", { index: at === "local" ? 0 : 1 });
  if (at === "clone") {
    await send("project.add.input", { text: "https://example.com/acme/shop.git" });
    await send("project.add.activate");
  }
  return {
    send,
    state: () => state,
    rows: () => state.rows.map((row) => row.title),
    choose: (title: string) =>
      send("project.add.select", {
        index: state.rows.find((row) => row.title === title)!.index,
      }),
  };
}

describe("browsing folders by key", () => {
  it("completes the typed name whatever its case, as far as the folders agree", async () => {
    const flow = await browsing({ "/work/": ["Coding-new", "Coding-old", "docs"] }, "local");

    await flow.send("project.add.input", { text: "/work/cod" });
    await flow.send("project.add.toggleFocus");
    expect(flow.state().query).toBe("/work/Coding-");

    await flow.send("project.add.input", { text: "/work/DO" });
    await flow.send("project.add.toggleFocus");
    expect(flow.state().query).toBe("/work/docs/");
    expect(flow.state().listFocused).toBe(false);
  });

  it("goes down into the list and back up out of its first row", async () => {
    const flow = await browsing({ "/work/": ["a", "b"] }, "local");

    await flow.send("project.add.move", { delta: 1 });
    expect(flow.state()).toMatchObject({ listFocused: true });
    expect(flow.state().rows.find((row) => row.selected)?.title).toBe("..");

    await flow.send("project.add.move", { delta: 1 });
    await flow.send("project.add.move", { delta: -1 });
    expect(flow.state().listFocused).toBe(true);
    await flow.send("project.add.move", { delta: -1 });
    expect(flow.state().listFocused).toBe(false);
    expect(flow.state().rows.some((row) => row.selected)).toBe(false);
  });
});

describe("choosing where to clone", () => {
  const tree = { "/work/": ["code", "Shop"], "/work/code/": ["shop"], "/": ["work"] };

  it("keeps the repository's folder on the end of each folder gone into", async () => {
    const flow = await browsing(tree, "clone");
    expect(flow.state().query).toBe("/work/shop");
    expect(flow.rows()).toEqual(["..", "code", "Shop"]);

    await flow.choose("code");
    expect(flow.state().query).toBe("/work/code/shop");
    await flow.choose("..");
    expect(flow.state().query).toBe("/work/shop");
    await flow.choose("Shop");
    expect(flow.state().query).toBe("/work/Shop/shop");
  });

  it("clones into the repository's own folder, whatever its case where that is one folder", async () => {
    const same = await browsing(tree, "clone");
    await same.choose("code");
    await same.choose("shop");
    expect(same.state().query).toBe("/work/code/shop/");

    const folding = await browsing(tree, "clone", true);
    await folding.choose("Shop");
    expect(folding.state().query).toBe("/work/Shop/");
  });
});
