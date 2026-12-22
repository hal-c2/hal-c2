// plugins/plugin-contributions.feature, "A plugin's threads look like what they are" and
// "A plugin fills the shell's named places" (sidebar.sections): the marks, headers and sections
// an MC's plugins add around the threads (src/host/pluginParts.ts, Conversation and Sidebar).
// The fake MC is features/support/mcPluginWorld.ts.
import { expect } from "bun:test";

import { threadKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { shell, thread } from "../fakeClient.ts";
import { plugin, republish, type McPluginWorld, state } from "../mcPluginWorld.ts";
import { listedTitles, selectThread } from "../threadUi.ts";
import { boot, findObject, settle, snapshot } from "../world.ts";

const THREAD = { id: "t-review", title: "Security review" };

interface MarksWorld extends McPluginWorld {
  /** The threads the plugin started, as the shell lists them. */
  pluginThreads?: Array<Record<string, unknown>>;
}

const HEADER = "ui/ReviewHeader.qml";
const SECTION = "slots/Section.qml";

/** A header as a plugin writes it for the terminal: QtQuick types only, given the thread. */
const headerSource = `import QtQuick

Item {
    objectName: "reviewHeader"
    property var plugin
    property var thread
    flexDirection: "column"
    Text { objectName: "reviewHeaderText"; text: "Reviewing " + (thread ? thread.title : "") }
}
`;

const sectionSource = `import QtQuick

Item {
    objectName: "reviewSection"
    property var plugin
    flexDirection: "column"
    Text { text: "[code-review section]" }
}
`;

/** The plugin says how its "review" threads look, and the shell is up with one such thread. */
async function startThread(ctx: MarksWorld, id: string, listed: boolean): Promise<void> {
  const target = plugin(ctx, id);
  target.contributes = {
    ...target.contributes,
    threadKinds: [
      { kind: "review", label: "review", rowMark: "ui/ReviewMark.qml", header: HEADER },
    ],
  };
  state(ctx).files.set(HEADER, headerSource);
  (ctx.pluginThreads ??= []).push({
    id: THREAD.id,
    projectId: "p1",
    title: THREAD.title,
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
    plugin: { id, kind: "review", listed },
  });
  await showShell(ctx);
}

/** The shell is up, with the plugin's threads when it started any. */
async function showShell(ctx: MarksWorld): Promise<void> {
  if (!ctx.app) {
    await boot(ctx, { columns: 120 });
    ctx.fake!.connect();
  }
  if (ctx.pluginThreads) ctx.fake!.emitShell(shell(ctx.pluginThreads as never));
  await settle(ctx);
}

step(/^"([^"]+)" started a(?: listed)? "([^"]+)" thread$/, (ctx: MarksWorld, id: string) =>
  startThread(ctx, id, true),
);
step(/^"([^"]+)" started a "([^"]+)" thread that is not listed$/, (ctx: MarksWorld, id: string) =>
  startThread(ctx, id, false),
);

step("the thread list is shown", showShell);

step("the thread's row shows the mark {string} gives {string} threads", async (ctx: MarksWorld) => {
  expect(listedTitles(ctx)).toContain(THREAD.title);
  expect(await snapshot(ctx)).toContain("[review]");
});

step("the user opens that thread", async (ctx: MarksWorld) => {
  await selectThread(ctx, THREAD.title);
  await loadThread(ctx);
});

/** The thread's detail arrives from the MC: the conversation and the header appear together. */
async function loadThread(ctx: MarksWorld): Promise<void> {
  ctx.fake!.emitThread({ ...thread(), id: THREAD.id as never, title: THREAD.title });
  await settle(ctx);
}

step("the user selects that thread and its detail has not loaded", async (ctx: MarksWorld) => {
  await selectThread(ctx, THREAD.title);
  await settle(ctx);
});

step("no plugin header is shown over the placeholder", async (ctx: MarksWorld) => {
  expect(await snapshot(ctx)).toContain("Select a thread to view its conversation.");
  expect(() => findObject(ctx, "reviewHeader")).toThrow();
  expect(await snapshot(ctx)).not.toContain(`Reviewing ${THREAD.title}`);
});

step("the thread's detail loads", loadThread);

step("the plugin's header is shown above the conversation", async (ctx: MarksWorld) => {
  expect(findObject(ctx, "reviewHeader").get("visible")).toBe(true);
  expect(await snapshot(ctx)).toContain(`Reviewing ${THREAD.title}`);
  expect(await snapshot(ctx)).not.toContain("Select a thread to view its conversation.");
});

step(
  "the plugin's header for {string} threads is shown above the conversation",
  async (ctx: MarksWorld) => {
    const header = findObject(ctx, "reviewHeader");
    expect(header.get("visible")).toBe(true);
    const pane = (findObject(ctx, "conversationPane") as unknown as Located).renderable;
    const at = (header as unknown as Located).renderable;
    expect(at.y).toBeGreaterThanOrEqual(pane.y);
    expect(at.y).toBeLessThan(pane.y + pane.height);
  },
);

step("the header is given the thread it is shown for", async (ctx: MarksWorld) => {
  expect(String(findObject(ctx, "reviewHeaderText").get("text"))).toBe(`Reviewing ${THREAD.title}`);
  expect(await snapshot(ctx)).toContain(`Reviewing ${THREAD.title}`);
});

step("the thread is not in it", (ctx: MarksWorld) => {
  expect(listedTitles(ctx)).not.toContain(THREAD.title);
});

step("the thread is listed and opens as an ordinary thread", async (ctx: MarksWorld) => {
  await settle(ctx);
  expect(listedTitles(ctx)).toContain(THREAD.title);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("[review]");
  await selectThread(ctx, THREAD.title);
  await settle(ctx);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", key: threadKey(THREAD.id) });
  expect(await snapshot(ctx)).not.toContain("Reviewing");
});

step("{string} contributes to {string}", async (ctx: MarksWorld, id: string, slot: string) => {
  state(ctx).files.set(SECTION, sectionSource);
  const target = plugin(ctx, id);
  target.contributes = { ...target.contributes, slots: [{ slot, qml: SECTION }] };
  await republish(ctx);
});

step("the plugin's section is shown below the threads", async (ctx: MarksWorld) => {
  const lines = (await snapshot(ctx)).split("\n");
  const heading = lines.findIndex((line) => line.includes("Threads"));
  const section = lines.findIndex((line) => line.includes("[code-review section]"));
  expect(section, "the section is on screen").toBeGreaterThan(-1);
  expect(section).toBeGreaterThan(heading);
});

interface Located {
  readonly renderable: { readonly x: number; readonly y: number; readonly height: number };
}
