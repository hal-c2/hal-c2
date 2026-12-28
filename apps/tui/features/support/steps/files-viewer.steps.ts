// The file viewer beyond reading (files/file-viewer-and-editing.feature):
// rendered files and their source, opening a file in an editor on this computer,
// and editing with saves that follow the typing.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, EDITORS, ProjectWriteFileError } from "@hal-c2/contracts";

import { ClusterRpcError } from "../../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import {
  HOST_WRITE_REFUSED,
  TRUNCATED_READ_ONLY,
  type TuiFilesState,
} from "../../../src/host/filesState.ts";
import { FILES_ELSEWHERE, hostedHere } from "../../../src/thisMachine.ts";
import { plainText } from "../../../src/host/styledText.ts";
import { step } from "../../steps.ts";
import { BROKEN_FLOWCHART, MERMAID_SOURCES, mermaidFence, serveMermaid } from "../fakeMermaid.ts";
import { PREVIEW_FILES } from "../filePreviewFixtures.ts";
import { chooseCommand } from "../threadUi.ts";
import { advance, findObject, pressKey, settle, typeText, type World } from "../world.ts";
import { ensureOpen, type FilesWorld, openFile } from "./files.steps.ts";
import { expectSource, type MermaidWorld } from "./mermaid.steps.ts";

interface ViewerWorld extends World {
  /** The MC's reason for refusing to write a path. */
  writeErrors?: Record<string, string>;
  /** Writes of these paths wait until the scenario lets them go on. */
  heldWrites?: Record<string, { promise: Promise<void>; release: () => void }>;
  /** This device was paired without terminal:operate: the MC refuses writes by full path. */
  noTerminal?: boolean;
  /** What the editor held before the scenario typed into it. */
  original?: string;
  /** Why the open file is read-only, as the client says it. */
  readOnly?: string;
}

const CHANGE = "// tuned ";
const WORKSPACE = "/home/sam/shop";
const files = (ctx: World) => ctx.host!.state.get("files") as TuiFilesState;
const viewer = (ctx: World) => files(ctx).viewer!;
export const status = (ctx: World) =>
  ctx.host!.state.get("status") as { kind: string; text: string };
export const statusLabel = (ctx: World) =>
  (ctx.host!.state.get("statusRow") as { label: string }).label;
export const mcCalls = (ctx: World, method: string) =>
  ctx.fake!.settings.callsTo(method).map((call) => call.payload as Record<string, unknown>);
const editorText = (ctx: World) => String(findObject(ctx, "fileEditor").get("text") ?? "");

/** Run `setup` on the fake client the files steps make, right before the client starts. */
export const beforeBoot = (ctx: World, setup: () => void) => {
  const previous = ctx.prepare;
  ctx.prepare = () => {
    previous?.();
    setup();
  };
};

/** The MC writes files, refusing the paths the scenario says it cannot. */
const servesWrites = (ctx: ViewerWorld) => {
  ctx.fake!.override("writeFile", async (cwd, relativePath, contents) => {
    await ctx.heldWrites?.[relativePath]?.promise;
    const refusal = ctx.writeErrors?.[relativePath];
    if (refusal) throw new Error(refusal);
    if (ctx.noTerminal && relativePath.startsWith("/")) {
      // As the session hands it on: the socket's refusal in the error's cause.
      throw new ProjectWriteFileError({
        cwd,
        relativePath,
        failure: "operation_failed",
        cause: new ClusterRpcError("terminal:operate is required", {
          _tag: "EnvironmentScopeRequiredError",
          requiredScope: "terminal:operate",
        }),
      });
    }
    ctx.fake!.server.written.set(`${cwd}:${relativePath}`, contents);
  });
};
/** The writes the client asked for, as `{ cwd, relativePath, contents }`. */
const writes = (ctx: World) =>
  ctx
    .fake!.calls.filter((call) => call.method === "writeFile")
    .map((call) => {
      const [cwd, relativePath, contents] = call.args as [string, string, string];
      return { cwd, relativePath, contents };
    });

