// features/timeline/scrolling-and-links.feature: thread links that read the thread's title,
// and the quotes a sent message carries: opening one, and following it to its reply.
// The MC here is "env-local"; in a cluster that machine is "laptop".
import { expect } from "bun:test";
import type { OrchestrationThread } from "@hal-c2/contracts";

import {
  citationOf,
  formatAssistantCitationLink,
  renderedReply,
  replyParts,
} from "../../../src/citation.ts";
import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { followFile, type CiteWorld } from "./timeline-singles.steps.ts";
import { ENVIRONMENT_ID } from "../environment.ts";
import { chooseCommand, statusText } from "../threadUi.ts";
import {
  clickText,
  command,
  hostState,
  latestTurn,
  message,
  openThread,
  plain,
  recorded,
  settle,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { pressKey, snapshot, typeText } from "../world.ts";

export interface LinkWorld extends ThreadWorld {
  /** The words the link under test reads on screen (moving.steps.ts clicks them). */
  replyLink?: string;
  /** The thread id that link names. */
  linked?: string;
  /** The MC fails the page of earlier turns a followed citation asks for. */
  olderFails?: boolean;
}

const select = (ctx: LinkWorld) => ctx.host!.state.get("select") as TuiSelectState;
const selectedThread = (ctx: LinkWorld) =>
  (hostState(ctx, "page") as { threadId: string }).threadId;
const environmentOf = (machine: string) => (machine === "laptop" ? ENVIRONMENT_ID : machine);

async function render(ctx: LinkWorld) {
  await settle();
  await snapshot(ctx);
  await snapshot(ctx);
}

// --- the thread list ---------------------------------------------------------------------

type Shell = ReturnType<NonNullable<ThreadWorld["fake"]>["latestShell"]>;

async function changeShell(ctx: LinkWorld, change: (shell: any) => object) {
  if (!ctx.fake) await openThread(ctx);
  const shell = ctx.fake!.latestShell();
  ctx.fake!.emitShell({ ...shell, ...change(shell) } as Shell);
  await render(ctx);
}

/** The cluster: this MC, "laptop", with whichever other machines are connected. */
async function connect(ctx: LinkWorld, ...labels: string[]) {
  await changeShell(ctx, () => ({
    machines: ["laptop", ...labels.filter((label) => label !== "laptop")].map((label) => ({
      id: environmentOf(label),
      label,
      online: true,
    })),
  }));
}

/** A thread listed under `id`, on `machine`. */
async function list(ctx: LinkWorld, id: string, title: string, machine = "laptop") {
  await changeShell(ctx, (shell) => {
    const projectId = `p-${machine}`;
    const row = { ...shell.threads[0], id, title, projectId, machine };
    const project = { ...shell.projects[0], id: projectId, machineId: environmentOf(machine) };
    return {
      threads: [...shell.threads.filter((thread: any) => thread.id !== id), row],
      projects: [...shell.projects.filter((entry: any) => entry.id !== projectId), project],
    };
  });
}

/** The agent's last reply is `text`. */
async function reply(ctx: LinkWorld, text: string) {
  await updateThread(ctx, (detail) => ({
    messages: [...detail.messages, message("m-link", "assistant", text, 200)],
  }));
  await render(ctx);
}

const linkTo = (ctx: LinkWorld, id: string, url: string, label = "Old name") => {
  ctx.linked = id;
  return reply(ctx, `Continue in [${label}](${url}) when you are ready.`);
};

/** The text runs on screen that carry a link, with what each points at. */
const links = (ctx: LinkWorld) =>
  (hostState(ctx, "timeline").items as Array<{ lines: Array<{ text: any }> }>)
    .flatMap((item) => item.lines)
    .flatMap((line) => line.text.chunks as Array<{ text: string; link?: { url: string } }>)
    .filter((part) => part.link !== undefined);

/** The reply's sentence as drawn, link or not. */
const linkLine = async (ctx: LinkWorld) =>
  (await snapshot(ctx)).split("\n").find((row) => row.includes("Continue in")) ?? "";

async function expectOpens(ctx: LinkWorld, id: string, title: string) {
  const [link, ...rest] = links(ctx);
  expect(rest).toEqual([]);
  expect(link!.text).toBe(title);
  expect(await linkLine(ctx)).toContain(`Continue in ${title} when`);
  await clickText(ctx, `${title} when`);
  await render(ctx);
  expect(selectedThread(ctx)).toBe(id);
}

async function expectOpensNothing(ctx: LinkWorld, reads: string) {
  expect(await linkLine(ctx)).toContain(`Continue in ${reads} when`);
  expect(links(ctx)).toEqual([]);
  const followed = ctx.dispatched!.length;
  await clickText(ctx, `${reads} when`);
  await render(ctx);
  expect(ctx.dispatched!.slice(followed).map((entry) => entry.action)).not.toContain("link.open");
  expect(selectedThread(ctx)).toBe("t1");
}

step(
  "a reply links to thread {string} with the label {string}",
  (ctx: LinkWorld, id: string, label: string) => linkTo(ctx, id, `hal-c2://thread/${id}`, label),
);

step(
  "{string} is titled {string} in the reply's environment",
  (ctx: LinkWorld, id: string, title: string) => list(ctx, id, title),
);

step("{string} is not known in the reply's environment", (ctx: LinkWorld, id: string) => {
  expect(ctx.fake!.latestShell().threads.some((row) => row.id === id)).toBe(false);
});

step("the user looks at the reply", async (ctx: LinkWorld) => {
  await render(ctx);
});

step(
  "the link reads {string} and opens {string}",
  async (ctx: LinkWorld, title: string, id: string) => {
    // Renamed while it is on screen, the link follows.
    await list(ctx, id, "Renamed since");
    expect(await linkLine(ctx)).toContain("Continue in Renamed since when");
    await list(ctx, id, title);
    await expectOpens(ctx, id, title);
  },
);

step("the link reads {string}", async (ctx: LinkWorld, label: string) => {
  expect(await linkLine(ctx)).toContain(`Continue in ${label} when`);
  expect(links(ctx).map((link) => link.text)).toEqual([label]);
});

step(
  "a reply on {string} links to thread {string} without naming an environment",
  async (ctx: LinkWorld, machine: string, id: string) => {
    await connect(ctx, machine);
    await linkTo(ctx, id, `hal-c2://thread/${id}`);
  },
);

step("{string} lives on {string}", async (ctx: LinkWorld, id: string, machine: string) => {
  await list(ctx, id, "Fix checkout", machine);
  ctx.replyLink = "Fix checkout when";
});

step("thread {string} on {string} opens", async (ctx: LinkWorld, id: string, machine: string) => {
  await render(ctx);
  expect(selectedThread(ctx)).toBe(id);
  const row = ctx.fake!.latestShell().threads.find((thread) => thread.id === id);
  expect((row as { machine?: string }).machine).toBe(machine);
});

step(
  "a reply links to thread {string} with its id percent-encoded",
  async (ctx: LinkWorld, id: string) => {
    await list(ctx, id, "Fix checkout");
    const encoded = [...id].map((char) => `%${char.charCodeAt(0).toString(16)}`).join("");
    await linkTo(ctx, id, `hal-c2://thread/${ENVIRONMENT_ID}/${encoded}`);
    ctx.replyLink = "Fix checkout when";
  },
);

step("thread {string} opens", async (ctx: LinkWorld, id: string) => {
  await render(ctx);
  expect(selectedThread(ctx)).toBe(id);
});

step("the client is connected to {string} and {string}", (ctx: LinkWorld, a: string, b: string) =>
  connect(ctx, a, b),
);

step(
  "a reply on {string} links to thread {string}, which lives on {string}",
  async (ctx: LinkWorld, _from: string, id: string, machine: string) => {
    await list(ctx, id, "Fix checkout", machine);
    await linkTo(ctx, id, `hal-c2://thread/${environmentOf(machine)}/${id}`);
    ctx.replyLink = "Fix checkout when";
  },
);

step(
  "a reply links to thread {string} as {string}",
  async (ctx: LinkWorld, id: string, text: string) => {
    await list(ctx, id, "Fix checkout");
    ctx.linked = id;
    await reply(ctx, `Continue in ${text} when you are ready.`);
  },
);

step("one link to {string} is shown, reading its title", async (ctx: LinkWorld, id: string) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Essay");
  expect(screen).not.toContain("hal-c2://");
  await expectOpens(ctx, id, "Fix checkout");
});

