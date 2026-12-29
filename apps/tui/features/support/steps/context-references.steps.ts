// composer/context-references.feature: what the "@" and "#" menus offer, models and files
// named in a message, and quotes in a sent one.
import { expect } from "bun:test";

import type {
  OrchestrationThread,
  ProjectEntry,
  PullRequestListEntry,
  ServerProvider,
} from "@hal-c2/contracts";

import {
  citationOf,
  formatAssistantCitationLink,
  renderedReply,
  replyParts,
} from "../../../src/citation.ts";
import type { TuiComposerState, TuiSelectState } from "../../../src/host/composerState.ts";
import { flattenModelOptions } from "../../../src/models.ts";
import { step } from "../../steps.ts";
import { addProject, addThread, env, ENVIRONMENT_ID, threadNamed, ui } from "../environment.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { chooseCommand, clickText, selectThread } from "../threadUi.ts";
import {
  deferred,
  hostState,
  message,
  plain,
  recorded,
  timelineText,
  type ThreadWorld,
} from "../threadWorld.ts";
import {
  clickObject,
  findObject,
  pasteText,
  pressKey,
  settle,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { chooseInPicker } from "./controls.steps.ts";
import { openPullRequest, world as pullRequestWorld } from "./pull-request-actions.steps.ts";
import { highlighted } from "./timeline-links.steps.ts";

interface ReferenceWorld extends ThreadWorld {
  /** The file the scenario is about. */
  file?: string;
  /** Answers a search the scenario holds open. */
  answers?: Map<string, (entries: ReadonlyArray<ProjectEntry>) => void>;
  /** Where the suggestion the user goes for was on screen. */
  aim?: { x: number; y: number };
  pullRequests?: PullRequestListEntry[];
  reference?: string;
  /** The thread after each page that covered it closed. */
  shown?: Array<{ below: number; screen: string }>;
}

const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const labels = (ctx: World) => select(ctx).options.map((option) => option.label);
const file = (path: string) => ({ path, kind: "file" }) as ProjectEntry;

/** The workspace holds these files, and the MC refuses a search longer than it takes. */
function holdFiles(ctx: World, ...paths: string[]) {
  ctx.fake!.override("searchEntries", async (_cwd, query, limit) => {
    if (query.length > 256) throw new Error("The search is too long.");
    const needle = query.toLowerCase();
    return paths
      .filter((path) => path.toLowerCase().includes(needle))
      .slice(0, limit)
      .map(file);
  });
}

const CLAUDE_MODELS = [
  ["claude-opus-5-5", "Opus 5.5"],
  ["claude-aurora-1", "Aurora 1"],
].map(([slug, name]) => ({ slug, name, isCustom: false, capabilities: null }));

/** Claude is signed in with models of its own, beside the thread's Codex. */
async function offerClaude(ctx: World) {
  const providers = PROVIDERS.map((provider) =>
    provider.instanceId === "claude"
      ? { ...provider, driver: "claudeAgent", models: CLAUDE_MODELS }
      : provider,
  ) as unknown as ServerProvider[];
  ctx.fake!.server.providers = providers;
  ctx.fake!.override(
    "getServerConfig",
    async () => ({ settings: ctx.fake!.server.settings, providers }) as never,
  );
  ctx.fake!.override("listModels", async () => flattenModelOptions(providers));
  await chooseCommand(ctx, "Refresh providers");
  await settle(ctx);
}

/** These messages follow what the thread holds. */
async function append(ctx: World, ...messages: ReturnType<typeof message>[]) {
  const detail = ctx.fake!.currentThread("t1")!;
  ctx.fake!.emitThread({ ...detail, messages: [...detail.messages, ...messages] });
  await settle(ctx);
}

/** The MC puts the message just sent in the thread. */
async function echo(ctx: World): Promise<string> {
  const [call, ...more] = recorded(ctx, "sendReply");
  expect(more).toEqual([]);
  const text = call![1] as string;
  await append(ctx, message("m-sent", "user", text, 100));
  return text;
}

/** The conversation's line that holds `text`, as it is styled. */
const styledLine = (ctx: World, text: string) =>
  (hostState(ctx, "timeline").items as Array<{ lines: Array<{ text: any }> }>)
    .flatMap((item) => item.lines)
    .filter((line) => plain(line.text).includes(text));

// --- the "@" menu ---------------------------------------------------------------------------

step("the open project's workspace contains files", (ctx: World) =>
  holdFiles(ctx, "README.md", "src/cart.ts"),
);

step("Claude is ready and offers {string}", async (ctx: World, name: string) => {
  expect(CLAUDE_MODELS.map((model) => model.name)).toContain(name);
  await offerClaude(ctx);
});

step(/^the user types "([@#][^"]*)" in the composer$/, async (ctx: World, typed: string) => {
  if (typed === "@a") {
    // Something of each kind that an "a" could stand for.
    holdFiles(ctx, "README.md", "src/cart.ts");
    await offerClaude(ctx);
  }
  expect(composer(ctx).text).toBe("");
  await typeText(ctx, typed[0]!);
  await settle(ctx);
  if (typed.length > 1) await typeText(ctx, typed.slice(1));
  await settle(ctx);
});

