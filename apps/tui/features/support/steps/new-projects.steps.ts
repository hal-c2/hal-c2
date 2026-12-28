// settings/projects.feature (@tui): Add project with several machines in the cluster, and a
// new project from just a name, also published to a host. The machines are environment.ts's;
// what each one's MC answers and was asked is kept here. Nothing reaches a real host.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import type { ProjectAdder } from "../../../src/connection.ts";
import { addProject, change, env, ui } from "../environment.ts";
import { sectionState } from "../settingsWorld.ts";
import { hostState } from "../threadWorld.ts";
import { chooseCommand, statusText } from "../threadUi.ts";
import { pressKey, settle, typeText, type World } from "../world.ts";
import { chooseSource, flow } from "./projects.steps.ts";

type Asked = { machine: string; method: string; input: unknown };

interface NewProjectsWorld extends World {
  /** What each machine's MC was asked, oldest first. */
  asked?: Asked[];
  /** The hosts every machine is signed in to. */
  hosts?: unknown[];
  /** The status shown as each repository began to publish. */
  publishing?: string[];
  /** The hosts the name step offered, with their marks. */
  offered?: string[];
}

const NAME = "Pinball Stats";
const FOLDER = "pinball-stats";
const slug = (text: string) => text.toLowerCase().replaceAll(" ", "-");
const none = { _tag: "None" };
const some = (value: string) => ({ _tag: "Some", value });

const host = (kind: string, label: string, account: string, status = "authenticated") => ({
  kind,
  label,
  status: "available",
  version: none,
  installHint: "",
  detail: none,
  auth: { status, account: some(account), host: none, detail: none },
});
const HOSTS: Record<string, unknown> = {
  GitHub: host("github", "GitHub", "sam"),
  GitLab: host("gitlab", "GitLab", "sam-lab"),
  "Forgejo with an account": host("forgejo", "Forgejo", "sam"),
  "Azure DevOps with an account": host("azure-devops", "Azure DevOps", "sam@example.com"),
  // Atlassian tells an API token without the account scope only the display name.
  "Bitbucket with an API token that names no username": host("bitbucket", "Bitbucket", "Sam Doe"),
};

/** Each machine's MC, as the cluster's client reaches it. */
async function machines(ctx: NewProjectsWorld): Promise<Asked[]> {
  await ui(ctx);
  if (ctx.asked) return ctx.asked;
  const asked: Asked[] = (ctx.asked = []);
  ctx.publishing = [];
  const onMachine = (id: string) => {
    const { label } = env(ctx).machines.find((machine) => machine.id === id)!;
    return {
      ...ctx.fake!.client,
      discoverSourceControl: async () => {
        asked.push({ machine: label, method: "discoverSourceControl", input: undefined });
        return { versionControlSystems: [], sourceControlProviders: ctx.hosts ?? [] };
      },
      // The MC makes the folder, its files and the first commit; the shell then lists it.
      createNewProject: async (name: string) => {
        asked.push({ machine: label, method: "createNewProject", input: name });
        const workspaceRoot = `/projects/${slug(name)}`;
        let projectId = "";
        change(ctx, () => {
          const project = Object.assign(addProject(ctx, name, label), { workspaceRoot });
          projectId = project.id;
        });
        return { projectId, workspaceRoot };
      },
    } as unknown as ProjectAdder;
  };
  Object.assign(ctx.fake!.client, { onMachine });
  ctx.fake!.override("publishRepository", (async (input: { repository: string }, id: string) => {
    ctx.publishing!.push(statusText(ctx));
    asked.push({ machine: id, method: "publishRepository", input });
    return { repository: { url: `https://host.example/${input.repository}` } };
  }) as never);
  return asked;
}
const askedOf = (ctx: NewProjectsWorld, method: string) =>
  ctx.asked!.filter((entry) => entry.method === method);
const created = (ctx: NewProjectsWorld) =>
  askedOf(ctx, "createNewProject").map(({ machine, input }) => [machine, input]);

