// Steps for what the agent needs from the user (features/tui/approvals.feature,
// composer/question-answers.feature): approvals, questions and plans.
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import { expect } from "bun:test";

import { ANSWER_GAP_MS } from "../../../src/host/answerGuard.ts";
import type { MarkdownLine } from "../../../src/host/styledText.ts";
import { THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { cellAt, cellOn, expectColour, rectOf, textAt } from "../design.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import {
  findObject,
  pressKey,
  resize,
  settle as settleHost,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { prepareHost, seedLocalFiles, type ComposerWorld } from "./composer.steps.ts";
import { restartClient } from "./controls.steps.ts";
import {
  activity,
  approvalRequest,
  approvalResolved,
  checkpoint,
  clickText,
  deferred,
  hostState,
  latestTurn,
  message,
  openThread,
  plain,
  plan,
  questionRequest,
  recorded,
  settle,
  updateThread,
  type QuestionFixture,
  type ThreadWorld,
} from "../threadWorld.ts";
import { addItem, startRun, type TurnWorld } from "../turnWorld.ts";

interface AnswerWorld extends ThreadWorld {
  typedAnswer?: string;
  failAnswer?: (error: unknown) => void;
  historyScreen?: string;
}

// One Background for the prompt, its controls and approvals: the thread world
// (answers through `ctx.respond`) with the composer's providers, editor and images.
step(
  "the terminal client is open on a thread with focus in the prompt",
  async (ctx: ThreadWorld & ComposerWorld) => {
    prepareHost(ctx);
    await openThread(ctx, undefined, { providers: PROVIDERS });
    seedLocalFiles(ctx);
    await settleHost(ctx);
    expect(hostState(ctx, "mode")).toBe("compose");
    expect(findObject(ctx, "composerInput").get("focused")).toBe(true);
  },
);

// --- approvals --------------------------------------------------------------------

const RUNNING = () => ({
  session: { status: "running" } as never,
  latestTurn: latestTurn("turn-1", 0),
});

async function askApprovals(ctx: ThreadWorld, commands: ReadonlyArray<string>) {
  await updateThread(ctx, () => ({
    ...RUNNING(),
    activities: commands.map((detail, index) =>
      approvalRequest(`r${index + 1}`, detail, index + 1),
    ),
  }));
}

// As the MC writes it: the call starts, then its approval waits on it.
step("the agent asks to run {string}", async (ctx: TurnWorld, command: string) => {
  await startRun(ctx);
  await addItem(ctx, "command_execution", {
    id: "call-1",
    status: "running",
    input: command,
    output: "",
  });
  await addItem(ctx, "approval_request", {
    id: "ask-1",
    status: "waiting",
    requestId: "r1",
    requestKind: "command",
    prompt: command,
  });
  // The user answers what is on the screen.
  await settleHost(ctx);
});

step("the agent has three pending approvals", async (ctx: ThreadWorld) => {
  await askApprovals(ctx, ["rm -rf build", "git push", "npm publish"]);
});

step("the terminal is made {int} by {int}", async (ctx: World, columns: number, rows: number) => {
  await resize(ctx, columns, rows);
  await settleHost(ctx);
});

const LONG_COMMAND = `tar czf backup.tgz ${"src/cart.ts ".repeat(13)}&& rm -rf src`;

step("the agent asks to run a command longer than the terminal has rows for", async (ctx) => {
  await updateThread(ctx as ThreadWorld, (detail) => ({
    activities: [...detail.activities, approvalRequest("r1", LONG_COMMAND, 9)],
  }));
  await settleHost(ctx as ThreadWorld);
});

step(
  "the start of the command shows with the keys that answer it, and the plan makes room",
  async (ctx: ThreadWorld) => {
    const screen = await snapshot(ctx);
    expect(screen).toContain("▸ command: tar czf backup.tgz");
    expect(screen).toContain("… PgDn");
    expect(screen).toContain("^A Approve · ");
    expect(screen).toContain("^R Decline");
    expect(screen).not.toContain("rm -rf src");
    expect(screen).not.toContain("Plan · ");
  },
);

step("the rest of the command shows", async (ctx: ThreadWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("rm -rf src");
  expect(screen).not.toContain("PgDn");
  expect(screen).toContain("^A Approve · ");
});

step("the request stays pending out of view", async (ctx: ThreadWorld) => {
  expect(recorded(ctx, "approve")).toEqual([]);
  expect(hostState(ctx, "approvals").count).toBe(1);
  expect(await snapshot(ctx)).not.toContain("rm -rf build");
});

step("the key hints offer {string}", async (ctx: ThreadWorld, hint: string) => {
  expect(hostState(ctx, "threadHints").items).toContain(hint);
  // The key-hint row carries it; like the OpenTUI client's, the row is cut to
  // leave the status its room, so a narrow terminal may not reach it.
  const screen = await snapshot(ctx);
  expect(screen).toContain((hostState(ctx, "statusRow") as { hint: string }).hint);
});

step("the key hints do not offer {string}", async (ctx: ThreadWorld, hint: string) => {
  expect(hostState(ctx, "threadHints").items).not.toContain(hint);
  expect(await snapshot(ctx)).not.toContain(hint);
});

step("the request is approved", async (ctx: ThreadWorld) => {
  await settleHost(ctx);
  expect(recorded(ctx, "approve")).toEqual([["t1", "r1", "accept"]]);
});

step("the request is declined", async (ctx: ThreadWorld) => {
  await settleHost(ctx);
  expect(recorded(ctx, "approve")).toEqual([["t1", "r1", "decline"]]);
});

step("the user approves it and the request fails", async (ctx: ThreadWorld) => {
  ctx.respond!.approve = async () => {
    throw new Error("provider offline");
  };
  await pressKey(ctx, "Ctrl+A");
  await settle();
});

step("the status line says the approval failed", async (ctx: ThreadWorld) => {
  const status = hostState(ctx, "status");
  expect(status).toEqual({ kind: "error", text: "Approval failed: provider offline" });
  expect(await snapshot(ctx)).toContain(hostState(ctx, "statusRow").label);
  expect(await snapshot(ctx)).not.toContain("Approved.");
});

step("the request stays pending", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "approvals").count).toBe(1);
  // On its call's row, with its answers offered again.
  const screen = await snapshot(ctx);
  expect(screen).toContain("Waiting for approval");
  expect(screen).toContain("rm -rf build");
  expect(screen).toContain("[Approve]  [Decline]");
  expect(screen).not.toContain("Sending your answer");
});

