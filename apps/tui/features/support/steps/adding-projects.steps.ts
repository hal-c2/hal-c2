// files/adding-projects.feature: completing and entering folders with Tab, a folder the MC
// refuses, and which sources a repository is cloned from and into. The environment and the
// flow's keys come from projects.steps.ts.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { plain, recorded } from "../threadWorld.ts";
import { pasteText, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import {
  chooseSource,
  env,
  fillField,
  flow,
  openAddProject,
  type ProjectsWorld,
} from "./projects.steps.ts";

interface RankWorld extends ProjectsWorld {
  /** The current folder's folders, the best match first. */
  ranked?: string[];
}

const none = { _tag: "None" };
const some = (value: string) => ({ _tag: "Some", value });

const titles = (ctx: World) => flow(ctx).rows.map((row) => row.title);
const highlighted = (ctx: World) => flow(ctx).rows.find((row) => row.selected)?.title;
const words = (rows: string[]) =>
  rows
    .map((row) => row.trim())
    .join(" ")
    .trim();
const lineOf = (frame: string, text: string) =>
  frame.split("\n").find((line) => line.includes(text)) ?? "";

/** ↓ and ↑ until the folder is the highlighted row. */
async function highlight(ctx: World, name: string) {
  for (let left = flow(ctx).rows.length; left > 0 && highlighted(ctx) !== name; left -= 1) {
    await pressKey(ctx, "Down");
  }
  expect(highlighted(ctx)).toBe(name);
}

/** From the top of the list back to the path (↑), and act on it. */
async function submitPath(ctx: World) {
  expect(flow(ctx).listFocused).toBe(true);
  await pressKey(ctx, "Up");
  expect(flow(ctx).listFocused).toBe(false);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

async function browseLocal(ctx: ProjectsWorld) {
  await openAddProject(ctx);
  await chooseSource(ctx, "Local folder");
  expect(flow(ctx).query).toBe("~/");
}

// --- Tab ---------------------------------------------------------------------------

step(
  /^"([^"]+)" holds the folders "([^"]+)" and "([^"]+)"$/,
  (ctx: ProjectsWorld, parent: string, first: string, second: string) => {
    env(ctx).folders[`${parent}/`] = [first, second];
  },
);
step("the user is browsing for a local folder", browseLocal);
step("the user types {string} and presses Tab", async (ctx: World, typed: string) => {
  await fillField(ctx, typed);
  await pressKey(ctx, "Tab");
});
step("the path reads {string}", async (ctx: World, path: string) => {
  const frame = await settle(ctx);
  expect(flow(ctx).query).toBe(path);
  expect(lineOf(frame, "＋ ")).toMatch(new RegExp(`＋ ${path.replace(/[~/]/g, "\\$&")}\\s`));
});
// The next key still lands in the path.
step("the user is still typing the path", async (ctx: World) => {
  const before = flow(ctx).query;
  expect(flow(ctx).listFocused).toBe(false);
  await typeText(ctx, "x");
  await settle(ctx);
  expect(flow(ctx).query).toBe(`${before}x`);
});
step("no project is added", (ctx: World) => {
  expect(flow(ctx).open).toBe(true);
  expect(recorded(ctx, "createProject")).toEqual([]);
});

step(
  "the user is browsing for a local folder at {string}",
  async (ctx: ProjectsWorld, path: string) => {
    env(ctx).folders["/home/sam/"] = ["Archive", "Creations"];
    env(ctx).folders["/home/sam/Creations/"] = ["Paintings", "Songs"];
    await browseLocal(ctx);
    await fillField(ctx, path);
  },
);
step("the folder {string} is highlighted", highlight);
step("the user presses Tab", async (ctx: World) => {
  await pressKey(ctx, "Tab");
  await settle(ctx);
});
step("the folders inside {string} are listed", async (ctx: ProjectsWorld, name: string) => {
  const inside = env(ctx).folders[`/home/sam/${name}/`]!;
  const frame = await settle(ctx);
  expect(titles(ctx)).toEqual(["..", ...inside]);
  for (const folder of inside) expect(frame).toContain(folder);
  expect(recorded(ctx, "createProject")).toEqual([]);
});