step(
  "a reply links to thread {string} on {string}",
  (ctx: LinkWorld, id: string, machine: string) =>
    linkTo(ctx, id, `hal-c2://thread/${environmentOf(machine)}/${id}`),
);

step("the client is connected to {string}", async (ctx: LinkWorld, machine: string) => {
  await connect(ctx, machine);
  await list(ctx, ctx.linked!, "Fix checkout", machine);
});

step("the client is not connected to {string}", async (ctx: LinkWorld, machine: string) => {
  await connect(ctx);
  expect((ctx.fake!.latestShell() as any).machines.map((entry: any) => entry.label)).not.toContain(
    machine,
  );
});

step("{string} was deleted from the reply's environment", async (ctx: LinkWorld, id: string) => {
  await connect(ctx);
  await list(ctx, id, "Fix checkout");
  await changeShell(ctx, (shell) => ({
    threads: shell.threads.filter((thread: any) => thread.id !== id),
  }));
});

step(
  "the link reads the current title of {string} and opens it on {string}",
  async (ctx: LinkWorld, id: string, machine: string) => {
    await list(ctx, id, "Fix checkout, again", machine);
    await expectOpens(ctx, id, "Fix checkout, again");
  },
);

step("the link reads {string} and opens nothing", (ctx: LinkWorld, reads: string) =>
  expectOpensNothing(ctx, reads),
);