// --- Rendered and source -----------------------------------------------------------

async function expectShown(ctx: World, rendered: boolean) {
  const screen = await settle(ctx);
  const file = viewer(ctx);
  const preview = PREVIEW_FILES[file.path];
  // A Mermaid file the MC cannot draw shows its text under the reason.
  if (!preview && (ctx as MermaidWorld).diagram) return expectSource(ctx);
  if (!preview) throw new Error(`no preview fixture for ${file.path}`);
  expect(file).toMatchObject({ status: "ready", renderable: true });
  expect(file.rendered !== null).toBe(rendered);
  for (const text of rendered ? preview.rendered : preview.source) expect(screen).toContain(text);
  for (const text of rendered ? preview.source : preview.rendered.slice(0, 0)) {
    expect(screen).not.toContain(text);
  }
  expect(findObject(ctx, "fileViewerCode").get("visible")).toBe(!rendered);
}

step("the file is shown rendered", (ctx: World) => expectShown(ctx, true));
step("the file's text is shown", (ctx: World) => expectShown(ctx, false));
step("the user switches to the source", async (ctx: World) => {
  await pressKey(ctx, "s");
});
/** `switchBack`: what else than a file's source another feature's steps switched from. */
step("the user switches back", async (ctx: World & { switchBack?: () => Promise<void> }) => {
  if (ctx.switchBack) return ctx.switchBack();
  await pressKey(ctx, "s");
});

