// plugins/plugin-contributions.feature, "Pages are tabs": the pages an MC's plugins add,
// as tabs beside the threads (src/host/pluginParts.ts, ShellWindow's tab bar). The fake MC
// is features/support/mcPluginWorld.ts; its page is `reviewsSource`, written for QtQuick.
import { expect } from "bun:test";
import type { QmlObject } from "opentui-qml";

import type { TuiPluginTabsState } from "../../../src/host/pluginParts.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { shell } from "../fakeClient.ts";
import {
  addPage,
  fakePlugin,
  plugin,
  REVIEWS_PAGE,
  reviewsSource,
  state,
  type FakePlugin,
  type McPluginWorld,
} from "../mcPluginWorld.ts";
import { mc } from "../settingsWorld.ts";
import { boot, findObject, pressKey, settle, snapshot, useClient } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

const PLUGIN = "code-review";
const SECOND = { id: "work", label: "Work" };
/** What the second environment's own page says it is, whatever version its MC reports. */
const SECONDS_OWN = "of-its-own";
/** A machine that joins this one's cluster while the shell is up. */
const JOINED = { id: "env-studio", label: "Studio" };

interface PartsWorld extends McPluginWorld {
  /** The page built for a tab, by tab key, to see it is kept. */
  builtPages?: Map<string, QmlObject>;
}

const tabsState = (ctx: PartsWorld) => ctx.host!.state.get("pluginTabs") as TuiPluginTabsState;

/** The tab titles the bar shows, "Threads" first. */
const tabTitles = (ctx: PartsWorld) => ["Threads", ...tabsState(ctx).tabs.map((tab) => tab.title)];

const selectedTitle = (ctx: PartsWorld) =>
  tabsState(ctx).tabs.find((tab) => tab.key === tabsState(ctx).selected)?.title ?? "Threads";

/** Every object named `objectName`, depth first. */
function objectsNamed(ctx: PartsWorld, objectName: string): QmlObject[] {
  const found: QmlObject[] = [];
  const queue: QmlObject[] = [ctx.app!.root];
  while (queue.length > 0) {
    const object = queue.shift()!;
    if (object.isDestroyed) continue;
    if (object.get("objectName") === objectName) found.push(object);
    queue.push(...object.children);
  }
  return found;
}

/** The plugin page shown now (the one built under `pluginPages` that is visible). */
function shownPage(ctx: PartsWorld): QmlObject {
  const shown = objectsNamed(ctx, "reviewsPage").filter((page) => page.get("visible") === true);
  expect(shown.length, "one plugin page is shown").toBe(1);
  return shown[0]!;
}

/** The scenario's plugin adds its page (before the shell is up, or published after). */
async function withReviewsPage(ctx: PartsWorld): Promise<void> {
  const target = plugin(ctx, PLUGIN);
  if (target.contributes?.pages) return;
  addPage(target, "Reviews");
  if (ctx.app) {
    mc(ctx).emitPlugins("");
    await settle(ctx);
  }
}

/** A second machine joins the cluster; it runs `code-review` at `version`. */
function linkSecond(ctx: PartsWorld, version: string): FakePlugin {
  const current = state(ctx);
  // The plugin is the same one: it adds its page on both.
  addPage(plugin(ctx, PLUGIN), "Reviews");
  const second = fakePlugin(PLUGIN, { version, revision: `r-${version}` });
  addPage(second, "Reviews");
  current.environments.push({ ...SECOND, online: true, list: [second] });
  (ctx.fake ?? useClient(ctx)).cluster.members.push({
    ...SECOND,
    addresses: ["work:47730"],
    connected: true,
  });
  return second;
}

async function showShell(ctx: PartsWorld): Promise<string> {
  await withReviewsPage(ctx);
  if (!ctx.app) {
    await boot(ctx, { columns: 120 });
    ctx.fake!.connect();
  }
  return settle(ctx);
}

/**
 * A page the terminal draws itself, not as a plugin tab (`sections/*.ts`): the palette opens
 * it, and a scenario that names its tab opens it that way. Returns true when it did.
 */
