// tui/prompt.feature: context found by a trigger character ("/" commands,
// "$" skills, "@" files), file references as chips, and how a sent reference reads.
import { expect } from "bun:test";

import type { ServerProvider } from "@hal-c2/contracts";

import type { TuiComposerState, TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { vcsStatus } from "../gitWorld.ts";
import { chooseCommand, clickText } from "../threadUi.ts";
import { message, timelineText, updateThread, type ThreadWorld } from "../threadWorld.ts";
import { findObject, pressKey, settle, typeText, type World } from "../world.ts";
import { chooseInPicker } from "./controls.steps.ts";

const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const labels = (ctx: World) => select(ctx).options.map((option) => option.label);
const sent = (ctx: World) => ctx.fake!.calls.filter((call) => call.method === "sendReply");

const FILES = ["src/cart.ts", "src/checkout.ts", "README.md"];

export type PromptWorld = World & {
  offeredSkills?: string[];
  skillDescription?: string;
  typedIntoComposer?: string;
};

/** The thread's provider has commands and skills, and its workspace has files. */
export async function withContext(ctx: PromptWorld) {
  const offered = ctx.offeredSkills;
  const providers = PROVIDERS.map((provider) =>
    provider.instanceId === "codex"
      ? {
          ...provider,
          slashCommands: [
            { name: "review", description: "Review the working tree" },
            { name: "compact", description: "Summarise the conversation so far" },
          ],
          skills: offered
            ? offered.map((name) => ({
                name,
                path: `/skills/${name}`,
                enabled: true,
                ...(ctx.skillDescription ? { shortDescription: ctx.skillDescription } : {}),
              }))
            : [
                {
                  name: "release-notes",
                  path: "/skills/release-notes",
                  enabled: true,
                  shortDescription: "Draft release notes",
                },
                { name: "retired", path: "/skills/retired", enabled: false },
              ],
        }
      : provider,
  ) as unknown as ServerProvider[];
  ctx.fake!.server.providers = providers;
  ctx.fake!.override(
    "getServerConfig",
    async () =>
      ({
        settings: ctx.fake!.server.settings,
        providers,
      }) as never,
  );
  ctx.fake!.override(
    "listEntries",
    async () => FILES.map((path) => ({ path, kind: "file" })) as never,
  );
  await chooseCommand(ctx, "Refresh providers");
  await settle(ctx);
}

async function typeTrigger(ctx: World, trigger: string) {
  await withContext(ctx);
  expect(composer(ctx).text).toBe("");
  await typeText(ctx, trigger);
  await settle(ctx);
}

step(/^the user types "([/$@])" in the prompt$/, typeTrigger);

// composer/context-references.feature: the word after the trigger searches its picker.
step(/^the user types "@(\w+)" in the prompt$/, async (ctx: World, query: string) => {
  await withContext(ctx);
  ctx.fake!.override(
    "listEntries",
    async () =>
      [
        { path: "src", kind: "directory" },
        ...FILES.map((path) => ({ path, kind: "file" })),
      ] as never,
  );
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, query);
  await settle(ctx);
});

step(/^the user types "([^"]*)" into the composer$/, async (ctx: PromptWorld, text: string) => {
  ctx.typedIntoComposer = text;
  await withContext(ctx);
  // Key by key, as typed: a trigger character opens its picker and what
  // follows searches it, which one whole-string insert would skip past.
  for (const char of text) {
    await typeText(ctx, char);
    await settle(ctx);
  }
});

// context-references.feature: skills whose names start with a digit are still offered.
step(
  "the provider offers the skills {string} and {string}",
  (ctx: PromptWorld, first: string, second: string) => {
    ctx.offeredSkills = [first, second];
  },
);

step("the skill menu opens", async (ctx: PromptWorld) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "skills", searchable: true });
  // The expected search comes from what the scenario typed after "$", not
  // from the picker's own query, so wrong search routing fails here.
  const typedText = ctx.typedIntoComposer ?? "";
  const expectedSearch = typedText.slice(typedText.lastIndexOf("$") + 1);
  expect(select(ctx).query).toBe(expectedSearch);
  for (const name of ctx.offeredSkills ?? []) {
    if (name.startsWith(expectedSearch)) expect(labels(ctx)).toContain(`$${name}`);
  }
  expect((await objectRows(ctx, "selectOverlay")).join("\n")).toContain("$");
});

step("no slash command or skill suggestions are offered", (ctx: World) => {
  const { open, title } = select(ctx);
  expect(open && (title === "commands" || title === "skills")).toBe(false);
});

step(/^the user is offered files and folders matching "(\w+)"$/, (ctx: World, query: string) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "files" });
  expect(labels(ctx)).toContain(`${query}/`);
  expect(labels(ctx).some((label) => !label.endsWith("/"))).toBe(true);
  for (const label of labels(ctx)) expect(label).toContain(query);
});

