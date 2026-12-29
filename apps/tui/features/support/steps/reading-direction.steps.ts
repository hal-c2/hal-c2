// The reading direction scenarios of features/timeline/markdown.feature on the terminal client.
// They read the drawn cells: right-to-left words must be there back to front, which is how a
// terminal that shows cells as written gets to show them right.
import { expect } from "bun:test";
import sharp from "sharp";

import { createAttachmentImageCache } from "../../../src/attachmentImages.ts";
import { step } from "../../steps.ts";
import { objectRows, rectOf } from "../design.ts";
import { pressKey } from "../world.ts";
import { latestTurn, openThread, message, questionRequest, updateThread } from "../threadWorld.ts";
import { thread } from "../fakeClient.ts";
import { addItem, settleRun, startRun, type TurnWorld } from "../turnWorld.ts";

interface DirectionWorld extends TurnWorld {
  said?: string;
}

export const backToFront = (text: string) => [...text].toReversed().join("");
const SENTENCES = ["يعمل الكود.", "نجح الاختبار.", "انتهى العمل."];
const ENGLISH = "The long English sentence here has many more words than those three do.";

async function answer(ctx: DirectionWorld, text: string) {
  ctx.said = text;
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", { id: "reply", text });
  await settleRun(ctx, "completed", 30);
}

/** The reply's drawn rows that hold something, to their full width, without its own actions. */
export const replyRows = async (ctx: DirectionWorld) =>
  (await objectRows(ctx, "timelineItem-reply")).filter(
    (row) => row.trim() !== "" && !row.includes("⧉ Copy ·"),
  );

export const onTheRight = (row: string) => expect(row).toMatch(/^\s{2,}\S.*\S$/);
const onTheLeft = (row: string) => expect(row).toMatch(/^\S.*\s{2,}$/);

step(
  /^the agent answers with the (paragraph|list) "(.*)"$/,
  (ctx: DirectionWorld, block: string, text: string) =>
    answer(ctx, block === "list" ? `- ${text}\n- ${text}\n\n1. ${text}\n\n> ${text}` : text),
);

/** What the ledger's texts look like in the terminal's cells. */
const DRAWN: Record<string, string> = {
  "StrictMode: يعيد الـ render مرتين": `${backToFront("مرتين")} render ${backToFront("يعيد الـ")} :StrictMode`,
  "اكتب دالة `sumBy` تجمع القيم": `${backToFront("تجمع القيم")} sumBy ${backToFront("اكتب دالة")}`,
  "Run `npm test` before you push": "Run npm test before you push",
};

step(
  /^the (paragraph|list) reads (right to left|left to right), its bullets, numbers or rule on that side$/,
  async (ctx: DirectionWorld, block: string, direction: string) => {
    const rows = await replyRows(ctx);
    const text = Object.entries(DRAWN).find(([said]) => ctx.said!.includes(said))![1];
    for (const row of rows) (direction === "right to left" ? onTheRight : onTheLeft)(row);
    expect(rows.map((row) => row.trim())).toEqual(
      block === "list" ? [`${text} -`, `${text} -`, `${text} .1`, `${text} │`] : [text],
    );
  },
);

step(
  "the agent answers with a paragraph of three Arabic sentences and one long English sentence",
  (ctx: DirectionWorld) => answer(ctx, [...SENTENCES, ENGLISH].join(" ")),
);

step("the paragraph has more English words than Arabic ones", (ctx: DirectionWorld) => {
  const words = ctx.said!.split(" ");
  const english = words.filter((word) => /^[a-z]/i.test(word)).length;
  expect(english).toBeGreaterThan(words.length - english);
});

step("the paragraph reads right to left", async (ctx: DirectionWorld) => {
  const rows = await replyRows(ctx);
  for (const row of rows) onTheRight(row);
  // The first sentence starts at the right edge, the next ones to its left.
  // The English one keeps its order on both rows, its full stop where the paragraph goes on.
  expect(rows.map((row) => row.trim())).toEqual([
    `The long English ${backToFront(SENTENCES.join(" "))}`,
    ".sentence here has many more words than those three do",
  ]);
});

step(
  "the agent answers in Arabic with {string} in inline code and a code block after it",
  (ctx: DirectionWorld, code: string) =>
    answer(ctx, `استخدم \`${code}\` لجلب البيانات\n\n\`\`\`ts\nconst r = fetch("سلام", 2);\n\`\`\``),
);

step(
  "{string} and the code block read left to right",
  async (ctx: DirectionWorld, code: string) => {
    const [prose, ...block] = await replyRows(ctx);
    onTheRight(prose!);
    expect(prose!.trim()).toBe(`${backToFront("لجلب البيانات")} ${code} ${backToFront("استخدم")}`);
    const source = block.find((row) => row.includes("const r"))!;
    onTheLeft(source);
    expect(source).toContain(`const r = fetch("${backToFront("سلام")}", 2);`);
  },
);

// --- around a message -------------------------------------------------------------------

const MESSAGE = "תראה את הקבצים האלה בבקשה";