export const ownPages = new Map<string, (ctx: PartsWorld) => Promise<boolean>>();

/** Click a tab in the bar, as the user does. */
async function clickTab(ctx: PartsWorld, title: string): Promise<void> {
  if (await ownPages.get(title)?.(ctx)) return;
  await showShell(ctx);
  await clickShownTab(ctx, title);
}

/** Click a tab of the shell as it is (no page added to this machine first). */
async function clickShownTab(ctx: PartsWorld, title: string): Promise<void> {
  const target =
    title === "Threads"
      ? findObject(ctx, "pluginTabThreads")
      : objectsNamed(ctx, "pluginTab").find((tab) => String(tab.get("text")).trim() === title);
  if (!target) throw new Error(`no "${title}" tab in ${JSON.stringify(tabTitles(ctx))}`);
  const { x, y } = (target as unknown as { renderable: { x: number; y: number } }).renderable;
  await ctx.app!.click(x, y);
  await settle(ctx);
  expect(selectedTitle(ctx)).toBe(title);
  const selected = tabsState(ctx).tabs.find((tab) => tab.key === tabsState(ctx).selected);
  if (selected && !selected.error) remember(ctx);
}

/** Note the page the selected tab shows, to see later that it is the same one. */
function remember(ctx: PartsWorld): void {
  (ctx.builtPages ??= new Map()).set(tabsState(ctx).selected, shownPage(ctx));
}

/** The tab of `environment`'s version of the Reviews page (versions side by side). */
async function selectTabOf(ctx: PartsWorld, environment: string): Promise<void> {
  await showShell(ctx);
  const tab = tabsState(ctx).tabs.find(
    (known) => known.environments.length === 1 && known.environments[0] === environment,
  );
  if (!tab) throw new Error(`no tab of ${environment} only in ${JSON.stringify(tabsState(ctx))}`);
  await clickTab(ctx, tab.title);
}

const threadsShown = (ctx: PartsWorld) => {
  expect(tabsState(ctx).selected).toBe("");
  expect(findObject(ctx, "body").get("visible")).toBe(true);
  expect(findObject(ctx, "pluginPages").get("visible")).toBe(false);
};

// --- The tabs ---------------------------------------------------------------------------------

step("{string} adds the page {string}", (ctx: PartsWorld, id: string, title: string) => {
  addPage(plugin(ctx, id), title);
});

step("no running plugin adds a page", (ctx: PartsWorld) => {
  expect(state(ctx).list.every((known) => !known.contributes?.pages)).toBe(true);
});

step("the shell is shown", async (ctx: PartsWorld) => {
  if (!ctx.app) {
    await boot(ctx, { columns: 120 });
    ctx.fake!.connect();
  }
  await settle(ctx);
});

step(
  "the shell has the tabs {string} and {string}",
  async (ctx: PartsWorld, a: string, b: string) => {
    expect(tabTitles(ctx)).toEqual([a, b]);
    expect(findObject(ctx, "pluginTabBar").get("visible")).toBe(true);
    expect(await snapshot(ctx)).toMatch(new RegExp(`${a}\\s+${b}`));
  },
);

// '"Threads" is selected' is threads.steps.ts's "{string} is selected", which knows the tabs.

step("the shell shows the threads with no tabs", (ctx: PartsWorld) => {
  expect(tabsState(ctx).tabs).toEqual([]);
  expect(findObject(ctx, "pluginTabBar").get("visible")).toBe(false);
  threadsShown(ctx);
});

// --- Switching --------------------------------------------------------------------------------

step("the user is reading the thread {string}", async (ctx: PartsWorld, title: string) => {
  await showShell(ctx);
  ctx.fake!.emitShell(
    shell([
      {
        id: "t-auth",
        projectId: "p1",
        title,
        updatedAt: "2026-07-13T00:00:00.000Z",
        session: { status: "idle" },
        latestTurn: null,
      },
    ] as never),
  );
  ctx.host!.dispatch("thread.open", { key: threadKey("t-auth") });
  await settle(ctx);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", threadId: "t-auth" });
});