const titles = (ctx: World) => flow(ctx).rows.map((row) => row.title);
const highlighted = (ctx: World) => flow(ctx).rows.find((row) => row.selected)?.title;
const hostRows = (ctx: World) => titles(ctx).filter((title) => title.includes("repository on"));

async function startAddProject(ctx: NewProjectsWorld) {
  await machines(ctx);
  await chooseCommand(ctx, "Add project");
  await settle(ctx);
}

/** Add project › `machine` › New project. */
async function openNameStep(ctx: NewProjectsWorld, machine = "laptop") {
  await startAddProject(ctx);
  expect(flow(ctx).step).toBe("machine");
  await chooseSource(ctx, machine);
  await chooseSource(ctx, "New project");
  expect(flow(ctx)).toMatchObject({ step: "name", query: "", listFocused: false });
}

/** ↓ from the field until the row is highlighted. */
export async function highlight(ctx: World, title: string) {
  for (let left = flow(ctx).rows.length; left > 0 && highlighted(ctx) !== title; left -= 1) {
    await pressKey(ctx, "Down");
  }
  expect(highlighted(ctx)).toBe(title);
}

async function createWith(ctx: NewProjectsWorld, name: string, option?: string) {
  await openNameStep(ctx);
  await typeText(ctx, name);
  if (option) {
    await highlight(ctx, `[ ] ${option}`);
    await pressKey(ctx, "Enter");
    expect(hostRows(ctx).filter((title) => title.startsWith("[x]"))).toEqual([`[x] ${option}`]);
  }
  ctx.offered = hostRows(ctx);
  await pressKey(ctx, "Ctrl+Enter");
  await settle(ctx);
}

/** The project was made before its repository was put on the host, which the messages name. */
function expectPublished(ctx: NewProjectsWorld, name: string, kind: string, on: string) {
  const repository = `${kind === "gitlab" ? "sam-lab" : "sam"}/${slug(name)}`;
  const steps = ctx.asked!.filter(({ method }) => method !== "discoverSourceControl").slice(-2);
  expect(steps).toEqual([
    { machine: "laptop", method: "createNewProject", input: name },
    {
      machine: `p-${slug(name)}-laptop`,
      method: "publishRepository",
      input: {
        cwd: `/projects/${slug(name)}`,
        provider: kind,
        repository,
        visibility: "private",
        protocol: "auto",
      },
    },
  ]);
  expect(ctx.publishing!.at(-1)).toBe(`Publishing to ${on}…`);
  expect(statusText(ctx)).toBe(`Published to ${on}: https://host.example/${repository}`);
}

// --- The machine -------------------------------------------------------------------

const switchOff = (ctx: World, index: number) =>
  change(ctx, ({ machines: all }) => {
    Object.assign(all[index]!, { off: true, online: false });
  });

step(
  "one environment is connected and another is switched off in Connections",
  async (ctx: NewProjectsWorld) => {
    await machines(ctx);
    // Three machines: with "server" off there is still a choice to show it missing from.
    change(ctx, ({ machines: all }) => {
      all.push({ id: "env-studio", label: "studio", online: true });
    });
    switchOff(ctx, 1);
  },
);
step("the user starts Add project", startAddProject);
step("the switched-off environment is not offered", async (ctx: World) => {
  const frame = await settle(ctx);
  expect(flow(ctx)).toMatchObject({ open: true, step: "machine" });
  expect(titles(ctx)).toEqual(["laptop", "studio"]);
  expect(frame).toContain("▸ laptop");
  expect(frame).toContain("New project · Machine ▸");
});
step(
  "with a single connected environment the chooser is skipped",
  async (ctx: NewProjectsWorld) => {
    await pressKey(ctx, "Esc");
    expect(flow(ctx).open).toBe(false);
    switchOff(ctx, 2);
    await startAddProject(ctx);
    expect(flow(ctx)).toMatchObject({ open: true, step: "source" });
    expect(titles(ctx)).toContain("Local folder");
    // It is the connected one: a project started here is made on it.
    await chooseSource(ctx, "New project");
    await typeText(ctx, NAME);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(created(ctx)).toEqual([["laptop", NAME]]);
  },
);