step("the user writes a message with images and files in Hebrew", async (ctx: DirectionWorld) => {
  const png = await sharp({
    create: { width: 80, height: 40, channels: 3, background: "#00ff00" },
  })
    .png()
    .toBuffer();
  const cache = createAttachmentImageCache({
    fetcher: async () =>
      new Response(new Uint8Array(png), {
        headers: { "content-type": "image/png", "content-length": String(png.length) },
      }),
  });
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct" };
  await openThread(
    ctx,
    {
      ...thread(),
      messages: [
        message("m1", "user", MESSAGE, 0, {
          attachments: [
            { type: "image", id: "shot", name: "shot.png", mimeType: "image/png", sizeBytes: 2048 },
            {
              type: "file",
              id: "spec",
              name: "spec.pdf",
              mimeType: "application/pdf",
              sizeBytes: 9,
            },
          ],
        } as never),
      ],
    } as never,
    {
      getAttachmentUrl: async (id: string) => `https://mc.example/${id}`,
      getAttachmentImage: (id: string, url: string) => cache.load(id, url),
    } as never,
  );
  await cache.load("shot", "https://mc.example/shot");
});

step(
  "the message, its images and file rows starting on the right reads right to left and lines up on the right",
  async (ctx: DirectionWorld) => {
    const rows = (await objectRows(ctx, "timelineItem-m1"))
      .filter((row) => row.includes("│"))
      .map((row) => row.slice(row.indexOf("│") + 2, row.lastIndexOf("│") - 1));
    const holding = (text: string) => rows.find((row) => row.includes(text))!;
    onTheRight(holding(backToFront(MESSAGE)));
    expect(holding("spec.pdf")).toMatch(/\S$/);
    const image = rectOf(ctx, "attachmentImage-shot");
    const bubble = rectOf(ctx, "timelineItem-m1");
    // Images stand right above the bubble, at the same edge.
    expect(image.width).toBeGreaterThan(0);
    expect(image.y + image.height).toBeLessThanOrEqual(bubble.y);
    expect(image.x + image.width).toBe(bubble.x + bubble.width);
  },
);

// --- a set of questions -------------------------------------------------------------------

const QUESTIONS = [
  {
    id: "q1",
    header: "סביבה",
    question: "באיזו סביבה להריץ את השרת?",
    options: [
      { label: "Node.js", description: "הסביבה הרגילה" },
      { label: "דפדפן", description: "להריץ `npm run dev` בחלון" },
    ],
  },
  {
    id: "q2",
    header: "בדיקות",
    question: "Which tests should run first?",
    options: [
      { label: "All tests", description: "Slow but complete" },
      { label: "רק החדשות", description: "" },
    ],
  },
];

step(
  "the agent asks two questions in Hebrew, with options holding a code block and {string}",
  async (ctx: DirectionWorld, label: string) => {
    expect(QUESTIONS[0]!.options[0]!.label).toBe(label);
    const asked = questionRequest("req-1", [], 1);
    (asked.payload as { questions: unknown }).questions = QUESTIONS.map((question) => ({
      ...question,
      multiSelect: false,
    }));
    await updateThread(ctx, () => ({
      session: { status: "running" } as never,
      latestTurn: latestTurn("turn-1", 0),
      activities: [asked],
    }));
  },
);

const card = async (ctx: DirectionWorld) =>
  (await objectRows(ctx, "pendingUserInput")).filter((row) => row.trim() !== "");

step(
  "each header, option label and description reads in its own direction",
  async (ctx: DirectionWorld) => {
    const [header, question, node, browser] = (await card(ctx)).map((row) => row.trim());
    expect(header).toBe(`(1 of 2)  ${backToFront("סביבה")}`);
    expect(question).toBe(`?${backToFront("באיזו סביבה להריץ את השרת")}`);
    expect(node).toBe(`${backToFront("הסביבה הרגילה")}  Node.js ( )`);
    expect(browser).toBe(
      `${backToFront("בחלון")} \`npm run dev\` ${backToFront("להריץ")}  ${backToFront("דפדפן")} ( )`,
    );
  },
);

step(
  "the question card, its choices and their numbers sit on the right",
  async (ctx: DirectionWorld) => {
    const [header, question, node, browser] = await card(ctx);
    for (const row of [header!, question!]) onTheRight(row);
    // The highlight's mark has two cells of its own beside every choice.
    for (const row of [node!, browser!]) expect(row).toMatch(/^\s{2,}\S.*\( \) {2}$/);
    await pressKey(ctx, "Down");
    expect((await card(ctx)).some((row) => row.endsWith("( ) ◂"))).toBe(true);
  },
);

step(
  "the card does not flip side while the user steps through the questions",
  async (ctx: DirectionWorld) => {
    await pressKey(ctx, "Return");
    const [header, question, all] = await card(ctx);
    onTheRight(header!);
    expect(header).toEndWith(`(2 of 2)  ${backToFront("בדיקות")}`);
    // By itself this question is mostly English: it keeps its own order, and the card its side.
    expect(question!.trim()).toBe("Which tests should run first?");
    onTheRight(question!);
    expect(all!).toMatch(/^\s{2,}\S.*\( \)(?: ◂| {2})$/);
    expect(all).toContain("Slow but complete  All tests ( )");
  },
);