const LISTS: Record<string, { title: string; labels: string[]; pick: string; text: string }> = {
  "slash commands": {
    title: "commands",
    labels: ["/review", "/compact", "/plan", "/default"],
    pick: "/compact",
    text: "/compact ",
  },
  // Only the skills that are switched on.
  skills: {
    title: "skills",
    labels: ["$release-notes"],
    pick: "$release-notes",
    text: "$release-notes ",
  },
  files: { title: "files", labels: FILES, pick: "src/checkout.ts", text: "@src/checkout.ts " },
};

step(
  /^a list of (slash commands|skills|files) opens to pick from$/,
  async (ctx: World, items: string) => {
    const list = LISTS[items]!;
    expect(select(ctx)).toMatchObject({ open: true, title: list.title, searchable: true });
    expect(labels(ctx)).toEqual(list.labels);
    const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
    for (const label of list.labels) expect(rows).toContain(label);
    // Typing narrows it, and the pick lands in the prompt where the trigger was.
    await typeText(ctx, list.pick.slice(1, 6));
    await settle(ctx);
    expect(labels(ctx)).toContain(list.pick);
    expect(labels(ctx).length).toBeLessThanOrEqual(list.labels.length);
    await chooseInPicker(ctx, list.pick);
    expect(select(ctx).open).toBe(false);
    expect(composer(ctx).text).toBe(list.text);
    expect(findObject(ctx, "composerInput").get("focus")).toBe(true);
  },
);

// --- A folder's own skills -------------------------------------------------------------

const folderSkill = (folder: string) => `${folder.split("/").pop()}-deploy`;

/** The thread's provider has no skills of its own; the MC reads each folder's when asked. */
async function skillsInFolders(ctx: World, folders: ReadonlyArray<string>) {
  let providers = PROVIDERS.map((provider) =>
    provider.instanceId === "codex"
      ? { ...provider, skills: [], slashCommands: [], workspaceSnapshots: [] }
      : provider,
  ) as unknown as ServerProvider[];
  ctx.fake!.server.providers = providers;
  ctx.fake!.override(
    "getServerConfig",
    async () =>
      ({
        settings: ctx.fake!.server.settings,
        providers,
      }) as never,
  );
  ctx.fake!.settings.on("server.refreshProviders", (payload) => {
    const { instanceId, cwd } = payload as { instanceId: string; cwd: string };
    if (!folders.includes(cwd)) return { providers };
    const snapshot = {
      cwd,
      checkedAt: "2026-11-11T12:00:00Z",
      slashCommands: [],
      skills: [{ name: folderSkill(cwd), path: `${cwd}/.codex/skills/deploy`, enabled: true }],
    };
    providers = providers.map((provider) =>
      provider.instanceId === instanceId
        ? { ...provider, workspaceSnapshots: [...(provider.workspaceSnapshots ?? []), snapshot] }
        : provider,
    ) as ServerProvider[];
    return { providers };
  });
  await chooseCommand(ctx, "Refresh providers");
  await settle(ctx);
}

step(
  /^the provider reports different skills for "([^"]+)" and for "([^"]+)"$/,
  (ctx: World, ...folders: string[]) => skillsInFolders(ctx, folders),
);

step(
  /^the user types "\$" in a thread working in "([^"]+)"$/,
  async (ctx: World, folder: string) => {
    // The Background's thread ("t1") moves to the folder.
    ctx.fake!.emitThread({ ...ctx.fake!.currentThread("t1")!, worktreePath: folder });
    await settle(ctx);
    await typeText(ctx, "$");
    await settle(ctx);
  },
);

step(/^only the skills reported for "([^"]+)" are offered$/, (ctx: World, folder: string) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "skills" });
  expect(labels(ctx)).toEqual([`$${folderSkill(folder)}`]);
  // The folder was read once, for the thread's provider and folder.
  expect(ctx.fake!.settings.callsTo("server.refreshProviders").map((call) => call.payload)).toEqual(
    [{ instanceId: "codex", cwd: folder }],
  );
});

const REMOVED_WORKTREE = "/worktrees/fix-cart";
const PROJECT_FOLDER = "/workspace/project-one";

// The MC says a worktree whose folder is gone is no checkout, and has nothing to read in it.
step("the thread's worktree was removed", async (ctx: World) => {
  ctx.fake!.setVcsStatus(vcsStatus());
  await skillsInFolders(ctx, [PROJECT_FOLDER]);
  ctx.fake!.emitThread({ ...ctx.fake!.currentThread("t1")!, worktreePath: REMOVED_WORKTREE });
  await settle(ctx);
  ctx.fake!.setVcsStatus(vcsStatus({ isRepo: false, refName: null }));
  await settle(ctx);
});

