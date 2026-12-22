// Steps for settings/project-environment.feature (@tui).
//
// A turn in an untrusted project: the MC does not run mise or direnv and puts a notice
// on the run instead (`HalC2.ProjectEnvironment.for_turn/3`); the fake MC below decides
// the same from the scenario's project and streams the run as the MC would (turnWorld.ts).
//
// Where a project's environment comes from: the project's settings page, on the
// agent-sandbox world's MC (settings-agent-sandbox.steps.ts), whose settings document
// the page reads and writes.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { chooseRow, fillField, pageText, paneWords, sectionState } from "../settingsWorld.ts";
import { clickText, plain } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  linesOf,
  settleRun,
  shownItems,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import {
  openProjectSettings,
  sandboxState,
  type AgentSandboxWorld,
} from "./settings-agent-sandbox.steps.ts";

// --- an untrusted project ------------------------------------------------------------

/** What the MC knows of the scenario's project when a turn starts. */
interface ShopProject {
  title: string;
  trusted: boolean;
  /** `projectEnvironment`: "off", "auto" (mise and direnv) or "dotenv". */
  source: string;
  envrcAllowed: boolean;
}

interface EnvTurnWorld extends TurnWorld {
  shopProject?: ShopProject;
}

const shopProject = (ctx: EnvTurnWorld, title: string): ShopProject => {
  ctx.shopProject ??= { title, trusted: true, source: "off", envrcAllowed: true };
  expect(ctx.shopProject.title).toBe(title);
  return ctx.shopProject;
};

const NOTICE_TITLE = "Project environment not loaded";
const UNTRUSTED =
  "The project is not trusted, so mise and direnv were not run. Trust it under Settings › Project to load its environment.";

/**
 * The notice the MC puts on a run for the project's environment, or null: only mise and
 * direnv ask for trust, and an untrusted project runs neither (project_environment.ex).
 */
function environmentNotice(project: ShopProject): string | null {
  if (project.source !== "auto") return null;
  if (!project.trusted) return UNTRUSTED;
  if (!project.envrcAllowed) {
    throw new Error("a trusted project's direnv refusal is the MC's (@mc), not modelled here");
  }
  return null;
}

step('"{word}" is marked untrusted', (ctx: EnvTurnWorld, title: string) => {
  shopProject(ctx, title).trusted = false;
});

step('"{word}" loads its environment from mise and direnv', (ctx: EnvTurnWorld, title: string) => {
  shopProject(ctx, title).source = "auto";
});

step(
  'the checkout of "{word}" has an .envrc direnv has not allowed',
  (ctx: EnvTurnWorld, title: string) => {
    shopProject(ctx, title).envrcAllowed = false;
  },
);

const ANSWER = "The cart total includes tax now.";

step('a Codex thread in "{word}" runs a turn', async (ctx: EnvTurnWorld, title: string) => {
  const project = shopProject(ctx, title);
  ctx.projectTitle = title;
  const run = await startRun(ctx);
  expect(String(ctx.thread!.modelSelection.instanceId)).toBe("codex");
  const notice = environmentNotice(project);
  if (notice !== null) {
    await addItem(ctx, "system_notice", {
      id: `turn-item:project-environment:${run}`,
      title: NOTICE_TITLE,
      message: notice,
    });
  }
  await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
  await settleRun(ctx, "completed", 30);
});

step("the session starts anyway and the turn completes", async (ctx: EnvTurnWorld) => {
  expect(ctx.thread!.latestTurn?.state).toBe("completed");
  const screen = await snapshot(ctx);
  expect(screen).toContain(ANSWER);
  expect(screen).toContain("Worked for 30s");
});

