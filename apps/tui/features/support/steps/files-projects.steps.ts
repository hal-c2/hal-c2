// Projects from the terminal (features/files/): removing one, its actions
// (run, add, edit, delete, shortcuts), and what its hal-c2.json offers. The
// project page is the `projects` settings section, opened from the palette.
import { expect } from "bun:test";
import type { ProjectScript, ProjectScriptIcon } from "@hal-c2/contracts";

import type { TuiClient } from "../../../src/connection.ts";
import type { TuiNewThreadState, TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import {
  addProject,
  addThread,
  autoSettleSweep,
  change,
  env,
  flush,
  projectNamed,
  threadNamed,
  ui,
} from "../environment.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { ensureConnected, type AgentSandboxWorld } from "./settings-agent-sandbox.steps.ts";
import { projectsMc, scriptsOf, writeProjectFile, type ScriptedProject } from "../projectsWorld.ts";
import { chooseRow, fillField, pageText, sectionState, selectRow } from "../settingsWorld.ts";
import {
  chooseCommand,
  fromMenu,
  listedRow,
  palette,
  rowLineYs,
  selectThread,
  sidebar,
} from "../threadUi.ts";
import { deferred } from "../threadWorld.ts";
import { findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";

interface FilesWorld extends World {
  /** The thread a scenario's actions run in. */
  actionThread?: string;
  /** The project's actions before the step under test. */
  scriptsBefore?: ProjectScript[];
  /** The MC's running terminals by id, and whether each is stopped when its thread settles. */
  running?: Map<string, boolean>;
}

interface RemovalWorld extends World {
  /** The MC's answer to where a new thread goes, while it is out. */
  placing?: ReturnType<typeof deferred>;
}

const WORKTREE = "/work/shop/.worktrees/current";
const status = (ctx: World) => ctx.host!.state.get("status") as { kind: string; text: string };
const statusLabel = (ctx: World) => (ctx.host!.state.get("statusRow") as { label: string }).label;
const newThread = (ctx: World) => ctx.host!.state.get("newThread") as TuiNewThreadState | null;
const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method);
const writesTo = (ctx: World, thread: string, terminalId: string) =>
  ctx.fake!.terminals.get(`${threadNamed(ctx, thread).id}:${terminalId}`)?.writes ?? [];
const opened = (ctx: World, terminalId: string) =>
  callsTo(ctx, "terminalOpen")
    .map((call) => call.args[0] as Record<string, any>)
    .find((input) => input.terminalId === terminalId);

const script = (name: string, command: string, extra: Partial<ProjectScript> = {}) =>
  ({
    id: name.toLowerCase().replace(/[^a-z0-9]+/g, "-"),
    name,
    command,
    icon: "play",
    runOnWorktreeCreate: false,
    ...extra,
  }) as ProjectScript;

/** The client running on the environment, with the project side of the MC behind it. */
async function start(ctx: World) {
  projectsMc(ctx);
  await ui(ctx);
  await settle(ctx);
}

/** A thread of `project` is open (the scenario's own, or one made for it). */
async function inThread(ctx: FilesWorld, project = "shop"): Promise<string> {
  if (!ctx.actionThread) {
    const existing = env(ctx).threads.find(
      (thread) => thread.projectId === projectNamed(ctx, project).id,
    );
    ctx.actionThread = existing?.title ?? "Current work";
    if (!existing) {
      // `change` pushes the new thread to a client that is already connected.
      change(ctx, () => void addThread(ctx, ctx.actionThread!, { project }));
    }
  }
  await start(ctx);
  await selectThread(ctx, ctx.actionThread);
  await settle(ctx);
  return ctx.actionThread;
}

async function openProjectPage(ctx: World, project: string): Promise<void> {
  await start(ctx);
  // A page left open by an earlier step is closed first (Ctrl+P), as a user would.
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  await chooseCommand(ctx, "Project settings");
  await settle(ctx);
  expect(sectionState(ctx)).toMatchObject({ id: "projects", title: `project · ${project}` });
}

const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;

/** Run a project action by name: the palette's own entry for the one offered first, else the picker. */
async function runAction(ctx: FilesWorld, name: string): Promise<void> {
  await inThread(ctx);
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  if (scriptsOf(ctx, "shop").length === 1) {
    await chooseCommand(ctx, `Run ${name}`);
  } else {
    await chooseCommand(ctx, "Run a project script…");
    const index = select(ctx).options.findIndex((option) => option.label === name);
    expect(index, `no "${name}" among the scripts`).toBeGreaterThanOrEqual(0);
    for (let at = select(ctx).index; at < index; at += 1) await pressKey(ctx, "Down");
    for (let at = select(ctx).index; at > index; at -= 1) await pressKey(ctx, "Up");
    await pressKey(ctx, "Enter");
  }
  await settle(ctx);
}

// --- Environments -------------------------------------------------------------

step(
  "a connected environment {string} with the project {string} at {string}",
  (ctx: World, _machine: string, title: string, root: string) => {
    addProject(ctx, title).workspaceRoot = root;
    projectsMc(ctx);
  },
);

step("{string} has the action {string} running {string}", (ctx: World, project, name, command) => {
  projectsMc(ctx);
  scriptsOf(ctx, project).push(script(name, command));
});

step(
  "{string} already has an action {string} running {string}",
  (ctx: World, project, name, command) => {
    projectsMc(ctx);
    scriptsOf(ctx, project).push(script(name, command));
  },
);

// --- Removing a project ---------------------------------------------------------

step("{string} has {int} threads", (ctx: World, project: string, count: number) => {
  for (let index = 1; index <= count; index += 1) addThread(ctx, `Thread ${index}`, { project });
});

step("the user asks to remove {string}", async (ctx: World, project: string) => {
  await start(ctx);
  await chooseCommand(ctx, `Remove project ${project}…`);
  await settle(ctx);
  expect(select(ctx)).toMatchObject({
    open: true,
    title: `remove ${project}? its files on disk are kept`,
  });
});

/** What removing would do, as the question's "Remove" choice says it. */
const removal = (ctx: World) =>
  select(ctx).options.find((option) => option.label.startsWith("Remove "))?.description ?? "";
const question = (ctx: World) => (sectionState(ctx).confirm?.lines ?? []).join(" ");
/** The screen's words, borders dropped and wrapped lines joined. */
const screenWords = async (ctx: World) =>
  (await snapshot(ctx)).replace(/[│╭╮╰╯─]/g, " ").replace(/\s+/g, " ");

step(
  "the user is told {int} threads and their conversation history will be cleared",
  async (ctx: World, count: number) => {
    expect(removal(ctx)).toBe(`Clears its ${count} threads and their conversation history.`);
    expect(await screenWords(ctx)).toContain(removal(ctx));
    // Nothing was removed by asking.
    expect(projectsMc(ctx).mutations).toEqual([]);
  },
);

step(
  "{string} has threads whose provider kept its own session files",
  (ctx: World, project: string) => {
    for (const title of ["Cart totals", "Fix login"]) addThread(ctx, title, { project });
  },
);

step("the user is told the threads are deleted from HAL-C2", async (ctx: World) => {
  expect(removal(ctx)).toBe("Clears its 2 threads and their conversation history.");
  expect(await screenWords(ctx)).toContain(
    "Those threads and any archived threads are deleted from HAL-C2.",
  );
  expect(projectsMc(ctx).mutations).toEqual([]);
});

step("the user is told the provider's sessions are kept", async (ctx: World) => {
  expect(await screenWords(ctx)).toContain("The provider's own sessions are kept.");
});

step("the user is told the files on disk are kept", async (ctx: World) => {
  expect(select(ctx).title).toContain("its files on disk are kept");
  expect(await screenWords(ctx)).toContain("remove shop? its files on disk are kept");
  // Keeping it is the first answer.
  expect(select(ctx).options[select(ctx).index]?.label).toBe("Keep shop");
});

step("{string} has an unsent draft", async (ctx: World, project: string) => {
  await start(ctx);
  await pressKey(ctx, "Ctrl+N");
  await typeText(ctx, "Fix the checkout");
  await settle(ctx);
  expect(newThread(ctx)?.projectName).toBe(project);
  expect(sidebar(ctx).drafts).toHaveLength(1);
});

step("the user confirms removing {string}", async (ctx: World, project: string) => {
  await start(ctx);
  await chooseCommand(ctx, `Remove project ${project}…`);
  await settle(ctx);
  expect(select(ctx).options.map((option) => option.label)).toEqual([
    `Keep ${project}`,
    `Remove ${project}`,
  ]);
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "{string} is the project the user worked in most recently",
  async (ctx: RemovalWorld, project: string) => {
    const mc = projectsMc(ctx);
    env(ctx).machines.push(
      { id: "env-laptop", label: "laptop", online: true },
      { id: "env-desk", label: "desk", online: true },
    );
    addThread(ctx, "Old page", { project: "site" });
    addThread(ctx, "Cart totals", { project });
    for (const entry of env(ctx).projects) entry.machine = "laptop";
    await start(ctx);
    // The MC says yes before its list has dropped the project.
    ctx.fake!.override("deleteProject", async (projectId) => {
      mc.mutations.push({ type: "project.delete", projectId });
    });
    const id = projectNamed(ctx, project).id;
    ctx.placing = deferred();
    ctx.fake!.override("placeThread", async () => {
      await ctx.placing!.promise;
      return { environmentId: "env-laptop", projectId: id } as never;
    });
    await selectThread(ctx, "Cart totals");
    // A new thread there is on its way: which machine gets it is still being asked.
    await pressKey(ctx, "Ctrl+N");
    await typeText(ctx, "Fix the checkout");
    ctx.held = 1;
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "placeThread")).toHaveLength(1);
    expect(newThread(ctx)?.projectName).toBe(project);
  },
);