step("the timeline shows that three approvals are pending", async (ctx: ThreadWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("Needs approval");
  expect(screen).toContain("Approval required  1/3");
  for (const command of ["rm -rf build", "git push", "npm publish"]) {
    expect(screen).toContain(`command: ${command}`);
  }
});

const expectHighlighted = async (ctx: ThreadWorld, requestId: string, command: string) => {
  const { items } = hostState(ctx, "approvals");
  expect(
    items
      .filter((item: { active: boolean }) => item.active)
      .map((item: { requestId: string }) => item.requestId),
  ).toEqual([requestId]);
  expect(await snapshot(ctx)).toContain(`▸ command: ${command}`);
};

step("the first one is highlighted", (ctx: ThreadWorld) =>
  expectHighlighted(ctx, "r1", "rm -rf build"),
);
step("the second approval is highlighted", (ctx: ThreadWorld) =>
  expectHighlighted(ctx, "r2", "git push"),
);

step("{string} approves that one", async (ctx: ThreadWorld, chord: string) => {
  await pressKey(ctx, chord);
  await settle();
  expect(recorded(ctx, "approve")).toEqual([["t1", "r2", "accept"]]);
});

step("the prompt contains two lines of text", async (ctx: ThreadWorld) => {
  ctx.host!.dispatch("composer.text.set", { text: "first line\nsecond line" });
  await settle();
  if (hostState(ctx, "composer")?.text !== "first line\nsecond line") {
    throw new Error(
      "needs the prompt from the composer port (Shell.state.composer, composer.text.set)",
    );
  }
});

step(
  "the cursor moves up a line and the highlighted approval does not change",
  async (ctx: ThreadWorld) => {
    await settle();
    expect(hostState(ctx, "approvals").index).toBe(0);
    expect(hostState(ctx, "composer").text).toBe("first line\nsecond line");
    await expectHighlighted(ctx, "r1", "rm -rf build");
  },
);

step("another client approves it", async (ctx: ThreadWorld) => {
  await updateThread(ctx, (detail) => ({
    activities: [...detail.activities, approvalResolved("r1", 5)],
  }));
});

step("the request is no longer pending in the terminal client", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "approvals").count).toBe(0);
  expect(findObject(ctx, "approvals").get("visible")).toBe(false);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("rm -rf build");
  expect(screen).not.toContain("^A/^R approve");
});

// --- questions ----------------------------------------------------------------------

async function ask(ctx: ThreadWorld, questions: ReadonlyArray<QuestionFixture>) {
  if (!ctx.app) {
    prepareHost(ctx);
    await openThread(ctx);
  }
  await updateThread(ctx, () => ({
    ...RUNNING(),
    activities: [questionRequest("req-1", questions, 1)],
  }));
}

const DATABASE = (multiSelect = false): QuestionFixture => ({
  id: "q1",
  header: "Question",
  question: "Which database?",
  options: ["Postgres", "SQLite"],
  multiSelect,
});

step(
  /^the agent (?:asks|has asked) "([^"]*)" with (?:the )?options "([^"]*)" and "([^"]*)"$/,
  async (ctx: ThreadWorld, question: string, first: string, second: string) => {
    await ask(ctx, [{ ...DATABASE(), question, options: [first, second] }]);
  },
);

step(
  "the agent asks {string} allowing several of {string}, {string} and {string}",
  async (ctx: ThreadWorld, question: string, ...options: string[]) => {
    await ask(ctx, [{ id: "q1", header: "Question", question, options, multiSelect: true }]);
  },
);

step("a question is pending", (ctx: ThreadWorld) => ask(ctx, [DATABASE()]));
step("a multiple-choice question with nothing selected", (ctx: ThreadWorld) =>
  ask(ctx, [DATABASE(true)]),
);

step("the agent asks two questions in one request", (ctx: ThreadWorld) =>
  ask(ctx, [
    DATABASE(),
    { id: "q2", header: "Cache", question: "Which cache?", options: ["Redis", "None"] },
  ]),
);

// Upstream #33353: a question's own line breaks are kept.
// Longer than one row in all: the lines after the first are cut when only one row is kept.
const BROKEN_LINES = [
  "Which plan do you want for the orders table?",
  "",
  "1. Migrate now, with the shop closed for ten minutes",
  "2. Migrate after the release, behind a feature flag",
];

step(
  "an agent asks a pending question whose prompt contains literal single line breaks",
  (ctx: ThreadWorld) => ask(ctx, [{ ...DATABASE(), question: BROKEN_LINES.join("\n") }]),
);