step(
  "the thread shows the project environment was deferred because the project is untrusted",
  async (ctx: EnvTurnWorld) => {
    // A settled turn folds its work; the notice is in it, so open it as the user would.
    const fold = plain(lastOf(ctx, "fold").lines[0]!.text);
    expect(fold).toBe("▸ Worked for 30s");
    await clickText(ctx, fold.slice(2));
    const notice = shownItems(ctx).find((item) => linesOf(item)[0]?.includes(NOTICE_TITLE));
    expect(notice, "the timeline shows no project environment notice").toBeDefined();
    // Its message is read whole, however wide the pane: why nothing was loaded and what to do.
    const said = linesOf(notice!)
      .map((row) => row.trim())
      .join(" ");
    expect(said).toContain(UNTRUSTED);
    const screen = await snapshot(ctx);
    for (const row of linesOf(notice!)) expect(screen).toContain(row.trim());
  },
);

// --- where the environment comes from ------------------------------------------------

type Source = "off" | "auto" | "dotenv";
const SHOWN = { off: "Off", auto: "mise and direnv", dotenv: "A dotenv file" } as const;

/** "off", "mise and direnv" or `the dotenv ".env.a"`, as the outline spells them. */
const SOURCE = /(off|mise and direnv|the dotenv "([^"]+)")/;
const parse = (spelled: string, file?: string): { source: Source; file?: string } =>
  spelled === "off"
    ? { source: "off" }
    : spelled === "mise and direnv"
      ? { source: "auto" }
      : { source: "dotenv", file: file! };

const shownSource = (ctx: AgentSandboxWorld): string | undefined =>
  /Project environment\s+(Off|mise and direnv|A dotenv file)/.exec(pageText(ctx))?.[1];

step('the user picked "{word}" in settings', async (ctx: AgentSandboxWorld, title: string) => {
  // The Background's project already reads a dotenv ".env", so every source the user picks
  // is a change the page has to write.
  const { machine, ownId } = sandboxState(ctx).projects.find((project) => project.title === title)!;
  machine.settings = {
    projectSettingsOverrides: {
      [ownId]: { projectEnvironment: "dotenv", projectEnvironmentFile: ".env" },
    },
  };
  await openProjectSettings(ctx, title);
});

step(
  new RegExp(`^the user sets the project environment to ${SOURCE.source}$`),
  async (ctx: AgentSandboxWorld, spelled: string, file?: string) => {
    const wanted = parse(spelled, file);
    // The row cycles Off, mise and direnv, A dotenv file.
    for (let presses = 0; shownSource(ctx) !== SHOWN[wanted.source]; presses += 1) {
      expect(
        presses,
        `the page never shows ${SHOWN[wanted.source]}:\n${pageText(ctx)}`,
      ).toBeLessThan(3);
      await chooseRow(ctx, "Project environment");
    }
    if (wanted.file !== undefined) {
      await chooseRow(ctx, "Dotenv file");
      await fillField(ctx, wanted.file);
    }
  },
);

step(
  new RegExp(
    `^the project settings of "([^"]+)" show the project environment as ${SOURCE.source}$`,
  ),
  async (ctx: AgentSandboxWorld, title: string, spelled: string, file?: string) => {
    const wanted = parse(spelled, file);
    expect(sectionState(ctx).title).toContain(`project · ${title}`);
    const words = await paneWords(ctx);
    expect(words).toContain(`Project environment ${SHOWN[wanted.source]}`);
    if (wanted.file !== undefined) expect(words).toContain(`Dotenv file ${wanted.file}`);
    else expect(words).not.toContain("Dotenv file");
    // Written as the project's own setting on its MC.
    const { machine, ownId } = sandboxState(ctx).projects.find(
      (project) => project.title === title,
    )!;
    const own = machine.settings.projectSettingsOverrides?.[ownId] ?? {};
    expect(own.projectEnvironment).toBe(wanted.source);
    if (wanted.file !== undefined) expect(own.projectEnvironmentFile).toBe(wanted.file);
  },
);

step(
  "the user is told loading it runs the checkout's own configuration",
  async (ctx: AgentSandboxWorld) => {
    expect(await paneWords(ctx)).toContain(
      "Loading runs the checkout's own mise, direnv or dotenv configuration, so turn it on only for a checkout you trust.",
    );
  },
);