step(
  "the app does not land on a new thread for {string}, even before the list has caught up",
  async (ctx: RemovalWorld, project: string) => {
    const { id } = projectNamed(ctx, project);
    const elsewhere = async () => {
      expect(newThread(ctx)).toBeNull();
      expect(sidebar(ctx).projects.map((entry) => entry.displayName)).toEqual(["site"]);
      expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", title: "Old page" });
      // One the user starts now is in the project that is left.
      await pressKey(ctx, "Ctrl+N");
      await settle(ctx);
      expect(newThread(ctx)?.projectName).toBe("site");
      await pressKey(ctx, "Escape");
      await settle(ctx);
    };
    expect(projectsMc(ctx).mutations).toEqual([{ type: "project.delete", projectId: id }]);
    expect(ctx.fake!.latestShell().projects.map((entry) => entry.id as string)).toContain(id);
    await elsewhere();
    change(ctx, (next) => {
      next.projects.splice(
        next.projects.findIndex((entry) => entry.id === id),
        1,
      );
      next.threads = next.threads.filter((thread) => thread.projectId !== id);
    });
    await settle(ctx);
    await elsewhere();
  },
);

step(
  "a new thread that was already being started for {string} is not created",
  async (ctx: RemovalWorld, _project: string) => {
    ctx.placing!.resolve(undefined);
    ctx.held = 0;
    await settle(ctx);
    expect(callsTo(ctx, "createThread")).toEqual([]);
    expect(status(ctx)).toMatchObject({ kind: "error" });
    expect(status(ctx).text).toContain("its project was removed");
    // What it said is not lost: the next new thread has it.
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(findObject(ctx, "composerInput").get("text")).toBe("Fix the checkout");
  },
);

