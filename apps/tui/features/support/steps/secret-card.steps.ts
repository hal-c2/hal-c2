// A secret an agent asks for (features/mc/orchestration/mcp-server.feature): the card is a
// question whose answer is marked `secret` (secret_requests.ex).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { rectOf, textAt } from "../design.ts";
import { thread } from "../fakeClient.ts";
import {
  activity,
  clickText,
  hostState,
  latestTurn,
  openThread,
  questionRequest,
  recorded,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { findObject, pasteText, pressKey, resize, settle, snapshot, typeText } from "../world.ts";

const SECRET = "sesame-street-42";

/** What every card of the MC ends with (secret_requests.ex). */
const NOTE =
  "The value stays out of chat, in a private file this agent's commands can read for 24 hours.";

interface CardSpec {
  readonly label?: string;
  readonly reason?: string;
  readonly signInUrl?: string;
}

const cardId = (name: string | number) => `runtime-request:secret:${name}`;

/** A card as the MC asks for it. */
export const secretCard = (name: string | number, spec: CardSpec = {}, seconds = 1) =>
  questionRequest(
    cardId(name),
    [
      {
        id: "secret",
        header: spec.label ?? "GitHub token",
        question: [
          spec.reason ?? "To push.",
          ...(spec.signInUrl ? [`Sign in at: ${spec.signInUrl}`] : []),
          NOTE,
        ].join("\n\n"),
        options: [],
        secret: true,
        ...(spec.signInUrl ? { signInUrl: spec.signInUrl } : {}),
      },
    ],
    seconds,
  );

const closedCard = (card: ReturnType<typeof secretCard>, requestStatus: string, seconds: number) =>
  activity(`${card.id}-closed`, seconds, {
    kind: "user-input.resolved",
    payload: { ...(card.payload as object), requestStatus },
  });

const asks = async (ctx: ThreadWorld, ...cards: ReadonlyArray<ReturnType<typeof secretCard>>) => {
  await updateThread(ctx, () => ({ activities: cards }) as never);
  await settle(ctx);
};

/** The text of the card on screen, its rows joined as they were before wrapping. */
async function cardText(ctx: ThreadWorld): Promise<string> {
  const rows = (await snapshot(ctx)).split("\n");
  const card = rectOf(ctx, "pendingUserInput");
  return rows
    .slice(card.y, card.y + card.height)
    .map((row) => row.replace(/^[\s│┃▌]+|[\s│┃▐]+$/g, ""))
    .join(" ")
    .replace(/\s+/g, " ");
}

/** What the agent was sent for each card, in order. */
const answers = (ctx: ThreadWorld) =>
  recorded(ctx, "respondUserInput").map((args) => args.slice(1, 3));

const caller = (ctx: ThreadWorld) => (ctx.thread ?? thread()).title;

step(
  "thread {string} in {string} runs on {string} in full-access mode and default interaction mode",
  (ctx: ThreadWorld, title: string, project: string, driver: string) => {
    ctx.projectTitle = project;
    ctx.thread = {
      ...thread(),
      title,
      modelSelection: { instanceId: driver, model: "gpt-5.2" },
      runtimeMode: "full-access",
      interactionMode: "default",
      activities: [],
    } as unknown as NonNullable<ThreadWorld["thread"]>;
  },
);

step("{string} has a turn running on {string}", async (ctx: ThreadWorld, title: string) => {
  expect(caller(ctx)).toBe(title);
  ctx.readsTerminal = true;
  await openThread(ctx, {
    ...ctx.thread!,
    session: { status: "running" },
    latestTurn: latestTurn("turn-1", 0),
  } as never);
});

step("an agent asks for a secret", async (ctx: ThreadWorld) => {
  await asks(ctx, secretCard(1));
  const screen = await settle(ctx);
  expect(screen).toContain("GitHub token");
  expect(findObject(ctx, "userInputAnswer").get("focused")).toBe(true);
  // The field comes up empty, whatever was entered on an earlier card.
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
});

step("the user types the secret into the card", async (ctx: ThreadWorld) => {
  // A letter at a time: none of them may show, not even the last one.
  for (let typed = 1; typed <= SECRET.length; typed += 1) {
    await typeText(ctx, SECRET[typed - 1]!);
    expect(await settle(ctx)).toMatch(new RegExp(`(?<!•)•{${typed}}(?!•)`));
  }
});

/** Answers the card and checks the agent got the value as it was typed. */
async function submit(ctx: ThreadWorld) {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(answers(ctx)).toEqual([[cardId(1), { secret: SECRET }]]);
}

// A terminal's screen reader reads the cells of the screen: they are all there is to it.
step("it is read out by screen readers as hidden, never as its value", async (ctx: ThreadWorld) => {
  const screen = await settle(ctx);
  expect(screen).toContain("•".repeat(SECRET.length));
  await submit(ctx);
  expect(await settle(ctx)).not.toContain(SECRET);
  // Nor did any frame on the way: a letter in the clear would be among the card's cells.
  expect(ctx.terminal!.written).not.toContain(SECRET);
  expect(ctx.clipboard).toEqual([]);
});

// A terminal has no form a password manager could fill in or save. What would keep the value
// here is the client: the prompt's draft and its history, and the card when it comes again.
step("it is not offered a saved login or kept by a password manager", async (ctx: ThreadWorld) => {
  await submit(ctx);
  await updateThread(ctx, () => ({ activities: [] }) as never);
  await settle(ctx);
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(hostState(ctx, "composer").text).toBe("");
  await pressKey(ctx, "Up");
  expect(await settle(ctx)).not.toContain(SECRET);
  expect(hostState(ctx, "composer").text).toBe("");

  const again = secretCard(2, { reason: "Again." }, 2);
  await asks(ctx, again);
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
  // What was written for a question nobody answered goes to the prompt's draft; a secret does not.
  await typeText(ctx, SECRET);
  await asks(ctx, again, closedCard(again, "cancelled", 3));
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(hostState(ctx, "composer").text).toBe("");
});

// --- a secret delivered as a file ------------------------------------------------------

/** Spaces at either end belong to the value: it goes to the agent as it was typed. */
const TYPED = ` ${SECRET} `;

/** Fails without repeating the value it looked for. */
const holdsSecret = (value: unknown) =>
  (typeof value === "string" ? value : (JSON.stringify(value) ?? "")).includes(SECRET);

step("an agent needs a token for a command-line tool", (ctx: ThreadWorld) => {
  expect(ctx.host).toBeDefined();
});

step("it asks for a secret to be delivered as a file", (ctx: ThreadWorld) =>
  asks(ctx, secretCard(1)),
);

step(
  "the card tells the user the value stays out of chat, in a private file this agent's commands can read for 24 hours",
  async (ctx: ThreadWorld) => {
    expect(await cardText(ctx)).toContain(NOTE);
    // However long the reason is, on the smallest screen too.
    await resize(ctx, 80, 24);
    await asks(ctx, secretCard(1, { reason: "The deploy needs it. ".repeat(24).trim() }));
    const said = await cardText(ctx);
    expect(said).toContain(NOTE);
    expect(said).toContain("Enter submit");
    expect(await settle(ctx)).toContain("GitHub token");
    expect(findObject(ctx, "userInputAnswer").get("focused")).toBe(true);
    // Nor do a long address and other requests beside it push the field off the screen.
    const signInUrl = `${SIGN_IN}?state=${"0123456789".repeat(20)}`;
    const reason = "The deploy needs it. ".repeat(24).trim();
    await asks(
      ctx,
      ...[1, 2, 3].map((at) => secretCard(at, { label: `Token ${at}`, reason, signInUrl }, at)),
    );
    const small = await settle(ctx);
    expect(small).toContain(NOTE.slice(0, 40));
    expect(small).toContain("Enter submit");
    expect(small).toContain("Type your answer");
    expect(small).toContain("Submit answer");
  },
);

// The file is the MC's; the client's part is that the value goes there once, and as typed.
step(
  "saving it gives the agent only the path of a file only the user's account can read",
  async (ctx: ThreadWorld) => {
    // A key of several lines would lose its breaks in the field: it is not taken, and said so.
    await pasteText(ctx, "first-line\nsecond-line");
    expect(await settle(ctx)).toContain("Nothing was pasted");
    expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
    // The line break copied after a token is no part of it.
    await pasteText(ctx, ` ${SECRET}\n`);
    await typeText(ctx, " ");
    expect(holdsSecret(await settle(ctx))).toBe(false);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(answers(ctx)).toHaveLength(1);
    expect(answers(ctx)[0]![1]).toEqual({ secret: TYPED });
  },
);

step(
  "the value leaves the secret store, and the file is removed 24 hours after it was made",
  async (ctx: ThreadWorld) => {
    // The client keeps no copy either: not while the sent card waits, nor once it is answered.
    expect(holdsSecret(hostState(ctx, "userInput"))).toBe(false);
    const card = secretCard(1);
    await asks(ctx, card, closedCard(card, "resolved", 2));
    expect(hostState(ctx, "mode")).toBe("compose");
    expect(holdsSecret(hostState(ctx, "userInput"))).toBe(false);
    // Nor does undo bring it back into the next card's field.
    await asks(ctx, secretCard(2, { label: "Second token" }, 3));
    for (let press = 0; press < 3; press += 1) await pressKey(ctx, "Ctrl+z");
    await settle(ctx);
    expect(holdsSecret(findObject(ctx, "userInputAnswer").get("text"))).toBe(false);
    expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
  },
);

step("the transcript never holds the value", async (ctx: ThreadWorld) => {
  const card = secretCard(1);
  await asks(ctx, card, closedCard(card, "resolved", 2));
  await clickText(ctx, "+1 previous tool call");
  const screen = await settle(ctx);
  // The answered row, the prompt and its history, every frame drawn, and the clipboard.
  await pressKey(ctx, "Up");
  for (const place of [
    screen,
    await settle(ctx),
    hostState(ctx, "timeline"),
    hostState(ctx, "composer"),
    ctx.terminal!.written,
    ctx.clipboard,
  ])
    expect(holdsSecret(place)).toBe(false);
});

// --- the sign-in page ------------------------------------------------------------------

step(
  "an agent signing a CLI in asks for the code with the sign-in address {string}",
  (ctx: ThreadWorld, signInUrl: string) =>
    asks(ctx, secretCard(1, { reason: "Enter the code the page shows.", signInUrl })),
);

const SIGN_IN = "https://auth.example.com/device";

/** Drags over `text` on the screen, from its first cell to the end of `to`. */
async function select(ctx: ThreadWorld, from: string, to: string) {
  const start = await textAt(ctx, from);
  const end = await textAt(ctx, to);
  await ctx.app!.mockMouse.drag(start.x, start.y, end.x + to.length - 1, end.y);
  await settle(ctx);
}

step("the card offers {string}", async (ctx: ThreadWorld, offer: string) => {
  // Its key stands beside it.
  expect(await cardText(ctx)).toContain(`${offer} ^L`);
  // The terminal opens the button like any link; a press or the key hands the address over.
  const { x, y } = await textAt(ctx, offer);
  expect(ctx.app!.renderer.getLinkAt(x, y)).toBe(SIGN_IN);
  await clickText(ctx, offer);
  expect(ctx.clipboard).toEqual([SIGN_IN]);
  await settle(ctx);
  expect(hostState(ctx, "status").text).toBe("Link copied: open it in your browser.");
  await typeText(ctx, "12");
  await pressKey(ctx, "Ctrl+l");
  await settle(ctx);
  expect(ctx.clipboard).toEqual([SIGN_IN, SIGN_IN]);
  // The code being typed stays, and nothing was answered.
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe("12");
  expect(answers(ctx)).toEqual([]);
});

step("the full address is shown as text the user can copy", async (ctx: ThreadWorld) => {
  expect((await cardText(ctx)).split(SIGN_IN)).toHaveLength(2);
  await select(ctx, SIGN_IN, SIGN_IN);
  expect(ctx.clipboard!.at(-1)).toBe(SIGN_IN);
  // One longer than the line wraps, and is copied without the breaks.
  const long = `${SIGN_IN}?user_code=ABCD-1234&state=${"0123456789".repeat(12)}&end=here`;
  await asks(ctx, secretCard(1, { signInUrl: long }));
  await select(ctx, SIGN_IN, "&end=here");
  expect(ctx.clipboard!.at(-1)).toBe(long);
});

step("an address that is not http or https is refused", async (ctx: ThreadWorld) => {
  const before = ctx.clipboard!.length;
  for (const address of ["file:///etc/passwd", "javascript:alert(1)", "ssh://auth.example.com"]) {
    await asks(ctx, secretCard(1, { signInUrl: address }));
    const said = await cardText(ctx);
    expect(said).not.toContain("^L");
    // It is still told, as the words it is.
    expect(said).toContain(address);
    const { x, y } = await textAt(ctx, address);
    expect(ctx.app!.renderer.getLinkAt(x, y)).toBeFalsy();
    await pressKey(ctx, "Ctrl+l");
    await settle(ctx);
  }
  expect(ctx.clipboard).toHaveLength(before);
});

const DASHBOARD = `https://dash.example.com/accounts/${"0123456789".repeat(12)}/tokens`;

step("an agent asks for a secret with a reason holding a long dashboard link", (ctx: ThreadWorld) =>
  asks(ctx, secretCard(1, { reason: `Make one at ${DASHBOARD} and enter it.` })),
);

step("the user looks at the card", async (ctx: ThreadWorld) => {
  await settle(ctx);
});

step("the whole link is shown within the card", async (ctx: ThreadWorld) => {
  // The address breaks at the card's edge; a row's end is no part of it.
  expect((await cardText(ctx)).replaceAll(" ", "")).toContain(DASHBOARD);
  const { x, y } = await textAt(ctx, "https://dash.example.com");
  expect(ctx.app!.renderer.getLinkAt(x, y)).toBe(DASHBOARD);
});

step("the user can select and copy it", async (ctx: ThreadWorld) => {
  await select(ctx, "https://dash.example.com", "/tokens");
  expect(ctx.clipboard).toEqual([DASHBOARD]);
});

// --- several credentials ---------------------------------------------------------------

const CREDENTIALS = [
  { label: "Access key", value: "alpha-made-up-1" },
  { label: "Secret key", value: "beta-made-up-22" },
  { label: "Session token", value: "gamma-made-up-333" },
];
const threeCards = () => CREDENTIALS.map(({ label }, at) => secretCard(at + 1, { label }, at + 1));

step("an agent needs three credentials the user copied as three lines", (ctx: ThreadWorld) => {
  expect(ctx.host).toBeDefined();
});

step("it asks the user for them", (ctx: ThreadWorld) => asks(ctx, ...threeCards()));

const field = (ctx: ThreadWorld): string =>
  findObject(ctx, "userInputAnswer").get("text") as string;
const shownCard = (ctx: ThreadWorld) => hostState(ctx, "userInput").requestId;

step("the thread shows three cards, one labelled for each credential", async (ctx: ThreadWorld) => {
  const [first, second, third] = CREDENTIALS;
  const said = await cardText(ctx);
  for (const { label } of CREDENTIALS) expect(said).toContain(label);
  // A value taken back out of one card is not undone into the next.
  await typeText(ctx, first!.value);
  for (const _ of first!.value) await pressKey(ctx, "Backspace");
  await pressKey(ctx, "Tab");
  await settle(ctx);
  for (let press = 0; press < 3; press += 1) await pressKey(ctx, "Ctrl+z");
  expect(field(ctx)).toBe("");
  await pressKey(ctx, "Shift+Tab");
  // What is typed in one stays in it, whichever way the user goes between them.
  await typeText(ctx, first!.value);
  await pressKey(ctx, "Tab");
  await settle(ctx);
  expect(shownCard(ctx)).toBe(cardId(2));
  expect(field(ctx)).toBe("");
  await pressKey(ctx, "Ctrl+z");
  expect(field(ctx)).toBe("");
  await typeText(ctx, second!.value);
  await clickText(ctx, `· ${third!.label}`);
  expect(shownCard(ctx)).toBe(cardId(3));
  expect(field(ctx)).toBe("");
  await pressKey(ctx, "Shift+Tab");
  await settle(ctx);
  expect(field(ctx) === second!.value).toBe(true);
  // Another card coming in changes nothing about the one being answered.
  await asks(ctx, ...threeCards(), secretCard(4, { label: "Region" }, 4));
  expect(shownCard(ctx)).toBe(cardId(2));
  expect(field(ctx) === second!.value).toBe(true);
  // Answering one leaves the others, each with its own.
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(answers(ctx)).toEqual([[cardId(2), { secret: second!.value }]]);
  const [one, two, three] = threeCards();
  await asks(ctx, one!, two!, three!, closedCard(two!, "resolved", 5));
  expect(shownCard(ctx)).toBe(cardId(1));
  expect(field(ctx) === first!.value).toBe(true);
  await pressKey(ctx, "Tab");
  await settle(ctx);
  expect(shownCard(ctx)).toBe(cardId(3));
  expect(field(ctx)).toBe("");
});

// The MC refuses it, so the agent's call fails; all the thread has is the cards that were asked.
step("a single request naming more than one value is refused", async (ctx: ThreadWorld) => {
  const cards = threeCards();
  const refused = activity("refused", 6, {
    kind: "tool.completed",
    summary: "request_secret",
    payload: { status: "failed", detail: "Ask for one value at a time." },
  });
  await asks(ctx, ...cards, refused);
  expect(hostState(ctx, "userInput").cards).toHaveLength(3);
  // Nor does a card take several lines for its one value.
  const before = field(ctx);
  await pasteText(ctx, CREDENTIALS.map(({ value }) => value).join("\n"));
  expect(await settle(ctx)).toContain("Nothing was pasted");
  expect(field(ctx)).toBe(before);
});

// --- a secret provider's reference -----------------------------------------------------

const REFERENCE = "op://vault/item/field";

/** The machine's settings, with the secret providers the user set up. */
export function provideSecrets(ctx: ThreadWorld, ...labels: string[]) {
  const secretProviders = Object.fromEntries(
    labels.map((label) => [label.toLowerCase(), { kind: "one_password", label, config: {} }]),
  );
  ctx.fake!.override("mcCall", (async (method: string) => {
    expect(method).toBe("hal-c2.readSettings");
    return { settings: { secretProviders }, version: 1 };
  }) as never);
}

step(
  "the user answers the card with a reference that {string} cannot read",
  async (ctx: ThreadWorld, label: string) => {
    provideSecrets(ctx, "Home", label);
    ctx.respond!.respondUserInput = async () => {
      throw new Error(
        `The secret could not be read from "${label}". Unlock it in Settings and try again, or enter the value.`,
      );
    };
    expect(await cardText(ctx)).toContain("From a secret provider… ^R");
    await clickText(ctx, "From a secret provider…");
    const picker = await settle(ctx);
    expect(picker).toContain("Home");
    expect(picker).toContain("1Password");
    expect(picker).not.toContain("pick an option above");
    const { x, y } = await textAt(ctx, `   ${label}`);
    await ctx.app!.click(x + 4, y);
    expect(await settle(ctx)).toContain(`Reference in ${label}`);
    await typeText(ctx, REFERENCE);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    // The answer is the reference itself: the MC reads the vault.
    expect(answers(ctx)).toEqual([
      [cardId(1), { secret: { provider: label.toLowerCase(), reference: REFERENCE } }],
    ]);
  },
);

step(
  "the card says the secret could not be read from {string}, to unlock it and try again or enter the value",
  async (ctx: ThreadWorld, label: string) => {
    expect(await cardText(ctx)).toContain(
      `The secret could not be read from "${label}". Unlock it in Settings and try again, or enter the value.`,
    );
  },
);

step("the card stays open", async (ctx: ThreadWorld) => {
  expect(hostState(ctx, "mode")).toBe("userInput");
  expect(await cardText(ctx)).toContain(`from Work · ${REFERENCE}`);
  expect(findObject(ctx, "userInputAnswer").get("focused")).toBe(true);
});

step(
  "the user unlocks {string} and answers with the same reference",
  async (ctx: ThreadWorld, label: string) => {
    ctx.respond!.respondUserInput = async () => {};
    await pressKey(ctx, "Enter");
    await settle(ctx);
    const answer = [cardId(1), { secret: { provider: label.toLowerCase(), reference: REFERENCE } }];
    expect(answers(ctx)).toEqual([answer, answer]);
  },
);

step("the card is answered", async (ctx: ThreadWorld) => {
  const card = secretCard(1);
  await asks(ctx, card, closedCard(card, "resolved", 2));
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(hostState(ctx, "userInput").pending).toBe(false);
  expect(hostState(ctx, "composer").text).toBe("");
  expect(await settle(ctx)).not.toContain("could not be read");
});