step("the question card is shown on desktop or mobile", async (ctx: ThreadWorld) => {
  await settleHost(ctx);
  expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(true);
});

step(
  "the single line breaks are preserved instead of collapsing onto one line",
  async (ctx: ThreadWorld) => {
    const rows = (await snapshot(ctx)).split("\n");
    const rowOf = (text: string) => rows.findIndex((row) => row.includes(text));
    const first = rowOf(BROKEN_LINES[0]!);
    expect(first).toBeGreaterThanOrEqual(0);
    expect(rowOf(BROKEN_LINES[2]!)).toBe(first + 2);
    expect(rowOf(BROKEN_LINES[3]!)).toBe(first + 3);
    // Its options and the answer field stay on screen below it.
    expect(rowOf("( ) Postgres")).toBe(first + 4);
    expect(rowOf("Type your own answer")).toBeGreaterThan(first + 5);
  },
);

// Upstream #34806: with nothing to select, the answer field does not speak of a selection.
step("the agent asks a question with no preset options", (ctx: ThreadWorld) =>
  ask(ctx, [{ ...DATABASE(), options: [] }]),
);

step("the user looks at the answer input", async (ctx: ThreadWorld) => {
  await settleHost(ctx);
  expect(hostState(ctx, "mode")).toBe("userInput");
});

step(
  "its placeholder reads {string} and does not mention a selected option",
  async (ctx: ThreadWorld, placeholder: string) => {
    const screen = await snapshot(ctx);
    expect(screen).toMatch(new RegExp(`${placeholder}\\s*(│|┃|$)`, "m"));
    expect(screen).not.toContain("selected option");
    expect(screen).not.toContain("pick an option");
  },
);

// Upstream #22874: what blocks a message (no provider to run it) does not block an answer.
step(
  "the agent asked {string} and the composer cannot send a message because no provider is chosen",
  async (ctx: ThreadWorld, question: string) => {
    await restartClient(ctx, {
      detail: { ...ctx.thread!, activities: [] },
      getServerConfig: async () =>
        ({
          settings: DEFAULT_SERVER_SETTINGS,
          providers: PROVIDERS.map((provider) => ({ ...provider, status: "error" })),
        }) as never,
    });
    ctx.host!.dispatch("composer.text.set", { text: "a message" });
    await pressKey(ctx, "Enter");
    await settleHost(ctx);
    expect(hostState(ctx, "status").text).toStartWith("Not sent: Codex cannot run a turn now.");
    expect(recorded(ctx, "sendReply")).toEqual([]);
    ctx.host!.dispatch("composer.text.set", { text: "" });
    await updateThread(ctx, () => ({
      ...RUNNING(),
      activities: [questionRequest("req-1", [{ id: "q1", question, options: [] }], 1)],
    }));
  },
);

step("the user answers {string} and submits", async (ctx: AnswerWorld, answer: string) => {
  ctx.typedAnswer = answer;
  await typeText(ctx, answer);
  await pressKey(ctx, "Enter");
  await settle();
});

step("the answer reaches the agent", (ctx: AnswerWorld) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([["t1", "req-1", { q1: ctx.typedAnswer }]]);
});

step("an answer still waits while the connection is lost", async (ctx: AnswerWorld) => {
  const again = { id: "q2", question: "Which remote?", options: [] };
  await updateThread(ctx, () => ({ activities: [questionRequest("req-2", [again], 2)] }));
  ctx.fake!.emitConnection("reconnecting");
  await typeText(ctx, "origin");
  await pressKey(ctx, "Enter");
  await settle();
  expect(recorded(ctx, "respondUserInput")).toHaveLength(1);
  expect(hostState(ctx, "status").text).toBe("Not sent: not connected.");
  expect(hostState(ctx, "userInput").customAnswer).toBe("origin");
  ctx.fake!.emitConnection("connected");
  // By now the press is not one meant for the question before.
  ctx.nowMs = (ctx.nowMs ?? Date.now()) + ANSWER_GAP_MS;
  await settle();
  await pressKey(ctx, "Enter");
  await settle();
  expect(recorded(ctx, "respondUserInput").slice(1)).toEqual([["t1", "req-2", { q2: "origin" }]]);
});

step("a question with thirty options", (ctx: ThreadWorld) =>
  ask(ctx, [
    {
      id: "q1",
      question: "Which option?",
      options: Array.from({ length: 30 }, (_, index) => `Option ${index + 1}`),
    },
  ]),
);

// The question already asked, now taking several of its options.
step("the question allows several answers", async (ctx: ThreadWorld) => {
  await updateThread(ctx, (detail) => ({
    activities: detail.activities.map((entry) => {
      const payload = entry.payload as { questions?: QuestionFixture[] };
      return entry.kind === "user-input.requested" && payload.questions
        ? ({
            ...entry,
            payload: {
              ...payload,
              questions: payload.questions.map((question) => ({ ...question, multiSelect: true })),
            },
          } as typeof entry)
        : entry;
    }),
  }));
});

/** Move the highlight to `label` with the arrow keys. */
async function moveTo(ctx: ThreadWorld, label: string) {
  for (let presses = 0; presses < 40; presses += 1) {
    const current = hostState(ctx, "userInput").options.find(
      (option: { highlighted: boolean }) => option.highlighted,
    );
    if (current?.label === label) return;
    await pressKey(ctx, "Down");
  }
  throw new Error(`the arrow keys never reached "${label}"`);
}

async function pick(ctx: ThreadWorld, labels: ReadonlyArray<string>) {
  for (const label of labels) {
    await moveTo(ctx, label);
    if (hostState(ctx, "userInput").multiSelect) await pressKey(ctx, "Space");
  }
}