step(/^the user (?:then )?switches (?:back )?to the "([^"]+)" tab$/, clickTab);
step(/^(?:and )?then switches back to the "([^"]+)" tab$/, clickTab);

step(
  "the thread {string} is shown where the user left it",
  async (ctx: PartsWorld, title: string) => {
    threadsShown(ctx);
    expect(ctx.host!.state.get("page")).toMatchObject({
      kind: "thread",
      threadId: "t-auth",
      title,
    });
    expect(ctx.host!.state.get("mode")).toBe("compose");
  },
);

step(
  "the user filtered the {string} page to failed reviews",
  async (ctx: PartsWorld, title: string) => {
    await clickTab(ctx, title);
    shownPage(ctx).set("filter", "failed");
    await settle(ctx);
    expect(await snapshot(ctx)).toContain("Only failed reviews");
  },
);

step(
  "the user switches to {string} and back to {string}",
  async (ctx: PartsWorld, threads: string, page: string) => {
    await clickTab(ctx, threads);
    threadsShown(ctx);
    const kept = ctx.builtPages?.get(tabsState(ctx).tabs[0]!.key);
    await clickTab(ctx, page);
    expect(shownPage(ctx)).toBe(kept!);
  },
);

step(
  "the {string} page still shows only failed reviews",
  async (ctx: PartsWorld, title: string) => {
    expect(selectedTitle(ctx)).toBe(title);
    expect(shownPage(ctx).get("filter")).toBe("failed");
    expect(await snapshot(ctx)).toContain("Only failed reviews");
  },
);

step(/^the user is on the "([^"]+)" (?:page|tab)$/, clickTab);

step("the user opens the thread of a review", async (ctx: PartsWorld) => {
  shownPage(ctx).call("open", "t1");
  await settle(ctx);
});

step("the {string} tab is selected with that thread open", (ctx: PartsWorld, title: string) => {
  expect(title).toBe("Threads");
  threadsShown(ctx);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", threadId: "t1" });
});

// --- The palette and the keys -----------------------------------------------------------------

step(
  "the user searches the command palette for {string}",
  async (ctx: PartsWorld, title: string) => {
    await showShell(ctx);
    ctx.paletteSearch = title;
  },
);

step("opening the result switches to the {string} tab", async (ctx: PartsWorld, title: string) => {
  await runPaletteCommand(ctx, ctx.paletteSearch!);
  expect(selectedTitle(ctx)).toBe(title);
  expect(shownPage(ctx).get("visible")).toBe(true);
});

step("the {string} tab is selected", async (ctx: PartsWorld, title: string) => {
  // Given: select it; Then: it is.
  if (ctx.stepType === "Context") {
    await showShell(ctx);
    if (title !== "Threads") await clickTab(ctx, title);
  }
  expect(selectedTitle(ctx)).toBe(title);
});

step(
  /^the user presses the keybinding for the (next|previous) tab$/,
  async (ctx: PartsWorld, which: string) => {
    await pressKey(ctx, which === "next" ? "Ctrl+PageDown" : "Ctrl+PageUp");
    await settle(ctx);
  },
);

// --- Going away -------------------------------------------------------------------------------

step(/^the "([^"]+)" tab is gone$/, (ctx: PartsWorld, title: string) => {
  expect(tabTitles(ctx)).not.toContain(title);
});

step("the threads are shown", (ctx: PartsWorld) => {
  threadsShown(ctx);
});

// --- Environments and versions ----------------------------------------------------------------

step("a second environment also runs {string}", (ctx: PartsWorld, id: string) => {
  expect(id).toBe(PLUGIN);
  linkSecond(ctx, plugin(ctx, PLUGIN).version);
});

step("a second environment runs another version of {string}", (ctx: PartsWorld, id: string) => {
  expect(id).toBe(PLUGIN);
  linkSecond(ctx, "2.0.0");
});

step(
  "a second environment reports the version of {string} the first one runs, with a {string} page of its own",
  (ctx: PartsWorld, id: string, title: string) => {
    expect([id, title]).toEqual([PLUGIN, "Reviews"]);
    const first = plugin(ctx, id);
    const second = linkSecond(ctx, first.version);
    first.revision = second.revision!;
    state(ctx).files.set(`${SECOND.id}:${REVIEWS_PAGE}`, reviewsSource(SECONDS_OWN));
  },
);