step(
  "the thread {string} is in the project {string}",
  async (ctx: LinkWorld, title: string, project: string) => {
    await list(ctx, "t-linked", title);
    await changeShell(ctx, (shell) => ({
      projects: shell.projects.map((row: any) =>
        row.id === "p-laptop"
          ? { ...row, title: project, projectIcon: { kind: "emoji", emoji: "🛒" } }
          : row,
      ),
    }));
  },
);
step(
  "the agent's reply links to {string} with the text {string}",
  (ctx: LinkWorld, title: string, text: string) => {
    const linked = ctx.fake!.latestShell().threads.find((row) => row.title === title)!;
    return linkTo(ctx, linked.id, `hal-c2://thread/${ENVIRONMENT_ID}/${linked.id}`, text);
  },
);
step(
  "the link is shown as a chip titled {string} with the icon of {string}",
  async (ctx: LinkWorld, title: string, project: string) => {
    const shell = ctx.fake!.latestShell();
    const linked = shell.threads.find((row) => row.id === ctx.linked)!;
    const shop = shell.projects.find((row) => row.id === linked.projectId)! as any;
    expect(shop.title).toBe(project);
    expect(links(ctx).map((link) => link.text)).toEqual([`${shop.projectIcon.emoji} ${title}`]);
    expect(await linkLine(ctx)).toContain(`${title} when you are ready.`);
  },
);
/** "following it opens {string}" for a thread link; a terminal's own links have their step. */
export async function followThread(ctx: LinkWorld, title: string) {
  await clickText(ctx, `${title} when`);
  await render(ctx);
  expect(selectedThread(ctx)).toBe(ctx.linked!);
}

step("the agent's reply links to a thread that has been deleted", async (ctx: LinkWorld) => {
  await connect(ctx);
  await list(ctx, "t-gone", "Fix checkout");
  await linkTo(ctx, "t-gone", `hal-c2://thread/${ENVIRONMENT_ID}/t-gone`);
  expect(await linkLine(ctx)).toContain("Continue in Fix checkout when");
  await changeShell(ctx, (shell) => ({
    threads: shell.threads.filter((thread: any) => thread.id !== "t-gone"),
  }));
});
// A terminal shows no tooltip: the link itself says it, so it is there to point at.
step("the user points at the link", (ctx: LinkWorld) => render(ctx));
step("it says {string}", (ctx: LinkWorld, words: string) => expectOpensNothing(ctx, words));

// --- a thread the list left out --------------------------------------------------------------

/** What the MC has of the threads its list leaves out, and what the client asked it for. */
interface LeftOut {
  readonly rows: Map<string, ReturnType<typeof leftOutRow>>;
  readonly asked: string[][];
  /** The MC answers once this is settled. */
  answer: PromiseWithResolvers<void>;
}
type LeftOutWorld = LinkWorld & { leftOut?: LeftOut };

