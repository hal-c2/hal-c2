import { describe, expect, it } from "bun:test";
import type { TemplateEntry, TemplateListResult } from "@hal-c2/contracts";
import * as Option from "effect/Option";

import type { Store } from "../store.ts";
import {
  createAddProjectController,
  type AddProjectControllerOptions,
  type TuiAddProjectState,
} from "./addProjectState.ts";

const configured = (addProjectBaseDirectory: string) => async () =>
  ({ settings: { addProjectBaseDirectory } }) as never;
const getServerConfig = configured("/work");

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
      getServerConfig,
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
      getServerConfig,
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

  it("completes a name found by its middle only when it is the one folder found", async () => {
    const flow = await browsing({ "/work/": ["app-web", "my-web", "webs", "docs"] }, "local");
    const tab = async (text: string) => {
      await flow.send("project.add.input", { text });
      await flow.send("project.add.toggleFocus");
      return flow.state().query;
    };
    expect(await tab("/work/ocs")).toBe("/work/docs/");
    // What starts with it is completed, whatever else has it.
    expect(await tab("/work/we")).toBe("/work/webs/");
    // Two that only have it agree on nothing to type.
    expect(await tab("/work/-web")).toBe("/work/-web");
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

const signedIn = (kind: string, label: string) => ({
  kind,
  label,
  status: "available",
  auth: { status: "authenticated", account: Option.some("sam") },
});

/** The New project name step on `desk`, the second of two machines. */
async function newProject(
  created: { commitError?: string },
  publishRepository: () => Promise<unknown> = async () => ({ repository: { url: "https://x" } }),
) {
  let state!: TuiAddProjectState;
  const statuses: string[] = [];
  const asked: unknown[] = [];
  const drafts: string[] = [];
  const project = { id: "desk:p-new", workspaceRoot: "/projects/tilt", machineId: "desk" };
  const projects = [{ id: "p-notes", workspaceRoot: "/work/notes", machineId: "here" }];
  const machine = {
    getServerConfig,
    discoverSourceControl: async () => ({
      versionControlSystems: [],
      sourceControlProviders: [signedIn("github", "GitHub")],
    }),
    createNewProject: async () => {
      projects.push(project);
      return { projectId: project.id, workspaceRoot: project.workspaceRoot, ...created };
    },
    createProject: async (path: string) => {
      asked.push(["createProject", path]);
      projects.push(project);
      return project.id;
    },
    browseFilesystem: async () => ({ parentPath: "/work", entries: [] }),
  };
  const controller = createAddProjectController({
    client: {
      hostPlatform: "linux",
      onMachine: (id: string) => (id === "desk" ? machine : undefined),
      publishRepository: (input: unknown, id: string) => {
        asked.push(["publishRepository", input, id]);
        return publishRepository();
      },
    } as unknown as AddProjectControllerOptions["client"],
    store: {
      getState: () => ({ shell: { projects }, projectScopeIds: [] }),
      followProject: () => {},
      setStatus: (text: string) => statuses.push(text),
    } as unknown as Store,
    machines: () => [
      { id: "here", label: "here" },
      { id: "desk", label: "desk" },
    ],
    openConnections: () => {},
    currentProject: () => null,
    foldsCase: () => false,
    viewport: () => ({ width: 80, maxRows: 40 }),
    setOpen: () => {},
    openDraft: (projectId) => drafts.push(projectId),
    publish: (next) => (state = next),
  });
  const send = async (action: string, payload: unknown = null) => {
    controller.dispatch(action, payload);
    await controller.settled();
  };
  const choose = (title: string) =>
    send("project.add.select", { index: state.rows.find((row) => row.title === title)!.index });
  await send("project.add");
  await choose("desk");
  return { send, choose, statuses, asked, drafts };
}

describe("a new project on another machine", () => {
  const onGitHub = async (flow: Awaited<ReturnType<typeof newProject>>) => {
    await flow.choose("New project");
    await flow.send("project.add.input", { text: "Tilt" });
    await flow.choose("[ ] Create private repository on GitHub");
    await flow.send("project.add.action");
  };

  it("is published as the account's, by the machine it is on", async () => {
    const flow = await newProject({});
    await onGitHub(flow);
    expect(flow.asked).toEqual([
      [
        "publishRepository",
        {
          cwd: "/projects/tilt",
          provider: "github",
          repository: "sam/tilt",
          visibility: "private",
          protocol: "auto",
        },
        "desk:p-new",
      ],
    ]);
    expect(flow.statuses.at(-1)).toBe("Published to GitHub: https://x");
  });

  it("is kept, and says so, when publishing fails", async () => {
    const flow = await newProject({}, async () => {
      throw new Error("name taken");
    });
    await onGitHub(flow);
    expect(flow.statuses.at(-1)).toBe(
      "Project created, but publishing to GitHub failed: name taken",
    );
  });

  it("is created and opened, but not published, when its first commit failed", async () => {
    const flow = await newProject({ commitError: "no user name" });
    await onGitHub(flow);
    expect(flow.drafts).toEqual(["desk:p-new"]);
    expect(flow.asked).toEqual([]);
    expect(flow.statuses.at(-1)).toBe(
      "Project created, not published to GitHub: its first commit failed: no user name",
    );
  });

  it("does not take the same folder on this machine for one already added there", async () => {
    const flow = await newProject({});
    await flow.choose("Local folder");
    await flow.send("project.add.input", { text: "/work/notes" });
    await flow.send("project.add.action");
    expect(flow.asked).toEqual([["createProject", "/work/notes"]]);
  });
});

describe("the add project base directory", () => {
  /** Two machines, whose settings answer only when told to. */
  async function machines() {
    let state!: TuiAddProjectState;
    const answers: Record<string, (folder: string) => void> = {};
    const machine = (id: string) => ({
      getServerConfig: () =>
        new Promise((resolve) => {
          answers[id] = (addProjectBaseDirectory) =>
            resolve({ settings: { addProjectBaseDirectory } });
        }),
      discoverSourceControl: async () => ({
        versionControlSystems: [],
        sourceControlProviders: [],
      }),
      browseFilesystem: async () => ({ parentPath: "/", entries: [] }),
    });
    const all = { here: machine("here"), desk: machine("desk") };
    const controller = createAddProjectController({
      client: {
        hostPlatform: "linux",
        onMachine: (id: "here" | "desk") => all[id],
      } as unknown as AddProjectControllerOptions["client"],
      store: {
        getState: () => ({ shell: { projects: [] }, projectScopeIds: [] }),
        setStatus: () => {},
      } as unknown as Store,
      machines: () => [
        { id: "here", label: "here" },
        { id: "desk", label: "desk" },
      ],
      openConnections: () => {},
      currentProject: () => null,
      foldsCase: () => false,
      viewport: () => ({ width: 80, maxRows: 40 }),
      setOpen: () => {},
      openDraft: () => {},
      publish: (next) => (state = next),
    });
    // The settings are held back, so only the turns already due are waited for.
    const turn = () => new Promise<void>((resolve) => setImmediate(resolve));
    const send = async (action: string, payload: unknown = null) => {
      controller.dispatch(action, payload);
      await turn();
    };
    return {
      send,
      choose: (title: string) =>
        send("project.add.select", { index: state.rows.find((row) => row.title === title)!.index }),
      answer: async (id: string, folder: string) => {
        answers[id]!(folder);
        await turn();
      },
      state: () => state,
    };
  }

  it("is the one of the machine the project is added on", async () => {
    const flow = await machines();
    await flow.send("project.add");
    await flow.choose("desk");
    await flow.answer("desk", "/srv/code");
    await flow.choose("Local folder");
    expect(flow.state().query).toBe("/srv/code/");
  });

  it("starts a clone's destination", async () => {
    const flow = await machines();
    await flow.send("project.add");
    await flow.choose("desk");
    await flow.answer("desk", "/srv/code");
    await flow.choose("Git URL");
    await flow.send("project.add.input", { text: "https://example.com/tools/tilt.git" });
    await flow.send("project.add.action");
    expect(flow.state().query).toBe("/srv/code/tilt");
  });

  it("moves a folder list opened before it was known, unless the user typed", async () => {
    const flow = await machines();
    await flow.send("project.add");
    await flow.choose("desk");
    await flow.choose("Local folder");
    expect(flow.state().query).toBe("~/");
    await flow.answer("desk", "/srv/code");
    expect(flow.state().query).toBe("/srv/code/");

    const typed = await machines();
    await typed.send("project.add");
    await typed.choose("desk");
    await typed.choose("Local folder");
    await typed.send("project.add.input", { text: "~/own/" });
    await typed.answer("desk", "/srv/code");
    expect(typed.state().query).toBe("~/own/");
  });

  it("is never the one of a machine left for another", async () => {
    const flow = await machines();
    await flow.send("project.add");
    await flow.choose("desk");
    await flow.send("project.add.back");
    await flow.choose("here");
    await flow.choose("Local folder");
    await flow.answer("desk", "/srv/code");
    expect(flow.state().query).toBe("~/");
    await flow.answer("here", "");
    expect(flow.state().query).toBe("~/");
  });
});

describe("creating an app from a template", () => {
  it("walks template -> app name -> prompt, calls createAppFromTemplate, and prefills draft", async () => {
    let state!: TuiAddProjectState;
    const projects: Array<{ id: string; workspaceRoot: string }> = [];
    const opened: Array<{ projectId: string; initialPrompt?: string | undefined }> = [];
    const createCalls: Array<Record<string, unknown>> = [];

    const controller = createAddProjectController({
      client: {
        hostPlatform: "linux",
        getServerConfig: async () => ({ settings: { addProjectBaseDirectory: "/work" } }),
        discoverSourceControl: async () => ({
          versionControlSystems: [],
          sourceControlProviders: [],
        }),
        browseFilesystem: async () => ({ parentPath: "/", entries: [] }),
        listTemplates: async (): Promise<TemplateListResult> => ({
          templates: [
            {
              id: "finance",
              name: "Finance & Accounting",
              version: "1.0.0",
              description: "Double-entry ledger and invoices with ljos-office.",
              category: "business",
              tags: ["elixir", "ash", "ljos-office"],
              source: "bundled",
              bundled: true,
              status: "ready",
              error: null,
              revision: "rev-1",
              stack: {
                summary: "Elixir + Ash + ljos-office + ljos-charts",
                runtime: "Elixir",
                framework: "Ash",
                ui: "Ljós UI + ljos-office",
              },
              mise: {
                tools: { elixir: "1.18", erlang: "27" },
                tasks: {},
                skills: { "make-it-right": "github:olafura/skills" },
              },
              options: [],
              instructions: {
                system: "Use double-entry accounting.",
                promptPlaceholder: "Describe your bookkeeping workflow…",
              },
            },
          ],
        }),
        createAppFromTemplate: async (input: Record<string, unknown>) => {
          createCalls.push(input);
          const projectId = "proj-acme-ledger";
          projects.push({ id: projectId, workspaceRoot: "/work/acme-ledger" });
          return {
            projectId,
            workspaceRoot: "/work/acme-ledger",
            title: "Acme Ledger",
            templateId: "finance",
            initialPrompt: `Build Acme Ledger: ${String(input.prompt ?? "")}`,
            bootstrap: [],
          };
        },
      } as unknown as AddProjectControllerOptions["client"],
      store: {
        getState: () => ({ shell: { projects }, projectScopeIds: [] }),
        setStatus: () => {},
        followProject: () => {},
      } as unknown as Store,
      machines: () => [{ id: null, label: "" }],
      openConnections: () => {},
      currentProject: () => null,
      foldsCase: () => false,
      viewport: () => ({ width: 80, maxRows: 40 }),
      setOpen: () => {},
      openDraft: (projectId, initialPrompt) => opened.push({ projectId, initialPrompt }),
      publish: (next) => (state = next),
    });

    expect(controller.commands().map((cmd) => cmd.action)).toContain("project.add.template");

    controller.dispatch("project.add", null);
    await controller.settled();
    expect(state.rows.map((r) => r.title)).toContain("New app from template");

    const templateSource = state.rows.find((r) => r.title === "New app from template")!;
    controller.dispatch("project.add.select", { index: templateSource.index });
    await controller.settled();
    expect(state.step).toBe("template");
    expect(state.rows).toHaveLength(1);
    expect(state.rows[0]?.title).toContain("Finance & Accounting");

    controller.dispatch("project.add.activate", null);
    expect(state.step).toBe("templateName");

    controller.dispatch("project.add.input", { text: "Acme Ledger" });
    controller.dispatch("project.add.activate", null);
    expect(state.step).toBe("templatePrompt");
    expect(state.placeholder).toContain("bookkeeping");

    controller.dispatch("project.add.input", { text: "Track invoices and monthly cashflow" });
    controller.dispatch("project.add.activate", null);
    await controller.settled();

    expect(createCalls).toEqual([
      {
        templateId: "finance",
        name: "Acme Ledger",
        prompt: "Track invoices and monthly cashflow",
      },
    ]);
    expect(opened).toEqual([
      {
        projectId: "proj-acme-ledger",
        initialPrompt: "Build Acme Ledger: Track invoices and monthly cashflow",
      },
    ]);
    expect(state.open).toBe(false);
  });

  it("lets the user pick template options such as a cloud provider before naming the app", async () => {
    const createCalls: Array<Record<string, unknown>> = [];
    const projects: Array<{ id: string; workspaceRoot: string }> = [];
    let state!: TuiAddProjectState;

    const controller = createAddProjectController({
      client: {
        hostPlatform: "linux",
        getServerConfig: async () => ({ settings: { addProjectBaseDirectory: "/work" } }),
        discoverSourceControl: async () => ({ providers: [] }),
        listTemplates: async (): Promise<TemplateListResult> => ({
          templates: [
            {
              id: "web-app",
              name: "Web App",
              version: "1.0.0",
              description: "Elixir + ljos-web",
              category: "web",
              tags: ["elixir", "ljos-web"],
              stack: { summary: "Elixir + Ash + ljos-web" },
              options: [
                {
                  key: "include-ash",
                  label: "Include Ash Framework",
                  type: "boolean",
                  default: true,
                },
                {
                  key: "cloud-provider",
                  label: "Cloud provider subscription",
                  type: "choice",
                  default: "none",
                  choices: [
                    { value: "none", label: "None (run locally first)" },
                    {
                      value: "fly",
                      label: "Fly.io",
                      description: "Deploy on Fly Machines",
                      instructions: "Target Fly.io with fly.toml.",
                    },
                  ],
                },
              ],
              source: "bundled",
              bundled: true,
              status: "ready",
              error: null,
              revision: "rev-1",
            },
          ],
        }),
        createAppFromTemplate: async (input: Record<string, unknown>) => {
          createCalls.push(input);
          const projectId = "proj-cloud-app";
          projects.push({ id: projectId, workspaceRoot: "/work/cloud-app" });
          return {
            projectId,
            workspaceRoot: "/work/cloud-app",
            title: "Cloud App",
            templateId: "web-app",
            initialPrompt: "Build Cloud App on Fly.io",
            bootstrap: [],
          };
        },
      } as unknown as AddProjectControllerOptions["client"],
      store: {
        getState: () => ({ shell: { projects }, projectScopeIds: [] }),
        setStatus: () => {},
        followProject: () => {},
      } as unknown as Store,
      machines: () => [{ id: null, label: "" }],
      openConnections: () => {},
      currentProject: () => null,
      foldsCase: () => false,
      viewport: () => ({ width: 80, maxRows: 40 }),
      setOpen: () => {},
      openDraft: () => {},
      publish: (next) => (state = next),
    });

    controller.dispatch("project.add.template", null);
    await controller.settled();
    expect(state.step).toBe("template");

    // Pick template → opens templateOptions step
    controller.dispatch("project.add.activate", null);
    expect(state.step).toBe("templateOptions");
    expect(state.rows[0]?.title).toBe("Continue →");

    // Toggle boolean option (index 1)
    controller.dispatch("project.add.select", { index: 1 });
    expect(state.step).toBe("templateOptions");
    expect(state.rows[1]?.title).toContain("Disabled");

    // Open cloud-provider choice picker (index 2)
    controller.dispatch("project.add.select", { index: 2 });
    expect(state.step).toBe("templateOptionChoice");
    expect(state.rows.map((r) => r.title)).toContain("[ ] Fly.io");

    // Pick Fly.io (index 1) → returns to templateOptions
    controller.dispatch("project.add.select", { index: 1 });
    expect(state.step).toBe("templateOptions");
    expect(state.rows[2]?.title).toContain("Fly.io");

    // Continue → templateName → templatePrompt → submit
    controller.dispatch("project.add.select", { index: 0 });
    expect(state.step).toBe("templateName");
    controller.dispatch("project.add.input", { text: "Cloud App" });
    controller.dispatch("project.add.activate", null);
    expect(state.step).toBe("templatePrompt");
    controller.dispatch("project.add.input", { text: "A SaaS booking app" });
    controller.dispatch("project.add.activate", null);
    await controller.settled();

    expect(createCalls).toEqual([
      {
        templateId: "web-app",
        name: "Cloud App",
        prompt: "A SaaS booking app",
        options: {
          "include-ash": false,
          "cloud-provider": "fly",
        },
      },
    ]);
  });

  it("preserves template launch across machine picker, disables broken templates, and hints text options", async () => {
    let state!: TuiAddProjectState;
    const projects: Array<{ id: string; workspaceRoot: string }> = [];
    const statuses: Array<string> = [];

    const brokenTemplate: TemplateEntry = {
      id: "broken-tpl",
      name: "Broken Template",
      version: "0.1.0",
      description: "Invalid manifest",
      category: "other",
      source: "user",
      bundled: false,
      status: "error",
      error: "Missing stack.summary",
      revision: "rev-broken",
      tags: [],
      stack: null,
      options: [],
    };

    const textOptionTemplate: TemplateEntry = {
      id: "text-opt-tpl",
      name: "Text Opt Template",
      version: "1.0.0",
      description: "Has a text option",
      category: "web",
      source: "bundled",
      bundled: true,
      status: "ready",
      error: null,
      revision: "rev-text",
      tags: [],
      stack: { summary: "Elixir + Ljós" },
      options: [
        {
          key: "region",
          label: "Region",
          type: "text",
          default: "eu-west-1",
          placeholder: "eu-west-1",
        },
      ],
      instructions: {
        system: "",
        promptPlaceholder: "",
        examplePrompts: [],
      },
    };

    const makeClient = () =>
      ({
        hostPlatform: "linux",
        getServerConfig: async () => ({ settings: { addProjectBaseDirectory: "/work" } }),
        discoverSourceControl: async () => ({
          versionControlSystems: [],
          sourceControlProviders: [],
        }),
        browseFilesystem: async () => ({ parentPath: "/", entries: [] }),
        listTemplates: async (): Promise<TemplateListResult> => ({
          templates: [brokenTemplate, textOptionTemplate],
        }),
        createAppFromTemplate: async () => ({
          projectId: "p-1",
          workspaceRoot: "/tmp/p-1",
          title: "Text App",
          templateId: "text-opt-tpl",
          initialPrompt: "",
          bootstrap: [],
        }),
      }) as unknown as AddProjectControllerOptions["client"];

    const controller = createAddProjectController({
      client: makeClient(),
      store: {
        getState: () => ({ shell: { projects }, projectScopeIds: [] }),
        setStatus: (msg: string) => statuses.push(msg),
        followProject: () => {},
      } as unknown as Store,
      machines: () => [
        { id: "m1", label: "Local" },
        { id: "m2", label: "Remote" },
      ],
      openConnections: () => {},
      currentProject: () => null,
      foldsCase: () => false,
      viewport: () => ({ width: 80, maxRows: 40 }),
      setOpen: () => {},
      openDraft: () => {},
      publish: (next) => (state = next),
    });

    // Multi-machine open with templates starts at machine picker, then routes to templates
    controller.dispatch("project.add.template", null);
    expect(state.step).toBe("machine");

    controller.dispatch("project.add.activate", null);
    await controller.settled();
    expect(state.step).toBe("template");
    expect(state.rows[0]?.disabled).toBe(true);
    expect(state.rows[0]?.description).toContain("Missing stack.summary");

    // Trying to activate a broken template is refused and stays on template step
    controller.dispatch("project.add.select", { index: 0 });
    expect(state.step).toBe("template");
    expect(statuses.some((s) => s.includes("Missing stack.summary"))).toBe(true);

    // Selecting the ready template opens templateOptions → text option shows dedicated hint
    controller.dispatch("project.add.select", { index: 1 });
    expect(state.step).toBe("templateOptions");
    controller.dispatch("project.add.select", { index: 1 });
    expect(state.step).toBe("templateOptionText");
    expect(state.hint).toBe("Enter save · Esc back");
  });
});