// A Markdown file holds the diagram in a "mermaid" code block; a .mmd file is the diagram.
step(
  /^"[^"]+" holds the file "([^"]+)" with a flowchart( with an unclosed bracket| in it)$/,
  (ctx: FilesWorld & MermaidWorld, path: string, how: string) => {
    serveMermaid(ctx);
    const source = how === " in it" ? MERMAID_SOURCES.flowchart! : BROKEN_FLOWCHART;
    const contents = path.endsWith(".md")
      ? `# Checkout\n\n${mermaidFence(source)}\n`
      : `${source}\n`;
    ctx.files = { ...ctx.files, [path]: contents };
    ctx.diagram = {
      source,
      lines: async () => {
        const screen = await settle(ctx);
        const rendered = viewer(ctx).rendered;
        return rendered ? rendered.map(plainText) : screen.split("\n");
      },
    };
  },
);

// --- The environment's editor ---------------------------------------------------------

const offering = (id: string) =>
  ({ settings: DEFAULT_SERVER_SETTINGS, availableEditors: [id] }) as never;
/** The editor the client's own MC offers, for a member's step to keep. */
const ownEditor = new WeakMap<World, string>();

/** The MC offers the editor `label`; asked to start one, it does. */
export const hasEditor = (ctx: World, label: string) => {
  const editor = EDITORS.find((candidate) => candidate.label === label)!;
  ownEditor.set(ctx, editor.id);
  beforeBoot(ctx, () => {
    ctx.fake!.override("getServerConfig", async () => offering(editor.id));
    ctx.fake!.settings.on("shell.openInEditor", () => null);
  });
};

step(
  "the thread runs on this computer, which has the editor {string}",
  (ctx: World, label: string) => hasEditor(ctx, label),
);

// Where the MC serving the thread is, as the client tells (thisMachine.ts):
// by the machine ids where both are known, else by being its own MC on loopback.
const HERE = "5e1f00000000000000000000000000000000000000000000000000000000c0de";
const ELSEWHERE = "a1".repeat(32);
const ELSEWHERES = {
  "an MC on another machine the client is paired with": {
    theirs: ELSEWHERE,
    own: true,
    origin: "ws://192.168.1.20:3773",
  },
  "an MC reached through an SSH port forward": {
    theirs: ELSEWHERE,
    own: true,
    origin: "ws://127.0.0.1:3773",
  },
} as const;

step(
  /^the thread's files are on (an MC on another machine the client is paired with|an MC reached through an SSH port forward)$/,
  (ctx: World, where: keyof typeof ELSEWHERES) => {
    hasEditor(ctx, "VS Code");
    beforeBoot(ctx, () => {
      ctx.fake!.override("localPathFor", async (path) =>
        hostedHere({ ours: HERE, ...ELSEWHERES[where] }) ? { path } : { problem: FILES_ELSEWHERE },
      );
    });
  },
);

// The client's own MC offers `own`, the member on this machine `member`: the fake
// settings MC answers each by the environment a call names (none: the client's own).
const MEMBER = "env-member";
const labelled = (label: string) => EDITORS.find((candidate) => candidate.label === label)!;

step(
  "the client is connected to an MC on another machine, which has the editor {string}",
  (ctx: World, label: string) => hasEditor(ctx, label),
);

step(
  "the thread runs on a cluster member on this computer, which has the editor {string}",
  (ctx: World, label: string) => {
    beforeBoot(ctx, () => {
      // Asked for a workspace's config, the client answers with its member's.
      ctx.fake!.override("getServerConfig", async (cwd) =>
        offering(cwd === undefined ? ownEditor.get(ctx)! : labelled(label).id),
      );
      ctx.fake!.override("localPathFor", async (path) => ({ path, environmentId: MEMBER }));
    });
  },
);

step(
  "{string} opens {string} on this computer through that member",
  async (ctx: World, label: string, path: string) => {
    await settle(ctx);
    expect(ctx.fake!.settings.callsTo("shell.openInEditor")).toEqual([
      {
        method: "shell.openInEditor",
        payload: { cwd: `${WORKSPACE}/${path}`, editor: labelled(label).id },
        environmentId: MEMBER,
      },
    ]);
    expect(status(ctx)).toEqual({ kind: "success", text: `Opened ${path} in ${label}.` });
  },
);

step("the user opens {string} in {string}", async (ctx: World, path: string, editor: string) => {
  await openFile(ctx, path);
  await chooseCommand(ctx, `Open file in ${editor}`);
  await settle(ctx);
});

step("the user opens {string} in an editor", async (ctx: World, path: string) => {
  await openFile(ctx, path);
  await chooseCommand(ctx, "Open file in VS Code");
  await settle(ctx);
});

step("nothing is started on that machine", (ctx: World) => {
  expect(mcCalls(ctx, "shell.openInEditor")).toEqual([]);
});

step(
  "the user is told the files are on another machine and can't be opened here yet",
  async (ctx: World) => {
    const screen = await settle(ctx);
    expect(status(ctx)).toEqual({
      kind: "error",
      text: "The files are on another machine and can't be opened here yet.",
    });
    expect(screen).toContain(statusLabel(ctx));
  },
);

step(
  "{string} opens {string} on this computer",
  async (ctx: World, label: string, path: string) => {
    const screen = await settle(ctx);
    const editor = EDITORS.find((candidate) => candidate.label === label)!;
    expect(mcCalls(ctx, "shell.openInEditor")).toEqual([
      { cwd: `${WORKSPACE}/${path}`, editor: editor.id },
    ]);
    expect(status(ctx)).toEqual({ kind: "success", text: `Opened ${path} in ${label}.` });
    expect(screen).toContain(statusLabel(ctx));
    // The file stays open here.
    expect(viewer(ctx).path).toBe(path);
  },
);

// --- Editing ------------------------------------------------------------------------------

/** Open the file and the editor in the viewer (`i`): the edit is typed here and saved as it goes. */
export async function editInPlace(ctx: ViewerWorld, path: string) {
  await openFile(ctx, path);
  servesWrites(ctx);
  await pressKey(ctx, "i");
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("fileEdit");
  expect(viewer(ctx)).toMatchObject({ path, editing: true, save: "saved" });
  expect(findObject(ctx, "fileEditor").get("focus")).toBe(true);
  ctx.original = editorText(ctx);
  expect(ctx.original).toContain("export const line1: number = 1;");
}

async function typeAndPause(ctx: ViewerWorld) {
  await typeText(ctx, CHANGE);
  await settle(ctx);
  // Nothing is written while the typing goes on.
  expect(viewer(ctx).save).toBe("pending");
  expect(writes(ctx)).toEqual([]);
  await advance(ctx, 500);
  await settle(ctx);
}

// "the user is editing {string}" is slice-files.steps.ts': in place here, in $EDITOR for tui/files.feature.
step("the user types a change and pauses", typeAndPause);

step("the change is written to {string}", async (ctx: ViewerWorld, path: string) => {
  const screen = await settle(ctx);
  const written = writes(ctx);
  expect(written).toHaveLength(1);
  expect(written[0]).toMatchObject({ cwd: WORKSPACE, relativePath: path });
  const contents = String(written[0]!.contents);
  expect(contents).toBe(editorText(ctx));
  expect(contents).toContain(CHANGE);
  expect(contents.replace(CHANGE, "")).toBe(ctx.original!);
  expect(viewer(ctx).save).toBe("saved");
  expect(status(ctx)).toEqual({ kind: "success", text: `Saved ${path}.` });
  expect(screen).toContain("saved · Esc done");
});

step("writing {string} fails", (ctx: ViewerWorld, path: string) => {
  (ctx.writeErrors ??= {})[path] = "permission denied";
});

step("the user edits {string}", async (ctx: ViewerWorld, path: string) => {
  await editInPlace(ctx, path);
  await typeAndPause(ctx);
});

step("the user is told the file could not be saved", async (ctx: ViewerWorld) => {
  const screen = await settle(ctx);
  expect(writes(ctx)).toHaveLength(1);
  expect(status(ctx)).toEqual({
    kind: "error",
    text: `Could not save ${viewer(ctx).path}: permission denied`,
  });
  expect(screen).toContain(statusLabel(ctx));
  expect(screen).toContain("not saved · Esc done");
});

// ^X a runs agents.toggle; the palette's "Show agents panel" runs agents.show.
step(
  /^the user asks for the agents panel (with Ctrl\+X and then a|from the command palette)$/,
  async (ctx: ViewerWorld, how: string) => {
    if (how.startsWith("with")) {
      await pressKey(ctx, "Ctrl+X");
      await pressKey(ctx, "a");
    } else {
      // The editor keeps ^K and ^P for its text: ^X k opens the palette over it.
      if (ctx.host!.state.get("mode") === "fileEdit") {
        await pressKey(ctx, "Ctrl+X");
        await pressKey(ctx, "k");
      }
      await chooseCommand(ctx, "Show agents panel");
    }
    await settle(ctx);
    expect(files(ctx).open).toBe(true);
    expect(
      (ctx.host!.state.get("layout") as { rightPanel: { focused: boolean } }).rightPanel,
    ).not.toMatchObject({ focused: true });
  },
);

step("writing {string} is held", (ctx: ViewerWorld, path: string) => {
  let release = () => {};
  const promise = new Promise<void>((resolve) => (release = resolve));
  (ctx.heldWrites ??= {})[path] = { promise, release };
  // settle() waits for the host's requests, so not while one is held.
  ctx.held = (ctx.held ?? 0) + 1;
});

step(
  /^the held write of "([^"]+)" (fails|finishes)$/,
  async (ctx: ViewerWorld, path: string, how: string) => {
    if (how === "fails") (ctx.writeErrors ??= {})[path] = "permission denied";
    const held = ctx.heldWrites![path]!;
    delete ctx.heldWrites![path];
    ctx.held = (ctx.held ?? 1) - 1;
    held.release();
    await settle(ctx);
  },
);

