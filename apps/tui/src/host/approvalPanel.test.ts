import { describe, expect, it } from "bun:test";

import { rectOf, regionRows } from "../../features/support/design.ts";
import { shell } from "../../features/support/fakeClient.ts";
import { withCleanups } from "../../features/steps.ts";
import {
  activity,
  approvalRequest,
  clickText,
  hostState,
  latestTurn,
  message,
  openThread,
  questionRequest,
  recorded,
  updateThread,
} from "../../features/support/threadWorld.ts";
import { addItem, startRun, type TurnWorld } from "../../features/support/turnWorld.ts";
import { pressKey, resize, settle, snapshot } from "../../features/support/world.ts";
import { THEME } from "../theme.ts";
import { approvalForm, type ApprovalAsk } from "./approvalPanel.ts";
import { threadKey } from "./sidebarState.ts";
import { plainText } from "./styledText.ts";

const SHORT = "rm -rf build";
const LONG =
  "find . -name '*.orig' -newer stamp -print0 | xargs -0 rm -f && git push --force origin main && npm publish --access public --tag next-release-candidate";

// --- the fit, without a renderer ---------------------------------------------------------------

const ask = (over: Partial<ApprovalAsk> = {}): ApprovalAsk => ({
  icon: "✦",
  countText: "2/3",
  title: "Command approval",
  items: [
    { requestId: "r1", label: "command: git fetch", active: false, failure: "", ask: "" },
    {
      requestId: "r2",
      label: `command: ${LONG}`,
      active: true,
      failure: "Approval failed: gone",
      ask: "r2",
    },
    { requestId: "r3", label: "command: npm test", active: false, failure: "", ask: "" },
  ],
  reason: "It changes files outside the project, which the sandbox does not allow.",
  why: "Full access still asks: your ask rule",
  warnings: [{ decision: "acceptForSession", text: "⚠ ^S Always: it may follow injected text." }],
  answers: [
    { text: "^A Approve", rank: 0 },
    { text: "^S Always allow this session", rank: 3 },
    { text: "^R Decline", rank: 1 },
    { text: "^X Cancel", rank: 2 },
    { text: "Alt+R Deny with reply", rank: 5 },
  ],
  answerKeys: "^A/^R",
  select: "↑/↓ select",
  problem: "",
  moreKey: "PgDn",
  ...over,
});

/** The words of a text, whatever rows they were broken into. */
const words = (text: string) => text.replace(/[\s…▸]|PgDn|\^A\/\^R/g, "");

describe("the approval panel's fit", () => {
  const draw = (said: ApprovalAsk, width: number, room: number, page = 0) => {
    const form = approvalForm(said, width, room, page, THEME);
    return { form, rows: form.parts.flatMap((part) => plainText(part.text).split("\n")) };
  };
  const everywhere = (said: ApprovalAsk, check: (width: number, room: number) => void) => {
    for (const width of [8, 12, 17, 33, 47, 73, 94])
      for (let room = 0; room <= 24; room += 1) check(width, room);
  };

  it("never takes more rows or cells than there are", () => {
    for (const said of [ask(), ask({ warnings: [], countText: "", items: [ask().items[1]!] })])
      everywhere(said, (width, room) => {
        const { form, rows } = draw(said, width, room);
        expect(form.rows).toBeLessThanOrEqual(room);
        expect(rows).toHaveLength(form.rows - (form.border ? 2 : 0));
        for (const row of rows) expect(Bun.stringWidth(row)).toBeLessThanOrEqual(width);
      });
  });

  it("shows the command, its warning and its place among several, or cannot be approved", () => {
    everywhere(ask(), (width, room) => {
      const { form, rows } = draw(ask(), width, room);
      const text = rows.join("\n");
      // Too few cells for anything after "2/3 command: " are as good as none.
      if (width >= 33) expect(form.readable).toBe(room >= 2);
      // The command's first characters, not only what kind of request it is.
      expect(words(text).includes("command:find")).toBe(form.readable);
      expect(text.includes("⚠ ^S")).toBe(form.readable);
      expect(words(text).includes("2/3")).toBe(form.readable);
      expect(text.startsWith("Make th")).toBe(room > 0 && !form.readable);
    });
  });

  it("gives every word of a command and its warning over its pages", () => {
    everywhere(ask(), (width, room) => {
      const { form } = draw(ask(), width, room);
      const pages = Array.from({ length: form.pages }, (_, page) => {
        const { parts } = draw(ask(), width, room, page).form;
        return plainText(parts.find((part) => part.name === "approval-r2")?.text ?? { chunks: [] });
      });
      if (!form.readable) return;
      expect(words(pages.join("")).replace("2/3", "")).toStartWith(words(`command: ${LONG}`));
    });
  });

  it("leaves out the border, the reason, the others, then how to choose one", () => {
    const has = (room: number) => {
      const { form, rows } = draw(ask(), 73, room);
      const text = rows.join("\n");
      return [form.border, /outside the/.test(text), /git fetch/.test(text), /select/.test(text)];
    };
    const seen: string[] = [];
    for (let room = 24; room >= 0; room -= 1) {
      const left = has(room).filter(Boolean).length;
      // Whatever is left is the end of that order.
      expect(has(room)).toEqual([0, 1, 2, 3].map((at) => at >= 4 - left));
      if (!seen.includes(`${left}`)) seen.push(`${left}`);
    }
    expect(seen).toEqual(["4", "3", "2", "1", "0"]);
  });
});