step("the user can choose a workspace file immediately", async (ctx: World) => {
  expect(select(ctx)).toMatchObject({ open: true, status: "ready", query: "" });
  expect(labels(ctx)).toEqual(["README.md", "src/cart.ts"]);
  expect(await snapshot(ctx)).toContain("src/cart.ts");
  // One bounded search, not a walk of the workspace.
  expect(recorded(ctx, "searchEntries").map((args) => args.slice(1))).toEqual([["", 80]]);
  expect(recorded(ctx, "listEntries")).toEqual([]);
  await chooseInPicker(ctx, "src/cart.ts");
  expect(composer(ctx).text).toBe("@src/cart.ts ");
});

step("the mention menu offers {string} from Claude", async (ctx: World, name: string) => {
  expect(select(ctx).options).toEqual([
    expect.objectContaining({ label: `✻ ${name}`, description: "Claude" }),
  ]);
  expect(await snapshot(ctx)).toContain(`✻ ${name}`);
});

step("the user picks it", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(select(ctx).open).toBe(false);
});

step(
  "the draft holds {string} shown as a chip with Claude's icon",
  async (ctx: World, token: string) => {
    expect(composer(ctx).text).toBe(`${token} `);
    expect(composer(ctx).models).toEqual([{ token, label: "✻ Opus 5.5" }]);
    const chip = findObject(ctx, `composerNamedModel-${token}`);
    expect(chip.get("visible")).toBe(true);
    expect(await snapshot(ctx)).toContain("× ✻ Opus 5.5");
  },
);

step("the mention menu offers only files", async (ctx: World) => {
  expect(labels(ctx)).toEqual(["README.md", "src/cart.ts"]);
  // A second letter is enough to name a model.
  await typeText(ctx, "u");
  await settle(ctx);
  expect(labels(ctx)).toEqual(["✻ Aurora 1"]);
});

// --- a thread on another machine of the cluster ----------------------------------------------

const HERE = "laptop";
const machineId = (label: string) => `env-${label}`;
const linkOf = (ctx: World, title: string) =>
  `[${title}](hal-c2://thread/${machineId(threadNamed(ctx, title).machine!)}/${threadNamed(ctx, title).id})`;

/** "Fix the cart" is open here, and `title` is a thread on `machine`. */
async function openBeside(ctx: World, title: string, machine: string) {
  env(ctx).machines = [HERE, machine].map((label) => ({
    id: machineId(label),
    label,
    online: true,
  }));
  for (const [name, label] of [
    ["Fix the cart", HERE],
    [title, machine],
  ] as const) {
    addThread(ctx, name, { projectId: addProject(ctx, "shop", label).id, machine: label });
  }
  await ui(ctx);
  await selectThread(ctx, "Fix the cart");
  const { id, projectId } = threadNamed(ctx, "Fix the cart");
  ctx.fake!.emitThread({
    ...thread(),
    id,
    projectId,
    title: "Fix the cart",
    messages: [],
  } as never);
  await settle(ctx);
}

step(
  "the machine {string} is in the MC's cluster and has a thread {string}",
  (ctx: World, machine: string, title: string) => openBeside(ctx, title, machine),
);