step("{string} is no longer listed for {string}", async (ctx: World, project: string) => {
  const screen = await settle(ctx);
  expect(projectsMc(ctx).mutations).toEqual([
    expect.objectContaining({ type: "project.delete", projectId: "p-shop" }),
  ]);
  expect(sidebar(ctx).projects.map((entry) => entry.displayName)).not.toContain(project);
  expect(env(ctx).projects).toEqual([]);
  // Nothing of it is left on screen, and the user is told its folder was not touched.
  expect(
    screen
      .split("\n")
      .filter((line) => !line.includes(`Removed ${project}`))
      .join("\n"),
  ).not.toContain(project);
  expect(status(ctx)).toEqual({
    kind: "success",
    text: `Removed ${project}; /home/sam/shop is untouched.`,
  });
});

step("the draft for {string} is gone", async (ctx: World, _project: string) => {
  await settle(ctx);
  expect(newThread(ctx)).toBeNull();
  expect(sidebar(ctx).drafts).toEqual([]);
  expect((ctx.host!.state.get("page") as { kind: string }).kind).not.toBe("draft");
});

step("{string} is still listed for {string}", async (ctx: World, project: string) => {
  await settle(ctx);
  expect(sidebar(ctx).projects.map((entry) => entry.displayName)).toContain(project);
  expect(env(ctx).projects.map((entry) => entry.title)).toContain(project);
  // The question is closed.
  expect(select(ctx).open).toBe(false);
});

step("the environment refuses to change projects with {string}", (ctx: World, reason: string) => {
  projectsMc(ctx).refusal = reason;
});

// The terminal's toast is its status line: the title, then what the environment said.
step(
  "the user sees an {string} toast {string} saying {string}",
  async (ctx: World, kind: string, title: string, message: string) => {
    const screen = await settle(ctx);
    expect(status(ctx)).toEqual({ kind, text: `${title}: ${message}` });
    expect(screen).toContain(statusLabel(ctx));
  },
);

// --- Running actions ------------------------------------------------------------

step(
  "the user is looking at a thread in {string} on a worktree",
  async (ctx: FilesWorld, project: string) => {
    ctx.actionThread = "Current work";
    addThread(ctx, ctx.actionThread, { project, branch: "feature/cart", worktreePath: WORKTREE });
    await inThread(ctx, project);
  },
);

step("the user runs the action {string}", (ctx: FilesWorld, name: string) => runAction(ctx, name));

step("a terminal in the worktree runs {string}", async (ctx: FilesWorld, command: string) => {
  await settle(ctx);
  expect(opened(ctx, "term-1")).toMatchObject({ cwd: WORKTREE, worktreePath: WORKTREE });
  expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([`${command}\r`]);
  // The drawer shows it without taking the keys from the prompt.
  expect(ctx.host!.state.get("terminal")).toMatchObject({ open: true, activeId: "term-1" });
  expect(ctx.host!.state.get("mode")).toBe("compose");
});