step("each tab shows the page its own environment served", async (ctx: PartsWorld) => {
  for (const [environment, served] of [
    ["local", plugin(ctx, PLUGIN).version],
    [SECOND.id, SECONDS_OWN],
  ] as const) {
    await selectTabOf(ctx, environment);
    expect(objectText(shownPage(ctx), "reviewsVersion")).toBe(`Reviews v${served}`);
    expect(await snapshot(ctx)).toContain(`Reviews v${served}`);
  }
});

step(
  "the second environment's page is refused when it asks the first environment for something",
  async (ctx: PartsWorld) => {
    await selectTabOf(ctx, SECOND.id);
    const page = shownPage(ctx);
    page.call("ask", "local");
    await settle(ctx);
    expect(page.get("answer")).toMatch(/^error: .* on local cannot be reached: /);
    // It still works with its own.
    page.call("ask", SECOND.id);
    await settle(ctx);
    expect(page.get("answer")).toBe(SECOND.id);
  },
);

step(/^there is one "([^"]+)" tab$/, (ctx: PartsWorld, title: string) => {
  expect(tabTitles(ctx)).toEqual(["Threads", title]);
  expect(tabsState(ctx).tabs[0]!.environments).toEqual(["local", SECOND.id]);
});

step("the page can tell each environment's data apart", async (ctx: PartsWorld) => {
  await clickTab(ctx, "Reviews");
  const page = shownPage(ctx);
  expect(String(page.get("objectName"))).toBe("reviewsPage");
  expect(await snapshot(ctx)).toContain(`local,${SECOND.id}`);
  const answers: string[] = [];
  for (const environment of ["local", SECOND.id]) {
    page.call("ask", environment);
    await settle(ctx);
    answers.push(String(page.get("answer")));
  }
  expect(answers).toEqual(["local", SECOND.id]);
});

step(
  /^there is a "([^"]+)" tab for each environment, named after it$/,
  (ctx: PartsWorld, title: string) => {
    expect(tabTitles(ctx)).toEqual([
      "Threads",
      `${title} · This machine`,
      `${title} · ${SECOND.label}`,
    ]);
  },
);

step("each tab's page runs on its own environment only", async (ctx: PartsWorld) => {
  for (const [environment, version] of [
    ["local", plugin(ctx, PLUGIN).version],
    [SECOND.id, "2.0.0"],
  ] as const) {
    await selectTabOf(ctx, environment);
    const page = shownPage(ctx);
    expect(objectText(page, "reviewsEnvironments")).toBe(environment);
    expect(objectText(page, "reviewsVersion")).toBe(`Reviews v${version}`);
    page.call("ask", undefined);
    await settle(ctx);
    expect(page.get("answer")).toBe(environment);
  }
});

/** A Text inside a page, by name. */
function objectText(page: QmlObject, objectName: string): string {
  const queue = [page];
  while (queue.length > 0) {
    const object = queue.shift()!;
    if (object.get("objectName") === objectName) return String(object.get("text"));
    queue.push(...object.children);
  }
  throw new Error(`the page has no "${objectName}"`);
}

step(
  /^the user is on the "([^"]+)" tab of the second environment$/,
  async (ctx: PartsWorld, _title: string) => {
    await selectTabOf(ctx, SECOND.id);
  },
);

step("{string} stops on the first environment", async (ctx: PartsWorld, id: string) => {
  plugin(ctx, id).status = "stopped";
  mc(ctx).emitPlugins("");
  await settle(ctx);
});

step("the user is still on the same page", (ctx: PartsWorld) => {
  const [key, kept] = [...ctx.builtPages!.entries()].at(-1)!;
  expect(tabsState(ctx).selected).toBe(key);
  expect(shownPage(ctx)).toBe(kept);
});

step("the second environment updates {string}", async (ctx: PartsWorld, id: string) => {
  const second = state(ctx).environments.find((known) => known.id === SECOND.id)!;
  Object.assign(
    second.list.find((known) => known.id === id)!,
    {
      version: "2.1.0",
      revision: "r-2.1.0",
    },
  );
  mc(ctx).emitPlugins(SECOND.id);
  await settle(ctx);
});