step("the editor stays open while it saves", async (ctx: ViewerWorld) => {
  const screen = await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("fileEdit");
  expect(viewer(ctx)).toMatchObject({ editing: true, save: "pending" });
  expect(writes(ctx)).toHaveLength(1);
  expect(screen).toContain("saving… · Esc done");
});

step("the editor closes on the saved file", async (ctx: ViewerWorld) => {
  const screen = await settle(ctx);
  expect(writes(ctx)).toHaveLength(1);
  expect(String(writes(ctx)[0]!.contents)).toContain(CHANGE);
  expect(ctx.host!.state.get("mode")).toBe("files");
  expect(viewer(ctx)).toMatchObject({ editing: false });
  expect(status(ctx)).toEqual({ kind: "success", text: `Saved ${viewer(ctx).path}.` });
  expect(screen).toContain(CHANGE);
});

const MORE = "more ";

step("the user types more and pauses", async (ctx: ViewerWorld) => {
  await typeText(ctx, MORE);
  await advance(ctx, 500);
  await settle(ctx);
  // The first write is still under way: the second waits for it.
  expect(writes(ctx)).toHaveLength(1);
  expect(viewer(ctx).save).toBe("pending");
});

step(
  "{string} is written again with the newer text, and saved",
  async (ctx: ViewerWorld, path: string) => {
    const screen = await settle(ctx);
    const written = writes(ctx).map((write) => String(write.contents));
    expect(writes(ctx).map((write) => write.relativePath)).toEqual([path, path]);
    expect(written[0]).not.toContain(MORE);
    expect(written[1]).toContain(MORE);
    expect(written[1]).toBe(editorText(ctx));
    expect(viewer(ctx).save).toBe("saved");
    expect(screen).toContain("saved · Esc done");
  },
);