// --- drawn by the real renderer ----------------------------------------------------------------

const plan = (steps: number) =>
  activity("plan", 1, {
    kind: "turn.plan.updated",
    payload: {
      plan: Array.from({ length: steps }, (_, at) => ({
        step: `Step ${at + 1}`,
        status: at < 3 ? "completed" : at === 3 ? "inProgress" : "pending",
      })),
    },
  });

const inTerminal =
  (columns: number, rows: number, check: (ctx: TurnWorld) => Promise<void>) => () => {
    const ctx = { cleanups: [], columns, rows } as unknown as TurnWorld;
    return withCleanups(
      async () => {
        await openThread(ctx);
        await check(ctx);
      },
      () => ctx.cleanups,
    );
  };

async function asks(ctx: TurnWorld, commands: ReadonlyArray<string>, planSteps = 0) {
  await updateThread(ctx, () => ({
    session: { status: "running" } as never,
    latestTurn: latestTurn("turn-1", 0),
    messages: [message("u", "user", "Hi", 0), message("a", "assistant", "Hello there.", 0.5)],
    activities: [
      ...(planSteps > 0 ? [plan(planSteps)] : []),
      ...commands.map((detail, at) => approvalRequest(`r${at + 1}`, detail, at + 2)),
    ],
  }));
  await settle(ctx);
}

/** The pane's rows inside its border, which has to be whole. */
async function pane(ctx: TurnWorld): Promise<string[]> {
  await settle(ctx);
  const [top, ...rows] = await regionRows(ctx, rectOf(ctx, "conversationPane"));
  expect(top).toMatch(/^╭─+╮$/);
  expect(rows.pop()).toMatch(/^╰─+╯$/);
  return rows.map((row) =>
    row
      .slice(1, -1)
      .replace(/[▄█▀]? *$/, "")
      .trim(),
  );
}

const approved = (ctx: TurnWorld) => recorded(ctx, "approve").map((call) => call.slice(1, 3));

