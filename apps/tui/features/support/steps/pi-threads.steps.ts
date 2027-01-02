// features/providers/pi.feature on the terminal client, the rows the MC already carries: what a
// Pi extension says of itself, a tool's screenshot, the thinking control, the members of a
// background run, a command's one output, the worktree a thread moved to, and the refusal of a
// Pi that is too old. The items are what the MC sends for its own steps of these scenarios
// (apps/server-ex/test/steps/providers/pi_rest_steps.exs), less what `HalC2.Web.Wire` keeps back.
import { expect } from "bun:test";
import { decodeImage } from "@hal-c2/opentui-image";

import type { ServerProvider } from "@hal-c2/contracts";

import type { TuiAgentRow } from "../../../src/host/agentsState.ts";
import { step } from "../../steps.ts";
import { rectOf } from "../design.ts";
import { PROVIDERS } from "../fakeClient.ts";
import {
  focusPanel,
  gitState,
  runAction,
  setCheckout,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { clickText, hostState, openThread, recorded, settle, shownText } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  setItem,
  setThread,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import {
  findObject,
  pressKey,
  settle as settleWorld,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { openPanel } from "./agents.steps.ts";
import { PNG } from "./appearance.steps.ts";
import { callsTo, composer } from "./composer.steps.ts";
import {
  chooseInPicker,
  openModelPicker,
  restartClient,
  select,
  type ControlsWorld,
} from "./controls.steps.ts";
import { returnedRows, servesReturned, type ReturnsWorld } from "./timeline-tool-calls.steps.ts";
import { shownLines } from "./subagent-states.steps.ts";

// --- what an extension says of itself (upstream #23901) ----------------------------------------

/** The Pi session of the thread as the MC sends it: with no field while nothing is shown. */
async function showStatuses(
  ctx: TurnWorld,
  statuses: ReadonlyArray<{ key: string; text: string }>,
) {
  const fixture = await turns(ctx);
  fixture.providerSessions = [
    {
      id: `provider-session:pi:${ctx.thread!.id}`,
      driver: "pi",
      providerInstanceId: "pi",
      status: "ready",
      cwd: "/workspace/project-one",
      model: "fake/one",
      capabilities: {},
      lastError: null,
      ...(statuses.length > 0 ? { extensionStatuses: statuses } : {}),
    },
  ];
  await sync(ctx);
}

/** The rows of the screen right above the prompt's box, as far up as `rows`. */
async function abovePrompt(ctx: World, rows: number): Promise<string[]> {
  const screen = (await snapshot(ctx)).split("\n");
  const { y } = rectOf(ctx, "composer");
  // The pane's own border is between them.
  return screen
    .slice(y - 1 - rows, y - 1)
    .map((row) => row.replace(/[│ ]+$/, "").replace(/^.*│ +/, ""));
}

step(
  "a Pi extension sets its status {string} to {string}",
  async (ctx: TurnWorld, key: string, text: string) => {
    await startRun(ctx, 5);
    await showStatuses(ctx, [
      { key, text },
      { key: "branch", text: "On main" },
    ]);
  },
);

step(
  "the thread shows {string} above the composer, on the phone in its floating control",
  async (ctx: TurnWorld, text: string) => {
    expect(await abovePrompt(ctx, 2)).toEqual([text, "On main"]);
    // The session's, not the turn's: it stays as the turn ends.
    await settleRun(ctx, "completed", 5);
    expect(await abovePrompt(ctx, 2)).toEqual([text, "On main"]);
  },
);

step("the extension sets {string} to {string}", (ctx: TurnWorld, key: string, text: string) =>
  showStatuses(ctx, [
    { key, text },
    { key: "branch", text: "On main" },
  ]),
);

step("that status reads {string} in place of the old one", async (ctx: TurnWorld, text: string) => {
  expect(await abovePrompt(ctx, 2)).toEqual([text, "On main"]);
  expect((await snapshot(ctx)).split("Planning step")).toHaveLength(2);
});

step("the extension clears {string}", async (ctx: TurnWorld, key: string) => {
  expect(key).toBe("plan");
  await showStatuses(ctx, [{ key: "branch", text: "On main" }]);
});

step("the status is gone", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toContain("Planning");
  expect(await abovePrompt(ctx, 1)).toEqual(["On main"]);
  // With the last one its row goes too.
  await showStatuses(ctx, []);
  expect(findObject(ctx, "extensionStatus").get("visible")).toBe(false);
  expect(await snapshot(ctx)).not.toContain("On main");
});

// --- an image beside structured results (upstream #17851) ---------------------------------------

const SHOT = { url: "http://localhost:3000/", width: 1280 };

step("a Pi tool returns a screenshot alongside structured results", async (ctx: ReturnsWorld) => {
  ctx.rows = 60;
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
  await openThread(ctx, undefined, {
    getAttachmentUrl: async (id) => `http://mc.test/${id}`,
    getAttachmentImage: async () => decodeImage(PNG),
  });
  await turns(ctx);
  await startRun(ctx, 5);
  servesReturned(ctx, { shot: "Took a screenshot." });
  await addItem(ctx, "dynamic_tool", {
    id: "shot",
    toolName: "screenshot",
    input: { url: SHOT.url },
    attachments: [
      { type: "image", id: "att-shot", name: "tool-image-1", mimeType: "image/png", sizeBytes: 70 },
    ],
    details: SHOT,
  });
  await clickText(ctx, "screenshot");
  await settle();
  await ctx.host!.settled();
});

step("the tool call shows the screenshot as an image, not as text", async (ctx: ReturnsWorld) => {
  await snapshot(ctx);
  const image = findObject(ctx, "attachmentImage-att-shot");
  expect(image.get("visible")).toBe(true);
  const box = rectOf(ctx, "attachmentImage-att-shot");
  expect(box.width).toBeGreaterThan(4);
  const rows = returnedRows(ctx, "⚙ screenshot");
  expect(rows).toContain("Took a screenshot.");
  expect(rows.join("\n")).not.toMatch(/base64|iVBOR|"type"/);
});

step("its structured results are kept in the tool's details", async (ctx: ReturnsWorld) => {
  const rows = returnedRows(ctx, "⚙ screenshot");
  expect(rows.slice(rows.indexOf("Details:"))).toEqual(["Details:", JSON.stringify(SHOT)]);
  expect(await snapshot(ctx)).toContain(JSON.stringify(SHOT));
});

// --- the thinking control (upstream #27397) -----------------------------------------------------

const LEVELS = ["low", "high", "max"].map((id) => ({
  id,
  label: id[0]!.toUpperCase() + id.slice(1),
}));

const piProvider = (models: ReadonlyArray<{ slug: string; name: string; capabilities: unknown }>) =>
  ({
    instanceId: "pi",
    driver: "pi",
    displayName: "Pi",
    enabled: true,
    status: "ready",
    models: models.map((model) => ({ isCustom: false, subProvider: "fake", ...model })),
  }) as unknown as ServerProvider;

step(
  "a Pi model offers low, high and max thinking without a default level",
  async (ctx: ControlsWorld) => {
    const thinking = { id: "thinking", label: "Thinking", type: "select", options: LEVELS };
    await restartClient(ctx, {
      providers: [
        ...PROVIDERS,
        piProvider([
          { slug: "fake/deep", name: "Deep", capabilities: { optionDescriptors: [thinking] } },
        ]),
      ],
    });
  },
);

step("the user picks that model", async (ctx: ControlsWorld) => {
  await openModelPicker(ctx);
  await chooseInPicker(ctx, "Deep");
  expect(composer(ctx).selectedModel).toBe("fake/deep");
});

const effortText = (ctx: World) => shownText(findObject(ctx, "composerEffort").get("text"));

step(
  "the composer's thinking control reads {string} and no level is marked chosen",
  async (ctx: ControlsWorld, name: string) => {
    expect(effortText(ctx)).toBe(`${name} ▾`);
    expect(await snapshot(ctx)).toContain(`${name} ▾`);
    expect(composer(ctx).effort).toBeNull();
    // What a message sent now asks of Pi: no level at all.
    await typeText(ctx, "hello Pi");
    await pressKey(ctx, "Enter");
    await settleWorld(ctx);
    const [sent] = callsTo(ctx, "sendReply");
    const options = (sent!.args[3] as { options?: ReadonlyArray<unknown> } | undefined)?.options;
    expect(options ?? []).toEqual([]);
  },
);

step(
  "once the user picks {string} the control reads {string}",
  async (ctx: ControlsWorld, level: string, shown: string) => {
    await pressKey(ctx, "Ctrl+Shift+E");
    await settleWorld(ctx);
    expect(select(ctx).options.map(({ label }) => label)).toEqual(["Low", "High", "Max"]);
    await chooseInPicker(ctx, level);
    expect(effortText(ctx)).toBe(`effort ${shown} ▾`);
    expect(await snapshot(ctx)).not.toContain("Thinking ▾");
    expect(composer(ctx).options.map(({ id, value }) => [id, value])).toEqual([
      ["thinking", "high"],
    ]);
  },
);

// --- the members of a background run (upstream #36599) -------------------------------------------

const GROUPS = ["workflow", "chain", "parallel"];

step("Pi starts a background workflow, chain or parallel group", async (ctx: TurnWorld) => {
  ctx.rows = 60;
  await startRun(ctx, 10);
  for (const kind of GROUPS) {
    await addItem(ctx, "dynamic_tool", { id: `call-${kind}`, toolName: "subagent", input: {} });
    for (const [n, status] of ["running", "pending"].entries())
      await addItem(ctx, "subagent", {
        id: `${kind}-${n + 1}`,
        subagentId: `node:${kind}-${n + 1}`,
        origin: "provider_native",
        driver: "pi",
        providerInstanceId: "pi",
        childThreadId: null,
        title: `${kind}-scout-${n + 1}`,
        prompt: "",
        result: null,
        status,
      });
  }
  await addItem(ctx, "assistant_message", { text: "Started." });
  // The turn that launched them ends, and they work on: their items stay open.
  const open = (await turns(ctx)).items.filter((item) => item.type === "subagent");
  await settleRun(ctx, "completed", 5);
  for (const { id, status } of open) await setItem(ctx, String(id), { status, completedAt: null });
});

step("the thread shows each member as a subagent", async (ctx: TurnWorld) => {
  // The conversation says the finished turn waits on them, by what they are.
  expect(shownLines(ctx).join("\n")).toContain("Waiting on 6 subagents");
  // The panel lists each with its state, on Pi.
  await openPanel(ctx);
  const rows: ReadonlyArray<TuiAgentRow> = hostState(ctx, "agents").rows;
  const listed = rows.map(({ title, stateLabel, meta }) => [title.trim(), stateLabel, meta]);
  expect(listed.toSorted()).toEqual(
    GROUPS.flatMap((kind) => [
      [`${kind}-scout-1`, "Working", " · Pi"],
      [`${kind}-scout-2`, "Queued", " · Pi"],
    ]).toSorted(),
  );
  const screen = await snapshot(ctx);
  for (const [title] of listed) expect(screen).toContain(title!);
});

// --- a command's one output (upstream #36429) ----------------------------------------------------

step("a running Pi command produces many partial updates", async (ctx: ReturnsWorld) => {
  await startRun(ctx, 5);
  // The MC keeps none of them: the call is running and has printed nothing it can answer with.
  servesReturned(ctx, { make: "" });
  await addItem(ctx, "command_execution", { id: "make", input: "make", status: "running" });
  await clickText(ctx, "make");
  await settle();
  expect(returnedRows(ctx, "make")).toEqual(["No output yet"]);
});

step("the command finishes", async (ctx: ReturnsWorld) => {
  // The client asks again for a call that changed, a throttle after it last did.
  const asked = Promise.withResolvers<void>();
  ctx.fake!.override("getCommandOutput", async () => {
    asked.resolve();
    return { output: "built 40 files", running: false };
  });
  await setItem(ctx, "make", { status: "completed", exitCode: 0 });
  await asked.promise;
  await settle();
});

step(
  "the command history contains just the start and completion with the final output",
  async (ctx: ReturnsWorld) => {
    // One call, which was running and is done, and under it what it printed in the end.
    const calls = itemsOf(ctx, "work")
      .flatMap(linesOf)
      .filter((row) => row.includes("make"));
    expect(calls).toHaveLength(1);
    expect(calls[0]).toContain("✓");
    expect(returnedRows(ctx, "make")).toEqual(["built 40 files"]);
    expect(await snapshot(ctx)).toContain("built 40 files");
  },
);

// --- the worktree a thread moved to (upstream #36586) --------------------------------------------

const MOVED = { branch: "hal-c2/pi-moved", worktreePath: "/worktrees/pi-moved" };

step("a thread has moved from its original checkout to a worktree", async (ctx: TurnWorld) => {
  ctx.columns = 120;
  await startRun(ctx, 60);
  await addItem(ctx, "assistant_message", { text: "/workspace/project-one" });
  await settleRun(ctx, "completed", 5);
  ctx.fake!.setVcsStatus(vcsStatus({ refName: "main" }));
  await settle();
  expect(await snapshot(ctx)).toContain("Local checkout");
  await setThread(ctx, MOVED);
  ctx.fake!.setVcsStatus(vcsStatus({ refName: MOVED.branch }));
  await settle();
});

step("the user resumes the thread with Pi", async (ctx: TurnWorld) => {
  await typeText(ctx, "where now");
  await pressKey(ctx, "Enter");
  await settle();
  await startRun(ctx);
  await addItem(ctx, "assistant_message", { text: MOVED.worktreePath });
  await settleRun(ctx, "completed", 2);
});

step("Pi works in that worktree", async (ctx: TurnWorld) => {
  // The message went to the same thread, and what the terminal does beside it goes to the
  // folder Pi works in now.
  const [sent] = recorded(ctx, "sendReply");
  expect(sent![0]).toMatchObject({ id: ctx.thread!.id, worktreePath: MOVED.worktreePath });
  expect(sent![1]).toBe("where now");
  const screen = await snapshot(ctx);
  expect(screen).toContain("Worktree checkout");
  expect(screen).toContain(`branch ${MOVED.branch}`);
  expect(screen).not.toContain("Local checkout");
  ctx.host!.dispatch("git.run", { action: "push", label: "Push" });
  await settle();
  expect(ctx.fake!.gitCalls.at(-1)).toMatchObject({ cwd: MOVED.worktreePath });
  ctx.host!.dispatch("terminal.toggle");
  await settle();
  const [terminal] = ctx.fake!.terminals.values();
  expect(terminal!.attach).toMatchObject({ cwd: MOVED.worktreePath });
});

// --- a Pi too old for a thinking level (upstream #26069) -----------------------------------------

// As the MC words it (`HalC2.Acp.pi_thinking_floor/1`, through `HalC2.GitActions`).
const REFUSED =
  "Could not write the PR description: Pi 0.84.2 would change your global thinking level to " +
  "generate text. Update to Pi 0.84.3 or newer, or choose no thinking level for text generation.";

step("the configured Pi in the project is older than 0.84.3", (ctx: World) => {
  setCheckout(ctx, vcsStatus({ aheadOfDefaultCount: 2 } as Parameters<typeof vcsStatus>[0]));
  ctx.fake!.setGitOutcome({ kind: "fail", message: REFUSED });
});

step("the user requests text generation with a saved thinking level", async (ctx: World) => {
  // A pull request's title and description are the text the terminal has the MC write.
  await runAction(ctx, "Create PR");
  expect(ctx.fake!.gitCalls).toMatchObject([{ action: "create_pr" }]);
});

step("generation is refused with a request to update Pi", async (ctx: World) => {
  expect(statusText(ctx)).toContain("Git failed");
  await focusPanel(ctx);
  await settleWorld(ctx);
  const errors = gitState(ctx).log.filter((line) => line.kind === "error");
  expect(errors.map((line) => line.text.trim()).join(" ")).toContain(
    "Update to Pi 0.84.3 or newer",
  );
  // All of it is there to read, not only the start a row has room for.
  const pane = await snapshot(ctx);
  expect(pane.replace(/[│\s]+/g, " ")).toContain("Pi 0.84.3");
});

// --- the models Pi lists (upstream #28557) -------------------------------------------------------

step(
  "the MC started in a folder with an unapproved project MCP configuration",
  async (ctx: ControlsWorld) => {
    // The MC lists them all the same, and calls Pi ready.
    const models = ["one", "two"].map((id) => ({
      slug: `fake/${id}`,
      name: id,
      capabilities: null,
    }));
    await restartClient(ctx, { providers: [...PROVIDERS, piProvider(models)] });
  },
);

step("the user lists Pi models", openModelPicker);

step(
  "all available models appear without requiring project approval",
  async (ctx: ControlsWorld) => {
    const listed = select(ctx).options.filter(({ description }) => description.startsWith("Pi"));
    expect(listed.map(({ label, disabled }) => [label, disabled ?? false])).toEqual([
      ["one", false],
      ["two", false],
    ]);
    await chooseInPicker(ctx, "two");
    expect(composer(ctx).selectedModel).toBe("fake/two");
    expect(composer(ctx).notice).toBeNull();
  },
);