step("the command knows the project folder and the worktree folder", (ctx: FilesWorld) => {
  const root = projectNamed(ctx, "shop").workspaceRoot;
  const wanted = { HAL_C2_PROJECT_ROOT: root, HAL_C2_WORKTREE_PATH: WORKTREE };
  expect(opened(ctx, "term-1")?.env).toMatchObject(wanted);
  // The shell the drawer attached to starts with them too.
  const terminal = ctx.fake!.terminals.get(`${threadNamed(ctx, ctx.actionThread!).id}:term-1`);
  expect((terminal?.attach as { env?: unknown } | null)?.env).toMatchObject(wanted);
});

step("the thread's terminal is running a command", async (ctx: FilesWorld) => {
  const thread = await inThread(ctx);
  ctx.fake!.emitTerminalMetadata({
    type: "upsert",
    terminal: {
      threadId: threadNamed(ctx, thread).id,
      terminalId: "term-1",
      cwd: projectNamed(ctx, "shop").workspaceRoot,
      worktreePath: null,
      status: "running",
      pid: 41,
      exitCode: null,
      exitSignal: null,
      hasRunningSubprocess: true,
      label: "bun test --watch",
      updatedAt: "2026-07-15T12:00:00.000Z",
    },
  } as never);
  await settle(ctx);
});

// The MC tells a prompt's helpers from a command (`terminals/process.ex`) and says so in the
// terminal's metadata. The terminal's own part: such a terminal marks nothing as working, and
// the next project action runs in it rather than beside it.
step(
  "{string} has one terminal waiting at an idle prompt",
  async (ctx: FilesWorld, title: string) => {
    ctx.actionThread = title;
    projectsMc(ctx);
    scriptsOf(ctx, "shop").push(script("Dev", "bun dev"));
    await inThread(ctx);
    ctx.fake!.emitTerminalMetadata({
      type: "snapshot",
      terminals: [
        {
          threadId: threadNamed(ctx, title).id,
          terminalId: "term-1",
          cwd: projectNamed(ctx, "shop").workspaceRoot,
          worktreePath: null,
          status: "running",
          pid: 41,
          exitCode: null,
          exitSignal: null,
          hasRunningSubprocess: false,
          label: "zsh",
          updatedAt: "2026-07-15T12:00:00.000Z",
        },
      ],
    } as never);
    await settle(ctx);
  },
);

step("{string} is not shown as busy", async (ctx: FilesWorld, title: string) => {
  const { thread } = listedRow(ctx, title)!;
  expect(thread.statusLabel ?? "").not.toMatch(/working|running|busy/i);
  const lines = (await snapshot(ctx)).split("\n");
  const drawn = rowLineYs(ctx, title).map((y) => lines[y]);
  expect(drawn.length).toBeGreaterThan(0);
  expect(drawn.join("\n")).not.toMatch(/working|running|busy/i);
  await runAction(ctx, "Dev");
  expect(writesTo(ctx, title, "term-1")).toEqual(["bun dev\r"]);
  const { tabs } = ctx.host!.state.get("terminal") as { tabs: Array<{ id: string }> };
  expect(tabs.map((tab) => tab.id)).toEqual(["term-1"]);
});

step("{string} runs in a new terminal", async (ctx: FilesWorld, command: string) => {
  await settle(ctx);
  expect(opened(ctx, "term-2")).toBeDefined();
  expect(writesTo(ctx, ctx.actionThread!, "term-2")).toEqual([`${command}\r`]);
  expect(ctx.host!.state.get("terminal")).toMatchObject({ open: true, activeId: "term-2" });
});

step("the busy terminal keeps running", (ctx: FilesWorld) => {
  expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([]);
  expect(callsTo(ctx, "terminalClose")).toEqual([]);
  expect(callsTo(ctx, "terminalRestart")).toEqual([]);
  const tabs = (ctx.host!.state.get("terminal") as { tabs: Array<{ id: string }> }).tabs;
  expect(tabs.map((tab) => tab.id)).toEqual(["term-1", "term-2"]);
});

// "mod+shift+d", as the server resolves it for a `script.<id>.run` rule.
step("{string} has the shortcut {string}", (ctx: World, name: string, shortcut: string) => {
  const parts = shortcut.toLowerCase().split("+");
  env(ctx).keybindings.push({
    command: `script.${script(name, "").id}.run`,
    shortcut: {
      key: parts.at(-1)!,
      metaKey: false,
      ctrlKey: parts.includes("ctrl"),
      shiftKey: parts.includes("shift"),
      altKey: parts.includes("alt"),
      modKey: parts.includes("mod"),
    },
  });
});

step(
  "the user presses {string} in a thread of {string}",
  async (ctx: FilesWorld, shortcut: string, project: string) => {
    // Ctrl+Shift+D differs from Ctrl+D only for a terminal that reports every modifier.
    ctx.kittyKeyboard = true;
    await inThread(ctx, project);
    expect(ctx.host!.state.get("mode")).toBe("compose");
    // `mod` is Ctrl in a terminal.
    await pressKey(ctx, shortcut.replace(/^mod\+/i, "Ctrl+"));
    await settle(ctx);
  },
);

