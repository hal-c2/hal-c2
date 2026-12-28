// The file viewer as links lead to it, its path, its images and the editor it hands files to
// (features/files/file-viewer-and-editing.feature, file-explorer.feature).
import { expect } from "bun:test";
import * as NodeFS from "node:fs";
import { DEFAULT_SERVER_SETTINGS, EDITORS } from "@hal-c2/contracts";

import type { TuiFilesState } from "../../../src/host/filesState.ts";
import { memoryPreferredEditor } from "../../../src/host/preferredEditorSetting.ts";
import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { clickText } from "../threadWorld.ts";
import { addItem, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { chooseCommand } from "../threadUi.ts";
import {
  advance,
  findObject,
  geometry,
  pressKey,
  resize,
  settle,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { PNG } from "./appearance.steps.ts";
import { browse, ensureOpen, openFile, openOnWorkspace, selectRow } from "./files.steps.ts";
import type { FilesWorld } from "./files.steps.ts";
import { beforeBoot, mcCalls, status } from "./files-viewer.steps.ts";

type PanelWorld = FilesWorld & TurnWorld;

const SHOP = "/home/sam/shop";
const files = (ctx: World) => ctx.host!.state.get("files") as TuiFilesState;
const viewer = (ctx: World) => files(ctx).viewer!;
const labelled = (label: string) => EDITORS.find((editor) => editor.label === label)!;

// --- Links ---------------------------------------------------------------------------------

/** Every file a link in these scenarios can lead to, by where it is. */
const LINKED: Record<string, string> = {
  "docs/b.md": "the project's own b",
  "/home/sam/other/notes.md": "notes beside the project",
  "/home/sam/notes/todo.txt": "buy milk",
};

step("a thread in {string} at {string}", (ctx: PanelWorld, name: string, root: string) => {
  ctx.files = { ...LINKED };
  return openOnWorkspace(ctx, root, name);
});

step("the agent linked {string}", async (ctx: PanelWorld, link: string) => {
  ctx.files ??= { ...LINKED };
  await ensureOpen(ctx);
  ctx.thread = baseThread();
  ctx.fake!.emitThread(ctx.thread);
  await turns(ctx);
  await startRun(ctx, 5);
  const text = `It is in [the file](${link}).`;
  await addItem(ctx, "assistant_message", { id: "cite", text, streaming: false });
  await settle(ctx);
});

/** `path` is in the viewer with its text, and both editors save it where it is. */
async function expectEditable(ctx: PanelWorld, path: string, project: string) {
  const text = LINKED[path]!;
  expect(files(ctx).project).toBe(project);
  expect(viewer(ctx)).toMatchObject({ path, status: "ready", readOnly: null });
  expect(await snapshot(ctx)).toContain(text);
  ctx.fake!.override("writeFile", async (_cwd, at, contents) => {
    ctx.files![at] = contents;
  });

  await pressKey(ctx, "i");
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("fileEdit");
  await typeText(ctx, "mine, ");
  await advance(ctx, 500);
  await pressKey(ctx, "escape");
  await settle(ctx);
  expect(status(ctx)).toEqual({ kind: "success", text: `Saved ${path}.` });

  ctx.runEditor = async (_command, file) => {
    const copy = file.replace(/:\d+$/, "");
    NodeFS.writeFileSync(copy, `${NodeFS.readFileSync(copy, "utf8")}, theirs`);
  };
  await pressKey(ctx, "e");
  await settle(ctx);
  expect(status(ctx)).toEqual({ kind: "success", text: `Saved ${path}.` });

  const written = ctx.fake!.calls.filter((call) => call.method === "writeFile");
  expect(written.map((call) => call.args)).toEqual([
    [SHOP, path, `mine, ${text}`],
    [SHOP, path, `mine, ${text}, theirs`],
  ]);
}

step("{string} opens as a host file", (ctx: PanelWorld, path: string) =>
  expectEditable(ctx, path, ""),
);

step("{string} opens as a project file", (ctx: PanelWorld, path: string) =>
  expectEditable(ctx, path, "shop"),
);

step(
  "the thread's MC runs as the user {string} with the home {string}",
  async (ctx: PanelWorld, _user: string, home: string) => {
    // This client's own home is another one, which the file must not come from.
    ctx.hostOptions = { ...ctx.hostOptions, homeDir: "/home/client" };
    ctx.files = { ...LINKED };
    await ensureOpen(ctx);
    ctx.fake!.override("readFile", async (_cwd, path) => {
      const whole = path.replace(/^~/, home);
      const contents = ctx.files![whole];
      return contents === undefined ? null : { contents, truncated: false, path: whole };
    });
  },
);

step("{string} opens in the file panel", (ctx: PanelWorld, path: string) =>
  expectEditable(ctx, path, ""),
);

step("the home is the thread's MC's, not the client machine's", (ctx: PanelWorld) => {
  const asked = ctx.fake!.calls.filter((call) => call.method === "readFile");
  // As the agent wrote it, then by the full path that MC answered with.
  expect(asked[0]!.args).toEqual([SHOP, "~/notes/todo.txt"]);
  expect(new Set(asked.slice(1).map((call) => call.args[1]))).toEqual(
    new Set(["/home/sam/notes/todo.txt"]),
  );
});

// The agent's document names its neighbour, which is looked for beside the document.
step(
  "a document links to {string}, which does not exist in the project",
  async (ctx: PanelWorld, link: string) => {
    ctx.files = {
      "docs/setup.md": `Look in [the file](${link}) for the list.\n`,
      "README.md": "# shop\n",
    };
    await openFile(ctx, "docs/setup.md");
    expect(await snapshot(ctx)).toContain("Look in the file for the list.");
  },
);

step("the preview says the file could not be read", async (ctx: PanelWorld) => {
  expect(viewer(ctx)).toMatchObject({ path: "docs/devices.md", status: "error" });
  expect(await snapshot(ctx)).toContain("failed to read file: ");
});

step(
  "it shows the path that was tried and the workspace folder it was looked up in",
  async (ctx: PanelWorld) => {
    const { message } = viewer(ctx);
    expect(message).toContain(`there is no ${SHOP}/docs/devices.md here`);
    expect(message).toContain(`(looked up in ${SHOP})`);
    // Wide enough for the message on one line, beside the thread list.
    await resize(ctx, 160, 40);
    expect(await snapshot(ctx)).toContain(message);
  },
);

step("it does not show the platform's raw error", async (ctx: PanelWorld) => {
  // The MC's own failure, for a file that is there and that its platform would not open.
  ctx.readErrors = { "docs/devices.md": "Failed to read docs/devices.md: eacces" };
  await pressKey(ctx, "Esc");
  await openFile(ctx, "docs/setup.md");
  await clickText(ctx, "the file");
  await settle(ctx);
  expect(viewer(ctx).message).toBe(`failed to read file: docs/devices.md (looked up in ${SHOP}).`);
  expect(await snapshot(ctx)).not.toContain("eacces");
});

// --- The path, and the tree -------------------------------------------------------------------

step("the files panel shows {string} in the project", async (ctx: PanelWorld, path: string) => {
  ctx.files = { [path]: "export {};\n", "README.md": "# shop\n" };
  await openFile(ctx, path);
  expect(await snapshot(ctx)).toContain(`shop · ${path}`);
});

step("the user chooses the project in its path", async (ctx: PanelWorld) => {
  await snapshot(ctx);
  const crumb = findObject(ctx, "fileViewerProject");
  const { x, y } = (crumb as unknown as { renderable: { x: number; y: number } }).renderable;
  expect(geometry(crumb).visible).toBe(true);
  await ctx.app!.click(x + 1, y);
  await settle(ctx);
});

step("the file explorer is shown", async (ctx: PanelWorld) => {
  expect(files(ctx)).toMatchObject({ open: true, viewer: null, status: "ready" });
  const screen = await snapshot(ctx);
  expect(screen).toContain(`files · ${SHOP}`);
  expect(screen).toContain("◦ README.md");
});

step(
  "{string} on a Linux or macOS environment has the folder {string} holding {string}",
  async (ctx: PanelWorld, name: string, folder: string, file: string) => {
    ctx.files = { [`${folder}/${file}`]: "the notes", "README.md": "# shop\n" };
    await openOnWorkspace(ctx, SHOP, name);
  },
);

step("the user expands {string} in the file explorer", async (ctx: PanelWorld, folder: string) => {
  await browse(ctx);
  expect(await snapshot(ctx)).toContain(`▸ ${folder}/`);
  await selectRow(ctx, folder);
  await pressKey(ctx, "Enter");
});

step(
  "{string} is listed inside {string}",
  async (ctx: PanelWorld, file: string, folder: string) => {
    expect(files(ctx).rows.map((row) => row.path)).toEqual([
      folder,
      `${folder}/${file}`,
      "README.md",
    ]);
    await selectRow(ctx, `${folder}/${file}`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(await snapshot(ctx)).toContain("the notes");
  },
);

/** The listings asked for and not answered yet, oldest first. */
const held = new WeakMap<World, Array<(paths: ReadonlyArray<string>) => void>>();

step(
  "the user viewed a folder that was deleted and recreated under the same name",
  async (ctx: PanelWorld) => {
    ctx.files = { "reports/old.md": "old", "README.md": "# shop\n" };
    await browse(ctx);
    await selectRow(ctx, "reports");
    await pressKey(ctx, "Enter");
    expect(await snapshot(ctx)).toContain("old.md");
    const waiting: Array<(paths: ReadonlyArray<string>) => void> = [];
    held.set(ctx, waiting);
    ctx.fake!.override("listEntries", () => {
      const { promise, resolve } = Promise.withResolvers<never>();
      waiting.push((paths) =>
        resolve(paths.map((path) => ({ path, kind: "file" as const })) as never),
      );
      return promise;
    });
  },
);

step("an old listing arrives after the replacement appears", async (ctx: PanelWorld) => {
  // Listed again before the folder was replaced and once more after, answered the other way round.
  await pressKey(ctx, "r");
  await pressKey(ctx, "r");
  const [before, after] = held.get(ctx)!;
  after!(["reports/new.md", "README.md"]);
  await Bun.sleep(0);
  expect(files(ctx).status).toBe("ready");
  before!(["reports/old.md", "README.md"]);
  await settle(ctx);
});

step("opening the folder shows only the replacement's files", async (ctx: PanelWorld) => {
  await selectRow(ctx, "reports");
  if (files(ctx).rows.length === 2) await pressKey(ctx, "Enter");
  expect(files(ctx).rows.map((row) => row.path)).toEqual([
    "reports",
    "reports/new.md",
    "README.md",
  ]);
  expect(await snapshot(ctx)).not.toContain("old.md");
});

// --- Editors ---------------------------------------------------------------------------------

step(
  "the user has picked {string} as their preferred editor",
  async (ctx: PanelWorld, label: string) => {
    ctx.hostOptions = {
      ...ctx.hostOptions,
      preferredEditor: memoryPreferredEditor(labelled(label).id),
    };
    beforeBoot(ctx, () => {
      const availableEditors = ["Cursor", "VS Code", "Zed"].map((name) => labelled(name).id);
      ctx.fake!.override(
        "getServerConfig",
        async () => ({ settings: DEFAULT_SERVER_SETTINGS, availableEditors }) as never,
      );
      ctx.fake!.settings.on("shell.openInEditor", () => null);
    });
    await browse(ctx);
  },
);

step(
  "the user picks {string} in the toolbar's editor picker",
  async (ctx: PanelWorld, label: string) => {
    await chooseCommand(ctx, "Choose preferred editor");
    await settle(ctx);
    // It starts on the one preferred now.
    expect(await snapshot(ctx)).toContain("▸ VS Code");
    await pressKey(ctx, "Down");
    expect(await snapshot(ctx)).toContain(`▸ ${label}`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step("{string} is the preferred editor", (ctx: PanelWorld, label: string) => {
  expect(ctx.hostOptions!.preferredEditor!.load()).toBe(labelled(label).id);
  expect(status(ctx)).toEqual({ kind: "success", text: `Files open in ${label} from now on.` });
});

step("no editor opens the workspace", async (ctx: PanelWorld) => {
  expect(mcCalls(ctx, "shell.openInEditor")).toEqual([]);
  expect(files(ctx).open).toBe(true);
  // The next file goes to the editor picked.
  await openFile(ctx, "README.md");
  await pressKey(ctx, "o");
  await settle(ctx);
  expect(mcCalls(ctx, "shell.openInEditor")).toEqual([
    { cwd: `${SHOP}/README.md`, editor: labelled("Zed").id },
  ]);
});

// --- Images and pages ----------------------------------------------------------------------

const PAGE = "<!doctype html><title>Report</title><h1>Totals</h1><p>All <b>fine</b>.</p>\n";
const shown = new WeakMap<World, Array<{ image: boolean; rendered: boolean; screen: string }>>();

step(
  "a project file named {string} and another named {string}",
  async (ctx: PanelWorld, image: string, page: string) => {
    ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
    ctx.files = {
      [image]: "png bytes",
      [page]: PAGE,
      [`${image}?raw=1`]: "words of the first",
      [`${page}#top`]: PAGE,
    };
    await ensureOpen(ctx);
    ctx.fake!.workspaceFiles.set(image, PNG);
    ctx.fake!.workspaceFiles.set(`${image}?raw=1`, PNG);
  },
);

step("the user opens each in the file viewer", async (ctx: PanelWorld) => {
  const seen = [];
  for (const path of Object.keys(ctx.files!)) {
    await openFile(ctx, path);
    await settle(ctx);
    const screen = await snapshot(ctx);
    seen.push({
      image: geometry(findObject(ctx, "fileViewerImage")).visible,
      rendered: viewer(ctx).rendered !== null,
      screen,
    });
    if (viewer(ctx).image) {
      const { width, height } = geometry(findObject(ctx, "fileViewerImage"));
      expect(width).toBeGreaterThan(4);
      expect(height).toBeGreaterThan(1);
    }
    await pressKey(ctx, "Esc");
  }
  shown.set(ctx, seen);
});

step("the first opens as an image and the second as a browser document", (ctx: PanelWorld) => {
  const [image, page] = shown.get(ctx)!;
  expect(image).toMatchObject({ image: true, rendered: false });
  expect(image!.screen).not.toContain("png bytes");
  expect(page).toMatchObject({ image: false, rendered: true });
  expect(page!.screen).toContain("Totals");
  expect(page!.screen).not.toContain("<h1>");
});

step(
  "a file whose name merely contains a URL-looking query or fragment is not treated as one",
  (ctx: PanelWorld) => {
    const [, , image, page] = shown.get(ctx)!;
    expect(image).toMatchObject({ image: false, rendered: false });
    expect(image!.screen).toContain("words of the first");
    expect(page).toMatchObject({ image: false, rendered: false });
    expect(page!.screen).toContain("<h1>Totals</h1>");
  },
);
