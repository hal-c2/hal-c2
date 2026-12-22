// Source-control scenarios the terminal client delivers through its palette commands and
// settings: the branch list after a checkout outside HAL-C2, where new worktrees go, a
// worktree the MC could not make again, and a worktree outside the project folder. The MC
// proves the checkout, the folder and the recovery itself; the fake plays its answers back.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  gitState,
  hostMode,
  ready,
  scm,
  setCheckout,
  setDetail,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  mc,
  pageText,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { typeText, pressKey, settle as settled, type World } from "../world.ts";
import { project, shell } from "../fakeClient.ts";
import { timelineText } from "../threadWorld.ts";
import { typeIntoPrompt } from "./composer.steps.ts";
import { runPaletteCommand, select } from "./controls.steps.ts";
import { openStorage } from "./settings-storage.steps.ts";
import { answer, command, pick } from "./slice-repository.steps.ts";

const callsTo = (ctx: World, method: string) =>
  ctx
    .fake!.calls.filter((call) => call.method === method)
    .map((call) => ({ args: [...call.args] }));

// --- Branches switched outside HAL-C2 ---------------------------------------------------------

step('the user ran "git switch main" in a terminal of the thread', async (ctx: World) => {
  scm(ctx);
  // What the thread last showed: the branch it was on, ahead of its upstream, with a pull request.
  setCheckout(
    ctx,
    vcsStatus({
      aheadCount: 2,
      behindCount: 1,
      pr: {
        number: 42,
        title: "Add tax to the cart",
        url: "https://github.com/acme/shop/pull/42",
        baseRef: "main",
        headRef: "feature/tax",
        state: "open",
      },
    }),
  );
  await ready(ctx);
  expect(gitState(ctx)).toMatchObject({ branch: "feature/tax", prState: "open" });
  // The checkout is on main and the stream has not looked yet. Listing the refs (no search)
  // makes the MC read the checkout again and publish it on the stream (`vcs.listRefs`), with
  // no fetch and no pull request lookup.
  ctx.fake!.override("listRefs", async () => {
    setCheckout(ctx, vcsStatus({ refName: "main", isDefaultRef: true, hasUpstream: true }));
    return {
      refs: ["main", "feature/tax"].map((name) => ({
        name,
        current: name === "main",
        isDefault: name === "main",
        worktreePath: null,
      })),
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: 2,
    } as never;
  });
});

step("the user opens the branch list", async (ctx: World) => {
  await command(ctx, "Switch or create a branch…");
});

step("{string} is marked current", (ctx: World, branch: string) => {
  const marked = select(ctx).options.filter((option) => option.description === "current");
  expect(marked.map((option) => option.label)).toEqual([branch]);
});

step(
  "the thread shows {string} with no ahead or behind counts or pull request left from {string}",
  (ctx: World, branch: string) => {
    // The branch list does not fetch or look the pull request up afresh to get there.
    expect(callsTo(ctx, "refreshVcsStatus")).toEqual([]);
    expect(gitState(ctx)).toMatchObject({
      branch,
      syncLine: "up to date with upstream",
      prLabel: "",
      prUrl: null,
    });
  },
);

// --- Where new worktrees are created ----------------------------------------------------------

type LocationWorld = SettingsWorld & { location?: string };

const REPO = "shop";
const locationOf = (ctx: SettingsWorld) =>
  String(documentOf(ctx).settings.worktreesDirectory ?? "").trim();

/**
 * The MC's half of making a worktree: `<location>/<repo>/<branch>`, or its refusal of a location
 * that is not an absolute folder, which names the setting to change.
 */
function serveWorktrees(ctx: SettingsWorld) {
  ctx.fake!.override("createWorktree", async (_cwd, _baseRef, newRef) => {
    const location = locationOf(ctx);
    if (!location.startsWith("/") && !/^[A-Za-z]:[\\/]/.test(location)) {
      throw new Error(
        `The worktree location "${location}" must be an absolute folder on this machine, not a drive root. Change it in Settings → Storage.`,
      );
    }
    const worktree = { path: `${location}/${REPO}/${newRef}`, refName: newRef };
    ctx.fake!.server.worktrees = [...ctx.fake!.server.worktrees, worktree];
    return worktree as never;
  });
}

