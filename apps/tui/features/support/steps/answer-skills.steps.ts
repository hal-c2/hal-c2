// composer/question-answers.feature: skills picked with "$" while answering a question.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { chooseCommand } from "../threadUi.ts";
import { hostState, settle } from "../threadWorld.ts";
import { findObject, pressKey, snapshot, typeText } from "../world.ts";
import { type PromptWorld, withContext } from "./slice-prompt.steps.ts";

const answer = (ctx: PromptWorld) => {
  const { question, customAnswer, skills } = hostState(ctx, "userInput");
  return { question, customAnswer, skills: [...skills] };
};
/** An open question keeps ^K for its answer; the palette is behind ^X there. */
async function openPalette(ctx: PromptWorld) {
  await pressKey(ctx, "Ctrl+X");
  await typeText(ctx, "k");
}
const picker = (ctx: PromptWorld) => ctx.host!.state.get("select") as { open: boolean };

step(
  /^the user types "\$(\w+)" in the answer to "([^"]+)" and picks the skill "([^"]+)"$/,
  async (ctx: PromptWorld, search: string, question: string, skill: string) => {
    ctx.offeredSkills = [skill, "release-notes"];
    await openPalette(ctx);
    await withContext(ctx);
    expect(answer(ctx).question).toBe(question);
    for (const char of `Use $${search}`) {
      await typeText(ctx, char);
      await settle();
    }
    expect(picker(ctx)).toMatchObject({ open: true, title: "skills", query: search });
    await pressKey(ctx, "Enter");
    await settle();
  },
);

step(
  "the answer shows the skill {string} as a chip and the skill picker closes",
  async (ctx: PromptWorld, skill: string) => {
    expect(picker(ctx).open).toBe(false);
    expect(answer(ctx)).toMatchObject({
      customAnswer: `Use $${skill} `,
      skills: [{ name: skill, label: `$${skill}` }],
    });
    expect(findObject(ctx, `answerSkill-${skill}`).get("visible")).toBe(true);
    const screen = await snapshot(ctx);
    expect(screen).toContain(`× $${skill}`);
    expect(screen).toContain(`Use $${skill}`);
    // The prompt under the question is none the wiser.
    expect(hostState(ctx, "composer").text).toBe("");
  },
);

step("what the user types next follows the chip", async (ctx: PromptWorld) => {
  await typeText(ctx, "first");
  await settle();
  expect(answer(ctx).customAnswer).toBe("Use $bro first");
  expect(await snapshot(ctx)).toContain("Use $bro first");
  // The way back: the chip's cross, or the palette for the keyboard.
  await openPalette(ctx);
  await chooseCommand(ctx, "Remove last skill from the answer");
  await settle();
  expect(answer(ctx)).toMatchObject({ customAnswer: "Use first", skills: [] });
  expect(await snapshot(ctx)).not.toContain("$bro");
});