step("{string} runs in the thread's terminal", async (ctx: FilesWorld, command: string) => {
  await settle(ctx);
  expect(opened(ctx, "term-1")).toMatchObject({
    threadId: threadNamed(ctx, ctx.actionThread!).id,
    cwd: projectNamed(ctx, "shop").workspaceRoot,
  });
  expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([`${command}\r`]);
  // The chord ran the action; nothing was typed into the prompt.
  expect((ctx.host!.state.get("composer") as { text: string }).text).toBe("");
});

step("terminals cannot be opened for the thread", async (ctx: FilesWorld) => {
  await inThread(ctx);
  ctx.fake!.override("terminalOpen", () =>
    Promise.reject(new Error("Terminal limit reached on this machine")),
  );
});

step(
  "the user is told the action {string} failed to run",
  async (ctx: FilesWorld, name: string) => {
    const screen = await settle(ctx);
    expect(status(ctx)).toEqual({
      kind: "error",
      text: `Failed to run action "${name}": Terminal limit reached on this machine`,
    });
    expect(screen).toContain(statusLabel(ctx));
    expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([]);
  },
);

// --- Adding, editing and removing actions ------------------------------------------

async function fillNewAction(
  ctx: FilesWorld,
  input: { name?: string; command?: string; icon?: ProjectScriptIcon },
): Promise<void> {
  ctx.scriptsBefore = [...scriptsOf(ctx, "shop")];
  await openProjectPage(ctx, "shop");
  await chooseRow(ctx, "+ Add an action");
  expect(sectionState(ctx).title).toBe("project · shop · new action");
  if (input.name !== undefined) {
    await chooseRow(ctx, "Name");
    await fillField(ctx, input.name);
  }
  if (input.command !== undefined) {
    await chooseRow(ctx, "Command");
    await fillField(ctx, input.command);
  }
  for (let guard = 0; guard < 6 && input.icon !== undefined; guard += 1) {
    if (pageText(ctx).includes(`Icon`) && new RegExp(`Icon\\s+${input.icon}`).test(pageText(ctx))) {
      break;
    }
    await chooseRow(ctx, "Icon");
  }
  await chooseRow(ctx, "Add action");
  await settle(ctx);
}

step(
  "the user adds an action named {string} running {string} with the test icon",
  (ctx: FilesWorld, name: string, command: string) =>
    fillNewAction(ctx, { name, command, icon: "test" }),
);

step("{string} has the action {string}", async (ctx: World, project: string, name: string) => {
  await settle(ctx);
  const added = scriptsOf(ctx, project).find((entry) => entry.name === name);
  expect(added).toMatchObject({ name, command: "bun test", icon: "test", id: "test" });
  // Back on the project's page, it is listed with its command.
  expect(sectionState(ctx).title).toBe(`project · ${project}`);
  expect(pageText(ctx)).toMatch(new RegExp(`${name}\\s+bun test`));
});

step("{string} can be run", async (ctx: FilesWorld, name: string) => {
  const command = scriptsOf(ctx, "shop").find((entry) => entry.name === name)!.command;
  await runAction(ctx, name);
  expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([`${command}\r`]);
});

step(/^the user adds an action with (no name|no command)$/, (ctx: FilesWorld, missing: string) =>
  fillNewAction(ctx, missing === "no name" ? { command: "bun test" } : { name: "Test" }),
);

step("no action is added", async (ctx: FilesWorld) => {
  await settle(ctx);
  expect(projectsMc(ctx).mutations).toEqual([]);
  expect(scriptsOf(ctx, "shop")).toEqual(ctx.scriptsBefore!);
  // The form is still open, saying what is missing.
  expect(sectionState(ctx).title).toBe("project · shop · new action");
  expect(pageText(ctx)).toMatch(/(Name|Command) is required\./);
});

step(
  "the user changes the command of {string} to {string}",
  async (ctx: World, name: string, command: string) => {
    await openProjectPage(ctx, "shop");
    await chooseRow(ctx, name);
    await chooseRow(ctx, "Command");
    await fillField(ctx, command);
    await settle(ctx);
  },
);

step("{string} runs {string}", async (ctx: FilesWorld, name: string, command: string) => {
  expect(scriptsOf(ctx, "shop").find((entry) => entry.name === name)?.command).toBe(command);
  expect(pageText(ctx)).toContain(command);
  await runAction(ctx, name);
  expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([`${command}\r`]);
});

step("the user deletes the action {string}", async (ctx: World, name: string) => {
  await openProjectPage(ctx, "shop");
  await chooseRow(ctx, name);
  await chooseRow(ctx, "Delete action…");
});