async function createWorktreeNamed(ctx: SettingsWorld, branch: string) {
  serveWorktrees(ctx);
  // Back from the settings page to the thread.
  await pressKey(ctx, "Esc");
  await settled(ctx);
  setCheckout(ctx, vcsStatus());
  await settled(ctx);
  // Not `command`: its boot would run again on a session that is already running.
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "Worktrees…");
  await pressKey(ctx, "Enter");
  await settled(ctx);
  await pick(ctx, "＋ New worktree…");
  await answer(ctx, branch);
}

step(
  "the worktree location setting holds an absolute path, including on another drive",
  async (ctx: LocationWorld) => {
    // The thread's checkout is a repository, so the same session also offers Worktrees….
    scm(ctx);
    fixture(ctx);
    await connected(ctx);
    await ready(ctx);
    await openStorage(ctx);
    ctx.fake!.server.worktrees = [
      { path: "/home/user/.hal-c2/worktrees/shop/old", refName: "old" },
    ];
    await chooseRow(ctx, "Worktree location");
    await fillField(ctx, "/mnt/fast/trees");
    expect(locationOf(ctx)).toBe("/mnt/fast/trees");
    ctx.location = locationOf(ctx);
  },
);

step("a worktree is created", (ctx: SettingsWorld) => createWorktreeNamed(ctx, "fix/login"));

step(
  'it is at "<location>/<repo>/<branch>" and existing worktrees stay put',
  async (ctx: LocationWorld) => {
    expect(statusText(ctx)).toBe(`Worktree for fix/login at ${ctx.location}/shop/fix/login.`);
    expect(ctx.fake!.server.worktrees.map((worktree) => worktree.path)).toEqual([
      "/home/user/.hal-c2/worktrees/shop/old",
      `${ctx.location}/shop/fix/login`,
    ]);
  },
);

step(
  "a path that is not absolute on the MC fails the creation, pointing to the setting",
  async (ctx: SettingsWorld) => {
    await runPaletteCommand(ctx, "Storage");
    await chooseRow(ctx, "Worktree location");
    await fillField(ctx, "trees");
    await createWorktreeNamed(ctx, "fix/other");
    expect(statusText(ctx)).toContain("Could not create the worktree");
    expect(statusText(ctx)).toContain("Change it in Settings → Storage.");
    expect(ctx.fake!.server.worktrees).toHaveLength(2);
  },
);

step(
  "storage cleanup accepts both the default and the custom folder",
  async (ctx: SettingsWorld) => {
    mc(ctx).on("hal-c2.deleteStorageNow", () => ({
      entries: [
        { kind: "worktree", outcome: "removed", path: "/home/user/.hal-c2/worktrees/shop/old" },
        { kind: "worktree", outcome: "removed", path: "/mnt/fast/trees/shop/fix/login" },
      ],
      bytesRecovered: 0,
    }));
    await runPaletteCommand(ctx, "Storage");
    await chooseRow(ctx, "Delete now");
    const text = pageText(ctx).replace(/\s+/g, " ");
    expect(text).toContain("/home/user/.hal-c2/worktrees/shop/old");
    expect(text).toContain("/mnt/fast/trees/shop/fix/login");
  },
);

// --- A worktree that was deleted --------------------------------------------------------------

const WORKTREE = "/work/shop/cart";

type RecoveryWorld = World & { recovered?: string; lost?: string };

async function sendNext(ctx: World, text = "Carry on") {
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  await settled(ctx);
}

step(
  'the thread "Fix checkout" worked in its own worktree on "feature/cart"',
  async (ctx: World) => {
    const state = scm(ctx, { title: "Fix checkout" });
    setDetail(ctx, {
      ...state.detail,
      branch: "feature/cart",
      worktreePath: WORKTREE,
    } as never);
    await ready(ctx);
  },
);