const threadUrl = (id: string) => `hal-c2://thread/${ENVIRONMENT_ID}/${id}`;
const leftOutRow = (ctx: LinkWorld, id: string, title: string, fields = {}) => ({
  ...ctx.fake!.latestShell().threads[0],
  id: id as string,
  title,
  projectId: "p-laptop",
  ...fields,
});

step(
  "a reply links to thread {string}, titled {string} in the project {string}",
  async (ctx: LeftOutWorld, id: string, title: string, project: string) => {
    await connect(ctx);
    await changeShell(ctx, (shell) => ({
      projects: [
        ...shell.projects,
        {
          ...shell.projects[0],
          id: "p-laptop",
          title: project,
          machineId: ENVIRONMENT_ID,
          projectIcon: { kind: "emoji", emoji: "🛒" },
        },
      ],
      settledLeftOut: [{ projectId: "p-laptop", plugin: false, count: 3 }],
    }));
    const leftOut: LeftOut = {
      rows: new Map([[id, leftOutRow(ctx, id, title)]]),
      asked: [],
      answer: Promise.withResolvers(),
    };
    ctx.leftOut = leftOut;
    ctx.fake!.override("readSettledThreads", async (ask) => {
      const ids = "threadIds" in ask ? [...ask.threadIds] : [];
      leftOut.asked.push(ids);
      await leftOut.answer.promise;
      const found = ids.flatMap((asked) => leftOut.rows.get(asked) ?? []);
      const shell = ctx.fake!.latestShell();
      if (found.length > 0)
        ctx.fake!.emitShell({ ...shell, threads: [...shell.threads, ...found] } as Shell);
      return found.map((thread) => thread.id);
    });
    await linkTo(ctx, id, threadUrl(id));
  },
);

step("the client has not loaded {string}", (ctx: LeftOutWorld, id: string) => {
  expect(ctx.fake!.latestShell().threads.map((thread) => thread.id as string)).not.toContain(id);
});

/** The MC answers what it was asked, and the links that answer names are drawn. */
async function answerLeftOut(ctx: LeftOutWorld) {
  ctx.leftOut!.answer.resolve();
  await render(ctx);
}

step(
  "the link reads {string} with the icon of {string}",
  async (ctx: LeftOutWorld, title: string, project: string) => {
    // As the agent wrote it until the MC answers, never as a thread that is gone.
    expect(links(ctx).map((link) => link.text)).toEqual(["Old name"]);
    await answerLeftOut(ctx);
    const shop = ctx.fake!.latestShell().projects.find((entry) => entry.id === "p-laptop") as any;
    expect(shop.title).toBe(project);
    expect(links(ctx).map((link) => link.text)).toEqual([`${shop.projectIcon.emoji} ${title}`]);
    expect(await linkLine(ctx)).toContain(`${title} when you are ready.`);
    // Asked for once, however often the timeline was drawn.
    expect(ctx.leftOut!.asked).toEqual([[ctx.linked!]]);
  },
);

/** Another thread the list left out, linked by the reply; what is known of one asked for is kept. */
async function another(ctx: LeftOutWorld, id: string, fields: object | null) {
  ctx.leftOut!.answer = Promise.withResolvers();
  if (fields) ctx.leftOut!.rows.set(id, leftOutRow(ctx, id, "Fix checkout", fields));
  await updateThread(ctx, (detail) => ({
    messages: detail.messages.filter((entry) => entry.id !== "m-link"),
  }));
  await linkTo(ctx, id, threadUrl(id));
  expect(ctx.leftOut!.asked.at(-1)).toEqual([id]);
  expect(links(ctx).map((link) => link.text)).toEqual(["Old name"]);
}

step(
  "it opens {string} even while its title is still being read or the client is offline",
  async (ctx: LeftOutWorld, id: string) => {
    const back = async () => {
      ctx.host!.dispatch("thread.open", { key: threadKey("t1" as never) });
      await render(ctx);
      expect(selectedThread(ctx)).toBe("t1");
    };
    await clickText(ctx, "Fix checkout when");
    await render(ctx);
    expect(selectedThread(ctx)).toBe(id);
    await back();
    ctx.fake!.override("findThread", async () => "open");
    await another(ctx, "t2-reading", {});
    await clickText(ctx, "Old name when");
    await render(ctx);
    expect(selectedThread(ctx)).toBe("t2-reading");
    await back();
    // Offline nothing answers, not even whether the thread is there.
    ctx.fake!.override("findThread", () => new Promise(() => {}));
    await another(ctx, "t2-offline", {});
    ctx.fake!.emitConnection("reconnecting");
    await render(ctx);
    await clickText(ctx, "Old name when");
    await render(ctx);
    expect(selectedThread(ctx)).toBe("t2-offline");
    ctx.fake!.emitConnection("connected");
    await back();
  },
);

