// A secret card's sign-in address and its answer kept in a secret provider: what the card says is
// what opens, and an answer reaches the card it was meant for and no other.
import { afterEach, describe, expect, it } from "bun:test";

import { thread } from "../../features/support/fakeClient.ts";
import { provideSecrets, secretCard } from "../../features/support/steps/secret-card.steps.ts";
import {
  activity,
  deferred,
  hostState,
  openThread,
  recorded,
  type ThreadWorld,
  updateThread,
} from "../../features/support/threadWorld.ts";
import { findObject, pressKey, settle, typeText } from "../../features/support/world.ts";
import { signInAddress, signInLabel } from "./secretCard.ts";

const worlds: ThreadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

describe("the sign-in address", () => {
  it("names the host that opens", () => {
    const host = (url: string) => signInAddress(url)?.host;
    expect(host("https://auth.example.com/device")).toBe("auth.example.com");
    expect(host("https://good.example@bad.example/")).toBe("bad.example");
    expect(host("https://good.example:443@bad.example:8443/good.example")).toBe("bad.example:8443");
    expect(host("https://good.example\\@bad.example/")).toBe("good.example");
    expect(host("http://localhost:4000/login")).toBe("localhost:4000");
    // The "а" is Cyrillic: the name is told as DNS has it.
    expect(host("https://\u0430pple.com/")).toBe("xn--pple-43d.com");
  });

  it("is http or https, and holds no control characters", () => {
    for (const url of ["file:///etc/passwd", "javascript:alert(1)", "https://", "auth.example.com"])
      expect(signInAddress(url)).toBeNull();
    expect(signInAddress(undefined)).toBeNull();
    const address = signInAddress("https://auth.example.com/\u001b]8;;https://bad.example\u0007");
    expect(address?.href ?? "").not.toMatch(/\p{Cc}/u);
  });

  it("keeps the end of a host too long for its button, which says whose it is", () => {
    const label = signInLabel(`${"good.example.".repeat(6)}bad.example`, 30);
    expect(label).toEndWith(".bad.example");
    expect(Bun.stringWidth(label)).toBeLessThanOrEqual(30);
  });
});

const REFERENCE = "op://vault/item/field";
const answers = (ctx: ThreadWorld) =>
  recorded(ctx, "respondUserInput").map((args) => args.slice(0, 3));
const field = (ctx: ThreadWorld) => findObject(ctx, "userInputAnswer").get("text");

async function shows(ctx: ThreadWorld, activities: ReadonlyArray<ReturnType<typeof activity>>) {
  await updateThread(ctx, () => ({ activities }) as never);
  await settle(ctx);
}

async function withCard(...providers: string[]) {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  await openThread(ctx);
  provideSecrets(ctx, ...providers);
  await shows(ctx, [secretCard(1)]);
  return ctx;
}

const press = async (ctx: ThreadWorld, key: string) => {
  await pressKey(ctx, key);
  await settle(ctx);
};