step(
  "the user moves to {string} and presses {string}",
  async (ctx: ThreadWorld, label: string, key: string) => {
    await moveTo(ctx, label);
    await pressKey(ctx, key);
    await settle();
  },
);

step(
  "the user toggles {string} and {string} with {string} and presses {string}",
  async (ctx: ThreadWorld, first: string, second: string, toggle: string, submit: string) => {
    for (const label of [first, second]) {
      await moveTo(ctx, label);
      await pressKey(ctx, toggle);
    }
    await pressKey(ctx, submit);
    await settle();
  },
);

step("the user picks {string} and submits", async (ctx: ThreadWorld, label: string) => {
  await pick(ctx, [label]);
  await pressKey(ctx, "Enter");
  await settle();
});

step(
  "the user picks {string} and {string} and submits",
  async (ctx: ThreadWorld, first: string, second: string) => {
    await pick(ctx, [first, second]);
    await pressKey(ctx, "Enter");
    await settle();
  },
);

step("the user picked {string}", (ctx: ThreadWorld, label: string) => pick(ctx, [label]));

step("the user types {string} and submits", async (ctx: AnswerWorld, text: string) => {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle();
});

step(
  "the user types {string} and presses {string}",
  async (ctx: AnswerWorld, text: string, key: string) => {
    await typeText(ctx, text);
    await pressKey(ctx, key);
    await settle();
  },
);

step("the user types {string} as a custom answer", async (ctx: AnswerWorld, text: string) => {
  ctx.typedAnswer = text;
  await typeText(ctx, text);
});

step("the user typed a custom answer", async (ctx: AnswerWorld) => {
  await ask(ctx, [DATABASE()]);
  ctx.typedAnswer = "MySQL";
  await typeText(ctx, "MySQL");
});

step("the user submits without picking or typing anything", async (ctx: ThreadWorld) => {
  await updateThread(ctx, () => ({ activities: [questionRequest("req-1", [DATABASE(true)], 1)] }));
  await pressKey(ctx, "Enter");
  await settle();
});

const expectAnswer = (ctx: ThreadWorld, answers: Record<string, unknown>) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([["t1", "req-1", answers]]);
};

step("the answer {string} is sent", async (ctx: ThreadWorld, answer: string) => {
  await settle();
  expectAnswer(ctx, { q1: answer });
});

step("the agent receives {string} as the answer", async (ctx: ThreadWorld, answer: string) => {
  await settle();
  expectAnswer(ctx, { q1: answer });
});

step(
  "the answer is {string} and {string}",
  async (ctx: ThreadWorld, first: string, second: string) => {
    await settle();
    expectAnswer(ctx, { q1: [first, second] });
  },
);

step("the agent receives both answers", async (ctx: ThreadWorld) => {
  await settle();
  expectAnswer(ctx, { q1: ["Postgres", "SQLite"] });
});

step("the user is told the answer was sent", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Answer sent." });
  expect(await snapshot(ctx)).toContain("Answer sent.");
});

step("the user is asked to pick an option or type an answer first", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "status").text).toBe("Pick an option or type an answer first.");
  expect(await snapshot(ctx)).toContain(hostState(ctx, "statusRow").label);
});

// Neither a reply nor an answer reached the agent.
step("nothing is sent", async (ctx: ThreadWorld) => {
  await settleHost(ctx);
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(recorded(ctx, "respondUserInput")).toEqual([]);
});

step("the composer shows the question with its options", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "mode")).toBe("userInput");
  const screen = await snapshot(ctx);
  expect(screen).toContain("Which database?");
  expect(screen).toContain("▸ ( ) Postgres");
  expect(screen).toContain("  ( ) SQLite");
});

step("the primary action is {string}", async (ctx: ThreadWorld, label: string) => {
  expect(plain(hostState(ctx, "composer").footer.primary)).toBe(`▸ ${label} ⏎`);
  expect(await snapshot(ctx)).toContain(`▸ ${label}`);
});

step("the custom answer keeps its spaces", async (ctx: AnswerWorld) => {
  expect(hostState(ctx, "userInput").customAnswer).toBe(ctx.typedAnswer);
  expect(await snapshot(ctx)).toContain(ctx.typedAnswer!);
});

step("no option is toggled", (ctx: ThreadWorld) => {
  const { options } = hostState(ctx, "userInput");
  expect(options.some((option: { selected: boolean }) => option.selected)).toBe(false);
});

step("the user answers the first", async (ctx: ThreadWorld) => {
  await pick(ctx, ["Postgres"]);
  await pressKey(ctx, "Enter");
  await settle();
});

step("the second question is shown", async (ctx: ThreadWorld) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Which cache?");
  expect(screen).toContain("(2 of 2)");
  expect(screen).toContain("( ) Redis");
});

step("the answers are sent together after the last one", async (ctx: ThreadWorld) => {
  await pick(ctx, ["Redis"]);
  await pressKey(ctx, "Enter");
  await settle();
  expectAnswer(ctx, { q1: "Postgres", q2: "Redis" });
});

step(
  "the user presses {string} twice and the request fails",
  async (ctx: AnswerWorld, key: string) => {
    const reply = deferred();
    ctx.respond!.respondUserInput = () => reply.promise;
    await pressKey(ctx, key);
    await pressKey(ctx, key);
    reply.reject(new Error("connection dropped"));
    await settle();
  },
);

step("one answer was sent", (ctx: ThreadWorld) => {
  expect(recorded(ctx, "respondUserInput")).toHaveLength(1);
});