step(
  "an archived {string} is shown the same way, but a deleted one reads {string}",
  async (ctx: LeftOutWorld, id: string, gone: string) => {
    await another(ctx, `${id}-archived`, { archivedAt: "2026-01-01T00:00:00.000Z" });
    await answerLeftOut(ctx);
    expect(links(ctx).map((link) => link.text)).toEqual(["🛒 Fix checkout"]);
    await another(ctx, `${id}-deleted`, null);
    await answerLeftOut(ctx);
    await expectOpensNothing(ctx, gone);
  },
);

// --- quotes in sent messages ---------------------------------------------------------------

const sentenceOf = (id: string) => `Second paragraph of ${id.replace("-", " ")}.`;
const bodyOf = (id: string) => `${id.replace("-", " ")}\n\n${sentenceOf(id)}`;

/** A sent message quoting the second sentence of the reply `id`, as the composer writes it. */
function quoting(id: string, comment?: string) {
  const rendered = renderedReply(bodyOf(id));
  const part = replyParts(rendered).find((entry) => entry.text === sentenceOf(id))!;
  const where = { environmentId: ENVIRONMENT_ID, threadId: "t1", messageId: id };
  const citation = citationOf(where, rendered, part);
  const link = formatAssistantCitationLink(comment ? { ...citation, comment } : citation);
  return message("m-quote", "user", `What about this?\n\n${link}`, 100);
}

async function sendQuote(ctx: LinkWorld, id: string, comment?: string) {
  ctx.linked = id;
  await updateThread(ctx, (detail) => ({
    messages: [...detail.messages, quoting(id, comment)],
  }));
  await render(ctx);
}

step("the user's message cites a sentence from an earlier reply", (ctx: LinkWorld) =>
  sendQuote(ctx, "Reply-3"),
);

step("the cited reply is unchanged", (ctx: LinkWorld) => {
  const cited = ctx.thread!.messages.find((entry) => entry.id === ctx.linked);
  expect(cited!.text).toBe(bodyOf(ctx.linked!));
});

step("the cited reply has been edited", async (ctx: LinkWorld) => {
  await updateThread(ctx, (detail) => ({
    messages: detail.messages.map((entry) =>
      entry.id === ctx.linked ? { ...entry, text: "Reply 3\n\nRewritten since." } : entry,
    ),
  }));
});

step("the cited reply is no longer in the thread", async (ctx: LinkWorld) => {
  await updateThread(ctx, (detail) => ({
    messages: detail.messages.filter((entry) => entry.id !== ctx.linked),
  }));
});

/** By keyboard: the palette opens the one quote, and Enter goes to its reply. */
async function followQuote(ctx: LinkWorld) {
  await chooseCommand(ctx, "Open a quote in the conversation…");
  await settle();
  expect(select(ctx).options.map((option) => option.label)).toEqual(["Go to the quoted reply"]);
  await pressKey(ctx, "Enter");
  await render(ctx);
  if (ctx.olderFails) await answerPage(ctx, [], { hasMore: true, error: "boom" });
}

step("the user follows the citation", (ctx: LinkWorld & CiteWorld) =>
  ctx.opened ? followFile(ctx) : followQuote(ctx),
);

/** The text drawn as the followed quote. */
export const highlighted = (ctx: ThreadWorld) =>
  (hostState(ctx, "timeline").items as Array<{ lines: Array<{ text: any }> }>)
    .flatMap((item) => item.lines)
    .map((line) =>
      plain({ chunks: line.text.chunks.filter((part: any) => part.bg && part.attributes & 8) }),
    )
    .filter(Boolean)
    .join(" ");

/** The reply is on screen with the sentence marked. */
async function expectRevealed(ctx: LinkWorld, id: string, sentence = sentenceOf(id)) {
  await render(ctx);
  expect(highlighted(ctx)).toBe(sentence);
  // In the reply itself: the quote's own row in the sent message says the sentence too.
  const rows = (await snapshot(ctx)).split("\n").filter((row) => row.includes(sentence));
  expect(rows.filter((row) => !row.includes("❝"))).not.toEqual([]);
}