step("the user types {string} in a draft on this machine", async (ctx: World, typed: string) => {
  // A file of that name comes first: Enter on what is typed fast still takes the file.
  holdFiles(ctx, "deploy.sh");
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, typed.slice(1));
  await settle(ctx);
});

step(
  "{string} is offered as a thread on {string}",
  async (ctx: World, title: string, machine: string) => {
    expect(select(ctx).options.map(({ label, description }) => [label, description])).toEqual([
      ["deploy.sh", ""],
      [title, `Thread on ${machine}`],
    ]);
    const rows = (await snapshot(ctx)).split("\n");
    const about = rows.findIndex((line) => line.includes(`Thread on ${machine}`));
    expect(rows[about - 1]).toContain(title);
    await pressKey(ctx, "Down");
  },
);

step(
  "the user copied a reference to {string} on the cluster machine {string}",
  async (ctx: ReferenceWorld, title: string, machine: string) => {
    await openBeside(ctx, title, machine);
    ctx.reference = linkOf(ctx, title);
  },
);

step("the user pastes it into a draft on this machine", async (ctx: ReferenceWorld) => {
  await pasteText(ctx, ctx.reference!);
  await settle(ctx);
});

step(
  "the draft references {string} on {string}",
  async (ctx: World, title: string, machine: string) => {
    expect(composer(ctx).text).toBe("");
    expect(composer(ctx).contexts.map((record) => record.label)).toEqual([`${title} · ${machine}`]);
    const screen = await snapshot(ctx);
    expect(screen).toContain(`× ${title} · ${machine}`);
    // The user knows what the agent gets of it before sending.
    expect(composer(ctx).noticeLines.join(" ")).toBe(
      `“${title}” is on ${machine}: the agent gets its title and link, and reads its history there.`,
    );
  },
);

/** It goes out as the link it is, which names the thread to an agent whose MC can read it there. */
async function sendReference(ctx: World) {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const [call, ...more] = recorded(ctx, "sendReply");
  expect(more).toEqual([]);
  expect(call![1]).toBe(linkOf(ctx, "Deploy the API"));
  expect(JSON.stringify(call)).not.toContain("records");
  expect(composer(ctx).contexts).toEqual([]);
}

step("the message can be sent", sendReference);

step("it is not marked as unreadable", async (ctx: World) => {
  // The link leads to the thread, and nothing holds the message back.
  await sendReference(ctx);
});

// --- an answer to an earlier search ---------------------------------------------------------

const MIGRATION = "db/Migrations/001.sql";

step(
  "the user typed {string} and {string} is suggested",
  async (ctx: ReferenceWorld, typed: string, found: string) => {
    const answers = (ctx.answers = new Map());
    ctx.held = 1;
    ctx.fake!.override("searchEntries", (_cwd, query) => {
      const answer = deferred<ReadonlyArray<ProjectEntry>>();
      answers.set(query, answer.resolve);
      return answer.promise;
    });
    await typeText(ctx, "@");
    await settle(ctx);
    await typeText(ctx, typed.slice(1));
    await settle(ctx);
    answers.get(typed.slice(1))!([file(found)]);
    await settle(ctx);
    expect(labels(ctx)).toEqual([found]);
    const rows = (await snapshot(ctx)).split("\n");
    const y = rows.findIndex((row) => row.includes(found));
    ctx.aim = { x: rows[y]!.indexOf(found) + 1, y };
  },
);

step(
  "the user typed on to {string} before new results arrived",
  async (ctx: ReferenceWorld, typed: string) => {
    for (const _letter of select(ctx).query) await pressKey(ctx, "Backspace");
    await typeText(ctx, typed.slice(1));
    await settle(ctx);
    expect(select(ctx).query).toBe(typed.slice(1));
    expect(ctx.answers!.has(typed.slice(1))).toBe(true);
  },
);

step(
  /^the user takes "([^"]+)" with (Click|Enter|Tab)$/,
  async (ctx: ReferenceWorld, taken: string, input: string) => {
    if (input === "Click") await ctx.app!.click(ctx.aim!.x, ctx.aim!.y);
    else await pressKey(ctx, input);
    await settle(ctx);
    // Its own answer comes late, too.
    ctx.answers!.get("")!([file(taken)]);
    await settle(ctx);
  },
);