step("the custom answer is still in the composer", async (ctx: AnswerWorld) => {
  expect(hostState(ctx, "userInput")).toMatchObject({
    active: true,
    customAnswer: ctx.typedAnswer,
  });
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe(ctx.typedAnswer);
  expect(hostState(ctx, "status").text).toContain("answer failed: connection dropped");
  expect(await snapshot(ctx)).toContain(hostState(ctx, "statusRow").label);
});

const expectQuestionClosed = async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(false);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("[ Submit answer ]");
  expect(screen).toContain("⚠ question pending — ^U to answer");
};

step("the question panel closes and the user can write a normal reply", expectQuestionClosed);

step("the user set a pending question aside", async (ctx: ThreadWorld) => {
  await ask(ctx, [DATABASE()]);
  await pressKey(ctx, "Esc");
});

step("the user puts the question off", (ctx: ThreadWorld) => pressKey(ctx, "Esc"));
step("the user can write a normal message", expectQuestionClosed);
step("the user reopens the pending question", (ctx: ThreadWorld) => pressKey(ctx, "Ctrl+U"));

const expectQuestionOpen = async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "mode")).toBe("userInput");
  expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(true);
  expect(await snapshot(ctx)).toContain("▸ Submit answer");
};

step("the question panel opens again", expectQuestionOpen);

step("{string} is shown again with its options", async (ctx: ThreadWorld, question: string) => {
  await expectQuestionOpen(ctx);
  const screen = await snapshot(ctx);
  expect(screen).toContain(question);
  expect(screen).toContain("( ) Postgres");
  expect(screen).toContain("( ) SQLite");
});

step("the user moves down to the twentieth option", async (ctx: ThreadWorld) => {
  for (let presses = 0; presses < 19; presses += 1) await pressKey(ctx, "Down");
});

step("the twentieth option is visible and highlighted", async (ctx: ThreadWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("▸ ( ) Option 20");
  expect(screen).not.toContain("( ) Option 1\n");
});

// --- plans ----------------------------------------------------------------------------

const planMarkdown = (title: string) =>
  [
    `# ${title}`,
    "",
    "## Summary",
    "",
    "Cache the product list.",
    "",
    "- Add a cache layer",
    "- Invalidate on write",
  ].join("\n");

async function proposePlan(ctx: ThreadWorld, extra: Parameters<typeof plan>[3] = {}) {
  await updateThread(ctx, () => ({
    proposedPlans: [plan("plan-1", planMarkdown("Add caching"), 5, extra)],
  }));
}

step("the agent proposed a plan titled {string}", async (ctx: ThreadWorld, title: string) => {
  await updateThread(ctx, () => ({ proposedPlans: [plan("plan-1", planMarkdown(title), 5)] }));
});

step("the agent proposed a plan", (ctx: ThreadWorld) => proposePlan(ctx));

step("the agent proposed a plan and the thread is idle", async (ctx: ThreadWorld) => {
  // The turn that asked has finished, so its question is resolved.
  await updateThread(ctx, (detail) => ({
    session: { status: "idle" } as never,
    latestTurn: latestTurn("turn-1", 0, 30),
    activities: [
      ...detail.activities,
      activity("act-req-1-resolved", 30, {
        tone: "info",
        kind: "user-input.resolved",
        summary: "User input resolved",
        payload: { requestId: "req-1" },
      }),
    ],
    proposedPlans: [plan("plan-1", planMarkdown("Add caching"), 5, { turnId: "turn-1" } as never)],
  }));
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(plain(hostState(ctx, "timeline").header.right.text)).toStartWith("Idle");
});

step("the timeline shows a plan card titled {string}", async (ctx: ThreadWorld, title: string) => {
  expect(findObject(ctx, "planCard").get("visible")).toBe(true);
  expect(plain(hostState(ctx, "timeline").plan.title)).toBe(`◆ ${title}`);
  expect(await snapshot(ctx)).toContain(`◆ ${title}`);
});

step(
  "the plan body does not repeat the title or a {string} heading",
  async (ctx: ThreadWorld, heading: string) => {
    const body = hostState(ctx, "timeline")
      .plan.lines.map((line: MarkdownLine) => plain(line.text))
      .join("\n");
    expect(body).toContain("Cache the product list.");
    expect(body).not.toContain("Add caching");
    expect(body).not.toContain(heading);
    const screen = await snapshot(ctx);
    expect(screen.split("Add caching")).toHaveLength(2);
    expect(screen).not.toContain(heading);
  },
);

step("the plan is handed to the agent to implement", async (ctx: ThreadWorld) => {
  await settle();
  const calls = recorded(ctx, "implementPlan") as Array<[{ id: string }, string]>;
  expect(calls.map(([detail, planId]) => [detail.id, planId])).toEqual([["t1", "plan-1"]]);
});

step("the user chooses to implement the plan", async (ctx: ThreadWorld) => {
  await pressKey(ctx, "Ctrl+Y");
  await settle();
});

step("a turn starts that carries out the plan", async (ctx: ThreadWorld) => {
  const calls = recorded(ctx, "implementPlan") as Array<[{ id: string }, string]>;
  expect(calls.map(([detail, planId]) => [detail.id, planId])).toEqual([["t1", "plan-1"]]);
  expect(await snapshot(ctx)).toContain("Implementing plan…");
});

step("the latest plan was already implemented", (ctx: ThreadWorld) =>
  proposePlan(ctx, {
    implementedAt: new Date().toISOString(),
    implementationThreadId: "t9",
  } as never),
);