// --- A folder the MC refuses -------------------------------------------------------

const CONTAINER = "/home/sam/shop";
// `HalC2.Projects` (container_error/1).
const CONTAINER_REFUSAL =
  `${CONTAINER} holds a repository's worktrees but is not a checkout itself. ` +
  "Add one of its worktrees as the project instead.";

step(
  "a folder holds a bare repository and its worktrees but has no checkout of its own",
  (ctx: ProjectsWorld) => {
    env(ctx).folders["/home/sam/"] = ["shop"];
    env(ctx).folders[`${CONTAINER}/`] = ["main", "topic"];
    env(ctx).refused = { [CONTAINER]: CONTAINER_REFUSAL };
  },
);
step("the user adds the containing folder as a project", async (ctx: ProjectsWorld) => {
  await browseLocal(ctx);
  await fillField(ctx, CONTAINER);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});
step("the folder is refused and an actual worktree can be added", async (ctx: ProjectsWorld) => {
  expect(recorded(ctx, "createProject")).toEqual([[CONTAINER]]);
  expect(env(ctx).projects).toHaveLength(1);
  // All of the MC's reason, on as many rows as it needs.
  expect(words(await objectRows(ctx, "addProjectMessage"))).toBe(CONTAINER_REFUSAL);
  // Still at the folder: its worktrees are a step away.
  expect(flow(ctx).open).toBe(true);
  await fillField(ctx, `${CONTAINER}/`);
  expect(flow(ctx).messageLine).toBeNull();
  await highlight(ctx, "topic");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await submitPath(ctx);
  expect(recorded(ctx, "createProject").at(-1)).toEqual([`${CONTAINER}/topic`]);
  expect(env(ctx).projects.map((project) => project.title)).toContain("topic");
  expect(flow(ctx).open).toBe(false);
});

// --- Cloning -----------------------------------------------------------------------

const KINDS: Record<string, string> = {
  GitHub: "github",
  "Forgejo / Gitea": "forgejo",
  GitLab: "gitlab",
  Bitbucket: "bitbucket",
  "Azure DevOps": "azure-devops",
};

/** A provider as the MC reports it (`HalC2.SourceControl` discovery). */
const provider = (label: string, fields: { status?: string; auth?: string; detail?: string }) => ({
  kind: KINDS[label],
  label,
  status: fields.status ?? "available",
  version: none,
  installHint: `Install the ${label} command-line tool.`,
  detail: none,
  auth: {
    status: fields.auth ?? "authenticated",
    account: none,
    host: none,
    detail: fields.detail === undefined ? none : some(fields.detail),
  },
});

/** At "Clone destination" for `repository`, found on a signed-in provider. */
async function lookUp(ctx: ProjectsWorld, repository: string, label: string) {
  env(ctx).providers = Object.keys(KINDS).map((name) => provider(name, {}));
  const previous = ctx.prepare;
  ctx.prepare = () => {
    previous?.();
    ctx.fake!.override("lookupRepository", (async (kind: string, name: string) => ({
      provider: kind,
      nameWithOwner: name,
      url: `https://${kind}.example/${name}`,
      sshUrl: `git@${kind}.example:${name}.git`,
    })) as never);
  };
  await openAddProject(ctx);
  await chooseSource(ctx, `${label} repository`);
  await fillField(ctx, repository);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(recorded(ctx, "lookupRepository").at(-1)).toEqual([KINDS[label], repository]);
  expect(flow(ctx).step).toBe("destination");
}

// --- What a typed name finds ----------------------------------------------------------

step(
  "the current folder contains {string}, {string}, {string}, {string} and {string}",
  (ctx: RankWorld, ...folders: string[]) => {
    ctx.ranked = folders;
    // As the MC lists them: by name.
    const listed = [...folders, "docs"].toSorted();
    ctx.fake!.override("browseFilesystem", (async () => ({
      parentPath: "/home/sam",
      entries: listed.map((name) => ({ name, fullPath: `/home/sam/${name}` })),
    })) as never);
  },
);