describe("a secret card answered from a secret provider", () => {
  it("does not answer the card that came while the reference was typed", async () => {
    const ctx = await withCard("Work");
    await press(ctx, "Ctrl+r");
    expect(hostState(ctx, "mode")).toBe("ask");
    await typeText(ctx, REFERENCE);
    await shows(ctx, [secretCard(2, { label: "Another token" })]);
    if (hostState(ctx, "mode") !== "ask") await press(ctx, "Escape");
    else await press(ctx, "Enter");
    expect(answers(ctx)).toEqual([]);
    expect(hostState(ctx, "userInput").reference.held).toBeNull();
    expect(field(ctx)).toBe("");
  });

  it("opens no dialog for a card that closed while the providers were read", async () => {
    const ctx = await withCard("Work");
    const read = deferred();
    ctx.fake!.override("mcCall", (async () => {
      await read.promise;
      return { settings: { secretProviders: { work: { label: "Work" } } }, version: 1 };
    }) as never);
    ctx.held = 1;
    await press(ctx, "Ctrl+r");
    await shows(ctx, []);
    read.resolve();
    ctx.held = 0;
    await settle(ctx);
    expect(hostState(ctx, "mode")).toBe("compose");
    expect(hostState(ctx, "ask") ?? null).toBeNull();
  });

  it("says so when there is no provider to pick", async () => {
    const ctx = await withCard();
    await press(ctx, "Ctrl+r");
    expect(hostState(ctx, "status").text).toContain("No secret providers yet");
    expect(hostState(ctx, "mode")).toBe("userInput");
  });

  it("sends the value typed after a reference failed, and forgets the reference", async () => {
    const ctx = await withCard("Work");
    ctx.respond!.respondUserInput = async () => {
      throw new Error("The secret could not be read.");
    };
    await press(ctx, "Ctrl+r");
    await typeText(ctx, REFERENCE);
    await press(ctx, "Enter");
    expect(hostState(ctx, "userInput").problem).toBe("The secret could not be read.");
    expect(hostState(ctx, "userInput").reference.held?.reference).toBe(REFERENCE);
    await typeText(ctx, "typed-instead");
    await settle(ctx);
    expect(hostState(ctx, "userInput").problem).toBeNull();
    expect(hostState(ctx, "userInput").reference.held).toBeNull();
    await press(ctx, "Enter");
    expect(answers(ctx).at(-1)![2]).toEqual({ secret: "typed-instead" });
  });

  it("is dropped by an empty one, with nothing sent", async () => {
    const ctx = await withCard("Work");
    ctx.respond!.respondUserInput = async () => {
      throw new Error("The secret could not be read.");
    };
    await press(ctx, "Ctrl+r");
    await typeText(ctx, REFERENCE);
    await press(ctx, "Enter");
    // The dialog holds it, to put right or to empty.
    await press(ctx, "Ctrl+r");
    expect(hostState(ctx, "ask").value).toBe(REFERENCE);
    for (const _ of REFERENCE) await pressKey(ctx, "Backspace");
    await press(ctx, "Enter");
    expect(answers(ctx)).toHaveLength(1);
    expect(hostState(ctx, "userInput").reference.held).toBeNull();
    await press(ctx, "Enter");
    expect(answers(ctx)).toHaveLength(1);
  });
});

it("holds for a secret a subagent asks for: its page, its reference, its other cards", async () => {
  const ctx = await withCard("Work");
  await shows(ctx, []);
  const child = "thread-child";
  const shell = ctx.fake!.latestShell();
  const [parent] = shell.threads;
  ctx.fake!.emitShell({
    ...shell,
    threads: [
      {
        ...parent,
        hasPendingUserInput: true,
        childRequest: { threadId: child, kind: "input" },
      },
      {
        ...parent,
        id: child,
        title: "Deploy",
        lineage: {
          rootThreadId: parent!.id,
          parentThreadId: parent!.id,
          relationshipToParent: "subagent",
        },
      },
    ],
  } as never);
  const cards = [
    secretCard("a", { label: "Code", signInUrl: "https://auth.example.com/device" }),
    secretCard("b", { label: "Token" }, 2),
  ];
  await settle(ctx);
  ctx.fake!.emitThread({ ...thread(), id: child, title: "Deploy", activities: cards } as never);
  await settle(ctx);
  if (!hostState(ctx, "userInput").active) await press(ctx, "Ctrl+u");
  expect(hostState(ctx, "userInput").requestId).toBe("runtime-request:secret:a");
  await press(ctx, "Ctrl+l");
  expect(ctx.clipboard).toEqual(["https://auth.example.com/device"]);
  await typeText(ctx, "for-the-first");
  await press(ctx, "Tab");
  expect(field(ctx)).toBe("");
  await press(ctx, "Ctrl+r");
  await typeText(ctx, REFERENCE);
  await press(ctx, "Enter");
  // The answered card is set aside until its agent has it; the other still waits.
  await press(ctx, "Ctrl+u");
  expect(field(ctx) === "for-the-first").toBe(true);
  await press(ctx, "Enter");
  expect(answers(ctx)).toEqual([
    [child, "runtime-request:secret:b", { secret: { provider: "work", reference: REFERENCE } }],
    [child, "runtime-request:secret:a", { secret: "for-the-first" }],
  ]);
});