describe("an approval on a short terminal", () => {
  it(
    "has the one row of 40x12, with its keys",
    inTerminal(40, 12, async (ctx) => {
      await asks(ctx, [SHORT], 12);
      expect((await pane(ctx)).slice(1)).toEqual([`▸ command: ${SHORT}  ^A/^R`]);
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([["r1", "accept"]]);
    }),
  );

  it(
    "is cut and counted in the one row of 40x12, and read on with PgDn and PgUp",
    inTerminal(40, 12, async (ctx) => {
      await asks(ctx, [LONG, "git push", "npm publish"]);
      const row = async () => (await pane(ctx))[1]!;
      const first = await row();
      expect(first).toBe("▸ 1/3 command: find … PgDn  ^A/^R");
      let read = first;
      for (let page = 1; page < 40 && (await row()).includes("PgDn"); page += 1) {
        await pressKey(ctx, "PageDown");
        read += await row();
      }
      expect(words(read)).toBe(words(`1/3command:${LONG}`));
      for (let page = 1; page < 40; page += 1) await pressKey(ctx, "PageUp");
      expect(await row()).toBe(first);
      // Another request starts at its own beginning.
      await pressKey(ctx, "PageDown");
      await pressKey(ctx, "Down");
      expect(await row()).toBe("▸ 2/3 command: git push  ^A/^R");
    }),
  );

  for (const commands of [[SHORT], [LONG, "git push", "npm publish"]])
    it(
      `shows the command over its keys on 80x14, before a long plan (${commands.length})`,
      inTerminal(80, 14, async (ctx) => {
        await asks(ctx, commands, 12);
        const rows = (await pane(ctx)).slice(1);
        expect(rows).toHaveLength(3);
        expect(rows.join("\n")).toContain(commands[0]!.slice(0, 40));
        expect(rows.at(-1)).toStartWith("^A Approve · ");
        expect(rows.join("\n")).not.toContain("Plan");
        expect(rows[0]!.includes("1/3")).toBe(commands.length > 1);
      }),
    );

  it(
    "shows all of it on 80x24, with what is left of the plan above",
    inTerminal(80, 24, async (ctx) => {
      await asks(ctx, [LONG], 12);
      const text = (await pane(ctx)).join("\n");
      expect(text).toContain("Approval required");
      expect(text).toContain("next-release-candidate");
      expect(text).toContain("Plan · 3/12 done");
      // The step being worked on stays.
      expect(text).toContain("⟳ Step 4");
      expect(text).toContain("+11 more steps");
    }),
  );

  it(
    "goes through the same rule when the terminal is resized",
    inTerminal(80, 24, async (ctx) => {
      await asks(ctx, [SHORT]);
      expect((await pane(ctx)).join("\n")).toContain("Approval required");
      await resize(ctx, 40, 8);
      await settle(ctx);
      expect(await snapshot(ctx)).not.toContain(SHORT);
      for (const key of ["Ctrl+A", "Ctrl+S"]) await pressKey(ctx, key);
      expect(approved(ctx)).toEqual([]);
      expect(hostState(ctx, "status").text).toContain("Make the terminal taller");
      // It is not offered either.
      expect(hostState(ctx, "threadHints").items).toEqual(["^R decline"]);
      await resize(ctx, 80, 14);
      await settle(ctx);
      expect(await snapshot(ctx)).toContain(SHORT);
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([["r1", "accept"]]);
    }),
  );

  it(
    "is declined or stopped without having been shown",
    inTerminal(40, 8, async (ctx) => {
      await asks(ctx, [SHORT, "git push"]);
      expect(await snapshot(ctx)).not.toContain(SHORT);
      await pressKey(ctx, "Ctrl+R");
      await pressKey(ctx, "Down");
      await pressKey(ctx, "Ctrl+X");
      expect(approved(ctx)).toEqual([
        ["r1", "decline"],
        ["r2", "cancel"],
      ]);
    }),
  );

  it(
    "says so when a warning leaves no row for the command",
    inTerminal(40, 12, async (ctx) => {
      await startRun(ctx);
      await addItem(ctx, "approval_request", {
        requestId: "r1",
        requestKind: "mcp-elicitation",
        prompt: "Allow the browser app?",
        options: [
          { decision: "accept", label: "Allow" },
          { decision: "acceptForSession", label: "Always allow", warning: "It reads any page." },
          { decision: "decline", label: "Deny" },
        ],
      });
      expect((await pane(ctx))[1]).toBe("Make the terminal taller to read");
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([]);
    }),
  );
});

describe("an approval something stands in front of", () => {
  it(
    "is not approved while a diff has the conversation's place",
    inTerminal(100, 40, async (ctx) => {
      await asks(ctx, [SHORT]);
      ctx.host!.dispatch("diff.open", { turnCount: null });
      await settle(ctx);
      ctx.host!.dispatch("composer.focus");
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([]);
      expect(hostState(ctx, "status").text).toContain("Go back to the conversation");
    }),
  );
});

