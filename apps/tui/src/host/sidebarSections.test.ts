// A plugin's sidebar sections and the footer take rows below the thread list; the host windows
// the list to what is left, so the selected thread is never in rows that are clipped.
import { afterEach, describe, expect, it } from "bun:test";

import { shell } from "../../features/support/fakeClient.ts";
import {
  plugin,
  republish,
  serveMcPlugins,
  type McPluginWorld,
} from "../../features/support/mcPluginWorld.ts";
import { sidebar, threadRows } from "../../features/support/threadUi.ts";
import { boot, findObject, pressKey, settle, snapshot } from "../../features/support/world.ts";

const SECTION = "slots/Section.qml";
const HEIGHT = 5;

const sectionSource = `import QtQuick

Item {
    property var plugin
    flexDirection: "column"
${Array.from({ length: HEIGHT }, (_, i) => `    Text { text: "[section line ${i + 1}]" }`).join("\n")}
}
`;

const threads = Array.from({ length: 30 }, (_, i) => ({
  id: `t${i}`,
  projectId: "p1",
  title: `Thread ${String(i).padStart(2, "0")}`,
  updatedAt: `2026-07-13T00:${String(59 - i).padStart(2, "0")}:00.000Z`,
  session: { status: "idle" },
  latestTurn: null,
}));

const worlds: McPluginWorld[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

describe("sidebar sections and the thread list", () => {
  it("keeps the selected last thread in the rows that stay visible", async () => {
    const ctx = { tags: [], cleanups: [] } as unknown as McPluginWorld;
    worlds.push(ctx);
    serveMcPlugins(ctx, ["code-review"]);
    const target = plugin(ctx, "code-review");
    target.contributes = { slots: [{ slot: "sidebar.sections", qml: SECTION }] };
    (ctx.mcPlugin!.files as Map<string, string>).set(SECTION, sectionSource);
    await boot(ctx, { columns: 120, rows: 30 });
    ctx.fake!.connect();
    ctx.fake!.emitShell(shell(threads as never));
    await settle(ctx);
    await republish(ctx);
    expect(await snapshot(ctx)).toContain("[section line 1]");

    ctx.host!.Shell.dispatch("sidebar.list.focus", {});
    const last = threadRows(ctx).at(-1)!;
    for (
      let i = 0;
      i < 80 && !sidebar(ctx).rows.find((row) => row.selected && row.key === last.key);
      i += 1
    ) {
      await pressKey(ctx, "Down");
    }
    await settle(ctx);

    expect(sidebar(ctx).rows.find((row) => row.selected)?.key).toBe(last.key);
    expect(await snapshot(ctx)).toContain(last.thread.title);
    // The list ends above the section: every drawn line is one the host windowed in.
    const list = findObject(ctx, "sidebarList") as unknown as { renderable: { height: number } };
    expect(list.renderable.height).toBe(sidebar(ctx).listRows);
  });
});