step("every environment is switched off", async (ctx: NewProjectsWorld) => {
  await machines(ctx);
  switchOff(ctx, 1);
  // The machine this terminal is on has no switch: it is off when its MC does not answer.
  ctx.fake!.emitConnection("reconnecting");
  await settle(ctx);
});
step("the user is directed to Connections", async (ctx: World) => {
  const frame = await settle(ctx);
  expect(flow(ctx).open).toBe(false);
  expect(sectionState(ctx)).toMatchObject({ open: true, id: "environments" });
  expect(statusText(ctx)).toBe("No machine is connected. Connect one to add a project.");
  expect(frame).toMatch(/laptop\s+reconnecting/);
});

// --- Just a name -------------------------------------------------------------------

step(
  "the user chooses New project and types {string}",
  async (ctx: NewProjectsWorld, name: string) => {
    await openNameStep(ctx);
    await typeText(ctx, name);
    expect(await settle(ctx)).toContain(name);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);
// The folder, its files and the commit are the MC's (its own half of the scenario): the
// client hands it the name as typed and shows the folder it made.
step(
  "the MC creates a folder {string} under its projects directory with a README, an icon and a first commit",
  (ctx: NewProjectsWorld, folder: string) => {
    expect(created(ctx)).toEqual([["laptop", NAME]]);
    const made = env(ctx).projects.find((project) => project.title === NAME);
    expect(made?.workspaceRoot).toBe(`/projects/${folder}`);
    expect(askedOf(ctx, "publishRepository")).toEqual([]);
  },
);
step("the project is titled {string}", async (ctx: World, title: string) => {
  await settle(ctx);
  const { projects } = hostState(ctx, "sidebar") as {
    projects: Array<{ displayName: string; workspaceRoot: string }>;
  };
  expect(projects.find((project) => project.workspaceRoot === `/projects/${FOLDER}`)).toMatchObject(
    { displayName: title },
  );
});
step("a new thread opens in it", async (ctx: World) => {
  const frame = await settle(ctx);
  expect(hostState(ctx, "page")).toMatchObject({ kind: "draft", projectTitle: NAME });
  expect(frame).toContain(`What should we build in ${NAME}?`);
});

step("more than one environment is connected", async (ctx: NewProjectsWorld) => {
  await machines(ctx);
  expect(env(ctx).machines.filter((machine) => machine.online)).toHaveLength(2);
});
step("the user opens the New project name step", (ctx: NewProjectsWorld) => openNameStep(ctx));
step("it lists the machines and the path line names the one chosen", async (ctx: World) => {
  const frame = await settle(ctx);
  expect(titles(ctx)).toEqual(["[x] On laptop", "[ ] On server"]);
  expect(frame).toContain("[x] On laptop");
  expect(frame).toContain("[ ] On server");
  expect(frame).toContain("Made in a new folder of laptop, named after the project.");
});
step("switching machine keeps the typed name", async (ctx: NewProjectsWorld) => {
  await typeText(ctx, NAME);
  await highlight(ctx, "[ ] On server");
  await pressKey(ctx, "Enter");
  const frame = await settle(ctx);
  expect(titles(ctx)).toEqual(["[ ] On laptop", "[x] On server"]);
  expect(frame).toContain("Made in a new folder of server, named after the project.");
  expect(flow(ctx).query).toBe(NAME);
  expect(frame).toContain(NAME);
  await pressKey(ctx, "Ctrl+Enter");
  await settle(ctx);
  expect(created(ctx)).toEqual([["server", NAME]]);
});

// --- Published too -----------------------------------------------------------------

step("GitHub is signed in", (ctx: NewProjectsWorld) => {
  ctx.hosts = [HOSTS.GitHub];
});
step("GitHub and GitLab are both signed in", (ctx: NewProjectsWorld) => {
  ctx.hosts = [HOSTS.GitLab, HOSTS.GitHub];
});
step(
  /^(Forgejo|Bitbucket|Azure DevOps) is signed in (with an .+)$/,
  (ctx: NewProjectsWorld, name: string, how: string) => {
    ctx.hosts = [HOSTS[`${name} ${how}`]];
  },
);
step("the user creates a new project with {string} on", (ctx: NewProjectsWorld, option: string) =>
  createWith(ctx, NAME, option),
);
step("the repository is published after the project is created", (ctx: NewProjectsWorld) =>
  expectPublished(ctx, NAME, "github", "GitHub"),
);

// On whichever host comes first; a host that is not offered leaves nothing to turn on.
step("the user creates a new project with publishing on", async (ctx: NewProjectsWorld) => {
  await openNameStep(ctx);
  const [first] = hostRows(ctx);
  await pressKey(ctx, "Esc");
  await pressKey(ctx, "Esc");
  await pressKey(ctx, "Esc");
  await createWith(ctx, NAME, first?.slice("[ ] ".length));
});
step("the user can pick GitHub or GitLab, with GitHub first", async (ctx: NewProjectsWorld) => {
  expect(ctx.offered).toEqual([
    "[x] Create private repository on GitHub",
    "[ ] Create private repository on GitLab",
  ]);
  expectPublished(ctx, NAME, "github", "GitHub");
  await createWith(ctx, "Tilt Log", "Create private repository on GitLab");
  expect(ctx.offered).toEqual([
    "[ ] Create private repository on GitHub",
    "[x] Create private repository on GitLab",
  ]);
});
step(
  "the repository is published to the chosen host, and the messages name it",
  (ctx: NewProjectsWorld) => {
    expectPublished(ctx, "Tilt Log", "gitlab", "GitLab");
    expect(askedOf(ctx, "publishRepository")).toHaveLength(2);
  },
);
step(
  /^(Forgejo|Bitbucket|Azure DevOps) is (offered|not offered)$/,
  (ctx: NewProjectsWorld, name: string, offered: string) => {
    if (offered === "offered") {
      expect(ctx.offered).toEqual([`[x] Create private repository on ${name}`]);
      expectPublished(ctx, NAME, name.toLowerCase(), name);
    } else {
      expect(ctx.offered).toEqual([]);
      // The project is made all the same, and nothing is published.
      expect(created(ctx)).toEqual([["laptop", NAME]]);
      expect(askedOf(ctx, "publishRepository")).toEqual([]);
    }
  },
);

step("the user typed a name in the New project step", async (ctx: NewProjectsWorld) => {
  ctx.hosts = [HOSTS.GitHub];
  await openNameStep(ctx);
  await typeText(ctx, NAME);
});
// "{string} is highlighted" is overlays.steps.ts, which walks to the option with `highlight`.
step("the create button offers mod+Enter", async (ctx: World) => {
  expect(flow(ctx).actionLabel).toBe("Create ⌃↵");
  expect(await settle(ctx)).toContain("Create ⌃↵");
});
step("the user presses mod+Enter", (ctx: World) => pressKey(ctx, "Ctrl+Enter"));
step("the project is created and the option is left as it was", async (ctx: NewProjectsWorld) => {
  await settle(ctx);
  expect(created(ctx)).toEqual([["laptop", NAME]]);
  // Off as it was, so nothing was published.
  expect(askedOf(ctx, "publishRepository")).toEqual([]);
});
step("pressing Enter alone toggles the highlighted option", async (ctx: NewProjectsWorld) => {
  await openNameStep(ctx);
  await typeText(ctx, "Tilt Log");
  const option = "Create private repository on GitHub";
  await highlight(ctx, `[ ] ${option}`);
  await pressKey(ctx, "Enter");
  expect(highlighted(ctx)).toBe(`[x] ${option}`);
  await pressKey(ctx, "Enter");
  expect(highlighted(ctx)).toBe(`[ ] ${option}`);
  expect(created(ctx)).toHaveLength(1);
});