step('the user types "$" in the composer', async (ctx: World) => {
  await typeText(ctx, "$");
  await settle(ctx);
});

step("the project's skills are offered", async (ctx: World) => {
  const skill = `$${folderSkill(PROJECT_FOLDER)}`;
  expect(select(ctx)).toMatchObject({ open: true, title: "skills" });
  expect(labels(ctx)).toEqual([skill]);
  await chooseInPicker(ctx, skill);
  expect(composer(ctx).text).toBe(`${skill} `);
  // The thread keeps its worktree, which the MC makes again before the next turn.
  expect(ctx.fake!.currentThread("t1")!.worktreePath).toBe(REMOVED_WORKTREE);
});

// --- Chips ---------------------------------------------------------------------------

async function addReference(ctx: World, path: string) {
  await typeText(ctx, "@");
  await settle(ctx);
  await chooseInPicker(ctx, path);
}

step("the user added a file reference to the prompt", async (ctx: World) => {
  await withContext(ctx);
  await typeText(ctx, "Fix the rounding in ");
  await addReference(ctx, "src/cart.ts");
  expect(composer(ctx).text).toBe("Fix the rounding in @src/cart.ts ");
});

step("the reference shows as a chip", async (ctx: World) => {
  expect(composer(ctx).references).toEqual([{ path: "src/cart.ts", label: "@src/cart.ts" }]);
  const [row] = await objectRows(ctx, "composerReferences");
  expect(row!.trim()).toBe("× @src/cart.ts");
});

step("the user can remove it before sending", async (ctx: World) => {
  await clickText(ctx, "× @src/cart.ts");
  await settle(ctx);
  // The chip and its mention are gone; the rest of the prompt stays.
  expect(composer(ctx).references).toEqual([]);
  expect(composer(ctx).text).toBe("Fix the rounding in ");
  expect(findObject(ctx, "composerReferences").get("visible")).toBe(false);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sent(ctx)).toHaveLength(1);
  expect(sent(ctx)[0]!.args[1]).toBe("Fix the rounding in");
});

// --- Sent references ---------------------------------------------------------------------

step("the user sends a prompt with a file reference", async (ctx: ThreadWorld) => {
  await withContext(ctx);
  await typeText(ctx, "Fix the rounding in ");
  await addReference(ctx, "src/cart.ts");
  await typeText(ctx, "please");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sent(ctx)).toHaveLength(1);
  const text = sent(ctx)[0]!.args[1] as string;
  expect(text).toBe("Fix the rounding in [cart.ts](src/cart.ts) please");
  // The server echoes the turn's message into the thread.
  await updateThread(ctx, (detail) => ({
    messages: [...detail.messages, message("m-sent", "user", text, 1)],
  }));
  await settle(ctx);
});

step("the sent message shows the reference inline", async (ctx: World) => {
  expect(timelineText(ctx)).toContain("Fix the rounding in cart.ts please");
  expect(await settle(ctx)).toContain("Fix the rounding in cart.ts please");
  // The prompt is clear again: no chip is left behind.
  expect(composer(ctx).references).toEqual([]);
});

// --- A slash after other text, and a price after "$" ------------------------------------

step("the provider offers the skill {string}", (ctx: PromptWorld, name: string) => {
  ctx.offeredSkills = [name];
});

step("the provider offers a skill described as {string}", (ctx: PromptWorld, text: string) => {
  ctx.offeredSkills = ["release"];
  ctx.skillDescription = text;
});

// The terminal's ^B toggle is always there: the setting has nothing to switch on.
step("the Build and Plan toggle setting is on", () => {});

step("the skill {string} is offered", (ctx: World, name: string) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "skills" });
  expect(labels(ctx)).toContain(`/skill:${name}`);
});

// The highlighted entry of what is open: a picker, or a menu (threads/search.feature).
step("the user chooses it", async (ctx: World) => {
  await settle(ctx);
  expect(select(ctx).open || ctx.host!.state.get("contextMenu") !== null).toBe(true);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the draft reads {string} followed by the skill {string}",
  async (ctx: World, before: string, name: string) => {
    await settle(ctx);
    expect(select(ctx).open).toBe(false);
    expect(composer(ctx).text).toBe(`${before}$${name} `);
  },
);

step("no skill menu opens", (ctx: World) => {
  const { open, title } = select(ctx);
  expect(open && title === "skills").toBe(false);
});

step(
  "pressing Enter sends the draft with {string} as typed",
  async (ctx: PromptWorld, typed: string) => {
    expect(composer(ctx).text).toBe(typed);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(select(ctx).open).toBe(false);
    expect(sent(ctx).map((call) => call.args[1])).toEqual([typed]);
  },
);