step(
  "the user is asked to confirm deleting {string} because it cannot be undone",
  async (ctx: World, name: string) => {
    expect(ctx.host!.state.get("mode")).toBe("sectionConfirm");
    expect(question(ctx)).toBe(`Delete action "${name}"? This cannot be undone.`);
    expect(await snapshot(ctx)).toContain(`Delete action "${name}"? This cannot be undone.`);
    expect(projectsMc(ctx).mutations).toEqual([]);
    expect(scriptsOf(ctx, "shop").map((entry) => entry.name)).toContain(name);
  },
);

step("{string} no longer has the action {string}", async (ctx: World, project, name) => {
  await settle(ctx);
  expect(scriptsOf(ctx, project).map((entry) => entry.name)).not.toContain(name);
  expect(sectionState(ctx).title).toBe(`project · ${project}`);
  expect(pageText(ctx)).not.toContain(name);
  await pressKey(ctx, "Ctrl+P");
  await pressKey(ctx, "Ctrl+K");
  await flush(ctx);
  expect(palette(ctx).commands.map((entry) => entry.title)).not.toContain(`Run ${name}`);
});

// --- As a thread settles ---------------------------------------------------------

/** The page as one line: a value that wraps reads on. */
const pageLine = (ctx: World) => pageText(ctx).replace(/\s+/g, " ");

step(
  "{string} of {string} runs in the thread's worktree when the thread settles",
  (ctx: World, name: string, project: string) => {
    projectsMc(ctx);
    scriptsOf(ctx, project).push(
      script(name, "bin/teardown", { runOnSettle: true, stopOnSettle: true, icon: "configure" }),
      script("Stop db", "docker compose stop db", { runOnWorktreeCreate: true, icon: "debug" }),
    );
  },
);

step("the user makes {string} run when a thread settles", async (ctx: FilesWorld, name: string) => {
  await openProjectPage(ctx, "shop");
  ctx.scriptsBefore = scriptsOf(ctx, "shop").map((entry) => ({ ...entry }));
  expect(pageLine(ctx)).toMatch(/Teardown bin\/teardown · runs when a thread settles · stops when/);
  await chooseRow(ctx, name);
  // Whose place it takes is said before it is taken.
  expect(pageLine(ctx)).toMatch(/Run when a thread settles Off · Teardown runs then/);
  await chooseRow(ctx, "Run when a thread settles");
  await settle(ctx);
});

step("{string} runs when a thread settles", async (ctx: FilesWorld, name: string) => {
  // One save gives it to one and takes it from the other, and leaves the rest of both alone.
  expect(projectsMc(ctx).mutations).toHaveLength(1);
  expect(scriptsOf(ctx, "shop")).toEqual(
    ctx.scriptsBefore!.map((entry) =>
      entry.name === "Dev" ? entry : { ...entry, runOnSettle: entry.name === name },
    ),
  );
  expect(pageLine(ctx)).toMatch(/Run when a thread settles On · in the thread's worktree/);
  expect(status(ctx).text).toBe(`${name} runs when a thread settles; Teardown no longer does.`);
});

step(/^"([^"+]*)" no longer does$/, async (ctx: FilesWorld, name: string) => {
  await openProjectPage(ctx, "shop");
  expect(pageLine(ctx)).toContain(`${name} bin/teardown · stops when its thread settles Stop db`);
  expect(pageLine(ctx)).toContain("stop db · setup script · runs when a thread settles +");
  // The way back: none runs then.
  await chooseRow(ctx, "Stop db");
  await chooseRow(ctx, "Run when a thread settles");
  await settle(ctx);
  expect(scriptsOf(ctx, "shop").filter((entry) => entry.runOnSettle)).toEqual([]);
  expect(pageLine(ctx)).toMatch(/Run when a thread settles Off Stop/);
});

/** The MC's rule: a shell takes the mark of what starts it, and an open without it drops it. */
function runTerminals(ctx: FilesWorld): Map<string, boolean> {
  if (ctx.running) return ctx.running;
  const running = (ctx.running = new Map<string, boolean>());
  const attach: TuiClient["subscribeTerminal"] = ctx.fake!.override(
    "subscribeTerminal",
    (input, onEvent, onRefused) => {
      if (!running.has(input.terminalId)) {
        running.set(input.terminalId, input.stopsOnSettle?.() ?? false);
      }
      return attach(input, onEvent, onRefused);
    },
  );
  const open: TuiClient["terminalOpen"] = ctx.fake!.override("terminalOpen", (input) => {
    if (!running.has(input.terminalId)) running.set(input.terminalId, input.stopOnSettle ?? false);
    else if (input.stopOnSettle === false) running.set(input.terminalId, false);
    return open(input);
  });
  return running;
}

const DEV_OUTPUT = "ready on port 5173";
const terminalOf = (ctx: FilesWorld, id: string) =>
  ctx.fake!.terminals.get(`${threadNamed(ctx, ctx.actionThread!).id}:${id}`)!;