step(
  "the suggestions for {string} can be taken once they arrive",
  async (ctx: ReferenceWorld, typed: string) => {
    expect(labels(ctx)).toEqual([]);
    expect(composer(ctx).references).toEqual([]);
    ctx.answers!.get(typed.slice(1))!([file(MIGRATION)]);
    await settle(ctx);
    expect(labels(ctx)).toEqual([MIGRATION]);
    await chooseInPicker(ctx, MIGRATION);
    expect(composer(ctx).text).toBe(`@${MIGRATION} `);
  },
);

// --- files by awkward names -----------------------------------------------------------------

const holdFile = (ctx: ReferenceWorld, path: string) => {
  ctx.file = path;
  holdFiles(ctx, path, "README.md");
};

step("the project has the file {string}", holdFile);
step("the project contains {string}", holdFile);

async function mention(ctx: World, path: string) {
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, path);
  await settle(ctx);
  await chooseInPicker(ctx, path);
}

step("the user mentions {string} in the composer", (ctx: World, path: string) =>
  mention(ctx, path),
);

step("{string} is a file reference", async (ctx: World, path: string) => {
  expect(composer(ctx).text).toBe(`@${path} `);
  expect(composer(ctx).references).toEqual([{ path, label: `@${path}` }]);
  expect(await snapshot(ctx)).toContain(`× @${path}`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const sent = await echo(ctx);
  // The address leads back to the file, and the conversation names it.
  const name = path.slice(path.lastIndexOf("/") + 1);
  const address = /^\[.*\]\(([^()\s]+)\)$/.exec(sent)?.[1];
  expect(decodeURIComponent(address ?? "")).toBe(path);
  expect(timelineText(ctx).filter((line) => line.trim() === name)).toHaveLength(1);
});

step(
  "the user types {string} or {string} in the composer",
  async (ctx: ReferenceWorld, first: string, second: string) => {
    await typeText(ctx, "@");
    await settle(ctx);
    await typeText(ctx, first.slice(1));
    await settle(ctx);
    expect(labels(ctx)).toEqual([ctx.file!]);
    for (const _letter of select(ctx).query) await pressKey(ctx, "Backspace");
    await typeText(ctx, second.slice(1));
    await settle(ctx);
    // The MC is asked for what was typed, brackets and all.
    const asked = recorded(ctx, "searchEntries").map((args) => args[1]);
    expect(asked).toContain(first.slice(1));
    expect(asked.at(-1)).toBe(second.slice(1));
  },
);

step("{string} appears in the suggestions", async (ctx: World, path: string) => {
  expect(labels(ctx)).toEqual([path]);
  await chooseInPicker(ctx, path);
  expect(composer(ctx).text).toBe(`@${path} `);
});

step(
  "the project has a file whose path is {int} characters long",
  (ctx: ReferenceWorld, length: number) => {
    const name = "/page.tsx";
    const path = `src/${"nested/".repeat(length)}`.slice(0, length - name.length - 1) + "x" + name;
    expect(path).toHaveLength(length);
    holdFile(ctx, path);
  },
);

step(
  "the user types {string} and that whole path in the composer",
  async (ctx: ReferenceWorld, trigger: string) => {
    await typeText(ctx, trigger);
    await settle(ctx);
    await typeText(ctx, ctx.file!);
    await settle(ctx);
  },
);

step("the file is offered as a suggestion", (ctx: ReferenceWorld) => {
  expect(select(ctx).status).toBe("ready");
  expect(labels(ctx)).toEqual([ctx.file!]);
});

step("picking it inserts the whole path", async (ctx: ReferenceWorld) => {
  await chooseInPicker(ctx, ctx.file!);
  expect(composer(ctx).text).toBe(`@${ctx.file} `);
  expect(composer(ctx).references.map((reference) => reference.path)).toEqual([ctx.file!]);
});

step("the draft mentions {string}", async (ctx: ReferenceWorld, path: string) => {
  holdFile(ctx, path);
  await mention(ctx, path);
});

step("the user sends it", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

const BOLD_OR_ITALIC = 1 | 4;

step(
  "the message shows one file reference labelled {string} without extra emphasized text",
  async (ctx: ReferenceWorld, label: string) => {
    const sent = await echo(ctx);
    // One link, its underscores escaped: a client that reads Markdown whole would drop them.
    expect(sent).toBe(`[${label.replaceAll("_", "\\_")}](${ctx.file})`);
    const [line, ...rest] = styledLine(ctx, label);
    expect(rest).toEqual([]);
    expect(plain(line!.text).trim()).toBe(label);
    for (const part of line!.text.chunks) {
      expect((part.attributes ?? 0) & BOLD_OR_ITALIC, `"${part.text}" is emphasized`).toBe(0);
    }
    expect(await snapshot(ctx)).toContain(label);
  },
);

// --- models in a message --------------------------------------------------------------------

step(
  "the agent receives the message text with the model reference as written",
  async (ctx: World) => {
    expect(await echo(ctx)).toBe("review this with model:claude/claude-opus-5-5");
    // It names a model on offer, so the reference was one the client knows.
    expect(timelineText(ctx).join("\n")).toMatch(/review this with \S Opus 5\.5/);
  },
);

step("the thread still runs on {string}", (ctx: World, model: string) => {
  expect(composer(ctx).selectedModel).toBe(model);
  expect(ctx.fake!.currentThread("t1")!.modelSelection.model).toBe(model);
  expect(recorded(ctx, "setThreadModel")).toEqual([]);
  // The message carries no pick of its own.
  expect(recorded(ctx, "sendReply")[0]![3]).toBeUndefined();
});

step("a message holds {string}", async (ctx: ReferenceWorld, reference: string) => {
  await offerClaude(ctx);
  ctx.reference = reference;
  await append(
    ctx,
    message("m-user", "user", `ask ${reference} first`, 100),
    message("m-agent", "assistant", `asked ${reference}, then model:claude/claude-opus-5-5`, 101),
  );
});

step("it is shown as plain text, not as a model chip", async (ctx: ReferenceWorld) => {
  const lines = timelineText(ctx).map((line) => line.trim());
  expect(lines).toContain(`ask ${ctx.reference} first`);
  // The one beside it does resolve, so what a chip looks like is known.
  expect(lines).toContain(`asked ${ctx.reference}, then ✻ Opus 5.5`);
  const [line] = styledLine(ctx, `asked ${ctx.reference}`);
  const drawn = (text: string) =>
    line!.text.chunks.find((part: { text: string }) => part.text.includes(text));
  expect(drawn("✻ Opus 5.5").fg).not.toEqual(drawn("asked").fg);
  expect(drawn("model:").fg).toEqual(drawn("asked").fg);
});

// --- quotes ---------------------------------------------------------------------------------

const PASSAGE = "The tax is rounded twice.";
const REPLY = `The cart was off by a cent. ${PASSAGE} I fixed both places.`;

/** The agent's reply `id`, with enough said after it to push it off the screen. */
const conversation = (id: string) => [
  message(id, "assistant", REPLY, 1),
  ...Array.from({ length: 40 }, (_, at) =>
    message(`later-${at}`, "assistant", `Later reply ${at}.`, 2 + at),
  ),
];

/** A long conversation ends with a message that quotes its first reply. */
async function sendQuote(ctx: World, comment: string) {
  const reply = renderedReply(REPLY);
  const part = replyParts(reply).find((entry) => entry.text === PASSAGE)!;
  const where = { environmentId: ENVIRONMENT_ID, threadId: "t1", messageId: "m-reply" };
  const link = formatAssistantCitationLink({ ...citationOf(where, reply, part), comment });
  await append(
    ctx,
    ...conversation("m-reply"),
    message("m-quote", "user", `Look here\n\n${link}`, 100),
  );
}

step(
  "the user sent a message quoting a passage of the agent's reply with the comment {string}",
  sendQuote,
);

step("the user looks at the sent message", async (ctx: World) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("Look here");
  expect(screen).not.toContain("citation://");
  expect(highlighted(ctx)).toBe("");
});

step(
  "the quote shows the quoted passage in its surrounding text, with {string} under it",
  async (ctx: World, comment: string) => {
    const lines = timelineText(ctx).map((line) => line.trim());
    const quote = lines.findIndex((line) => line.startsWith("❝"));
    const under = lines.indexOf(comment);
    expect(quote).toBeGreaterThanOrEqual(0);
    expect(under).toBeGreaterThan(quote);
    expect(lines.slice(quote, under).join(" ")).toBe(
      `❝ The cart was off by a cent. “${PASSAGE}” I fixed both places.`,
    );
    const screen = await snapshot(ctx);
    expect(screen).toContain("❝ The cart was off by a cent.");
    expect(screen).toContain(comment);
  },
);

step("choosing the quote goes to the passage in the agent's reply", async (ctx: World) => {
  await clickText(ctx, "❝ The cart was off by a cent.");
  await settle(ctx);
  expect(highlighted(ctx)).toBe(PASSAGE);
  const rows = (await snapshot(ctx)).split("\n").filter((row) => row.includes(PASSAGE));
  expect(rows.some((row) => !row.includes("“"))).toBe(true);
});

/** Rows of the conversation below the screen. */
const rowsBelow = (ctx: World) => {
  const view = findObject(ctx, "timeline");
  const read = (name: string) => Number(view.get(name));
  return read("contentHeight") - read("layoutHeight") - read("contentY");
};

step("the user went to the source of a quote in a sent message", async (ctx: World) => {
  await sendQuote(ctx, "why?");
  await clickText(ctx, "❝ The cart was off by a cent.");
  await settle(ctx);
  expect(highlighted(ctx)).toBe(PASSAGE);
  expect(rowsBelow(ctx)).toBeGreaterThan(20);
});

step("then scrolled to the end of the thread", async (ctx: World) => {
  ctx.host!.dispatch("timeline.scroll", { to: "bottom" });
  await settle(ctx);
  expect(rowsBelow(ctx)).toBeLessThanOrEqual(1);
});

step("the user opens Settings or Usage and closes it again", async (ctx: ReferenceWorld) => {
  ctx.shown = [];
  for (const [command, place] of [
    ["Open settings", "settings"],
    ["Open usage", "usage"],
  ] as const) {
    await chooseCommand(ctx, command);
    await settle(ctx);
    expect(await snapshot(ctx), `${place} covers the thread`).not.toContain("Look here");
    await pressKey(ctx, "Escape");
    await settle(ctx);
    ctx.shown.push({ below: rowsBelow(ctx), screen: await snapshot(ctx) });
  }
});

step(
  "the thread is still at its end and does not jump back to the quote's source",
  (ctx: ReferenceWorld) => {
    expect(ctx.shown).toHaveLength(2);
    for (const { below, screen } of ctx.shown!) {
      expect(below).toBeLessThanOrEqual(1);
      expect(screen).toContain("Look here");
      expect(screen).toContain("Later reply 39.");
    }
  },
);

step("copying the message copies each quote once, with its comment", async (ctx: World) => {
  await chooseCommand(ctx, "Copy a message…");
  await chooseInPicker(ctx, "Look here");
  expect(ctx.clipboard).toEqual([`Look here\n\n> ${PASSAGE}\n\nwhy?`]);
});

step("the agent's reply has an id over {int} characters long", async (ctx: World, over: number) => {
  await append(ctx, message(`reply-${"x".repeat(over)}`, "assistant", REPLY, 1));
});

step("the user quotes part of the reply", async (ctx: World) => {
  await chooseCommand(ctx, "Quote part of a reply in the prompt…");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await chooseInPicker(ctx, PASSAGE);
});

step("the draft carries the quote with a comment field", async (ctx: World) => {
  const [quote, ...rest] = composer(ctx).citations;
  expect(rest).toEqual([]);
  expect(quote!.label).toBe(`“${PASSAGE}”`);
  expect(composer(ctx).text).toBe("");
  await clickObject(ctx, `composerCitationLabel-${quote!.id}`);
  expect(hostState(ctx, "ask")).toMatchObject({ label: "comment" });
  await typeText(ctx, "why?");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).citations[0]).toMatchObject({ commented: true, label: "“why?”" });
});