// The MC makes the worktree again as the turn starts (its @mc scenarios prove each source of the
// branch); the terminal only sends the message, to the thread as it knows it.
step(/^the worktree was deleted and (.+)$/, (ctx: RecoveryWorld, branch: string) => {
  ctx.lost = branch;
});

step(
  'the thread "Fix checkout" lost its worktree and making it again fails',
  async (ctx: World) => {
    const state = scm(ctx, { title: "Fix checkout" });
    setDetail(ctx, { ...state.detail, branch: "feature/cart", worktreePath: WORKTREE } as never);
    await ready(ctx);
    ctx.fake!.override("sendReply", async () => {
      // The MC accepts the message, fails to make the worktree and does not start the agent.
      ctx.fake!.emitShell(
        shell(
          [
            {
              id: "t1",
              projectId: "p1",
              title: "Fix checkout",
              updatedAt: "2026-07-13T00:00:00.000Z",
              session: {
                status: "error",
                // The MC's text (`Orchestration.restore_worktree` and the turn's retry hint).
                lastError: `Could not make the worktree of "feature/cart" again at ${WORKTREE}. Send the message again to retry.`,
              },
              latestTurn: null,
            },
          ] as never,
          [project] as never,
        ),
      );
    });
  },
);

step('the user sends the next message in "Fix checkout"', async (ctx: RecoveryWorld) => {
  if (ctx.lost !== undefined) {
    // The MC answers with the worktree made again, in the same folder.
    ctx.fake!.override("sendReply", async () => {
      ctx.recovered = WORKTREE;
    });
  }
  await sendNext(ctx);
});

step(/^the worktree is made again (.+)$/, (ctx: RecoveryWorld) => {
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  expect(ctx.recovered).toBe(WORKTREE);
});

step("the turn runs in it", (ctx: RecoveryWorld) => {
  const [detail] = callsTo(ctx, "sendReply")[0]!.args as [{ worktreePath: string }];
  expect(detail.worktreePath).toBe(WORKTREE);
});

step("the agent is not started", (ctx: World) => {
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  expect(ctx.host!.state.get("composer")).toMatchObject({ isSendBusy: false });
});

step(
  "the thread says it could not make the worktree again, naming the branch and the path and how to retry, without raw git output",
  async (ctx: World) => {
    await settled(ctx);
    // The thread's error line, unwrapped: the MC's text as it composed it.
    expect(timelineText(ctx)).toContainEqual(
      `✖ Could not make the worktree of "feature/cart" again at ${WORKTREE}. Send the message again to retry.\t✕ dismiss`,
    );
    expect(timelineText(ctx).join("\n")).not.toContain("fatal:");
  },
);

step("the user can send again to retry", async (ctx: World) => {
  await sendNext(ctx, "Try again");
  expect(callsTo(ctx, "sendReply")).toHaveLength(2);
});

// --- A worktree outside the project folder ----------------------------------------------------

const OUTSIDE = "/mnt/fast/trees/shop/work";

step(
  'thread "Work" of project "shop" works in a worktree outside the project folder',
  async (ctx: World) => {
    const state = scm(ctx, { title: "Work" });
    setDetail(ctx, { ...state.detail, branch: "feature/tax", worktreePath: OUTSIDE } as never);
    await ready(ctx);
    // The MC's working-tree source: the worktree's uncommitted edit.
    ctx.fake!.server.reviewDiffs.set(
      "working-tree:all",
      [
        "diff --git a/src/cart.ts b/src/cart.ts",
        "--- a/src/cart.ts",
        "+++ b/src/cart.ts",
        "@@ -1 +1 @@",
        "-total",
        "+total + tax",
      ].join("\n"),
    );
  },
);

step('the user reviews the working tree of "Work"', async (ctx: World) => {
  await command(ctx, "Review uncommitted changes…");
  await pick(ctx, "Every change");
});