step("no plan card is shown", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "timeline").plan).toBeNull();
  expect(findObject(ctx, "planCard").get("visible")).toBe(false);
  expect(await snapshot(ctx)).not.toContain("Add caching");
});

step(
  "the latest turn proposed a plan and an older turn's plan was edited later",
  async (ctx: ThreadWorld) => {
    await updateThread(ctx, () => ({
      latestTurn: latestTurn("turn-2", 10, 20),
      proposedPlans: [
        plan("latest", "# Latest turn plan\n\nShip it.", 20, { turnId: "turn-2" } as never),
        plan("older", "# Older turn plan\n\nWait.", 40, { turnId: "turn-1" } as never),
      ],
    }));
  },
);

step("the plan card shows the latest turn's plan", async (ctx: ThreadWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("◆ Latest turn plan");
  expect(screen).not.toContain("Older turn plan");
});

step(
  "the approval panel is inside the conversation frame and as wide as the timeline",
  async (ctx: ThreadWorld) => {
    await snapshot(ctx);
    const pane = rectOf(ctx, "conversationPane");
    const panel = rectOf(ctx, "approvals");
    const timeline = rectOf(ctx, "timeline");
    const column = rectOf(ctx, "timelineColumn");
    expect(panel.x).toBeGreaterThan(pane.x);
    expect(panel.x + panel.width).toBeLessThan(pane.x + pane.width);
    expect(panel.y).toBeGreaterThanOrEqual(timeline.y + timeline.height);
    expect(panel.y + panel.height).toBeLessThan(pane.y + pane.height);
    expect({ x: panel.x, width: panel.width }).toEqual({ x: column.x, width: column.width });
  },
);

step(
  "the selected approval's {string} marker is in the accent colour",
  async (ctx: ThreadWorld, marker: string) => {
    const cell = await cellOn(ctx, marker, marker);
    expectColour(cell.span.fg, THEME.accent);
  },
);

step("the user clicks the plan card's caption", async (ctx: ThreadWorld) => {
  await clickText(ctx, "proposed plan");
});

step("the plan is not handed to the agent", (ctx: ThreadWorld) => {
  expect(recorded(ctx, "implementPlan")).toEqual([]);
});

// --- The question's look (ComposerPendingUserInputPanel) -----------------------

step(
  'the question\'s header and the "▸" marker are in the accent colour',
  async (ctx: ThreadWorld) => {
    await settleHost(ctx);
    const header = await textAt(ctx, "Question");
    expectColour((await cellAt(ctx, header.x, header.y)).span.fg, THEME.accent);
    expectColour((await cellOn(ctx, "( ) Postgres", "▸")).span.fg, THEME.accent);
  },
);

step(
  "the question's header is followed by {string} in the dim colour",
  async (ctx: ThreadWorld, count: string) => {
    await settleHost(ctx);
    const at = await textAt(ctx, `Question  ${count}`);
    const counter = { x: at.x + "Question  ".length, y: at.y };
    expectColour((await cellAt(ctx, counter.x, counter.y)).span.fg, THEME.dim);
  },
);

// --- Several questions in one request: the answer button ---------------------------------

const TWO_QUESTIONS = () => [
  DATABASE(),
  { id: "q2", header: "Cache", question: "Which cache?", options: ["Redis", "None"] },
];

step('the agent asked "Which database?" and "Which cache?" in one request', (ctx: ThreadWorld) =>
  ask(ctx, TWO_QUESTIONS()),
);

step(
  'the user went on to "Which cache?" without answering "Which database?"',
  async (ctx: ThreadWorld) => {
    await pressKey(ctx, "Tab");
    await settle();
    expect(hostState(ctx, "userInput").question).toBe("Which cache?");
  },
);

step(
  "the user types {string} as the answer to {string}",
  async (ctx: AnswerWorld, text: string, question: string) => {
    expect(hostState(ctx, "userInput").question).toBe(question);
    ctx.typedAnswer = text;
    await typeText(ctx, text);
    await settle();
  },
);

step("the answer button reads {string}", async (ctx: ThreadWorld, label: string) => {
  expect(hostState(ctx, "userInput").primaryActionLabel).toBe(label);
  expect(plain(hostState(ctx, "composer").footer.primary)).toBe(`▸ ${label} ⏎`);
  expect(await snapshot(ctx)).toContain(`▸ ${label}`);
});

step("the user presses Enter in the answer", async (ctx: ThreadWorld) => {
  await pressKey(ctx, "Enter");
  await settle();
});

step("the user presses the answer button", async (ctx: ThreadWorld) => {
  await clickText(ctx, hostState(ctx, "userInput").primaryActionLabel);
  await settle();
});

/** An open question's text; plugins.steps.ts's "{string} is shown" calls this first. */
export async function expectQuestionShown(ctx: ThreadWorld, question: string) {
  expect(hostState(ctx, "userInput").question).toBe(question);
  expect(await snapshot(ctx)).toContain(question);
}

step("no answer has been sent", (ctx: ThreadWorld) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([]);
});

// Upstream #23626: neither Enter nor the answer button passes a question with no answer.
step('the user presses Enter before answering "Which database?"', async (ctx: ThreadWorld) => {
  await pressKey(ctx, "Enter");
  await settle();
});

step('"Which database?" is still shown and Next stays unavailable', async (ctx: ThreadWorld) => {
  const stillThere = async () => {
    await expectQuestionShown(ctx, "Which database?");
    expect(recorded(ctx, "respondUserInput")).toEqual([]);
  };
  await stillThere();
  const button = await cellOn(ctx, "▸ Next question", "▸");
  expectColour(button.span.fg, THEME.dim);
  await clickText(ctx, "Next question");
  await settle();
  await stillThere();
});