step("the sent message carries it as a quote, not as link text", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const sent = await echo(ctx);
  expect(sent).toContain(encodeURIComponent(ctx.fake!.currentThread("t1")!.messages[0]!.id));
  const lines = timelineText(ctx).map((line) => line.trim());
  expect(lines.join(" ")).toContain(`“${PASSAGE}”`);
  expect(lines).toContain("why?");
  expect(await snapshot(ctx)).not.toContain("citation://");
});

// --- what a thread can be asked -------------------------------------------------------------

step(
  "a thread has user messages only before the loaded page of history",
  async (ctx: ReferenceWorld) => {
    const providers = PROVIDERS.map((provider) => ({
      ...provider,
      slashCommands: [{ name: "compact", description: "Summarise the conversation so far" }],
    })) as unknown as ServerProvider[];
    ctx.fake!.server.providers = providers;
    ctx.fake!.override(
      "getServerConfig",
      async () => ({ settings: ctx.fake!.server.settings, providers }) as never,
    );
    await chooseCommand(ctx, "Refresh providers");
    const detail = {
      ...ctx.fake!.currentThread("t1")!,
      messages: [message("m-late", "assistant", "Still at it.", 1)],
    } as OrchestrationThread;
    ctx.fake!.emitThread(detail, { hasMore: true, loadingOlder: false });
    await settle(ctx);
  },
);