step("the earlier reply is shown with the sentence highlighted", (ctx: LinkWorld) =>
  expectRevealed(ctx, ctx.linked!),
);

step("the earlier reply is shown with {string}", async (ctx: LinkWorld, told: string) => {
  expect(statusText(ctx)).toBe(told);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Rewritten since.");
  expect(highlighted(ctx)).toBe("");
});

/** The quote as its chip in the sent message draws it. */
const chip = (ctx: LinkWorld) => `❝ ${ctx.linked!.replace("-", " ")} “${sentenceOf(ctx.linked!)}”`;

async function expectUnavailable(ctx: LinkWorld, told: string) {
  await render(ctx);
  expect(statusText(ctx)).toBe(told);
  expect(highlighted(ctx)).toBe("");
  // The quote is still readable, on its row and in full when opened.
  await chooseCommand(ctx, "Open a quote in the conversation…");
  await settle();
  expect(await snapshot(ctx)).toContain(`“${sentenceOf(ctx.linked!)}”`);
}

step("the quote is still readable and {string} is shown", async (ctx: LinkWorld, told: string) => {
  expect(await snapshot(ctx)).toContain(chip(ctx));
  await expectUnavailable(ctx, told);
});

step(
  "the user sent a message quoting a reply with the comment {string}",
  (ctx: LinkWorld, comment: string) => sendQuote(ctx, "Reply-3", comment),
);

step("the user opens the quote in the sent message", async (ctx: LinkWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain(chip(ctx));
  expect(screen).not.toContain("citation://");
  await chooseCommand(ctx, "Open a quote in the conversation…");
  await render(ctx);
});

step("the quoted text and {string} are shown", async (ctx: LinkWorld, comment: string) => {
  // In the opened quote itself, not only in the conversation.
  const shown = (select(ctx).detail ?? []).join("\n");
  expect(shown).toContain(`“${sentenceOf("Reply-3")}”`);
  expect(shown).toContain(comment);
  expect(await snapshot(ctx)).toContain(shown.split("\n")[0]!.trim());
});

step("the user can go to the quoted reply from there", async (ctx: LinkWorld) => {
  await pressKey(ctx, "Enter");
  await expectRevealed(ctx, "Reply-3");
});

// --- a reply older than what is loaded ------------------------------------------------------

const CITED = "Older-2";

step(
  "the user's message cites a sentence from a reply older than the loaded history",
  async (ctx: LinkWorld) => {
    ctx.page = { hasMore: true, loadingOlder: false };
    await sendQuote(ctx, CITED);
  },
);

const asked = (ctx: LinkWorld) => recorded(ctx, "loadOlderThreadTurns").length;
/** A wheel's worth of pages, the most the client asks for. */
const PAGES = 20;

/** The MC answers the page asked for: it loads, then these messages arrive above the rest. */
async function answerPage(
  ctx: LinkWorld,
  older: OrchestrationThread["messages"],
  page: { hasMore: boolean; error?: string } = { hasMore: true },
) {
  ctx.page = { hasMore: true, loadingOlder: true };
  await updateThread(ctx, () => ({}));
  ctx.page = { loadingOlder: false, ...page } as NonNullable<LinkWorld["page"]>;
  await updateThread(ctx, (detail) => ({ messages: [...older, ...detail.messages] }));
  await render(ctx);
}

const olderPage = (page: number) => [
  message(`Page-${page}`, "assistant", `Page ${page}`, -100 * page),
];
const citedPage = () =>
  Array.from({ length: 4 }, (_, at) =>
    message(`Older-${at}`, "assistant", bodyOf(`Older-${at}`), -5000 + at),
  );

step("the reply is a few pages back", (ctx: LinkWorld) => expect(ctx.page!.hasMore).toBe(true));
step("loading older history fails", (ctx: LinkWorld) => {
  ctx.olderFails = true;
});
step("the reply is further back than 20 pages", (ctx: LinkWorld) =>
  expect(ctx.page!.hasMore).toBe(true),
);
step("the thread has no older history", async (ctx: LinkWorld) => {
  ctx.page = { hasMore: false, loadingOlder: false };
  await updateThread(ctx, () => ({}));
});
step("the user follows another link while it loads", async (ctx: LinkWorld) => {
  await list(ctx, "t2", "Fix checkout");
  await reply(ctx, `Continue in [Old name](hal-c2://thread/${ENVIRONMENT_ID}/t2) now.`);
});