const terminalView = (ctx: World) =>
  ctx.host!.state.get("terminal") as { activeId: string | null; tabs: Array<{ id: string }> };

step(
  "{string} of {string} is set to stop when its thread settles",
  async (ctx: World, name: string, project: string) => {
    await openProjectPage(ctx, project);
    await chooseRow(ctx, name);
    expect(pageLine(ctx)).toMatch(/Stop when its thread settles Off/);
    await chooseRow(ctx, "Stop when its thread settles");
    await settle(ctx);
    expect(pageLine(ctx)).toMatch(/Stop when its thread settles On · in a terminal of its own/);
    expect(scriptsOf(ctx, project)).toMatchObject([{ name, stopOnSettle: true }]);
    await openProjectPage(ctx, project);
    expect(pageLine(ctx)).toContain("bun dev · stops when its thread settles");
    ctx.host!.dispatch("section.close");
  },
);

step(
  "the user ran {string} in a thread of {string}, and its dev server is running",
  async (ctx: FilesWorld, name: string, project: string) => {
    const running = runTerminals(ctx);
    await inThread(ctx, project);
    // The user's own terminal comes first, idle at its prompt: the action must not take it.
    await chooseCommand(ctx, "Show terminal");
    await settle(ctx);
    ctx.host!.dispatch("terminal.toggle");
    await runAction(ctx, name);
    expect(writesTo(ctx, ctx.actionThread!, "term-1")).toEqual([]);
    expect(writesTo(ctx, ctx.actionThread!, "term-2")).toEqual(["bun dev\r"]);
    expect([...running]).toEqual([
      ["term-1", false],
      ["term-2", true],
    ]);
    ctx.fake!.emitTerminalMetadata({
      type: "snapshot",
      terminals: ["term-1", "term-2"].map((terminalId) => ({
        threadId: threadNamed(ctx, ctx.actionThread!).id,
        terminalId,
        cwd: projectNamed(ctx, project).workspaceRoot,
        worktreePath: null,
        status: "running",
        pid: 41,
        exitCode: null,
        exitSignal: null,
        hasRunningSubprocess: terminalId === "term-2",
        label: "bun dev",
        updatedAt: "2026-07-15T12:00:00.000Z",
      })),
    } as never);
    await settle(ctx);
  },
);