step("the changes in that worktree are shown", async (ctx: World) => {
  // The review asks for the thread's own folder, not the project's, and for its uncommitted
  // changes (no base: the working-tree source), not its commits since a base.
  expect(callsTo(ctx, "reviewDiff")[0]!.args.slice(0, 3)).toEqual([OUTSIDE, null, false]);
  expect(hostMode(ctx)).toBe("diff");
  expect((ctx.host!.state.get("diff") as { files: Array<{ path: string }> }).files).toEqual([
    expect.objectContaining({ path: "src/cart.ts" }),
  ]);
});

// --- The issue tracker's queue ----------------------------------------------------------------

interface TrackerRun {
  id: string;
  status: string;
  error?: string;
  action: string;
  repository: string;
  number: number;
  title: string;
  summary: string;
  report: {
    summary: string;
    items: Array<{ repository: string; number: number; labels: string[]; comment: string }>;
  };
}

type TrackerWorld = World & {
  /** `takenOver`: the next Apply's claim goes to another caller, which then holds it. */
  tracker?: {
    runs: TrackerRun[];
    comments: string[];
    takenOver: boolean;
    /** What the plugin was asked to start, with the environment it was asked on ("" is this machine). */
    started: Array<{ method: string; input: unknown; environment: string }>;
  };
};

const ISSUES = [
  { repository: "acme/api", number: 7, title: "Crash on an empty cart", labels: ["bug"] },
];
const STUDIO_ISSUES = [{ repository: "acme/web", number: 3, title: "Typo on the pricing page" }];

// The plugin's own proofs are the MC's; this plays its `tracker`, `apply` and `discard` calls
// for the terminal's queue.
step('an MC running the plugin "issue-tracker" over GitHub issues', (ctx: TrackerWorld) => {
  scm(ctx);
  const state = {
    runs: [] as TrackerRun[],
    comments: [] as string[],
    takenOver: false,
    started: [] as Array<{ method: string; input: unknown; environment: string }>,
  };
  ctx.tracker = state;
  // The terminal offers the queue only on an MC that runs the plugin.
  mc(ctx).pluginsOf = () => [{ id: "issue-tracker", enabled: true, status: "running" }];
  mc(ctx).on("plugins.call", (payload: { id: string; method: string; input: any }, env) => {
    expect(payload.id).toBe("issue-tracker");
    // Another machine of the cluster keeps its own queue.
    if (payload.method === "tracker") {
      return env === undefined
        ? { repositories: ["acme/api"], issues: ISSUES, runs: state.runs }
        : { repositories: ["acme/web"], issues: STUDIO_ISSUES, runs: [] };
    }
    if (payload.method === "prioritise" || payload.method === "implement") {
      state.started.push({
        method: payload.method,
        input: payload.input,
        environment: env ?? "",
      });
      return {};
    }
    const run = state.runs.find((each) => each.id === payload.input.runId);
    // Like the plugin, Apply answers with the run as it stands once the caller is done.
    if (payload.method === "apply" && run?.status === "proposed") {
      if (state.takenOver) {
        run.status = "applying";
        return structuredClone(run);
      }
      run.status = "applied";
      for (const item of run.report.items)
        state.comments.push(`${item.repository}#${item.number}: ${item.comment}`);
      return structuredClone(run);
    }
    if (payload.method === "discard" && run) run.status = "discarded";
    return {};
  });
});

// The issue tracker's and the planner's backgrounds both name the project; their plugin steps
// already seed it.
step(
  'the project "api" whose remote is "acme/api" on GitHub',
  (ctx: TrackerWorld & { planner?: unknown; mcPlugin?: unknown }) => {
    expect(ctx.tracker ?? ctx.planner ?? ctx.mcPlugin).toBeDefined();
  },
);

step('"issue-tracker" follows "acme/api"', (ctx: TrackerWorld) => {
  expect(ctx.tracker).toBeDefined();
});

step("#7 is listed with a proposed follow-up", (ctx: TrackerWorld) => {
  ctx.tracker!.runs.push({
    id: "run-1",
    status: "proposed",
    action: "followUp",
    repository: "acme/api",
    number: 7,
    title: "Follow up on acme/api#7",
    summary: "Ask for the cart that crashes",
    report: {
      summary: "Ask for the cart that crashes",
      items: [
        {
          repository: "acme/api",
          number: 7,
          labels: ["needs-info"],
          comment: "Which cart crashes?",
        },
      ],
    },
  });
});