step("the edit is still on screen", async (ctx: ViewerWorld) => {
  const screen = await settle(ctx);
  expect(files(ctx).open).toBe(true);
  expect(viewer(ctx)).toMatchObject({ editing: false });
  expect(screen).toContain(CHANGE);
});

step("the edit is still in the editor", async (ctx: ViewerWorld) => {
  expect(viewer(ctx)).toMatchObject({ editing: true, save: "error" });
  expect(editorText(ctx)).toContain(CHANGE);
  expect(await settle(ctx)).toContain(CHANGE);
  // Leaving tries again and, refused again, keeps the editor and what was typed.
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("fileEdit");
  expect(editorText(ctx)).toContain(CHANGE);
});

// --- A file the agent left outside the project ----------------------------------------
// The fake client stands in for the cluster client, which sends a thread's reads and
// writes to the MC of the machine it runs on by its workspace (clusterClient.ts, and
// its test for a full path), so both places look alike from here.

step(/^the thread is (on this computer|on another machine of the cluster)$/, (ctx: FilesWorld) =>
  ensureOpen(ctx),
);

step("the agent wrote {string} outside the project", (ctx: FilesWorld, path: string) => {
  // The tree lists the project; the file is read by its full path.
  ctx.listedPaths ??= Object.keys(ctx.files!);
  ctx.files![path] = "dish,price\nsoup,4.50\n";
});

step(
  "the user opens {string} and edits it",
  async (ctx: ViewerWorld & FilesWorld, path: string) => {
    servesWrites(ctx);
    // As a link to it in the conversation opens it.
    ctx.host!.dispatch("files.view", { path, linked: true });
    await settle(ctx);
    expect(viewer(ctx)).toMatchObject({ path, status: "ready" });
    await pressKey(ctx, "i");
    await settle(ctx);
    expect(ctx.host!.state.get("mode")).toBe("fileEdit");
    ctx.original = editorText(ctx);
    await typeAndPause(ctx);
  },
);

step("this device was paired without terminal access", async (ctx: ViewerWorld & FilesWorld) => {
  ctx.noTerminal = true;
  ctx.readOnly = HOST_WRITE_REFUSED;
  await ensureOpen(ctx);
});

step(
  "the user is told saving outside the project needs terminal access",
  async (ctx: ViewerWorld) => {
    const screen = await settle(ctx);
    expect(writes(ctx)).toHaveLength(1);
    expect(status(ctx)).toEqual({
      kind: "error",
      text: `Could not save ${viewer(ctx).path}: ${HOST_WRITE_REFUSED}`,
    });
    expect(screen).toContain(statusLabel(ctx));
    // The editor closed on the edit, which stays on screen, unsaved.
    expect(ctx.host!.state.get("mode")).toBe("files");
    expect(viewer(ctx).editing).toBe(false);
    expect(screen).toContain(CHANGE);
  },
);

