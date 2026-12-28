// files/adding-projects.feature: the folder browser opened again, a path pasted as a file manager
// or a shell writes it, and folder names macOS stores decomposed.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { recorded } from "../threadWorld.ts";
import { pasteText, pressKey, settle, type World } from "../world.ts";
import {
  chooseSource,
  env,
  fillField,
  flow,
  openAddProject,
  type ProjectsWorld,
} from "./projects.steps.ts";

const titles = (ctx: World) => flow(ctx).rows.map((row) => row.title);

async function browse(ctx: ProjectsWorld, path = "~/") {
  await openAddProject(ctx);
  await chooseSource(ctx, "Local folder");
  if (path !== "~/") await fillField(ctx, path);
}
/** Out of the flow, a step at a time. */
async function leave(ctx: World) {
  for (let left = 4; left > 0 && flow(ctx).open; left -= 1) await pressKey(ctx, "Esc");
  expect(flow(ctx).open).toBe(false);
}

// --- Opened again --------------------------------------------------------------------

step(
  "the user browsed {string} and closed the folder browser",
  async (ctx: ProjectsWorld, path: string) => {
    env(ctx).folders[`${path}/`] = ["alpha", "gone"];
    await browse(ctx, `${path}/`);
    expect(titles(ctx)).toEqual(["..", "alpha", "gone"]);
    await leave(ctx);
  },
);
step("the folder {string} was created outside HAL-C2", (ctx: ProjectsWorld, path: string) => {
  const slash = path.lastIndexOf("/") + 1;
  env(ctx).folders[path.slice(0, slash)] = ["alpha", path.slice(slash)];
});
step(
  "the user reopens the folder browser at {string} some seconds later",
  async (ctx: ProjectsWorld, path: string) => {
    await browse(ctx, `${path}/`);
    // "gone" was removed meanwhile.
    expect(titles(ctx)).toEqual(["..", ...env(ctx).folders[`${path}/`]!]);
    expect(titles(ctx)).not.toContain("gone");
  },
);
// "{string} is listed" is in threads.steps.ts.

// --- Pasted paths --------------------------------------------------------------------

step("{string} and {string} are folders", (ctx: ProjectsWorld, first: string, second: string) => {
  for (const path of [first, second]) {
    const slash = path.lastIndexOf("/") + 1;
    (env(ctx).folders[path.slice(0, slash)] ??= []).push(path.slice(slash));
  }
});
step(
  /^the user pastes (.+) while adding a local folder$/,
  async (ctx: ProjectsWorld, path: string) => {
    await browse(ctx);
    // The field starts at the home folder: the path is pasted after it.
    await pasteText(ctx, path);
  },
);
step("the folder to add is {string}", async (ctx: World, folder: string) => {
  expect(flow(ctx).query).toBe(folder);
  expect((await settle(ctx)).split("\n").find((l) => l.includes("＋ "))).toContain(`＋ ${folder} `);
  // Pasted once more after itself, the field shows the same folder.
  await pasteText(ctx, `'${folder.replaceAll("'", "'\\''")}'`);
  expect(flow(ctx).query).toBe(folder);
  expect((await settle(ctx)).split("\n").find((l) => l.includes("＋ "))).toContain(`＋ ${folder} `);
});
step("no folder is offered to be created", async (ctx: World) => {
  const folder = flow(ctx).query;
  expect(flow(ctx).actionLabel).toBe("Add");
  expect(titles(ctx)).toEqual(["..", folder.slice(folder.lastIndexOf("/") + 1)]);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(recorded(ctx, "createProject")).toEqual([[folder]]);
});

// --- Unicode names -------------------------------------------------------------------

step(
  "the folder {string} exists on disk in decomposed Unicode (NFD)",
  (ctx: ProjectsWorld, name: string) => {
    expect(name.normalize("NFD")).not.toBe(name.normalize("NFC"));
    env(ctx).folders["/home/sam/"] = ["Documents", name.normalize("NFD")];
  },
);
step(
  "the user types {string} or {string} in the Add project or clone folder picker",
  async (ctx: ProjectsWorld, start: string, name: string) => {
    await browse(ctx);
    for (const typed of [start, name]) {
      await fillField(ctx, `~/${typed.normalize("NFC")}`);
      expect(titles(ctx)).toEqual([name.normalize("NFD")]);
    }
  },
);
step(
  "{string} matches and is offered to add or clone into using its on-disk path",
  async (ctx: ProjectsWorld, name: string) => {
    const onDisk = `/home/sam/${name.normalize("NFD")}`;
    expect(flow(ctx).actionLabel).toBe("Add");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(recorded(ctx, "createProject")).toEqual([[onDisk]]);

    await openAddProject(ctx);
    await chooseSource(ctx, "Git URL");
    await fillField(ctx, "https://example.com/acme/shop.git");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(flow(ctx).step).toBe("destination");
    await fillField(ctx, `~/${name.normalize("NFC")}`);
    expect(flow(ctx).actionLabel).toBe("Clone");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(recorded(ctx, "cloneRepository")).toEqual([
      ["https://example.com/acme/shop.git", onDisk],
    ]);
  },
);
step(
  "if an exact literal match also exists, the literal match wins first",
  async (ctx: ProjectsWorld) => {
    const [, decomposed] = env(ctx).folders["/home/sam/"]!;
    const literal = decomposed!.normalize("NFC");
    // The decomposed one is listed first, so the order does not decide.
    env(ctx).folders["/home/sam/"] = [decomposed!, literal];
    await browse(ctx);
    await fillField(ctx, `~/${literal}`);
    expect(titles(ctx)).toEqual([decomposed!, literal]);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(recorded(ctx, "createProject").at(-1)).toEqual([`/home/sam/${literal}`]);
  },
);
