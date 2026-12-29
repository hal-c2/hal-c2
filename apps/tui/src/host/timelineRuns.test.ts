import { afterEach, describe, expect, it } from "bun:test";

import { TextRenderable, type Renderable } from "@opentui/core";
import { testQml, type QmlTestApp } from "opentui-qml/testing";

import { thread } from "../../features/support/fakeClient.ts";
import {
  message,
  numberedLines,
  openThread,
  plan,
  updateThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { findObject, resize, snapshot } from "../../features/support/world.ts";
import { drawnTypes } from "./drawnTypes.ts";
import { THEME } from "../theme.ts";
import { chunk, inlineMarkdown, plainText, styled } from "./styledText.ts";
import { placeInRun, RUN_LINES, runText, selectedInRun, timelineRuns } from "./timelineRuns.ts";
import type { TimelineLine } from "./timelineState.ts";

type Line = Pick<TimelineLine, "text"> & Partial<TimelineLine>;

const text = (value: string) => styled(chunk(value));
const line = (value: string, extra: Partial<TimelineLine> = {}): Line => ({
  text: text(value),
  ...extra,
});
const part = (value: string, action = "") => ({
  text: text(value),
  action,
  payload: null,
});
const image = { id: "a1", columns: 4, rows: 2, source: null } as unknown as TimelineLine["image"];
const linesOf = (lines: ReadonlyArray<Line>, width = 20) =>
  timelineRuns(lines, width).map((run) => plainText(runText(run)).split("\n"));

describe("timelineRuns", () => {
  it("fills runs from the first line on, so lines added change only the last one", () => {
    const lines = Array.from({ length: RUN_LINES * 2 + 5 }, (_, i) => line(`${i}`));
    expect(timelineRuns(lines, 20).map((run) => run.lines.length)).toEqual([
      RUN_LINES,
      RUN_LINES,
      5,
    ]);
    const more = timelineRuns([...lines, line("next")], 20);
    expect(more.slice(0, 2)).toEqual(timelineRuns(lines, 20).slice(0, 2));
    expect(timelineRuns([], 20)).toEqual([]);
  });

  it("gives an image a run of its own", () => {
    const runs = timelineRuns([line("a"), line("", { image }), line("b"), line("c")], 20);
    expect(runs.map((run) => [run.image, run.lines.length])).toEqual([
      [null, 1],
      [image, 1],
      [null, 2],
    ]);
  });

  it("gives images side by side a run of their own", () => {
    const tiles = [{ id: "a1", name: "a.png", source: null, columns: 4, rows: 2 }];
    const runs = timelineRuns([line("a"), line("", { tiles }), line("b")], 20);
    expect(runs.map((run) => run.tiles)).toEqual([null, tiles, null]);
  });

  it("puts a line's right part at the edge, and beside the text when it has no room", () => {
    const right = part("Copy", "copy");
    expect(linesOf([line("sh", { right }), line("日本", { right }), line("end")])).toEqual([
      ["sh              Copy", "日本            Copy", "end"],
    ]);
    for (const wide of ["seventeen letters", "a\ttab", "two\nrows"]) {
      const runs = timelineRuns([line("a"), line(wide, { right }), line("b")], 20);
      expect(runs.map((run) => run.right)).toEqual([null, right, null]);
      expect(plainText(runText(runs[1]!))).toBe(wide);
    }
    // One that does nothing is not shown.
    expect(linesOf([line("sh", { right: part("Copy") })])).toEqual([["sh"]]);
  });
});

describe("placeInRun", () => {
  const lines = [
    line("Read a.ts", { action: "open", payload: 1 }),
    line("two\nrows", { action: "both", payload: 2 }),
    line("", { parts: [part("日本", "first"), part(" · "), part("more", "last")] }),
    line("sh", { pan: "block", right: part("Copy", "copy") }),
  ];
  const [run] = timelineRuns(lines, 20);
  const actionAt = (row: number, column: number) => placeInRun(run!, row, column)?.action;

  it("finds the line, also below one that holds a line break", () => {
    expect(placeInRun(run!, 0, 3)).toEqual({ action: "open", payload: 1, pan: null });
    expect([actionAt(1, 0), actionAt(2, 0)]).toEqual(["both", "both"]);
    expect(placeInRun(run!, 5, 0)).toBeNull();
  });

  it("finds the part of a line by the cells before it", () => {
    expect([0, 3, 4, 6, 7, 10, 11].map((column) => actionAt(3, column))).toEqual([
      "first",
      "first",
      "",
      "",
      "last",
      "last",
      null,
    ]);
  });

  it("finds the file of a chip, and the line's own click beside it", () => {
    const reply = styled(...inlineMarkdown("See [cart](src/cart.ts#L7) now", THEME));
    const [run] = timelineRuns([line("", { text: reply, action: "open" })], 40);
    expect(placeInRun(run!, 0, 1)?.action).toBe("open");
    expect(placeInRun(run!, 0, 5)).toMatchObject({
      action: "files.view",
      payload: { path: "src/cart.ts", line: 7, linked: true },
    });
    expect(placeInRun(run!, 0, plainText(reply).length - 1)?.action).toBe("open");
  });

  it("finds the right part at the edge, and the block to pan all along the row", () => {
    expect([1, 15, 16, 19].map((column) => actionAt(4, column))).toEqual([
      null,
      null,
      "copy",
      "copy",
    ]);
    expect(placeInRun(run!, 4, 8)?.pan).toBe("block");
  });
});

const apps: QmlTestApp[] = [];
const worlds: ThreadWorld[] = [];
afterEach(async () => {
  for (const app of apps.splice(0)) app.destroy();
  for (const world of worlds.splice(0)) {
    for (const clean of world.cleanups.toReversed()) await clean();
  }
});

describe("TimelineText", () => {
  it("knows what a click hit on a wrapped row", async () => {
    const hits: unknown[] = [];
    const app = await testQml(
      `import OpenTUI
       Item {
         width: 12; height: 8; flexDirection: "column"
         TimelineText {
           width: 12; wrapMode: "word"; run: TimelineText.runs(lines, 12)[0]
           onMouseDown: (mouse) => hit(this.at(mouse))
         }
       }`,
      {
        width: 12,
        height: 8,
        types: drawnTypes,
        context: {
          hit: (place: { action: string } | null) => hits.push(place?.action),
          lines: [
            line("one two three four", { action: "wrapped" }),
            line("", { parts: [part("aaaa aaaa ", "a"), part("bbbb bbbb", "b")] }),
          ],
        },
      },
    );
    apps.push(app);
    await app.renderOnce();
    expect(app.warnings).toEqual([]);
    expect(
      app
        .captureCharFrame()
        .split("\n")
        .slice(0, 4)
        .map((row) => row.trimEnd()),
    ).toEqual(["one two", "three four", "aaaa aaaa", "bbbb bbbb"]);
    for (const row of [0, 1, 2, 3]) await app.click(1, row);
    expect(hits).toEqual(["wrapped", "wrapped", "a", "b"]);
  });

  it("selects a double-clicked word without the marks around it", async () => {
    // Each row, a cell of its word, and what a double-click there selects.
    const rows: ReadonlyArray<readonly [string, number, string]> = [
      ["end git.", 5, "git"],
      ["see (git), ok", 6, "git"],
      ["a “git”?! b", 4, "git"],
      ["[«git»]: b", 3, "git"],
      ["run v1.2.3, b", 6, "v1.2.3"],
      ["a plain b", 3, "plain"],
      // Marks alone stay selected: there is no word to keep.
      ["wait ... b", 6, "..."],
      ["a ?! b", 2, "?!"],
    ];
    const app = await testQml(
      `import OpenTUI
       TimelineText { width: 20; height: ${rows.length}; run: TimelineText.runs(lines, 20)[0] }`,
      {
        width: 20,
        height: rows.length,
        types: drawnTypes,
        context: { lines: rows.map(([value]) => line(value)) },
      },
    );
    apps.push(app);
    await app.renderOnce();
    const selected: Array<string | undefined> = [];
    for (const [row, [, column]] of rows.entries()) {
      await app.mockMouse.doubleClick(column, row);
      await app.renderOnce();
      selected.push(app.renderer.getSelection()?.getSelectedText());
      app.renderer.clearSelection();
    }
    expect(app.warnings).toEqual([]);
    expect(selected).toEqual(rows.map(([, , word]) => word));
  });
});

describe("selecting text", () => {
  const lines = [
    line("naïve 日本 text"),
    line("const a = 1;", { right: part("▶ Run", "run") }),
    line("", { parts: [part("⧉ Copy", "copy")] }),
    line("last"),
    line("مرحبا بكم", { rtl: true }),
  ];
  const [run] = timelineRuns(lines, 20);
  const drawn = plainText(runText(run!));

  it("gives the text without the controls beside and between it", () => {
    expect(drawn).toContain("▶ Run");
    expect(selectedInRun(run!, 0, drawn.length)).toBe(
      "naïve 日本 text\nconst a = 1;\nlast\nمرحبا بكم",
    );
    expect(selectedInRun(run!, 6, drawn.indexOf(" a = 1"))).toBe("日本 text\nconst");
    expect(selectedInRun(run!, drawn.indexOf("▶"), drawn.indexOf("▶") + 3)).toBe("");
    // Up to the start of a line is not into it.
    expect(selectedInRun(run!, 0, drawn.indexOf("const"))).toBe("naïve 日本 text");
  });

  async function shown(drawnLines = lines) {
    const events: unknown[] = [];
    const app = await testQml(
      `import OpenTUI
       TimelineText {
         id: body
         width: 20; height: 5; wrapMode: "word"
         run: TimelineText.runs(lines, 20)[0]
         onMouseDown: (mouse) => body.press(mouse, (place) => events.push(place?.action ?? null), (text) => events.push({ text }))
       }`,
      { width: 20, height: 5, types: drawnTypes, context: { lines: drawnLines, events } },
    );
    apps.push(app);
    await app.renderOnce();
    return { app, events };
  }

  it("copies what was dragged over once the button is let go, past cells of two columns", async () => {
    const { app, events } = await shown();
    await app.mockMouse.pressDown(6, 0);
    await app.mockMouse.moveTo(4, 1);
    expect(events).toEqual([]);
    await app.mockMouse.release(4, 1);
    expect(events).toEqual([{ text: "日本 text\nconst" }]);
    // What was selected still is.
    expect(app.renderer.getSelection()?.getSelectedText()).toBe("日本 text\nconst");
    expect(app.warnings).toEqual([]);
  });

  it("clicks for a press let go where it was, and copies a word on the second", async () => {
    const { app, events } = await shown();
    await app.mockMouse.doubleClick(1, 3);
    expect(events).toEqual([null, { text: "last" }]);
  });

  it("clicks a control as often as it is pressed, with any button", async () => {
    const { app, events } = await shown();
    await app.mockMouse.doubleClick(3, 2);
    expect(events).toEqual(["copy", "copy"]);
    events.length = 0;
    await app.mockMouse.pressDown(3, 2, 2);
    expect(events).toEqual(["copy"]);
  });

  it("clicks once more, and copies nothing, for a second press on a line that acts", async () => {
    const { app, events } = await shown([line("Show full message", { action: "show" })]);
    await app.mockMouse.doubleClick(6, 0);
    expect(events).toEqual(["show", "show"]);
  });

  it("clicks for a press reported twice, and leaves nothing for the next one", async () => {
    const { app, events } = await shown();
    await app.mockMouse.pressDown(3, 2);
    await app.mockMouse.pressDown(3, 2);
    expect(events).toEqual(["copy"]);
    await app.mockMouse.release(3, 2);
    events.length = 0;
    await app.mockMouse.drag(0, 3, 3, 3);
    expect(events).toEqual([{ text: "last" }]);
  });

  it("still clicks when the reply grows before the button is let go", async () => {
    const ctx = { tags: [], cleanups: [], columns: 80, rows: 30 } as unknown as ThreadWorld;
    worlds.push(ctx);
    const reply = (text: string) => ({ messages: [message("m1", "assistant", text, 1)] });
    const code = "```sh\nmake it\n```";
    await openThread(ctx, { ...thread(), ...reply(code) } as never);
    const rows = (await snapshot(ctx)).split("\n");
    const y = rows.findIndex((row) => row.includes("make it"));
    const x = rows[y]!.indexOf("make it");
    await ctx.app!.mockMouse.pressDown(x, y);
    await updateThread(ctx, () => reply(`${code}\n\nand more`) as never);
    expect(ctx.clipboard).toEqual([]);
    await ctx.app!.mockMouse.release(x, y);
    await snapshot(ctx);
    expect(ctx.clipboard).toEqual(["make it"]);
  });
});

describe("a thread of 20,000 lines", () => {
  const COUNT = 20_000;
  // The whole screen's; there is native room for some 60,000.
  const FEW = 1_000;

  async function open(detail: object) {
    const ctx = { tags: [], cleanups: [], columns: 100, rows: 40 } as unknown as ThreadWorld;
    worlds.push(ctx);
    await openThread(ctx, { ...thread(), ...detail } as never);
    expect(ctx.app!.warnings).toEqual([]);
    return ctx;
  }
  const reply = (text: string) => ({ messages: [message("m", "assistant", text, 1)] });

  /** The texts drawn, on screen or not: each holds native buffers and is laid out every frame. */
  const texts = (ctx: ThreadWorld) => {
    const of = (parent: Renderable): TextRenderable[] =>
      (parent.getChildren() as Renderable[]).flatMap((child) => [
        ...(child instanceof TextRenderable ? [child] : []),
        ...of(child),
      ]);
    return of(ctx.app!.renderer.root);
  };
  const number = (ctx: ThreadWorld, name: string) => Number(findObject(ctx, "timeline").get(name));
  const atEnd = (ctx: ThreadWorld) =>
    number(ctx, "contentHeight") - number(ctx, "layoutHeight") - number(ctx, "contentY") <= 1;

  it("draws a reply in few texts, with all its rows at every width", async () => {
    const ctx = await open(reply(numberedLines(COUNT, { 9: "word ".repeat(30) })));
    expect(texts(ctx).length).toBeLessThan(FEW);
    const wide = number(ctx, "contentHeight");
    expect(wide).toBeGreaterThan(COUNT);
    expect(await snapshot(ctx)).toContain(`Line ${COUNT} of ${COUNT}.`);

    await resize(ctx, 50);
    await snapshot(ctx);
    expect(await snapshot(ctx)).toContain(`Line ${COUNT} of ${COUNT}.`);
    expect(number(ctx, "contentHeight")).toBeGreaterThan(wide);
    expect(atEnd(ctx)).toBe(true);
    expect(texts(ctx).length).toBeLessThan(FEW);
  });

  it("draws every line of its code blocks, whose copy buttons sit on the text's rows", async () => {
    const block = (i: number) => `Step ${i}:\n\n\`\`\`sh\necho ${i}\n\`\`\``;
    const steps = COUNT / 5;
    const ctx = await open(reply(Array.from({ length: steps }, (_, i) => block(i)).join("\n\n")));
    expect(texts(ctx).length).toBeLessThan(FEW);
    // A step is its sentence, the block's label, its line, and the space between.
    expect(number(ctx, "contentHeight")).toBeGreaterThan(steps * 3);
    expect(await snapshot(ctx)).toContain(`echo ${steps - 1}`);
  });

  it("draws a message the user sent, and a plan, in few texts", async () => {
    const sent = await open({ messages: [message("m", "user", numberedLines(COUNT), 1)] });
    sent.host!.dispatch("timeline.message.toggle", { id: "m" });
    await snapshot(sent);
    await snapshot(sent);
    expect(number(sent, "contentHeight")).toBeGreaterThan(COUNT);
    expect(texts(sent).length).toBeLessThan(FEW);

    const planned = await open({
      messages: [],
      proposedPlans: [plan("p", `# Plan\n\n${numberedLines(COUNT)}`, 5)],
    });
    expect(number(planned, "contentHeight")).toBeGreaterThan(COUNT);
    expect(texts(planned).length).toBeLessThan(FEW);
  });

  it("sets only the last text again when more is written, and stays at the end", async () => {
    const ctx = await open(reply(numberedLines(COUNT)));
    const full = texts(ctx).filter((text) => text.plainText.split("\n").length === RUN_LINES);
    expect(full.length).toBe(COUNT / RUN_LINES);
    const held = full.map((text) => text.content);
    await updateThread(ctx, () => reply(`${numberedLines(COUNT)}\n\nAnd one more.`));
    expect(await snapshot(ctx)).toContain("And one more.");
    expect(atEnd(ctx)).toBe(true);
    const drawn = new Set(texts(ctx));
    const kept = full.filter((text, i) => drawn.has(text) && text.content === held[i]);
    expect(kept.length).toBe(full.length);
  });
});