describe("an approval on its call's row", () => {
  const rowed = async (ctx: TurnWorld, commands: ReadonlyArray<string>) => {
    await startRun(ctx);
    for (const [at, input] of commands.entries()) {
      const id = `call-${at + 1}`;
      await addItem(ctx, "command_execution", { id, status: "running", input, output: "" });
      await addItem(ctx, "approval_request", {
        id: `ask-${at + 1}`,
        status: "waiting",
        requestId: `r${at + 1}`,
        requestKind: "command",
        prompt: input,
      });
    }
    await settle(ctx);
  };

  it(
    "goes to the panel when the pane is too short for the row",
    inTerminal(80, 14, async (ctx) => {
      await rowed(ctx, [SHORT]);
      const rows = (await pane(ctx)).slice(1);
      expect(rows[1]).toBe(`▸ command: ${SHORT}`);
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([["r1", "accept"]]);
    }),
  );

  it(
    "is not approved by a click when its command is above the view",
    inTerminal(100, 40, async (ctx) => {
      // Two rows, the second taller than the view: its buttons show, its command does not.
      await rowed(ctx, [SHORT, `echo ${"cart ".repeat(700)}`]);
      await clickText(ctx, "[Approve]");
      expect(approved(ctx)).toEqual([]);
      // The click chose it: the panel says what it asks, and another press answers it.
      await settle(ctx);
      expect(hostState(ctx, "approvals").items.at(-1)).toMatchObject({
        requestId: "r2",
        active: true,
      });
      expect(await snapshot(ctx)).toContain("2/2");
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([["r2", "accept"]]);
    }),
  );
});

describe("an approval the user has not seen, though one like it was", () => {
  const ask = async (ctx: TurnWorld, command: string, fields: object = {}) => {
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
      ...fields,
    });
  };

  it(
    "is not approved for having the id and the command of another thread's",
    inTerminal(100, 40, async (ctx) => {
      const [row] = shell().threads;
      ctx.fake!.emitShell(shell([row, { ...row!, id: "t2", title: "Two" }] as never));
      await startRun(ctx);
      await ask(ctx, SHORT);
      for (let frame = 0; frame < 3; frame += 1) await settle(ctx);
      expect(await snapshot(ctx)).toContain("Waiting for approval");
      Object.assign(ctx, { thread: { ...ctx.thread!, id: "t2" }, turns: undefined });
      // As the MC sends it: there and waiting before any frame.
      const shown = ctx.app!.captureCharFrame();
      ctx.host!.dispatch("thread.open", { key: threadKey("t2") });
      await startRun(ctx);
      await ask(ctx, SHORT);
      expect(ctx.app!.captureCharFrame()).toBe(shown);
      await pressKey(ctx, "Ctrl+A");
      expect(recorded(ctx, "approve")).toEqual([]);
      await settle(ctx);
      await pressKey(ctx, "Ctrl+A");
      expect(recorded(ctx, "approve").map((call) => call.slice(0, 2))).toEqual([["t2", "r1"]]);
    }),
  );

  it(
    "is in the panel when only its heading is in view, whatever its answers are",
    inTerminal(80, 24, async (ctx) => {
      await startRun(ctx);
      await ask(ctx, `echo ${"cart ".repeat(400)}`, {
        options: [
          { decision: "acceptForSession", label: "Always" },
          { decision: "cancel", label: "Stop" },
        ],
      });
      for (let frame = 0; frame < 3; frame += 1) await settle(ctx);
      expect(hostState(ctx, "approvals").panel).toBe(true);
      const { parts } = hostState(ctx, "approvals").form as { parts: Array<{ name: string }> };
      expect(parts.map(({ name }) => name)).toContain("approval-r1");
      await pressKey(ctx, "Ctrl+S");
      expect(approved(ctx)).toEqual([["r1", "acceptForSession"]]);
    }),
  );
});