step(
  "the phone and the terminal show the queue, the proposal, and applying it posts its comment",
  async (ctx: TrackerWorld) => {
    await command(ctx, "Issue queue…");
    // The proposal waiting for the user comes first, then the open issues.
    expect(select(ctx).options.map((option) => option.label)).toEqual([
      "Waiting for you: Follow up on acme/api#7",
      "acme/api#7 Crash on an empty cart",
      "Prioritise acme/api",
    ]);
    await pick(ctx, "Waiting for you: Follow up on acme/api#7");
    // The proposal shows the comment and labels Apply sends before it is applied.
    expect(select(ctx).options.map((option) => option.label)).toEqual([
      "Ask for the cart that crashes",
      "acme/api#7 · labels: needs-info",
      "  Comment: Which cart crashes?",
      "Apply",
      "Dismiss",
    ]);
    // Nothing reaches GitHub until Apply is chosen.
    expect(ctx.tracker!.comments).toEqual([]);
    await pick(ctx, "Apply");
    expect(ctx.tracker!.comments).toEqual(["acme/api#7: Which cart crashes?"]);
    expect(statusText(ctx)).toBe("Applied: Follow up on acme/api#7.");
  },
);

const triageRun = (id: string, status: string, action: string, extra: Partial<TrackerRun>) => ({
  id,
  status,
  action,
  repository: "acme/api",
  number: 7,
  title: `${action === "followUp" ? "Follow up on" : "Summarise"} acme/api#7`,
  summary: "",
  report: { summary: "", items: [] },
  ...extra,
});

step(
  "triage runs on #7 that are running, failed, and done with nothing to apply",
  (ctx: TrackerWorld) => {
    ctx.tracker!.runs.push(
      triageRun("run-running", "running", "summarise", {}),
      triageRun("run-failed", "failed", "followUp", {
        error: "The agent finished without reporting.",
      }),
      triageRun("run-done", "done", "followUp", {
        summary: "Ready to work on.",
        report: { summary: "Ready to work on.", items: [] },
      }),
    );
  },
);

step("the queue lists each run with how it stands", async (ctx: TrackerWorld) => {
  await command(ctx, "Issue queue…");
  // In the Issues page's words, and with what went wrong where something did.
  expect(select(ctx).options.map((option) => [option.label, option.description || null])).toEqual([
    ["Running: Summarise acme/api#7", null],
    ["Failed: Follow up on acme/api#7", "The agent finished without reporting."],
    ["Nothing to apply: Follow up on acme/api#7", "Ready to work on."],
    ["acme/api#7 Crash on an empty cart", "bug"],
    ["Prioritise acme/api", "Starts the prioritising agent on this repository's queue."],
  ]);
});

step(
  "of those only the run with nothing to apply offers anything, to dismiss it",
  async (ctx: TrackerWorld) => {
    const open = async (label: string) => {
      // Back out of the run read before, as a user would, then open the queue again.
      if (select(ctx).open) await pressKey(ctx, "Esc");
      await command(ctx, "Issue queue…");
      await pick(ctx, label);
    };
    await open("Running: Summarise acme/api#7");
    expect(statusText(ctx)).toBe("Running: Summarise acme/api#7.");
    await open("Failed: Follow up on acme/api#7");
    expect(select(ctx).options.map((option) => option.label)).toEqual([
      "The agent finished without reporting.",
    ]);
    await open("Nothing to apply: Follow up on acme/api#7");
    expect(select(ctx).options.map((option) => option.label)).toEqual([
      "Ready to work on.",
      "Dismiss",
    ]);
  },
);

step("another caller takes over applying it as the user applies it", (ctx: TrackerWorld) => {
  ctx.tracker!.takenOver = true;
});

step("the user applies the proposal in the queue", async (ctx: TrackerWorld) => {
  await command(ctx, "Issue queue…");
  await pick(ctx, "Waiting for you: Follow up on acme/api#7");
  await pick(ctx, "Apply");
});