step(
  /^the user is on the "([^"]+)" tab of the version the second environment runs$/,
  (ctx: PartsWorld, title: string) => {
    const selected = tabsState(ctx).tabs.find((tab) => tab.key === tabsState(ctx).selected);
    expect(selected?.key).toBe(`${PLUGIN}/${title.toLowerCase()}@2.1.0`);
    expect(selected?.environments).toEqual([SECOND.id]);
    expect(objectText(shownPage(ctx), "reviewsVersion")).toBe("Reviews v2.1.0");
  },
);

// --- Failures ---------------------------------------------------------------------------------

step(
  "the {string} page of {string} fails to load",
  (ctx: PartsWorld, _title: string, _id: string) => {
    // A type the terminal does not have: building the page fails as a Ljós part would.
    state(ctx).files.set("ui/ReviewsPage.qml", "import QtQuick\n\nItem {\n    NoSuchCard {}\n}\n");
  },
);

step("the tab shows that {string} failed with its message", async (ctx: PartsWorld, id: string) => {
  const selected = tabsState(ctx).tabs.find((tab) => tab.key === tabsState(ctx).selected)!;
  expect(selected.error).toMatch(new RegExp(`^${id} failed: .*NoSuchCard`));
  expect(findObject(ctx, "pluginPageProblem").get("visible")).toBe(true);
  expect(await snapshot(ctx)).toContain(`${id} failed:`);
});

step("the other tabs keep working", async (ctx: PartsWorld) => {
  await clickTab(ctx, "Threads");
  threadsShown(ctx);
  expect(await snapshot(ctx)).toContain("Thread one");
});

step(
  "a second environment runs a version of {string} whose {string} page could not be fetched",
  (ctx: PartsWorld, id: string, _title: string) => {
    expect(id).toBe(PLUGIN);
    linkSecond(ctx, "2.0.0");
    state(ctx).unfetchable.add(SECOND.id);
  },
);

step(
  "the second environment goes offline and comes back with the page",
  async (ctx: PartsWorld) => {
    await showShell(ctx);
    const tab = tabsState(ctx).tabs.find((known) => known.environments.join() === SECOND.id)!;
    expect(tab.error).toContain("could not be fetched");
    const second = state(ctx).environments.find((known) => known.id === SECOND.id)!;
    second.online = false;
    state(ctx).unfetchable.delete(SECOND.id);
    second.online = true;
    mc(ctx).emitPlugins(SECOND.id);
    await settle(ctx);
  },
);

step(
  /^the "([^"]+)" tab of the second environment shows its page$/,
  async (ctx: PartsWorld, _title: string) => {
    await selectTabOf(ctx, SECOND.id);
    expect(objectText(shownPage(ctx), "reviewsVersion")).toBe("Reviews v2.0.0");
  },
);

declare module "../world.ts" {
  interface World {
    /** What the user typed into the palette (plugin-contributions.feature). */
    paletteSearch?: string;
  }
}

// --- Machines that come and go ----------------------------------------------------------------

step(
  "a machine whose {string} adds the page {string} joins the cluster",
  async (ctx: PartsWorld, id: string, title: string) => {
    if (!ctx.app) {
      await boot(ctx, { columns: 120 });
      ctx.fake!.connect();
      await settle(ctx);
    }
    const joined = fakePlugin(id, { version: plugin(ctx, id).version, revision: "r-studio" });
    addPage(joined, title);
    state(ctx).environments.push({ ...JOINED, online: true, list: [joined] });
    const { cluster } = ctx.fake!;
    cluster.members = [
      ...cluster.members,
      { ...JOINED, addresses: ["studio:47730"], connected: true },
    ];
    ctx.fake!.emitCluster();
    await settle(ctx);
  },
);

step(
  /^the user is on the "([^"]+)" tab of that machine$/,
  async (ctx: PartsWorld, title: string) => {
    expect(tabsState(ctx).tabs.find((tab) => tab.title === title)?.environments).toEqual([
      JOINED.id,
    ]);
    await clickShownTab(ctx, title);
  },
);