step("the user asks which commands are available", async (ctx: World) => {
  await typeText(ctx, "/");
  await settle(ctx);
  expect(select(ctx)).toMatchObject({ open: true, title: "commands" });
});

step("the user can compact the conversation", async (ctx: World) => {
  await chooseInPicker(ctx, "/compact");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(recorded(ctx, "sendReply").map((args) => args[1])).toEqual(["/compact"]);
});

// --- the "#" menu ---------------------------------------------------------------------------

/** The host lists these open pull requests for the project. */
function listPullRequest(ctx: ReferenceWorld, change: Partial<PullRequestListEntry>) {
  if (!ctx.pullRequests) {
    const listed = (ctx.pullRequests = [] as PullRequestListEntry[]);
    ctx.fake!.override("listPullRequests", async () => ({
      entries: [...listed],
      errors: [],
      providers: [],
    }));
  }
  openPullRequest(ctx, change.number!);
  ctx.pullRequests.push({ ...pullRequestWorld(ctx).entry!, ...change });
}

step(
  "the project's repository has pull request {int} updated at {string}",
  (ctx: ReferenceWorld, number: number, updatedAt: string) =>
    listPullRequest(ctx, { number, updatedAt, title: `Change ${number}` }),
);

step(
  "pull request {int} updated at {string}",
  (ctx: ReferenceWorld, number: number, updatedAt: string) =>
    listPullRequest(ctx, { number, updatedAt, title: `Change ${number}` }),
);

