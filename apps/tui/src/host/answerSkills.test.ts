import { afterEach, describe, expect, it } from "bun:test";

import {
  activity,
  hostState,
  openThread,
  questionRequest,
  settle,
  updateThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { pressKey, typeText } from "../../features/support/world.ts";
import { withContext } from "../../features/support/steps/slice-prompt.steps.ts";
import { skillsIn, withoutSkill } from "./answerSkills.ts";

const offered = (name: string) => ["bro", "pdf:read", "lint-fix"].includes(name);

describe("the skills an answer names", () => {
  it("are those on offer, once each, in order", () => {
    expect(skillsIn("$lint-fix then $bro, $bro. and ($HOME) $pdf:read!", offered)).toEqual([
      "lint-fix",
      "bro",
      "pdf:read",
    ]);
    expect(skillsIn("costs a$bro $brother $", offered)).toEqual([]);
  });

  it("leave the text everywhere they are named", () => {
    expect(withoutSkill("Use $bro and $bro, not $brother", "bro")).toBe("Use and , not $brother");
  });
});

describe('a "$" typed in an answer', () => {
  const worlds: ThreadWorld[] = [];
  afterEach(async () => {
    for (const ctx of worlds.splice(0))
      for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
  });

  const asks = (id: string, at: number, secret = false) =>
    questionRequest(id, [{ id: "q", question: `Go on ${at}?`, options: [], secret }], at);

  async function asked(request: ReturnType<typeof asks>) {
    const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
    worlds.push(ctx);
    await openThread(ctx);
    await withContext(ctx);
    await updateThread(ctx, () => ({
      session: { status: "running" } as never,
      activities: [request],
    }));
    await typeText(ctx, "$");
    await settle();
    return ctx;
  }

  it("picks nothing into the question that took the first one's place", async () => {
    const ctx = await asked(asks("one", 1));
    expect(hostState(ctx, "select")).toMatchObject({ open: true, title: "skills" });
    // Answered on the phone, and the next one comes under the id it had.
    await updateThread(ctx, (detail) => ({
      activities: [
        ...detail.activities,
        activity("over", 2, {
          kind: "user-input.resolved",
          payload: { requestId: "one", requestStatus: "resolved" },
        }),
        asks("one", 3),
      ],
    }));
    expect(hostState(ctx, "userInput")).toMatchObject({ question: "Go on 3?", customAnswer: "" });
    await pressKey(ctx, "Enter");
    await settle();
    expect(hostState(ctx, "select").open).toBe(false);
    expect(hostState(ctx, "userInput")).toMatchObject({ question: "Go on 3?", customAnswer: "" });
  });

  it("is a secret's own character", async () => {
    const ctx = await asked(asks("one", 1, true));
    expect(hostState(ctx, "select").open).toBe(false);
    expect(hostState(ctx, "userInput").customAnswer).toBe("$");
  });
});