step(
  /^the user searches for "([^"]+)" while choosing a (local project folder|clone destination)$/,
  async (ctx: RankWorld, text: string, destination: string) => {
    if (destination === "clone destination") {
      await openAddProject(ctx);
      await chooseSource(ctx, "Git URL");
      await fillField(ctx, "https://example.com/acme/shop.git");
      await pressKey(ctx, "Enter");
      await settle(ctx);
      expect(flow(ctx).step).toBe("destination");
    } else await browseLocal(ctx);
    await fillField(ctx, `~/${text}`);
  },
);

step("those folders are offered in that order", async (ctx: RankWorld) => {
  const offered = titles(ctx).filter((title) => title !== "..");
  expect(offered).toEqual(ctx.ranked!);
  const screen = await snapshot(ctx);
  const drawn = offered.map((name) => screen.search(new RegExp(`(?<![\\w/-])${name}(?![\\w-])`)));
  expect(drawn).not.toContain(-1);
  expect(drawn).toEqual(drawn.toSorted((a, b) => a - b));
});

step(
  /^the user looked up "([^"]+)" on (GitHub|Forgejo \/ Gitea|GitLab|Bitbucket|Azure DevOps)$/,
  lookUp,
);
// The MC reads the address (its own steps prove how); the client hands it over as pasted.
step("the user adds a GitLab project", async (ctx: ProjectsWorld) => {
  env(ctx).providers = Object.keys(KINDS).map((name) => provider(name, {}));
  const previous = ctx.prepare;
  ctx.prepare = () => {
    previous?.();
    ctx.fake!.override("lookupRepository", (async (kind: string, address: string) => {
      const { host, pathname } = new URL(address);
      const nameWithOwner = pathname.slice(1);
      const sshUrl = `git@${host}:${nameWithOwner}.git`;
      return { provider: kind, nameWithOwner, url: address, sshUrl };
    }) as never);
  };
  await openAddProject(ctx);
  await chooseSource(ctx, "GitLab repository");
  (ctx as { paste?: (text: string) => Promise<void> }).paste = async (address) => {
    await pasteText(ctx, address);
    await settle(ctx);
    expect(flow(ctx).query).toBe(address);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  };
});
step(
  "the MC looks up {string} on {string} and offers its clone addresses",
  async (ctx: ProjectsWorld, name: string, host: string) => {
    expect(recorded(ctx, "lookupRepository")).toEqual([["gitlab", `https://${host}/${name}`]]);
    expect(flow(ctx)).toMatchObject({ step: "destination", query: "~/app" });
    const frame = await settle(ctx);
    expect(frame).toContain(name);
    expect(frame).toContain(`git@${host}:${name}.git`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(recorded(ctx, "cloneRepository")).toEqual([[`git@${host}:${name}.git`, "~/app"]]);
  },
);

step("the user clones it", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
});
step(/^the repository is cloned over (HTTPS|SSH)$/, (ctx: World, transport: string) => {
  const [kind, name] = recorded(ctx, "lookupRepository").at(-1) as [string, string];
  const url =
    transport === "HTTPS" ? `https://${kind}.example/${name}` : `git@${kind}.example:${name}.git`;
  expect(recorded(ctx, "cloneRepository")).toEqual([[url, "~/shop"]]);
});

step(
  "the user is choosing where to clone {string} and the browsed folder holds {string}",
  async (ctx: ProjectsWorld, repository: string, folder: string) => {
    env(ctx).folders["/home/sam/"] = ["code", folder];
    await lookUp(ctx, repository, "GitHub");
  },
);
step("the user chooses the folder {string}", async (ctx: World, name: string) => {
  await highlight(ctx, name);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});
step(
  "the destination is that {string} folder and not {string}",
  async (ctx: World, folder: string, nested: string) => {
    expect(flow(ctx).query).toBe(`~/${folder}/`);
    expect(lineOf(await settle(ctx), "＋ ")).toContain(`~/${folder}/`);
    await submitPath(ctx);
    const [, destination] = recorded(ctx, "cloneRepository").at(-1) as [string, string];
    expect(destination).toBe(`/home/sam/${folder}`);
    expect(destination).not.toContain(nested);
  },
);