step(
  "pull request {int} is offered before pull request {int}",
  async (ctx: World, first: number, second: number) => {
    expect(select(ctx)).toMatchObject({ open: true, title: "pull requests" });
    expect(labels(ctx)).toEqual([`#${first} Change ${first}`, `#${second} Change ${second}`]);
    // Picked, it goes into the message as a link the agent can follow.
    await chooseInPicker(ctx, `#${first} Change ${first}`);
    expect(composer(ctx).text).toBe(`[#${first}](https://github.com/acme/shop/pull/${first}) `);
  },
);

const HOSTS = ["github.com", "github.acme.dev"];

step(
  "two repositories on different Git hosts share the same owner, repository name, and pull request number",
  (ctx: ReferenceWorld) => {
    for (const host of HOSTS)
      listPullRequest(ctx, {
        number: 12,
        host: host as never,
        url: `https://${host}/acme/shop/pull/12` as never,
      });
  },
);

step(/^the user types "#" to search review suggestions in the composer$/, async (ctx: World) => {
  await typeText(ctx, "#");
  await settle(ctx);
});

step("both pull requests are offered as separate suggestions", async (ctx: World) => {
  expect(select(ctx).options.map((option) => option.description)).toEqual(
    HOSTS.map((host) => `${host}/acme/shop`),
  );
  const values = select(ctx).options.map((option) => option.label);
  expect(values).toEqual(["#12 Add tax to the cart", "#12 Add tax to the cart"]);
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).text).toBe(`[#12](https://${HOSTS[1]}/acme/shop/pull/12) `);
});
