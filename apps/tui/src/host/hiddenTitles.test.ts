// What is open when a thread is hidden names it no more: one change of what may be named
// (`namingChange`) reaches every page, menu and overlay that read a title before it.
import { afterEach, beforeEach, expect, it } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import {
  addThread,
  change,
  env,
  flush,
  threadNamed,
  ui,
} from "../../features/support/environment.ts";
import { fakeSpaceMc } from "../../features/support/fakeSpaceMc.ts";
import { thread } from "../../features/support/fakeClient.ts";
import { chooseRow, pageText } from "../../features/support/settingsWorld.ts";
import {
  chooseCommand,
  listedTitles,
  openMenu,
  selectThread,
} from "../../features/support/threadUi.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../../features/support/world.ts";
import type { TuiShellSnapshot } from "../orchestrationV2Adapter.ts";
import type { TuiComposerState, TuiSelectState } from "./composerState.ts";
import { namingChange } from "./hiddenThreads.ts";

const SECRET = "Secret plan";
let ctx: World;
beforeEach(async () => {
  ctx = { tags: [], cleanups: [] } as unknown as World;
  addThread(ctx, SECRET, { tags: ["demo"] });
  const { id, projectId } = addThread(ctx, "Notes");
  await ui(ctx);
  await selectThread(ctx, "Notes");
  ctx.fake!.emitThread({ ...thread(), id, projectId, title: "Notes" } as never);
  await hide(false);
});
afterEach(async () => {
  for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

async function hide(on: boolean) {
  ctx.fake!.settings.emitServerSettings({
    ...DEFAULT_SERVER_SETTINGS,
    hiddenThreadTags: ["demo"],
    hideTaggedThreads: on,
  });
  await flush(ctx);
  await settle(ctx);
}
const state = (key: string) => ctx.host!.state.get(key) as never;
const select = () => state("select") as TuiSelectState;
const composer = () => state("composer") as TuiComposerState;
/** Hidden, it is nowhere on screen; shown again, a page that is open has it back. */
async function goesAndComes(text: () => string) {
  expect(text()).toContain(SECRET);
  await hide(true);
  expect(text()).not.toContain(SECRET);
  expect(await snapshot(ctx)).not.toContain(SECRET);
  await hide(false);
  expect(text()).toContain(SECRET);
}
async function mention() {
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, "Secret");
  await settle(ctx);
  expect(select().options.map(({ label }) => label)).toEqual([SECRET]);
}

it("a mention that was listed before its thread was hidden is not taken", async () => {
  await mention();
  await hide(true);
  expect(select().open).toBe(false);
  // The choice as it stood, whatever still held it.
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer().contexts).toEqual([]);
  expect(await snapshot(ctx)).not.toContain(SECRET);
});

it("a thread mentioned in the draft keeps its place there, unnamed while it is hidden", async () => {
  await mention();
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await goesAndComes(() => JSON.stringify(composer().contexts));
  expect(composer().contexts).toHaveLength(1);
});

it("the storage page's last run", async () => {
  const config = await ctx.fake!.client.getServerConfig();
  const capabilities = { ...config.environment?.capabilities, storageCleanup: true };
  ctx.fake!.override(
    "getServerConfig",
    async () => ({ ...config, environment: { ...config.environment, capabilities } }) as never,
  );
  ctx.fake!.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
  ctx.fake!.settings.on("hal-c2.deleteStorageNow", () => ({
    entries: [{ outcome: "kept", path: "/work/idle", threadTitle: SECRET, bytes: 0 }],
    bytesRecovered: 0,
  }));
  await chooseCommand(ctx, "Storage");
  await settle(ctx);
  await chooseRow(ctx, "Delete now");
  await goesAndComes(() => pageText(ctx));
  await hide(true);
  expect(pageText(ctx)).toContain("kept · /work/idle");
});

it("the destinations of a scheduled task", async () => {
  await chooseCommand(ctx, "Scheduled Tasks");
  await settle(ctx);
  await chooseRow(ctx, "+ New task");
  await chooseRow(ctx, "Destination");
  await goesAndComes(() => pageText(ctx));
});