step("the user is told it is still being applied", (ctx: TrackerWorld) => {
  // The call came back, but the run is still another caller's to settle.
  expect(statusText(ctx)).toBe("Applying: Follow up on acme/api#7…");
});

step("the other caller's apply fails with {string}", async (ctx: TrackerWorld, why: string) => {
  const run = ctx.tracker!.runs[0]!;
  run.status = "proposed";
  run.error = `Part of the proposal did not reach GitHub: ${why}`;
  // The plugin publishes its runs on the `tracker` topic of the MC the terminal is on.
  mc(ctx).emitPluginTopic("", "issue-tracker", "tracker", {
    repositories: ["acme/api"],
    issues: ISSUES,
    runs: structuredClone(ctx.tracker!.runs),
  });
  await settled(ctx);
});

step("the user is told applying failed with {string}", (ctx: TrackerWorld, why: string) => {
  expect(statusText(ctx)).toBe(
    `Could not apply: Part of the proposal did not reach GitHub: ${why}`,
  );
  expect(ctx.tracker!.comments).toEqual([]);
});

// The plugin is a machine's own: the terminal's MC lacks it and the member runs it.
step('only {string} runs the plugin "issue-tracker"', (ctx: TrackerWorld, label: string) => {
  mc(ctx).pluginsOf = (environmentId) =>
    environmentId === `env-${label}`
      ? [{ id: "issue-tracker", enabled: true, status: "running" }]
      : [];
});

// The command shows only because a member runs the plugin, and the picker leaves this machine out.
step(
  "the user opens the issue queue, which offers only {string}",
  async (ctx: TrackerWorld, label: string) => {
    await command(ctx, "Issue queue…");
    expect(select(ctx).options.map((option) => option.label)).toEqual([label]);
    await pick(ctx, label);
  },
);

step("the user opens the issue queue of {string}", async (ctx: TrackerWorld, label: string) => {
  await command(ctx, "Issue queue…");
  // With a cluster the terminal first asks whose queue to read.
  expect(select(ctx).options.map((option) => option.label)).toContain(label);
  await pick(ctx, label);
});

step("the queue lists #{int} of {string}", (ctx: TrackerWorld, number: number, repo: string) => {
  expect(select(ctx).options.map((option) => option.label)).toContain(
    `${repo}#${number} Typo on the pricing page`,
  );
});

step("the user is told {string} is offline", (ctx: TrackerWorld, label: string) => {
  expect(statusText(ctx)).toBe(`${label} is offline; its issue queue cannot be read.`);
});

step("the user asks the queue to prioritise {string}", async (ctx: TrackerWorld, repo: string) => {
  await command(ctx, "Issue queue…");
  await pick(ctx, `Prioritise ${repo}`);
});

step("the prioritising agent is started on {string}", (ctx: TrackerWorld, repo: string) => {
  expect(ctx.tracker!.started).toEqual([
    { method: "prioritise", input: { repository: repo }, environment: "" },
  ]);
});

step("the user implements #{int} from the queue", async (ctx: TrackerWorld, number: number) => {
  await command(ctx, "Issue queue…");
  await pick(ctx, `acme/api#${number} Crash on an empty cart`);
  await pick(ctx, "Implement");
});

step("the implementing agent is started on #{int}", (ctx: TrackerWorld, number: number) => {
  expect(ctx.tracker!.started).toEqual([
    { method: "implement", input: { repository: "acme/api", number }, environment: "" },
  ]);
});

step(
  "the user prioritises {string} from the queue of {string}",
  async (ctx: TrackerWorld, repo: string, label: string) => {
    await command(ctx, "Issue queue…");
    await pick(ctx, label);
    await pick(ctx, `Prioritise ${repo}`);
  },
);

step(
  "{string} is asked to prioritise {string}, not this machine",
  (ctx: TrackerWorld, label: string, repo: string) => {
    expect(ctx.tracker!.started).toEqual([
      { method: "prioritise", input: { repository: repo }, environment: label },
    ]);
  },
);