step("that machine leaves the cluster", async (ctx: PartsWorld) => {
  const { cluster } = ctx.fake!;
  cluster.members = cluster.members.filter((member) => member.id !== JOINED.id);
  const world = state(ctx);
  world.environments = world.environments.filter((known) => known.id !== JOINED.id);
  ctx.fake!.emitCluster();
  await settle(ctx);
});

// --- Calls, topics and new versions -----------------------------------------------------------

/** The followers of the Reviews topic on this machine's MC (the "" environment). */
const reviewsTopic = (ctx: PartsWorld) =>
  mc(ctx)
    .topicWatchers()
    .filter((key) => key === `/${PLUGIN}/reviews`);

step(/^the "([^"]+)" page is shown$/, clickTab);

step("the page asks {string} for its reviews", async (ctx: PartsWorld, id: string) => {
  expect(id).toBe(PLUGIN);
  shownPage(ctx).call("ask", undefined);
  await settle(ctx);
});

step("the answer comes from the MC that runs {string}", (ctx: PartsWorld, id: string) => {
  expect(id).toBe(PLUGIN);
  // The fake MC answers with the environment that ran the call; this machine is "local".
  expect(shownPage(ctx).get("answer")).toBe("local");
});

step(/^the "([^"]+)" page watches the "([^"]+)" topic$/, async (ctx: PartsWorld, title: string) => {
  await clickTab(ctx, title);
  expect(reviewsTopic(ctx)).toHaveLength(1);
});

step("{string} publishes a new list of reviews", async (ctx: PartsWorld, id: string) => {
  expect(id).toBe(PLUGIN);
  mc(ctx).emitPluginTopic("", id, "reviews", ["r1", "r2"]);
  await settle(ctx);
});

step("the page shows the new list without reloading", async (ctx: PartsWorld) => {
  const page = shownPage(ctx);
  expect(page).toBe(ctx.builtPages!.get(tabsState(ctx).selected)!);
  expect(objectText(page, "reviewsList")).toBe("Reviews: r1,r2");
  expect(await snapshot(ctx)).toContain("Reviews: r1,r2");
});

step("another part of {string} watches the {string} topic", async (ctx: PartsWorld) => {
  mc(ctx).emitPluginTopic("", PLUGIN, "reviews", ["r1"]);
  shownPage(ctx).call("watchAgain");
  await settle(ctx);
});

step("the other part is given the last list at once", (ctx: PartsWorld) => {
  expect(shownPage(ctx).get("other")).toEqual(["r1"]);
});

step("the MC sends the {string} topic to the client once", (ctx: PartsWorld, topic: string) => {
  expect(topic).toBe("reviews");
  expect(reviewsTopic(ctx)).toHaveLength(1);
});

const NEW_VERSION = "2.0.0";

step("the MC runs a new version of {string}", async (ctx: PartsWorld, id: string) => {
  Object.assign(plugin(ctx, id), { version: NEW_VERSION, revision: `r-${NEW_VERSION}` });
  mc(ctx).emitPlugins("");
  await settle(ctx);
});

step("the page is loaded again from the new version", async (ctx: PartsWorld) => {
  const [, kept] = [...ctx.builtPages!.entries()].at(-1)!;
  const page = shownPage(ctx);
  expect(page).not.toBe(kept);
  expect(kept.isDestroyed).toBe(true);
  expect(objectText(page, "reviewsVersion")).toBe(`Reviews v${NEW_VERSION}`);
  expect(await snapshot(ctx)).toContain(`Reviews v${NEW_VERSION}`);
});

step("only the new version's UI parts are kept", (ctx: PartsWorld) => {
  expect(tabsState(ctx).tabs.map((tab) => tab.key)).toEqual([`${PLUGIN}/reviews@${NEW_VERSION}`]);
  expect(objectsNamed(ctx, "reviewsPage")).toHaveLength(1);
  // The old page let go of its topic; the new one follows it.
  expect(reviewsTopic(ctx)).toHaveLength(1);
});