step(
  /^the thread settles (by the user's hand|automatically after a day)$/,
  async (ctx: FilesWorld, how: string) => {
    const { id: threadId } = threadNamed(ctx, ctx.actionThread!);
    if (how.startsWith("by")) await fromMenu(ctx, ctx.actionThread!, "Settle thread");
    else autoSettleSweep(ctx);
    expect(threadNamed(ctx, ctx.actionThread!).settledOverride).toBe("settled");
    // The MC closes the marked ones and keeps their output (terminal.ex, `settled`).
    for (const [terminalId, stops] of ctx.running!) {
      if (!stops) continue;
      ctx.running!.delete(terminalId);
      terminalOf(ctx, terminalId).emit({ type: "closed", threadId, terminalId } as never);
      ctx.fake!.emitTerminalMetadata({ type: "remove", threadId, terminalId } as never);
    }
    await settle(ctx);
  },
);

step("{string}'s terminal and the processes it started are stopped", async (ctx: FilesWorld) => {
  expect([...ctx.running!.keys()]).toEqual(["term-1"]);
  // The client let go of it, and asked nothing of its own: a close would drop the output.
  expect(terminalOf(ctx, "term-2").listener).toBeNull();
  expect(callsTo(ctx, "terminalClose")).toEqual([]);
  expect(terminalView(ctx).tabs.map((tab) => tab.id)).not.toContain("term-2");
});

step("its output can still be read", async (ctx: FilesWorld) => {
  // What the MC answers an attach to a stopped terminal with.
  const attach: TuiClient["subscribeTerminal"] = ctx.fake!.override(
    "subscribeTerminal",
    (input, onEvent, onRefused) => {
      const stop = attach(input, onEvent, onRefused);
      if (input.terminalId === "term-2") {
        onEvent({
          type: "snapshot",
          snapshot: { status: "running", pid: 2, history: `${DEV_OUTPUT}\r\n`, sequence: 0 },
        } as never);
      }
      return stop;
    },
  );
  await selectThread(ctx, ctx.actionThread!);
  ctx.host!.dispatch("terminal.toggle");
  if (!(ctx.host!.state.get("terminal") as { open: boolean }).open) {
    ctx.host!.dispatch("terminal.toggle");
  }
  await settle(ctx);
  expect(terminalView(ctx).tabs.map((tab) => tab.id)).toEqual(["term-1", "term-2"]);
  while (terminalView(ctx).activeId !== "term-2") ctx.host!.dispatch("terminal.next");
  expect(await settle(ctx)).toContain(DEV_OUTPUT);
});

step("a terminal the user opened in that thread keeps running", (ctx: FilesWorld) => {
  expect(ctx.running!.get("term-1")).toBe(false);
  expect(terminalOf(ctx, "term-1").listener).not.toBeNull();
  expect(callsTo(ctx, "terminalRestart")).toEqual([]);
});

// --- hal-c2.json ---------------------------------------------------------------------

const projectFile = (ctx: World, contents: object) =>
  writeProjectFile(ctx, "shop", "hal-c2.json", JSON.stringify(contents, null, 2));

step(
  "the checkout's hal-c2.json sets the default workspace to {string}",
  (ctx: World, mode: string) => projectFile(ctx, { defaultThreadEnvMode: mode }),
);

step("the user never chose a default workspace for {string}", (ctx: World, project: string) => {
  expect((projectNamed(ctx, project) as ScriptedProject).defaultThreadEnvMode ?? null).toBeNull();
  expect(env(ctx).defaultThreadEnvMode).toBeNull();
});

step(
  "the user set the default workspace for {string} to {string}",
  (ctx: World, project: string, mode: string) => {
    (projectNamed(ctx, project) as ScriptedProject).defaultThreadEnvMode = mode as "local";
  },
);

step("the user starts a new thread in {string}", async (ctx: World, project: string) => {
  // The sandbox scenarios bring their own cluster of machines.
  if ((ctx as AgentSandboxWorld).agentSandbox) await ensureConnected(ctx as AgentSandboxWorld);
  else await start(ctx);
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  if ((ctx as AgentSandboxWorld).agentSandbox && newThread(ctx)?.projectName !== project) {
    const peers = (ctx as AgentSandboxWorld).agentSandbox!.machines;
    const owner = (ctx as AgentSandboxWorld).agentSandbox!.projects.find(
      (p) => p.title === project,
    );
    const suffix = peers.length > 1 && owner ? ` · ${owner.machine.label}` : "";
    await runPaletteCommand(ctx, `Show project ${project}${suffix}`);
  }
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(newThread(ctx)?.projectName).toBe(project);
});

step("the draft starts in a new worktree", async (ctx: World) => {
  expect(newThread(ctx)).toMatchObject({ workspaceMode: "new-worktree", worktreePath: null });
  expect(await snapshot(ctx)).toContain("New worktree");
});

step("the draft starts in the project folder", async (ctx: World) => {
  expect(newThread(ctx)).toMatchObject({ workspaceMode: "current", worktreePath: null });
  expect(await snapshot(ctx)).not.toContain("New worktree");
});

step(
  "the checkout's hal-c2.json declares the actions {string} and {string}",
  (ctx: World, first: string, second: string) =>
    projectFile(ctx, {
      scripts: [
        { name: first, command: `bun ${first.toLowerCase()}` },
        { name: second, command: `bun ${second.toLowerCase()}` },
      ],
    }),
);

step(
  "the checkout's hal-c2.json declares {string} running {string} and {string} running {string}",
  (ctx: World, first: string, firstCommand: string, second: string, secondCommand: string) =>
    projectFile(ctx, {
      scripts: [
        { name: first, command: firstCommand },
        { name: second, command: secondCommand },
      ],
    }),
);

step("the user looks at the actions of {string}", (ctx: World, project: string) =>
  openProjectPage(ctx, project),
);

step(
  "{string} and {string} are offered to import from hal-c2.json",
  async (ctx: World, first: string, second: string) => {
    const screen = await settle(ctx);
    const lines = sectionState(ctx).lines;
    const heading = lines.indexOf("From hal-c2.json");
    expect(heading).toBeGreaterThan(0);
    const offered = lines.slice(heading + 1).join("\n");
    for (const name of [first, second]) {
      expect(offered).toMatch(new RegExp(`Import ${name}\\s+bun ${name.toLowerCase()}`));
      expect(screen).toContain(`Import ${name}`);
    }
    // Offered, not added.
    expect(projectsMc(ctx).mutations).toEqual([]);
  },
);

step("the user imports actions from hal-c2.json", async (ctx: World) => {
  await openProjectPage(ctx, "shop");
  const offered = sectionState(ctx).lines.filter((line) => line.trim().startsWith("Import "));
  expect(offered.length).toBeGreaterThan(0);
  // Every offered action: the one row, or "Import all" when there are several.
  await selectRow(ctx, offered.length > 1 ? "Import all" : offered[0]!.trim().split(/\s{2,}/)[0]!);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("only {string} is added", async (ctx: World, name: string) => {
  await settle(ctx);
  expect(projectsMc(ctx).mutations).toHaveLength(1);
  expect(scriptsOf(ctx, "shop").map((entry) => [entry.name, entry.command])).toEqual([
    ["dev", "bun dev"],
    [name, `bun ${name.toLowerCase()}`],
  ]);
  // Nothing is left to import.
  expect(pageText(ctx)).not.toContain("From hal-c2.json");
});