/** The client started afresh against an environment on `os`, choosing where to clone. */
async function cloneOn(ctx: ProjectsWorld, os: string, folder: string) {
  for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
  delete ctx.app;
  delete ctx.host;
  delete ctx.fake;
  env(ctx).folders["/home/sam/"] = [folder];
  ctx.prepare = () =>
    ctx.fake!.override("getServerConfig", (async () => ({
      settings: DEFAULT_SERVER_SETTINGS,
      environment: { environmentId: "env-1", platform: { os, arch: "arm64" } },
    })) as never);
  await lookUp(ctx, "acme/shop", "GitHub");
  await highlight(ctx, folder);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  return flow(ctx).query;
}
step(
  "the match ignores case where the environment's file system does",
  async (ctx: ProjectsWorld) => {
    expect(await cloneOn(ctx, "darwin", "Shop")).toBe("~/Shop/");
    expect(await cloneOn(ctx, "windows", "Shop")).toBe("~/Shop/");
    expect(await cloneOn(ctx, "linux", "Shop")).toBe("~/Shop/shop");
  },
);

// --- Sources -----------------------------------------------------------------------

const BITBUCKET_HINT = "Set HAL_C2_BITBUCKET_EMAIL and HAL_C2_BITBUCKET_API_TOKEN on the server.";

step(
  "GitLab is signed in, GitHub is installed but signed out, and Bitbucket is not installed",
  (ctx: ProjectsWorld) => {
    env(ctx).providers = [
      // What the MC says of a signed-out `gh` (`github_login/1`).
      provider("GitHub", {
        auth: "unauthenticated",
        detail: "Run `gh auth login` to sign in to GitHub.",
      }),
      provider("GitLab", {}),
      { ...provider("Bitbucket", { status: "missing" }), installHint: BITBUCKET_HINT },
    ];
  },
);
// The terminal client lists every host; the setting narrows the desktop's and the phone's lists.
step("GitLab and Bitbucket are turned on in Settings > Source control", () => {});
step("the user chooses to clone a repository", openAddProject);

const source = (ctx: World, title: string) => {
  const row = flow(ctx).rows.find((candidate) => candidate.title === title);
  if (!row) throw new Error(`"${title}" is not listed: ${titles(ctx).join(", ")}`);
  return row;
};
/** Choose a source that is not ready, and what the box then says in full. */
async function reasonFor(ctx: World, title: string) {
  expect(source(ctx, title).disabled).toBe(true);
  expect(lineOf(await settle(ctx), title)).toContain("setup required");
  await chooseSource(ctx, title);
  expect(flow(ctx).step).toBe("source");
  const said = words(await objectRows(ctx, "addProjectMessage"));
  expect(said).toBe(plain(flow(ctx).messageLine));
  return said;
}

step("the Git URL source is always ready", async (ctx: World) => {
  expect(source(ctx, "Git URL").disabled).toBe(false);
  expect(lineOf(await settle(ctx), "Git URL")).not.toContain("setup required");
});
step("GitLab is listed before GitHub and Bitbucket", async (ctx: World) => {
  const frame = await settle(ctx);
  const at = (title: string) => {
    const row = frame.split("\n").findIndex((line) => line.includes(title));
    expect(row).toBeGreaterThanOrEqual(0);
    return row;
  };
  expect(source(ctx, "GitLab repository").disabled).toBe(false);
  expect(at("GitLab repository")).toBeLessThan(at("Bitbucket repository"));
  expect(at("GitLab repository")).toBeLessThan(at("GitHub repository"));
});
step(
  "GitHub says it is not authenticated and points to source control settings",
  async (ctx: World) => {
    const said = await reasonFor(ctx, "GitHub repository");
    expect(said).toContain("GitHub is not authenticated. Open Source Control settings");
    expect(said).toContain("Run `gh auth login`");
  },
);
step("Bitbucket gives its install hint", async (ctx: World) => {
  expect(await reasonFor(ctx, "Bitbucket repository")).toBe(BITBUCKET_HINT);
});
step(
  "a provider the environment has not reported says to open source control settings and rescan",
  async (ctx: World) => {
    expect(await reasonFor(ctx, "Azure DevOps repository")).toBe(
      "Provider status unavailable. Open Source Control settings and rescan.",
    );
  },
);