step("the user picks {string} and then {string}", async (ctx: ThreadWorld, ...labels: string[]) => {
  for (const label of labels) {
    await pick(ctx, [label]);
    await pressKey(ctx, "Enter");
    await settle();
  }
});

step("both answers are sent to the agent", (ctx: ThreadWorld) => {
  expectAnswer(ctx, { q1: "Postgres", q2: "Redis" });
});

// Upstream #35574. Choosing an option in place of typed text is erasing the text
// (typed wins over the highlight) and moving to the option; Undo is the field's own.
step("the user types an answer and chooses an option instead", async (ctx: AnswerWorld) => {
  ctx.typedAnswer = "MySQL";
  await typeText(ctx, "MySQL");
  await pressKey(ctx, "Ctrl+U");
  await pick(ctx, ["SQLite"]);
  expect(hostState(ctx, "userInput").customAnswer).toBe("");
});

step("the user restores the text with Undo and submits it", async (ctx: AnswerWorld) => {
  await pressKey(ctx, "Ctrl+Z");
  expect(hostState(ctx, "userInput").customAnswer).toBe(ctx.typedAnswer);
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe(ctx.typedAnswer);
  await pressKey(ctx, "Enter");
  await settle();
  expectAnswer(ctx, { q1: ctx.typedAnswer });
});

step("the thread draft no longer contains that answer", async (ctx: AnswerWorld) => {
  // The request resolves, so the prompt's own draft is what shows again.
  await updateThread(ctx, (detail) => ({
    activities: [
      ...detail.activities,
      activity("act-req-1-resolved", 30, {
        tone: "info",
        kind: "user-input.resolved",
        summary: "User input resolved",
        payload: { requestId: "req-1" },
      }),
    ],
  }));
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(findObject(ctx, "composerInput").get("text")).toBe("");
  expect(recorded(ctx, "respondUserInput")).toHaveLength(1);
});

// Upstream #34855. The note is made where the diff is read, so it is made with the
// same keys as a note for the next prompt; while a question waits it joins the answer.
const AUTH_LINES = [10, 11, 12, 13, 14].map((line) => `+  const step${line} = check(${line});`);
const AUTH_DIFF = [
  "diff --git a/src/auth.ts b/src/auth.ts",
  "--- a/src/auth.ts",
  "+++ b/src/auth.ts",
  "@@ -9,0 +10,5 @@",
  ...AUTH_LINES,
].join("\n");
const AUTH_NOTE = "Check the token before reading it";

step("the agent is waiting on an answer to a pending question", async (ctx: ThreadWorld) => {
  await expectQuestionShown(ctx, "Which database?");
});