step("the file cannot be edited", async (ctx: ViewerWorld & FilesWorld) => {
  const before = writes(ctx).length;
  const why = ctx.readOnly!;
  await pressKey(ctx, "i");
  const screen = await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("files");
  expect(viewer(ctx).editing).toBe(false);
  expect(status(ctx)).toEqual({ kind: "warning", text: why });
  expect(screen).toContain(statusLabel(ctx));
  if (why === TRUNCATED_READ_ONLY) {
    // Nor in $EDITOR, which would save the first 1 MB over the whole file.
    let started = false;
    ctx.runEditor = async () => {
      started = true;
    };
    await pressKey(ctx, "e");
    await settle(ctx);
    expect(started).toBe(false);
    expect(status(ctx)).toEqual({ kind: "warning", text: why });
  }
  expect(writes(ctx)).toHaveLength(before);
});

step(
  "the change is written to {string} on the thread's machine",
  async (ctx: ViewerWorld, path: string) => {
    await settle(ctx);
    const written = writes(ctx);
    expect(written).toHaveLength(1);
    expect(written[0]).toMatchObject({ cwd: WORKSPACE, relativePath: path });
    expect(String(written[0]!.contents)).toBe(`${CHANGE}${ctx.original}`);
    expect(viewer(ctx).save).toBe("saved");
    expect(status(ctx)).toEqual({ kind: "success", text: `Saved ${path}.` });
  },
);

// --- A file larger than the MC reads whole -------------------------------------------
// The MC sends its first 1 MB marked truncated; the fake's `files` holds that start.

const isLarge = (ctx: FilesWorld, path: string) => {
  ctx.files = { ...ctx.files, [path]: "line\n".repeat(200) };
  (ctx.truncated ??= new Set()).add(path);
};

step("{string} in {string} is 3 MB", (ctx: FilesWorld, path: string) => isLarge(ctx, path));

step("the user opens a file larger than one megabyte", async (ctx: ViewerWorld & FilesWorld) => {
  const path = "logs/big.log";
  isLarge(ctx, path);
  ctx.readOnly = TRUNCATED_READ_ONLY;
  await openFile(ctx, path);
  servesWrites(ctx);
  expect(viewer(ctx)).toMatchObject({ path, status: "ready" });
});

// --- Copying the open file -------------------------------------------------------------

step("the user is reading {string} in the viewer", (ctx: FilesWorld, path: string) =>
  openFile(ctx, path),
);

step(
  /^the user copies the file's text from the (viewer|command palette)$/,
  async (ctx: World, from: string) => {
    if (from === "viewer") await pressKey(ctx, "c");
    else await chooseCommand(ctx, "Copy file contents");
    await settle(ctx);
  },
);

step("the whole of {string} is on the clipboard", (ctx: FilesWorld, path: string) => {
  expect(ctx.clipboard?.at(-1)).toBe(ctx.files![path]);
});

step("the user is told the file's text was copied", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(status(ctx)).toEqual({ kind: "success", text: "File contents copied." });
  expect(screen).toContain(statusLabel(ctx));
});

step("the first megabyte of {string} is on the clipboard", (ctx: FilesWorld, path: string) => {
  expect(ctx.truncated?.has(path)).toBe(true);
  expect(ctx.clipboard?.at(-1)).toBe(ctx.files![path]);
});

step(
  "the user is told only the first 1 MB of {string} was copied",
  async (ctx: World, path: string) => {
    const screen = await settle(ctx);
    expect(status(ctx)).toEqual({
      kind: "warning",
      text: `File contents copied: only the first 1 MB of ${path}.`,
    });
    expect(screen).toContain(statusLabel(ctx));
  },
);