describe("a waiting call that ends a folded group", () => {
  it(
    "has its row, and is not in the panel too",
    inTerminal(100, 40, async (ctx) => {
      await startRun(ctx);
      for (const input of ["ls", "pwd"])
        await addItem(ctx, "command_execution", { input, output: "ok", exitCode: 0 });
      await addItem(ctx, "command_execution", { id: "call-1", status: "running", input: SHORT });
      await addItem(ctx, "approval_request", {
        status: "waiting",
        requestId: "r1",
        requestKind: "command",
        prompt: SHORT,
      });
      for (let frame = 0; frame < 3; frame += 1) await settle(ctx);
      const screen = await snapshot(ctx);
      expect(screen).toContain("+2 previous tool calls");
      expect(screen.split(SHORT)).toHaveLength(2);
      expect(hostState(ctx, "approvals").panel).toBe(false);
      await pressKey(ctx, "Ctrl+A");
      expect(approved(ctx)).toEqual([["r1", "accept"]]);
    }),
  );
});

describe("an approval the panel names beside the selected one", () => {
  it(
    "is read on with PgDn, and the keys that are offered follow the selection",
    inTerminal(100, 20, async (ctx) => {
      await startRun(ctx);
      await addItem(ctx, "command_execution", { id: "call-1", status: "running", input: SHORT });
      for (const [requestId, prompt] of [
        ["r1", SHORT],
        ["r2", `echo ${"cart ".repeat(400)}end`],
      ])
        await addItem(ctx, "approval_request", {
          status: "waiting",
          requestId,
          requestKind: "command",
          prompt,
        });
      // The panel has every row, so the selected one is on it: the other is named from a row.
      const { dispatch } = ctx.host!;
      const { ask } = hostState(ctx, "timeline").approvalAnchors[0];
      dispatch("approval.rows", { inView: { [ask]: true } });
      const text = () =>
        hostState(ctx, "approvals")
          .form.parts.map((part: { text: never }) => plainText(part.text))
          .join("\n");
      const first = text();
      expect(first).toContain("select it to answer");
      dispatch("timeline.pageDown");
      expect(text()).not.toBe(first);
      dispatch("timeline.pageUp");
      expect(text()).toBe(first);
      // With one too short a pane to show, only declining is offered, and that is kept up to date.
      dispatch("approval.room", { rows: 0 });
      expect(hostState(ctx, "threadHints").items).toEqual(["^R decline"]);
      dispatch("approval.room", { rows: 1 });
      dispatch("approval.next");
      expect(hostState(ctx, "threadHints").items).toEqual(["^A/^R approve (↑/↓)"]);
    }),
  );
});

describe("a plan with too few rows", () => {
  for (const [rows, said] of [
    [12, ["◆ Plan · 3/12 done · +12 steps"]],
    [14, ["◆ Plan · 3/12 done", "+12 more steps"]],
  ] as const)
    it(
      `counts the steps it leaves out on ${rows} rows`,
      inTerminal(rows === 12 ? 40 : 80, rows, async (ctx) => {
        await asks(ctx, [], 12);
        expect((await pane(ctx)).slice(-said.length)).toEqual([...said]);
      }),
    );
});

describe("a question with more options than rows", () => {
  for (const [columns, rows] of [
    [40, 12],
    [80, 14],
    [80, 24],
  ] as const)
    it(
      `shows the option Enter sends on ${columns}x${rows}, and says which it shows`,
      inTerminal(columns, rows, async (ctx) => {
        const options = Array.from({ length: 12 }, (_, at) => `host-${at + 1}.example.com`);
        await updateThread(ctx, () => ({
          session: { status: "running" } as never,
          latestTurn: latestTurn("turn-1", 0),
          activities: [
            questionRequest("q1", [{ id: "a", question: "Which hosts may it reach?", options }], 1),
          ],
        }));
        for (const option of options) {
          await settle(ctx);
          const screen = await snapshot(ctx);
          expect(screen).toContain(`▸ ( ) ${option}`);
          expect(screen).toMatch(/\d+–\d+ of 12 options/);
          await pressKey(ctx, "Down");
        }
      }),
    );
});