export async function noteOnAuth(ctx: ThreadWorld) {
  ctx.respond!.getFullThreadDiff = async () => AUTH_DIFF;
  await updateThread(ctx, () => ({ checkpoints: [checkpoint(1, ["src/auth.ts"], 5, null)] }));
  // ^K is the answer field's own while a question waits: the palette is behind ^X.
  await pressKey(ctx, "Ctrl+X");
  await typeText(ctx, "k");
  await chooseCommand(ctx, "View all changes");
  await settle();
  expect(hostState(ctx, "mode")).toBe("diff");
  await pressKey(ctx, "c");
  await settle();
  // The first changed line, then the last one the note runs through.
  await pressKey(ctx, "Enter");
  await settle();
  for (let line = 10; line < 14; line += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle();
  await typeText(ctx, AUTH_NOTE);
  await pressKey(ctx, "Enter");
  await settle();
  await pressKey(ctx, "Esc");
  await settle();
}

step(
  "the user adds a review comment on {string} lines {int} to {int} to the answer",
  async (ctx: ThreadWorld, path: string, first: number, last: number) => {
    expect([path, first, last]).toEqual(["src/auth.ts", 10, 14]);
    await noteOnAuth(ctx);
    // Back at the question, which says what the answer carries.
    expect(hostState(ctx, "mode")).toBe("userInput");
    expect(await snapshot(ctx)).toContain("▪ src/auth.ts L10-14");
  },
);

step("the user submits the answer", async (ctx: ThreadWorld) => {
  await pressKey(ctx, "Enter");
  await settle();
});

step(
  "the agent receives the file path, line range, comment text and diff lines of that review comment",
  (ctx: ThreadWorld) => {
    const [call, ...more] = recorded(ctx, "respondUserInput");
    expect(more).toEqual([]);
    const [, requestId, answers, context] = call as [
      string,
      string,
      Record<string, string>,
      { version: number; records: Array<Record<string, unknown>> },
    ];
    expect(requestId).toBe("req-1");
    expect(context.version).toBe(1);
    expect(context.records).toHaveLength(1);
    const [record] = context.records;
    expect(record).toMatchObject({
      kind: "review-comment",
      filePath: "src/auth.ts",
      rangeLabel: "+10 to +14",
      label: "src/auth.ts L10-14",
      text: AUTH_NOTE,
      diff: AUTH_LINES.join("\n"),
    });
    // The answer names the comment, so the agent reads it where it belongs.
    expect(answers.q1).toStartWith("Postgres");
    expect(answers.q1).toContain(`(hal-c2-context://v1/review-comment/${record!.contextId})`);
  },
);

// Upstream #35897. The MC keeps the answer as typed, its links pointing at the
// records; the row in history is made from that.
const TYPED_XML = "<b>keep</b>";

step(
  "the user submits a review comment with an answer containing literal XML",
  async (ctx: ThreadWorld) => {
    await noteOnAuth(ctx);
    await typeText(ctx, TYPED_XML);
    await pressKey(ctx, "Enter");
    await settle();
    const [, requestId, answers, context] = recorded(ctx, "respondUserInput")[0] as [
      string,
      string,
      Record<string, string>,
      unknown,
    ];
    await updateThread(ctx, (detail) => ({
      activities: [
        ...detail.activities,
        activity("act-req-1-resolved", 30, {
          tone: "approval",
          kind: "user-input.resolved",
          summary: "Input requested",
          payload: {
            requestId,
            turnItem: {
              id: "item-req-1",
              type: "user_input_request",
              requestId,
              questions: [DATABASE()],
              questionAnswer: { requestId, answers, attachmentsByQuestionId: {}, context },
            },
          },
        }),
      ],
    }));
  },
);

step("the user reads the answer in history", async (ctx: AnswerWorld) => {
  // The question's row opens into the whole answer.
  await clickText(ctx, `Which database?  ${TYPED_XML}`);
  ctx.historyScreen = await snapshot(ctx);
});

step("the typed XML remains and the provider's context envelope is hidden", (ctx: AnswerWorld) => {
  const screen = ctx.historyScreen!;
  const rows = screen.split("\n").map((row) => row.trim());
  expect(rows.some((row) => row.includes(` ${TYPED_XML} src/auth.ts L10-14`))).toBe(true);
  // Neither the link that carries the comment nor the record behind it.
  expect(screen).not.toContain("hal-c2-context");
  expect(screen).not.toContain("review_comment");
  expect(screen).not.toContain(AUTH_NOTE);
  expect(screen).not.toContain(AUTH_LINES[0]!);
});

// --- a question that closes unanswered ----------------------------------------------

/** How the question last asked ends: its activity carries the MC's request status. */
async function closeQuestion(ctx: ThreadWorld, requestStatus: "cancelled" | "expired") {
  const asked = ctx.thread!.activities.findLast(({ kind }) => kind === "user-input.requested")!;
  const { requestId } = asked.payload as { requestId: string };
  await updateThread(ctx, (detail) => ({
    session: { status: "idle" } as never,
    activities: [
      ...detail.activities,
      activity("act-closed", 30, {
        tone: "info",
        kind: "user-input.resolved",
        summary: "User input resolved",
        payload: { requestId, requestStatus },
      }),
    ],
  }));
  await settle();
}

step("the thread's ordinary draft reads {string}", async (ctx: ThreadWorld, text: string) => {
  ctx.host!.dispatch("composer.text.set", { text });
  await settle();
});

step(
  "the user is editing a queued message when the agent asks {string} again",
  async (ctx: ThreadWorld, question: string) => {
    // The first question was answered, and a message queued behind the running turn.
    await updateThread(ctx, (detail) => ({
      activities: [
        ...detail.activities,
        activity("act-answered", 5, {
          tone: "info",
          kind: "user-input.resolved",
          summary: "User input resolved",
          payload: { requestId: "req-1", requestStatus: "resolved" },
        }),
      ],
      messages: [
        ...detail.messages,
        message("queued-a", "user", "fix typo", 6, {
          queued: { runId: "run-a", position: 1, held: false },
        } as never),
      ],
    }));
    ctx.host!.dispatch("composer.queue.edit", { runId: "run-a" });
    await settle();
    expect(hostState(ctx, "composer").text).toBe("fix typo");
    // Asked with a second question whose suggested answer the user never touches.
    await updateThread(ctx, (detail) => ({
      activities: [
        ...detail.activities,
        questionRequest(
          "req-2",
          [
            { ...DATABASE(), question },
            { id: "q2", question: "Any notes?", options: [], initialAnswer: "No notes" },
          ],
          7,
        ),
      ],
    }));
  },
);

step(
  "the user typed {string} as a custom answer to {string} without submitting",
  async (ctx: ThreadWorld, text: string, question: string) => {
    expect(hostState(ctx, "userInput").question).toBe(question);
    await typeText(ctx, text);
    expect(hostState(ctx, "userInput").customAnswer).toBe(text);
  },
);

step("the user stops the turn", async (ctx: ThreadWorld) => {
  // Esc sets the question aside; the Stop button then stops the turn and leaves the edit.
  await pressKey(ctx, "Esc");
  await settle();
  await clickText(ctx, "Stop");
  expect(recorded(ctx, "interrupt")).toEqual([["t1"]]);
  // The MC closes what the stopped run left waiting.
  await closeQuestion(ctx, "cancelled");
});

step("the turn ends without an answer", (ctx: ThreadWorld) => closeQuestion(ctx, "expired"));

step(
  "{string} is appended to the thread's ordinary draft without disturbing any queued-message edit",
  async (ctx: ThreadWorld, text: string) => {
    expect(hostState(ctx, "userInput").pending).toBe(false);
    expect(hostState(ctx, "composer").text).toBe("fix typo");
    expect(findObject(ctx, "composerInput").get("text")).toBe("fix typo");
    expect(recorded(ctx, "editQueued")).toEqual([]);
    ctx.host!.dispatch("composer.queue.cancelEdit");
    await settle();
    expect(hostState(ctx, "composer").text).toBe(`also check caching\n\n${text}`);
  },
);

step("untouched suggested answers are not copied into the draft", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "composer").text).not.toContain("No notes");
  expect(await snapshot(ctx)).not.toContain("No notes");
});