step("older history loads until the reply is shown, highlighted", async (ctx: LinkWorld) => {
  expect(asked(ctx)).toBe(1);
  await answerPage(ctx, olderPage(1));
  expect(asked(ctx)).toBe(2);
  await answerPage(ctx, olderPage(2));
  expect(asked(ctx)).toBe(3);
  await answerPage(ctx, citedPage());
  expect(asked(ctx)).toBe(3);
  await expectRevealed(ctx, CITED);
});

step("the cited response is shown as unavailable", async (ctx: LinkWorld) => {
  expect(asked(ctx)).toBe(0);
  await expectUnavailable(ctx, "Could not open the cited response");
});

step("loading stops and the cited response is shown as unavailable", async (ctx: LinkWorld) => {
  for (let page = 1; page <= PAGES; page += 1) {
    expect(asked(ctx)).toBe(page);
    await answerPage(ctx, olderPage(page));
  }
  expect(asked(ctx)).toBe(PAGES);
  await expectUnavailable(ctx, "Could not open the cited response");
});

step("loading stops and the citation does not take the user back", async (ctx: LinkWorld) => {
  expect(asked(ctx)).toBe(1);
  await clickText(ctx, "Fix checkout now");
  await render(ctx);
  expect(selectedThread(ctx)).toBe("t2");
  // The page asked for arrives, then the user comes back: nothing more is asked for or jumped to.
  ctx.host!.dispatch("thread.open", { key: threadKey("t1" as never) });
  await render(ctx);
  expect(selectedThread(ctx)).toBe("t1");
  await answerPage(ctx, olderPage(1));
  await answerPage(ctx, citedPage());
  expect(asked(ctx)).toBe(1);
  expect(highlighted(ctx)).toBe("");
  // Neither shown nor reported as missing: it was dropped when the user left.
  expect(statusText(ctx)).not.toContain("cited response");
});

// --- text an agent sent mid-turn ------------------------------------------------------------

const REPORT = "Progress so far.";
const FINDING = "The slow part is the tax query.";

step("the agent used {string} to send a progress report", async (ctx: LinkWorld, _tool: string) => {
  // What the MC makes of send_to_user: an assistant message in the middle of the turn,
  // which the settled turn folds away.
  await updateThread(ctx, (detail) => ({
    messages: [
      ...detail.messages,
      message("m-ask", "user", "Why is checkout slow?", 300),
      message("m-report", "assistant", `${REPORT}\n\n${FINDING}`, 301, {
        turnId: "turn-9" as never,
      }),
      message("m-done", "assistant", "Done.", 310, { turnId: "turn-9" as never }),
    ],
    activities: [command("act-tax", 305, "explain tax.sql", "turn-9")],
    latestTurn: latestTurn("turn-9", 300, 320, "m-done"),
  }));
  await render(ctx);
  expect(await snapshot(ctx)).not.toContain(FINDING);
});

async function choose(ctx: LinkWorld, label: string) {
  await settle();
  const index = select(ctx).options.findIndex((option) => option.label === label);
  expect(index, `no "${label}" in the picker`).toBeGreaterThanOrEqual(0);
  for (let i = 0; i < index; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle();
}

step("the user cites a sentence from that report in a message", async (ctx: LinkWorld) => {
  await chooseCommand(ctx, "Quote part of a reply in the prompt…");
  await choose(ctx, REPORT);
  await choose(ctx, FINDING);
  await typeText(ctx, "Fix that");
  await pressKey(ctx, "Enter");
  await render(ctx);
  const [sent] = recorded(ctx, "sendReply");
  await updateThread(ctx, (detail) => ({
    messages: [...detail.messages, message("m-quote", "user", sent![1] as string, 400)],
  }));
  await render(ctx);
});

step(
  "following the citation reveals the sentence in the original report",
  async (ctx: LinkWorld) => {
    await followQuote(ctx);
    await expectRevealed(ctx, "m-report", FINDING);
  },
);