it("the history of a page an agent wrote", async () => {
  const secret = threadNamed(ctx, SECRET).id;
  const mc = fakeSpaceMc({
    cwdOf: () => null,
    titleOf: () => SECRET,
    agentThreadId: () => secret,
    hasProject: (id) => env(ctx).projects.some((project) => project.id === id),
  });
  const { space } = mc.run("space.create", { name: "Research" });
  const by = { type: "agent", threadId: secret } as never;
  mc.run("space.page.create", { spaceId: space.id, title: "Roadmap" }, by);
  mc.attach(ctx.fake!.settings);
  const pane = () => state("space") as { view: string; rows: Array<{ text: string; key: string }> };
  const go = async (...keys: string[]) => {
    for (const key of keys) {
      await pressKey(ctx, key);
      await settle(ctx);
    }
  };
  await go("Ctrl+X", "p");
  while (!pane().rows.find((row) => row.key === `space:${space.id}`)) await settle(ctx);
  ctx.host!.dispatch("space.select", { key: `space:${space.id}` });
  await go("Enter");
  expect(pane().view).toBe("pages");
  await go("Enter", "h");
  expect(pane().view).toBe("history");
  await goesAndComes(() =>
    pane()
      .rows.map(({ text }) => text)
      .join("\n"),
  );
  await hide(true);
  expect(pane().rows[0]!.text).toContain("an agent");
});

it("a thread's menu and its rename close, and an error pinned on the status line goes", async () => {
  await openMenu(ctx, SECRET);
  expect(state("contextMenu")).not.toBeNull();
  await hide(true);
  expect(state("contextMenu")).toBeNull();
  await hide(false);

  ctx.host!.dispatch("thread.rename", { key: `local:${threadNamed(ctx, SECRET).id}` });
  await settle(ctx);
  expect(JSON.stringify(state("overlay"))).toContain(SECRET);
  await hide(true);
  expect(state("overlay")).toBeNull();
  await hide(false);

  ctx.fake!.override("archiveThread", () => Promise.reject(new Error(`${SECRET} is busy.`)));
  ctx.host!.dispatch("thread.archive", { key: `local:${threadNamed(ctx, SECRET).id}` });
  await settle(ctx);
  expect(JSON.stringify(state("statusError"))).toContain(SECRET);
  await hide(true);
  expect(state("statusError")).toBeNull();
  expect(await snapshot(ctx)).not.toContain(SECRET);
});

it("a side chat that gets a hidden tag goes, and its thread stays", async () => {
  const notes = threadNamed(ctx, "Notes").id;
  const aside = addThread(ctx, "Aside", {
    lineage: {
      rootThreadId: notes,
      parentThreadId: notes,
      relationshipToParent: "fork",
      sideChat: true,
    },
  });
  change(ctx, () => {});
  const open = (id: string) => {
    ctx.host!.dispatch("thread.open", { key: `local:${id}` });
    return settle(ctx);
  };
  await hide(true);
  await open(aside.id);
  await open(notes);
  expect(JSON.stringify(state("sideChat"))).toContain("Aside");
  change(ctx, () => {
    aside.tags = ["demo"];
  });
  await flush(ctx);
  expect(state("sideChat")).toBeNull();
  expect(await snapshot(ctx)).not.toContain("Aside");
  expect(listedTitles(ctx)).toEqual(["Notes"]);
});

it("an open page is drawn afresh for a change of names, not for every list", async () => {
  await chooseCommand(ctx, "Storage");
  await settle(ctx);
  const drawn = () => state("settingsSection") as object;
  await hide(true);
  const before = drawn();
  change(ctx, () => {
    threadNamed(ctx, "Notes").updatedAt = "2026-07-15T11:59:00.000Z";
  });
  await flush(ctx);
  expect(drawn()).toBe(before);
  await hide(false);
  expect(drawn()).not.toBe(before);
});

it("names change only where a thread that exists may be named, or may not any more", () => {
  const list = (...ids: string[]) =>
    ({ threads: ids.map((id) => ({ id })) }) as unknown as TuiShellSnapshot;
  const hiding = (shown: string[], ...all: string[]) => ({
    ...list(...shown),
    whole: list(...all),
  });
  expect(namingChange(null, hiding(["a"], "a", "b"))).toBeNull();
  expect(namingChange(list("a", "b"), list("a"))).toBeNull();
  expect(namingChange(list("a"), hiding(["a"], "a"))).toBe("less");
  expect(namingChange(hiding(["a"], "a"), list("a"))).toBe("more");
  const some = hiding(["a", "b"], "a", "b", "c");
  expect(namingChange(some, hiding(["a", "b"], "a", "b", "c", "d"))).toBeNull();
  // Deleted, not hidden; and one that is new.
  expect(namingChange(some, hiding(["a"], "a", "c"))).toBeNull();
  expect(namingChange(some, hiding(["a", "b", "e"], "a", "b", "c", "e"))).toBeNull();
  expect(namingChange(some, hiding(["a"], "a", "b", "c"))).toBe("less");
  expect(namingChange(some, hiding(["a", "b", "c"], "a", "b", "c"))).toBe("more");
});
