// The prompt editor: drafting, sending, $EDITOR and image attachments
// (features/tui/prompt.feature and composer/*). Assertions read the published
// `composer` key and what the fake client was asked.
import { expect } from "bun:test";
import * as NodeFSP from "node:fs/promises";

import {
  DEFAULT_SERVER_SETTINGS,
  PROVIDER_SEND_TURN_MAX_ATTACHMENTS,
  type OrchestrationThread,
  type ServerProvider,
} from "@hal-c2/contracts";

import {
  collectComposerContextReferences,
  formatComposerContextReference,
  replaceComposerContextReferences,
} from "@hal-c2/shared/composerContextReferences";

import { decodeImage } from "@hal-c2/opentui-image";

import { step } from "../../steps.ts";
import type { TuiComposerState, TuiNewThreadState } from "../../../src/host/composerState.ts";
import { projectKey } from "../../../src/host/sidebarState.ts";
import type { EditorCommand } from "../../../src/promptEditor.ts";
import { clip } from "../../../src/format.ts";
import type { StyledText } from "../../../src/host/styledText.ts";
import { ui, type Environment } from "../environment.ts";
import { PROVIDERS, project, shell, thread } from "../fakeClient.ts";
import { THEME } from "../../../src/theme.ts";
import { block, cellAt, cellOn, expectColour, objectRows, rectOf, textAt } from "../design.ts";
import { vcsStatus } from "../gitWorld.ts";
import { chooseCommand, clickText, statusText } from "../threadUi.ts";
import { openSearchable } from "../threadSearch.ts";
import { message, shownText } from "../threadWorld.ts";
import {
  boot,
  findObject,
  geometry,
  holdKey,
  pasteBytes,
  pasteText,
  pressKey,
  settle,
  snapshot,
  typeText,
  useClient,
  type World,
} from "../world.ts";

/** A valid 1x1 PNG. */
export const PNG = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==",
    "base64",
  ),
);
export const HOME = "/home/tester";

export interface ComposerWorld extends World {
  /** Mutable: steps set `VISUAL` / `EDITOR` after boot. */
  editorEnv?: { VISUAL?: string; EDITOR?: string };
  editorRuns?: Array<{ command: EditorCommand; file: string }>;
  /** What the stub editor saves (null keeps the file as written). */
  editorSaves?: string | null;
  localImages?: Map<string, Uint8Array>;
  localReads?: string[];
  /** Any other file of this machine, by path. */
  localFiles?: Map<string, Uint8Array>;
  /** Images whose reading a step holds open, oldest first: `finish` one, then wait for `read`. */
  heldImages?: Array<{ finish: () => void; read: Promise<unknown> }>;
  clipboardImage?: { bytes: Uint8Array; mimeType: string };
  textBeforePaste?: string;
  releaseSend?: () => void;
  /** Attachments already in the draft before the step under test. */
  attachedBefore?: number;
  /** Text the user typed before the step under test. */
  typedText?: string;
  threadBDraft?: string;
}

export function composer(ctx: World): TuiComposerState {
  return ctx.host!.state.get("composer") as TuiComposerState;
}

export function callsTo(ctx: World, method: string) {
  return ctx.fake!.calls.filter((call) => call.method === method);
}

/** Stub editor, fixed home and local files; set before boot. */
export function prepareHost(ctx: ComposerWorld): void {
  const env = (ctx.editorEnv ??= {});
  const runs = (ctx.editorRuns ??= []);
  const localImages = (ctx.localImages ??= new Map());
  const localReads = (ctx.localReads ??= []);
  const localFiles = (ctx.localFiles ??= new Map());
  ctx.kittyKeyboard = true;
  ctx.hostOptions = {
    env,
    homeDir: HOME,
    runEditor: async (command, file) => {
      runs.push({ command, file });
      const saves = ctx.editorSaves === undefined ? "Edited in the editor" : ctx.editorSaves;
      if (saves !== null) await NodeFSP.writeFile(file, saves, "utf8");
    },
    readLocalImage: async (path) => {
      localReads.push(path);
      const bytes = localImages.get(path);
      if (!bytes) throw new Error("The pasted image path is not a file.");
      return bytes;
    },
    openLocalFile: async (path) => {
      const bytes = localFiles.get(path) ?? localImages.get(path);
      if (!bytes) throw new Error("not a file");
      const mimeType = Bun.file(path).type.split(";")[0]!;
      return { sizeBytes: bytes.byteLength, mimeType, read: async () => bytes };
    },
    decodeImage: async (encoded) => {
      const decode = () => decodeImage(encoded, { maxWidth: 240, maxHeight: 160 });
      if (!ctx.heldImages) return decode();
      const held = Promise.withResolvers<void>();
      const read = held.promise.then(decode);
      ctx.heldImages.push({ finish: held.resolve, read });
      return read;
    },
    ...ctx.hostOptions,
  };
}

/** Boot on thread t1 (or `detail`), connected and settled, focus in the prompt. */
/** The images a scenario attaches: in the workspace and in ~/Pictures. */
export function seedLocalFiles(ctx: ComposerWorld): void {
  ctx.fake!.workspaceFiles.set("assets/logo.png", PNG);
  ctx.fake!.workspaceFiles.set("logo.png", PNG);
  ctx.localImages!.set(`${HOME}/Pictures/bug.png`, PNG);
}

export async function openOnThread(
  ctx: ComposerWorld,
  detail: OrchestrationThread = thread(),
  options: Parameters<typeof useClient>[1] = {},
): Promise<void> {
  prepareHost(ctx);
  // The Background's environment ("a connected environment with the project …",
  // common.steps.ts) names the thread's project; this client is that connection.
  const environment = (ctx as { env?: Environment }).env;
  const projectTitle = environment?.projects[0]?.title;
  if (!ctx.fake) {
    useClient(ctx, {
      detail,
      providers: PROVIDERS,
      ...(projectTitle !== undefined && {
        shellSnapshot: shell(undefined, [{ ...project, title: projectTitle }] as never),
      }),
      ...options,
    });
  }
  if (environment) environment.connected = true;
  seedLocalFiles(ctx);
  await boot(ctx);
  ctx.fake!.connect();
  await settle(ctx);
}

/** Push a new version of the selected thread. */
export async function updateThread(
  ctx: World,
  patch: (detail: OrchestrationThread) => OrchestrationThread,
): Promise<void> {
  const current = ctx.fake!.currentThread("t1") ?? thread();
  ctx.fake!.emitThread(patch(current));
  await settle(ctx);
}

export const running = (detail: OrchestrationThread) =>
  ({
    ...detail,
    session: { ...(detail.session as object), status: "running" },
  }) as OrchestrationThread;

export const withQuestion = (detail: OrchestrationThread) =>
  ({
    ...detail,
    activities: [
      ...detail.activities,
      {
        id: "q-activity",
        tone: "info",
        kind: "user-input.requested",
        summary: "user-input.requested",
        payload: {
          requestId: "r1",
          questions: [
            {
              id: "q1",
              header: "Database",
              question: "Which driver?",
              options: [
                { label: "Postgres", description: "pg" },
                { label: "SQLite", description: "sqlite" },
              ],
              multiSelect: false,
            },
          ],
        },
        turnId: null,
        sequence: 1,
        createdAt: "2026-07-13T00:00:01.000Z",
      },
    ],
  }) as unknown as OrchestrationThread;

async function expectPrompt(ctx: World, text: string): Promise<void> {
  await settle(ctx);
  expect(composer(ctx).text).toBe(text);
  expect(
    findObject(ctx, "composerInput").get("plainText") ??
      findObject(ctx, "composerInput").get("text"),
  ).toBe(text);
}

/** Type into the prompt as the user would. */
export async function typeIntoPrompt(ctx: World, text: string): Promise<void> {
  await typeText(ctx, text);
  await settle(ctx);
  expect(composer(ctx).text).toContain(text);
}

const attachmentNames = (ctx: World) => composer(ctx).attachments.map((image) => image.name);
const attachmentLabel = (ctx: World, name: string) =>
  composer(ctx).attachments.find((image) => image.name === name)?.label ?? name;

// --- Background ------------------------------------------------------------

// "the terminal client is open on a thread with focus in the prompt" is in approvals.steps.ts.

// --- Drafting and sending --------------------------------------------------

// Given: type the text. Then: the draft is exactly that text.
step("the prompt contains {string}", async (ctx: World, text: string) => {
  if (ctx.stepType === "Outcome") await expectPrompt(ctx, text);
  else await typeIntoPrompt(ctx, text);
});

step("the prompt still contains {string}", async (ctx: World, text: string) => {
  await expectPrompt(ctx, text);
});

step("{string} is sent to the thread", async (ctx: World, text: string) => {
  await settle(ctx);
  const sent = callsTo(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  expect(String((sent[0]!.args[0] as OrchestrationThread).id)).toBe("t1");
  expect(sent[0]!.args[1]).toBe(text);
});

step(
  "the user presses {string} and types {string}",
  async (ctx: World, key: string, text: string) => {
    await pressKey(ctx, key);
    await typeText(ctx, text);
    await settle(ctx);
  },
);

step("the prompt holds two lines and nothing is sent", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).text).toBe("First line\nSecond line");
  expect(callsTo(ctx, "sendReply")).toHaveLength(0);
});

const TEN_LINES = Array.from({ length: 10 }, (_, index) => `line ${index + 1}`);

step("the user pastes ten lines of text", async (ctx: World) => {
  await pasteText(ctx, TEN_LINES.join("\n"));
});

step("all ten lines are in the prompt", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).text).toBe(TEN_LINES.join("\n"));
});

step("a reply is being sent", async (ctx: ComposerWorld) => {
  await typeIntoPrompt(ctx, "Run the tests");
  let release!: () => void;
  const answered = new Promise<void>((resolve) => {
    release = resolve;
  });
  ctx.releaseSend = release;
  ctx.cleanups.push(() => release());
  ctx.fake!.override("sendReply", () => answered.then(() => undefined));
  await pressKey(ctx, "Enter");
  expect(composer(ctx).isSendBusy).toBe(true);
});

step(
  "the user presses {string} again before the server answers",
  async (ctx: World, key: string) => {
    await pressKey(ctx, key);
  },
);

step("only one reply is sent", async (ctx: ComposerWorld) => {
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  ctx.releaseSend?.();
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
});

step("the user sends it and the server accepts it", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
});

step("the user sends it and the request fails", async (ctx: World) => {
  ctx.fake!.override("sendReply", () => Promise.reject(new Error("offline")));
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
});

step("the user presses {string} and then closes the palette", async (ctx: World, key: string) => {
  await pressKey(ctx, key);
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("command");
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("compose");
});

step("the thread is running a turn", async (ctx: World) => {
  await updateThread(ctx, running);
  expect(composer(ctx).isRunning).toBe(true);
});

step("the turn is interrupted", async (ctx: World) => {
  await settle(ctx);
  expect(callsTo(ctx, "interrupt").map((call) => call.args[0])).toEqual(["t1"]);
});

async function expectPrimaryAction(ctx: World, label: string): Promise<void> {
  await settle(ctx);
  expect(composer(ctx).primaryAction as string).toBe(label);
  await snapshot(ctx);
  expect(shownText(findObject(ctx, "composerPrimaryAction").get("text"))).toContain(label);
}

step(
  "the primary action is {string} when the thread is idle",
  async (ctx: World, label: string) => {
    await expectPrimaryAction(ctx, label);
  },
);

step("it is {string} while the agent is working", async (ctx: World, label: string) => {
  await updateThread(ctx, running);
  await expectPrimaryAction(ctx, label);
});

step("it is {string} while a question is pending", async (ctx: World, label: string) => {
  await updateThread(ctx, (detail) =>
    withQuestion({ ...detail, session: { status: "idle" } } as OrchestrationThread),
  );
  await expectPrimaryAction(ctx, label);
});

// --- $EDITOR ---------------------------------------------------------------

step(
  "the environment variable {string} is {string}",
  (ctx: ComposerWorld, name: string, value: string) => {
    ctx.editorEnv![name as "VISUAL" | "EDITOR"] = value;
  },
);

const envValue = (raw: string): string | undefined =>
  raw === "unset" ? undefined : raw === "blank" ? "  " : raw.replace(/^"|"$/g, "");

step(
  /^VISUAL is (unset|blank|"[^"]*") and EDITOR is (unset|blank|"[^"]*")$/,
  (ctx: ComposerWorld, visual: string, editor: string) => {
    const env = ctx.editorEnv!;
    delete env.VISUAL;
    delete env.EDITOR;
    const nextVisual = envValue(visual);
    const nextEditor = envValue(editor);
    if (nextVisual !== undefined) env.VISUAL = nextVisual;
    if (nextEditor !== undefined) env.EDITOR = nextEditor;
  },
);

step("the draft opens in {string}", async (ctx: ComposerWorld, command: string) => {
  await settle(ctx);
  const runs = ctx.editorRuns!;
  expect(runs).toHaveLength(1);
  expect([runs[0]!.command.cmd, ...runs[0]!.command.args].join(" ")).toBe(command);
});

step("the edited text replaces the draft when the editor closes", async (ctx: World) => {
  await expectPrompt(ctx, "Edited in the editor");
});

async function saveInEditor(ctx: ComposerWorld, text: string): Promise<void> {
  ctx.editorSaves = text;
  await pressKey(ctx, "Ctrl+G");
  await settle(ctx);
  expect(ctx.editorRuns).toHaveLength(1);
}

step(
  "the user saves a draft with Windows line endings and trailing blank lines in the editor",
  async (ctx: ComposerWorld) => {
    await saveInEditor(ctx, "First paragraph\r\n\r\nSecond paragraph\r\n\r\n\r\n");
  },
);

step("the prompt uses plain line endings", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).text).not.toContain("\r");
});

step("the trailing blank lines are gone while interior blank lines stay", async (ctx: World) => {
  await expectPrompt(ctx, "First paragraph\n\nSecond paragraph");
});

step(
  "the user saves a draft in the editor with a line that is only a workspace image path",
  async (ctx: ComposerWorld) => {
    await saveInEditor(ctx, "Look at this\nassets/logo.png\nWhat is wrong?");
  },
);

step("that image is attached", async (ctx: World) => {
  await settle(ctx);
  expect(attachmentNames(ctx)).toEqual(["logo.png"]);
});

step("the path line is removed from the prompt", async (ctx: World) => {
  await expectPrompt(ctx, "Look at this\nWhat is wrong?");
});

// --- Pasting images --------------------------------------------------------

step("the clipboard holds a PNG image", (ctx: ComposerWorld) => {
  ctx.clipboardImage = { bytes: PNG, mimeType: "image/png" };
});

step("the clipboard holds truncated image bytes", (ctx: ComposerWorld) => {
  ctx.clipboardImage = { bytes: PNG.slice(0, 24), mimeType: "image/png" };
});

step("the user pastes into the prompt", async (ctx: ComposerWorld) => {
  ctx.textBeforePaste = composer(ctx).text;
  await pasteBytes(ctx, ctx.clipboardImage!.bytes, ctx.clipboardImage!.mimeType);
});

step("the image is attached", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).attachments).toHaveLength(1);
  expect(await snapshot(ctx)).toContain(`× ${composer(ctx).attachments[0]!.label}`);
});

step("the draft text is unchanged", async (ctx: ComposerWorld) => {
  await expectPrompt(ctx, ctx.textBeforePaste ?? "");
});

step("the path is not inserted into the prompt", async (ctx: ComposerWorld) => {
  await expectPrompt(ctx, ctx.textBeforePaste ?? "");
});

step("the image is attached from the local disk", async (ctx: ComposerWorld) => {
  await settle(ctx);
  expect(attachmentNames(ctx)).toEqual(["bug.png"]);
  expect(ctx.localReads).toEqual([`${HOME}/Pictures/bug.png`]);
});

step("the prompt holds the prose without the path", async (ctx: World) => {
  await settle(ctx);
  const text = composer(ctx).text;
  expect(text).not.toContain("bug.png");
  expect(text).toContain("Why does");
  expect(text).toContain("look wrong?");
});

step("nothing is attached", async (ctx: ComposerWorld) => {
  await settle(ctx);
  expect(composer(ctx).attachments).toHaveLength(ctx.attachedBefore ?? 0);
});

// --- Attachment chips ------------------------------------------------------

async function attach(ctx: World, name: string): Promise<void> {
  ctx.host!.dispatch("composer.attach", { path: name });
  await settle(ctx);
}

// Given: attach it. Then: it is attached (and shown).
step("{string} is attached", async (ctx: World, name: string) => {
  if (ctx.stepType === "Outcome") await settle(ctx);
  else await attach(ctx, name);
  expect(attachmentNames(ctx)).toContain(name);
  expect(await snapshot(ctx)).toContain(`× ${attachmentLabel(ctx, name)}`);
});

step("the user attaches {string} again", async (ctx: World, name: string) => {
  await attach(ctx, name);
  expect(attachmentNames(ctx).filter((entry) => entry === name)).toHaveLength(1);
});

step(/^the status line says "([^"]*)" is already attached$/, async (ctx: World, name: string) => {
  await settle(ctx);
  expect((ctx.host!.state.get("status") as { text: string }).text).toBe(
    `${name} is already attached.`,
  );
});

step("the prompt has the most attachments a turn allows", async (ctx: World) => {
  for (let index = 0; index < PROVIDER_SEND_TURN_MAX_ATTACHMENTS; index += 1) {
    ctx.fake!.workspaceFiles.set(`shot-${index}.png`, PNG);
    ctx.host!.dispatch("composer.attach", { path: `shot-${index}.png` });
  }
  await settle(ctx);
  expect(composer(ctx).attachments).toHaveLength(PROVIDER_SEND_TURN_MAX_ATTACHMENTS);
});

step("the user attaches another image", async (ctx: World) => {
  ctx.fake!.workspaceFiles.set("one-more.png", PNG);
  await attach(ctx, "one-more.png");
});

step("the image is refused", async (ctx: World) => {
  expect(composer(ctx).attachments).toHaveLength(PROVIDER_SEND_TURN_MAX_ATTACHMENTS);
  expect(attachmentNames(ctx)).not.toContain("one-more.png");
});

step("the status line says how many images a turn can carry", async (ctx: World) => {
  expect((ctx.host!.state.get("status") as { text: string }).text).toContain(
    `up to ${PROVIDER_SEND_TURN_MAX_ATTACHMENTS} images`,
  );
});

step("the user removes the last attachment", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "remove last attachment");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("{string} is no longer attached", async (ctx: World, name: string) => {
  await settle(ctx);
  expect(attachmentNames(ctx)).not.toContain(name);
  expect(await snapshot(ctx)).not.toContain(`× ${clip(name, 12)}`);
});

step(
  "{string} is attached and the prompt contains {string}",
  async (ctx: World, name: string, text: string) => {
    await attach(ctx, name);
    await typeIntoPrompt(ctx, text);
  },
);

step("the user sends the reply", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the reply carries {string} and a bounded copy of {string}",
  async (ctx: World, text: string, name: string) => {
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[1]).toBe(text);
    const uploads = sent[0]!.args[2] as Array<{ name: string; sizeBytes: number; dataUrl: string }>;
    expect(uploads.map((upload) => upload.name)).toEqual([name]);
    expect(uploads[0]!.dataUrl.startsWith("data:image/")).toBe(true);
    const { PROVIDER_SEND_TURN_MAX_IMAGE_BYTES } = await import("@hal-c2/contracts");
    expect(uploads[0]!.sizeBytes).toBeLessThanOrEqual(PROVIDER_SEND_TURN_MAX_IMAGE_BYTES);
  },
);

// --- composer/*.feature -------------------------------------------------------

step("a project with an open thread", async (ctx: ComposerWorld) => {
  await openOnThread(ctx);
});

step("a thread whose agent is working on a turn", async (ctx: ComposerWorld) => {
  await openOnThread(ctx, running(thread()));
  expect(composer(ctx).isRunning).toBe(true);
});

// The MC answers the launch before the thread list has the thread, and another
// thread's news arrives in between (upstream #27522).
const MADE = "t-new";
const PROMPT = "Reply with one word";

const said = (id: string, role: string, text: string, streaming = false) => ({
  id,
  role,
  text,
  turnId: null,
  streaming,
  createdAt: "2026-01-01T00:00:01.000Z",
  updatedAt: "2026-01-01T00:00:01.000Z",
});

const madeDetail = (answer: string, streaming: boolean): OrchestrationThread =>
  ({
    ...thread(),
    id: MADE,
    title: PROMPT,
    session: { status: streaming ? "running" : "ready" },
    messages: [said("m1", "user", PROMPT), said("m2", "assistant", answer, streaming)],
  }) as unknown as OrchestrationThread;

step("the user sends {string} and the agent replies", async (ctx: ComposerWorld, text: string) => {
  ctx.fake!.override("createThread", async () => MADE as never);
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread")).toHaveLength(1);
});

step("the thread shows the agent's reply as it streams", async (ctx: ComposerWorld) => {
  const list = ctx.fake!.latestShell()!;
  ctx.fake!.emitShell({ ...list, threads: [...list.threads] });
  await settle(ctx);
  ctx.fake!.emitShell({
    ...list,
    threads: [...list.threads, { ...list.threads[0]!, id: MADE as never, title: PROMPT as never }],
  });
  ctx.fake!.emitThread(madeDetail("Sure", true));
  await settle(ctx);
  expect(composer(ctx).target).toBe(`thread:${MADE}`);
  expect(await snapshot(ctx)).toContain("Sure");
  ctx.fake!.emitThread(madeDetail("Sure thing", true));
  await settle(ctx);
  expect(await snapshot(ctx)).toContain("Sure thing");
});

step(
  "the reply is still shown after the user switches to another thread and back",
  async (ctx: ComposerWorld) => {
    ctx.fake!.emitThread(madeDetail("Sure thing", false));
    await settle(ctx);
    await pressKey(ctx, "Alt+Down");
    await settle(ctx);
    expect(composer(ctx).target).toBe("thread:t1");
    expect(await snapshot(ctx)).not.toContain("Sure thing");
    await pressKey(ctx, "Alt+Up");
    await settle(ctx);
    expect(composer(ctx).target).toBe(`thread:${MADE}`);
    expect(await snapshot(ctx)).toContain("Sure thing");
  },
);

step("the thread's provider is ready", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).selectedModel).not.toBeNull();
});

step("the user has typed {string}", async (ctx: ComposerWorld, text: string) => {
  await typeIntoPrompt(ctx, (ctx.typedText = text));
});

step(/^the user presses (Enter|Escape)( again)?$/, async (ctx: World, key: string) => {
  await pressKey(ctx, key === "Escape" ? "Esc" : key);
  await settle(ctx);
});

step("the user holds Escape", async (ctx: World) => {
  await holdKey(ctx, "escape");
  await settle(ctx);
});

// "\n" in a feature string is a line break.
const unescape = (text: string) => text.replace(/\\n/g, "\n");

// Given: type it. Then: the draft is exactly that.
step("the draft reads {string}", async (ctx: ComposerWorld, text: string) => {
  if (ctx.stepType === "Outcome") await expectPrompt(ctx, unescape(text));
  else await typeIntoPrompt(ctx, (ctx.typedText = text));
});

step("the draft is empty", async (ctx: World) => {
  await expectPrompt(ctx, "");
});

step("the composer is empty", async (ctx: World) => {
  await expectPrompt(ctx, "");
  expect(composer(ctx).attachments).toHaveLength(0);
});

step("the message {string} is sent to the agent", async (ctx: World, text: string) => {
  await settle(ctx);
  const sent = callsTo(ctx, "sendReply");
  expect(sent.map((call) => call.args[1])).toEqual([text]);
  expect(String((sent[0]!.args[0] as OrchestrationThread).id)).toBe("t1");
});

// --- Sending while a send is in flight

step("the user has sent {string}", async (ctx: ComposerWorld, text: string) => {
  let release!: () => void;
  const answered = new Promise<void>((resolve) => {
    release = resolve;
  });
  ctx.releaseSend = release;
  ctx.cleanups.push(() => release());
  ctx.fake!.override("sendReply", () => answered.then(() => undefined));
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  expect(callsTo(ctx, "sendReply").map((call) => call.args[1])).toEqual([text]);
});

step("the reply is still sending", (ctx: World) => {
  expect(composer(ctx).isSendBusy).toBe(true);
});

step(
  "the draft reads {string} after the send completes",
  async (ctx: ComposerWorld, text: string) => {
    ctx.releaseSend!();
    await settle(ctx);
    expect(composer(ctx).isSendBusy).toBe(false);
    await expectPrompt(ctx, text);
    expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  },
);

step("the user sends it and the MC rejects the message", async (ctx: World) => {
  ctx.fake!.override("sendReply", () => Promise.reject(new Error("turn rejected by the MC")));
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the user sees why the send failed", async (ctx: World) => {
  await settle(ctx);
  expect(String(findObject(ctx, "statusText").get("text"))).toContain("send failed");
  // The status line is short: the composer carries the whole reason.
  expect(composer(ctx).notice).toBe("Not sent: turn rejected by the MC");
  expect(geometry(findObject(ctx, "composerNotice")).visible).toBe(true);
  expect(await snapshot(ctx)).toContain("⚠ Not sent: turn rejected by the MC");
});

step("the draft reads {string} again", async (ctx: World, text: string) => {
  await expectPrompt(ctx, text);
});

// --- Drafts per thread

const TWO_THREADS = [
  {
    id: "t1",
    projectId: "p1",
    title: "Thread A",
    updatedAt: "2026-07-13T00:00:02.000Z",
    session: { status: "idle" },
    latestTurn: null,
  },
  {
    id: "t2",
    projectId: "p1",
    title: "Thread B",
    updatedAt: "2026-07-13T00:00:01.000Z",
    session: { status: "idle" },
    latestTurn: null,
  },
];

step("the user has typed {string} in thread A", async (ctx: ComposerWorld, text: string) => {
  ctx.fake!.emitShell(shell(TWO_THREADS as never));
  ctx.fake!.emitThread({
    ...thread(),
    id: "t2",
    title: "Thread B",
  } as unknown as OrchestrationThread);
  await settle(ctx);
  expect(composer(ctx).target).toBe("thread:t1");
  await typeIntoPrompt(ctx, text);
});

step("the user switches to thread B and back to thread A", async (ctx: ComposerWorld) => {
  await pressKey(ctx, "Alt+Down");
  await settle(ctx);
  expect(composer(ctx).target).toBe("thread:t2");
  ctx.threadBDraft = composer(ctx).text;
  await pressKey(ctx, "Alt+Up");
  await settle(ctx);
  expect(composer(ctx).target).toBe("thread:t1");
});

step("thread A's draft reads {string}", async (ctx: World, text: string) => {
  await expectPrompt(ctx, text);
});

step("thread B's draft is empty", (ctx: ComposerWorld) => {
  expect(ctx.threadBDraft).toBe("");
});

// --- A draft moved between projects -----------------------------------------

/** "shop" (p1, the open thread's) and "docs" (p2), each with its own new-thread defaults. */
const DEFAULTS_PROJECTS = [
  {
    ...project,
    title: "shop",
    newThreadModelSelection: { instanceId: "codex", model: "gpt-5" },
    newThreadRuntimeMode: "full-access",
  },
  {
    ...project,
    id: "p2",
    title: "docs",
    workspaceRoot: "/workspace/docs",
    newThreadModelSelection: { instanceId: "claude", model: "opus" },
    newThreadRuntimeMode: "approval-required",
  },
];

step(
  "the projects {string} and {string} start new threads on different models and access",
  async (ctx: World) => {
    ctx.fake!.emitShell(shell(undefined, DEFAULTS_PROJECTS as never));
    await settle(ctx);
  },
);

step("{string} is on a machine that runs only {string}", async (ctx: World) => {
  const [shop, docs] = DEFAULTS_PROJECTS;
  ctx.fake!.emitShell(shell(undefined, [shop, { ...docs, machineId: "laptop" }] as never));
  ctx.fake!.override("getServerConfig", async (cwd) => {
    const runs = PROVIDERS.filter((provider) => provider.instanceId === "claude");
    return {
      settings: DEFAULT_SERVER_SETTINGS,
      providers: cwd === docs!.workspaceRoot ? runs : PROVIDERS,
    } as never;
  });
  await settle(ctx);
});

/** The questions about what a machine runs, oldest first, each still to be answered. */
type Asked = World & {
  asks?: Array<PromiseWithResolvers<ReadonlyArray<ServerProvider>>>;
  placements?: Array<(placement?: { environmentId: string; projectId: string }) => void>;
};

step("{string} is on a machine that has not said what it runs", async (ctx: Asked) => {
  const [shop, docs] = DEFAULTS_PROJECTS;
  ctx.fake!.emitShell(shell(undefined, [shop, { ...docs, machineId: "laptop" }] as never));
  const asks = (ctx.asks = []) as NonNullable<Asked["asks"]>;
  // The host is not idle while that question is out: don't wait for it to be.
  ctx.held = 1;
  ctx.cleanups.push(() => asks.forEach((ask) => ask.resolve([])));
  ctx.fake!.override("getServerConfig", async () => {
    const ask = Promise.withResolvers<ReadonlyArray<ServerProvider>>();
    asks.push(ask);
    return { settings: DEFAULT_SERVER_SETTINGS, providers: await ask.promise } as never;
  });
  await settle(ctx);
});

const runsOnly = (instanceId: string) =>
  PROVIDERS.filter((provider) => provider.instanceId === instanceId);

step("that machine says it runs only {string}", async (ctx: Asked) => {
  ctx.asks!.at(-1)!.resolve(runsOnly("claude"));
  ctx.held = 0;
  await settle(ctx);
});

step("the first question about that machine is answered late", async (ctx: Asked) => {
  expect(ctx.asks!.length).toBeGreaterThan(1);
  ctx.asks![0]!.resolve(runsOnly("claude"));
  await settle(ctx);
});

step("asking that machine what it runs fails", async (ctx: Asked) => {
  ctx.asks!.at(-1)!.reject(new Error("the laptop is unreachable"));
  await settle(ctx);
});

step(
  "each project is on its own machine, and the MC has yet to place a new thread",
  async (ctx: Asked) => {
    const [shop, docs] = DEFAULTS_PROJECTS;
    ctx.fake!.emitShell({
      ...shell(undefined, [
        { ...shop, machineId: "main" },
        { ...docs, machineId: "laptop" },
      ] as never),
      machines: ["main", "laptop"].map((id) => ({ id, label: id, online: true })),
    } as never);
    const placements = (ctx.placements = []) as NonNullable<Asked["placements"]>;
    ctx.cleanups.push(() => placements.forEach((answer) => answer()));
    ctx.fake!.override("placeThread", (asked) => {
      ctx.held = 1;
      return new Promise((resolve) => placements.push((placement) => resolve(placement ?? asked)));
    });
    await settle(ctx);
  },
);

step("the user starts another new thread while that one is being made", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect((ctx.host!.state.get("newThread") as TuiNewThreadState).projectName).toBe("shop");
});

step("the MC places the thread where the user asked", async (ctx: Asked) => {
  ctx.placements!.shift()!();
  ctx.held = 0;
  await settle(ctx);
});

step("the MC places the thread in {string}", async (ctx: Asked, title: string) => {
  const placed = DEFAULTS_PROJECTS.find((candidate) => candidate.title === title)!;
  ctx.placements!.shift()!({
    environmentId: title === "shop" ? "main" : "laptop",
    projectId: placed.id,
  });
  ctx.held = 0;
  await settle(ctx);
});

step("no thread is created", (ctx: World) => {
  expect(callsTo(ctx, "createThread")).toEqual([]);
});

step("the user is starting a new thread in {string}", async (ctx: World, title: string) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  const draft = ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  expect(draft?.projectName).toBe(title);
});

/** Choose the row of an open picker whose label is exactly `label`. */
async function pickFrom(ctx: World, command: string, label: string): Promise<void> {
  await chooseCommand(ctx, command);
  const picker = ctx.host!.state.get("select") as {
    readonly options: ReadonlyArray<{ readonly label: string }>;
    readonly index: number;
  };
  const target = picker.options.findIndex((option) => option.label === label);
  expect(target, `no "${label}" in the picker`).toBeGreaterThanOrEqual(0);
  for (let i = picker.index; i < target; i += 1) await pressKey(ctx, "Down");
  for (let i = picker.index; i > target; i -= 1) await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step("the user moves the draft to {string}", async (ctx: World, title: string) => {
  await pickFrom(ctx, "Change project", title);
});
step("the user picks the draft's model {string}", async (ctx: World, model: string) => {
  await pickFrom(ctx, "Change model", model);
});
step("the user picks the draft's access {string}", async (ctx: World, access: string) => {
  await pickFrom(ctx, "Change runtime access", access);
});

step(
  "the draft shows the model {string} and the access {string}",
  async (ctx: World, model: string, access: string) => {
    await settle(ctx);
    const read = (chip: StyledText) => chip.chunks.map((chunk) => chunk.text).join("");
    const { footer } = composer(ctx);
    // The chip drops the "GPT-" of a longer name.
    expect(read(footer.model)).toBe(`model ${model === "GPT-5 Codex" ? "5 Codex" : model} ▾`);
    expect(read(footer.access)).toContain(access);
  },
);

step("the user sends the task {string}", async (ctx: World, text: string) => {
  await typeText(ctx, text);
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the thread starts in {string} on {string} with {string} access",
  (ctx: World, title: string, model: string, access: string) => {
    const created = callsTo(ctx, "createThread");
    expect(created).toHaveLength(1);
    const slugs: Record<string, string> = {
      Opus: "opus",
      "GPT-5": "gpt-5",
      "GPT-5 Codex": "gpt-5-codex",
    };
    const modes: Record<string, string> = {
      Supervised: "approval-required",
      "Full access": "full-access",
    };
    expect(created[0]!.args[0]).toMatchObject({
      projectId: DEFAULTS_PROJECTS.find((candidate) => candidate.title === title)!.id,
      modelSelection: { model: slugs[model] },
      runtimeMode: modes[access],
    });
  },
);

// --- New threads

step("the user is starting a new thread in the project", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  const draft = ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  expect(draft?.projectKey).toBe(projectKey("p1"));
});

step("the user sends {string}", async (ctx: World, text: string) => {
  // A Background that only names the thread the user is looking at: open it, empty.
  if (!ctx.app && "subject" in ctx) await openSearchable(ctx, []);
  await typeText(ctx, text);
  await settle(ctx);
  // A "/" opens the provider's command menu and what follows narrows it: Enter picks the
  // command. Otherwise the text is in the prompt and Enter sends it.
  const picker = ctx.host!.state.get("select") as { open: boolean };
  if (!picker.open) expect(composer(ctx).text).toContain(text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("a thread titled from {string} is created", async (ctx: World, text: string) => {
  const created = callsTo(ctx, "createThread");
  expect(created).toHaveLength(1);
  expect(created[0]!.args[0]).toMatchObject({ projectId: "p1", title: text });
  expect(ctx.host!.state.get("newThread")).toBeNull();
});

step("its first turn starts with that message", (ctx: World) => {
  const [input] = callsTo(ctx, "createThread")[0]!.args as [
    { title: string; firstMessage: string },
  ];
  expect(input.firstMessage).toBe(input.title);
  expect(callsTo(ctx, "sendReply")).toHaveLength(0);
});

// --- Escape on a running turn

step("the turn is still running", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).isRunning).toBe(true);
  expect(callsTo(ctx, "interrupt")).toHaveLength(0);
});

step("the running turn is interrupted", async (ctx: World) => {
  await settle(ctx);
  expect(callsTo(ctx, "interrupt").map((call) => String(call.args[0]))).toEqual(["t1"]);
});

// --- Outside editor

step("the user's editor is set in VISUAL or EDITOR", (ctx: ComposerWorld) => {
  ctx.editorEnv!.VISUAL = "nvim";
});

step(
  "the user opens the draft in their editor and saves {string}",
  async (ctx: ComposerWorld, text: string) => {
    await saveInEditor(ctx, `${unescape(text)}\n\n\n`);
    expect(ctx.editorRuns![0]!.command.cmd).toBe("nvim");
  },
);

step("the draft reads the saved text without trailing blank lines", async (ctx: World) => {
  await expectPrompt(ctx, "start\nmore");
});

step(
  "the user saves a line naming {string} from their editor",
  async (ctx: ComposerWorld, path: string) => {
    ctx.editorEnv!.EDITOR = "vi";
    ctx.fake!.workspaceFiles.set(path, PNG);
    ctx.fake!.workspaceFiles.set(path.replace(/^\.\//, ""), PNG);
    await saveInEditor(ctx, `Why is this broken?\n${path}`);
  },
);

step("that line is not part of the prompt text", async (ctx: World) => {
  await expectPrompt(ctx, "Why is this broken?");
});

// --- Attachments

step("the draft carries {string}", async (ctx: ComposerWorld, name: string) => {
  if (ctx.stepType === "Outcome") {
    await settle(ctx);
    expect(attachmentNames(ctx)).toContain(name);
    return;
  }
  ctx.fake!.workspaceFiles.set(name, PNG);
  await typeIntoPrompt(ctx, (ctx.typedText = "What is wrong here?"));
  await attach(ctx, name);
  expect(attachmentNames(ctx)).toEqual([name]);
});

// --- A message of only images ------------------------------------------------

/** What an agent is given for a message with attachments and no words (`HalC2.ComposerContext`). */
const FILES_ONLY =
  "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]";

/** The prompt the MC gives the agent for a message, by the rule of its `for_provider/3`. */
function promptFor(text: string, attachments: ReadonlyArray<unknown>): string {
  const references = collectComposerContextReferences(text);
  const words = replaceComposerContextReferences(text, () => "").trim();
  const wordless = words === "" && references.every((reference) => reference.kind === "image");
  return attachments.length > 0 && wordless ? FILES_ONLY : text;
}

interface ImagesWorld extends ComposerWorld {
  /** The words drafted beside the image, and each message sent with them. */
  words?: string;
  sentMessages?: Array<{ text: string; attachments: ReadonlyArray<{ name: string }> }>;
}

async function draftImage(ctx: ImagesWorld, name: string): Promise<void> {
  if (ctx.words) await typeIntoPrompt(ctx, ctx.words);
  await attach(ctx, name);
  expect(attachmentNames(ctx)).toEqual([name]);
  expect(composer(ctx).text).toBe(ctx.words!);
}

step(
  /^the draft carries "([^"]*)" and (no text|only a reference to it|a reference to "[^"]*"|"[^"]*")$/,
  async (ctx: ImagesWorld, name: string, text: string) => {
    ctx.fake!.workspaceFiles.set(name, PNG);
    const quoted = /"([^"]*)"$/.exec(text)?.[1];
    if (text === "no text") ctx.words = "";
    else if (text === "only a reference to it")
      ctx.words = formatComposerContextReference({
        kind: "image",
        contextId: "bug" as never,
        label: name,
      });
    else ctx.words = text.startsWith("a reference") ? `@${quoted}` : quoted!;
    await draftImage(ctx, name);
  },
);

step("the user sends it, in a thread or as a new task", async (ctx: ImagesWorld) => {
  const name = attachmentNames(ctx)[0]!;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  const [, text, attachments] = callsTo(ctx, "sendReply")[0]!.args as [never, string, never];

  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await draftImage(ctx, name);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread")).toHaveLength(1);
  const task = callsTo(ctx, "createThread")[0]!.args[0] as {
    firstMessage: string;
    attachments: never;
  };
  ctx.sentMessages = [
    { text, attachments },
    { text: task.firstMessage, attachments: task.attachments },
  ];
});

step(
  /^the agent receives (the prompt saying the user attached files without more text|the message unchanged)$/,
  (ctx: ImagesWorld, prompt: string) => {
    for (const sent of ctx.sentMessages!) {
      // The message keeps the user's own words: the MC writes the prompt, for the agent only.
      expect(sent.text).toBe(ctx.words!);
      expect(promptFor(sent.text, sent.attachments)).toBe(
        prompt === "the message unchanged" ? ctx.words! : FILES_ONLY,
      );
    }
  },
);

step("{string} stays attached to the message", (ctx: ImagesWorld, name: string) => {
  const dataUrl = `data:image/png;base64,${Buffer.from(PNG).toString("base64")}`;
  expect(ctx.sentMessages).toHaveLength(2);
  for (const sent of ctx.sentMessages!) {
    expect(sent.attachments).toEqual([expect.objectContaining({ type: "image", name, dataUrl })]);
  }
});

/** Remove the named attachment from the draft (the palette's "remove last attachment"). */
export async function removeAttachment(ctx: World, name: string): Promise<void> {
  expect(attachmentNames(ctx).at(-1)).toBe(name);
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "remove last attachment");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step("the draft carries no attachments", async (ctx: World) => {
  await settle(ctx);
  expect(composer(ctx).attachments).toHaveLength(0);
  await snapshot(ctx);
  expect(findObject(ctx, "composerAttachments").get("visible")).toBe(false);
});

step("the typed text is unchanged", async (ctx: ComposerWorld) => {
  await expectPrompt(ctx, ctx.typedText ?? "");
});

step(/^the user pastes (.+) into the prompt$/, async (ctx: ComposerWorld, raw: string) => {
  const pasted = raw.trim();
  const path = (pasted.match(/^'([^']+)'/)?.[1] ?? pasted.split(" ")[0])!;
  if (path.startsWith("/")) ctx.localImages!.set(path, PNG);
  else if (path.startsWith("~/")) ctx.localImages!.set(`${HOME}${path.slice(1)}`, PNG);
  else ctx.fake!.workspaceFiles.set(path, PNG);
  await pasteText(ctx, pasted);
});

step("the prompt text reads {string}", async (ctx: World, text: string) => {
  await expectPrompt(ctx, text);
});

step("the terminal can read images from the clipboard", (ctx: ComposerWorld) => {
  expect(ctx.kittyKeyboard).toBe(true);
  ctx.clipboardImage = { bytes: PNG, mimeType: "image/png" };
});

step("the user pastes an image", async (ctx: ComposerWorld) => {
  await pasteBytes(ctx, ctx.clipboardImage!.bytes, ctx.clipboardImage!.mimeType);
});

/** From now on an image takes until `finishImage` to load. */
export function holdImages(ctx: ComposerWorld): void {
  ctx.heldImages = [];
  ctx.held = (ctx.held ?? 0) + 1;
}

/** Let the `at`th image still loading finish. */
export async function finishImage(ctx: ComposerWorld, at = 0): Promise<void> {
  const [image] = ctx.heldImages!.splice(at, 1);
  image!.finish();
  // Its own decoding, however long: `settle` waits for no other image while one is held.
  await image!.read.catch(() => undefined);
  if (ctx.heldImages!.length === 0) {
    delete ctx.heldImages;
    ctx.held = ctx.held! - 1;
  }
  await settle(ctx);
}

step(
  "the user pastes an image and types {string} before it finishes loading",
  async (ctx: ComposerWorld, text: string) => {
    holdImages(ctx);
    await pasteBytes(ctx, PNG, "image/png");
    await typeIntoPrompt(ctx, text);
    expect(attachmentNames(ctx)).toEqual([]);
    // Sent now, the message would go without its image: it waits, and nothing is lost.
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "sendReply")).toEqual([]);
    await expectPrompt(ctx, text);
    expect(statusText(ctx)).toContain("Still adding an image");
    // A second image that loads sooner does not take the first one's place.
    await pasteBytes(ctx, PNG, "image/png");
    await finishImage(ctx, 1);
    expect(attachmentNames(ctx)).toEqual(["clipboard-image-2.png"]);
    await finishImage(ctx);
  },
);

step(
  "the image precedes {string} and typing continues after {string}",
  async (ctx: ComposerWorld, before: string, after: string) => {
    const names = ["clipboard-image-1.png", "clipboard-image-2.png"];
    expect(attachmentNames(ctx)).toEqual(names);
    await expectPrompt(ctx, before);
    const screen = await snapshot(ctx);
    const image = screen.indexOf(`× ${attachmentLabel(ctx, names[0]!)}`);
    expect(image).toBeGreaterThan(-1);
    expect(screen.indexOf(before, image)).toBeGreaterThan(image);
    await typeText(ctx, " there");
    await expectPrompt(ctx, `${after} there`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(JSON.stringify(sent[0]!.args)).toContain(`${after} there`);
    expect(
      [...JSON.stringify(sent[0]!.args).matchAll(/"name":"([^"]+)"/g)].map((m) => m[1]),
    ).toEqual(names);
  },
);

step("a clipboard image is attached to the draft", async (ctx: World) => {
  await settle(ctx);
  expect(attachmentNames(ctx)).toEqual(["clipboard-image-1.png"]);
});

step(/^the user tries to attach (.+)$/, async (ctx: ComposerWorld, image: string) => {
  const files = ctx.fake!.workspaceFiles;
  switch (image) {
    case "a 12 MB photo":
      files.set("photo.png", new Uint8Array(12 * 1024 * 1024));
      await attach(ctx, "photo.png");
      return;
    case "an empty image file":
      files.set("empty.png", new Uint8Array(0));
      await attach(ctx, "empty.png");
      return;
    case "a file that is not a supported image":
      files.set("notes.txt", new TextEncoder().encode("notes"));
      await attach(ctx, "notes.txt");
      return;
    case "an image that is already attached":
      files.set("bug.png", PNG);
      await attach(ctx, "bug.png");
      ctx.attachedBefore = 1;
      await attach(ctx, "bug.png");
      return;
    case "a 101st image":
      for (let index = 0; index < PROVIDER_SEND_TURN_MAX_ATTACHMENTS; index += 1) {
        files.set(`shot-${index}.png`, PNG);
        ctx.host!.dispatch("composer.attach", { path: `shot-${index}.png` });
      }
      await settle(ctx);
      ctx.attachedBefore = PROVIDER_SEND_TURN_MAX_ATTACHMENTS;
      files.set("one-more.png", PNG);
      await attach(ctx, "one-more.png");
      return;
    default:
      throw new Error(`unknown image "${image}"`);
  }
});

// --- Prompt recall

step("the user sent {string} earlier in this thread", async (ctx: World, text: string) => {
  const at = "2026-07-13T00:00:01.000Z";
  const message = (id: string, role: string, body: string) => ({
    id,
    role,
    text: body,
    turnId: null,
    streaming: false,
    createdAt: at,
    updatedAt: at,
  });
  if (!ctx.host) await openOnThread(ctx);
  await updateThread(ctx, (detail) => ({
    ...detail,
    messages: [
      message("m1", "user", "Read the README"),
      message("m2", "assistant", "Done."),
      message("m3", "user", text),
      message("m4", "assistant", "All green."),
    ] as unknown as OrchestrationThread["messages"],
  }));
});

step("the user asks for the previous prompt in an empty prompt", async (ctx: World) => {
  expect(composer(ctx).text).toBe("");
  await pressKey(ctx, "Up");
  await settle(ctx);
});

// --- The OpenTUI client's look ----------------------------------------------
// ChatComposer, ComposerDock and ComposerFooter: a rounded faint box, the
// footer's chips and primary action, the checkout under the box.

type Colour = "accent" | "dim" | "text" | "faint" | "error";
const colour = (name: string) => THEME[name as Colour];

/** The composer's rows inside its border and padding, cut before the footer. */
async function composerBody(ctx: World): Promise<string[]> {
  const rows = await objectRows(ctx, "composer");
  const frame = rectOf(ctx, "composer");
  const footer = rectOf(ctx, "composerFooter");
  return rows.slice(1, footer.y - frame.y).map((row) => [...row].slice(2, -2).join(""));
}

/** The composer's inner rows (inside the border and padding), footer included. */
async function composerInner(ctx: World): Promise<string[]> {
  const rows = await objectRows(ctx, "composer");
  return rows.slice(1, -1).map((row) => [...row].slice(2, -2).join(""));
}

/** An inner row that starts with `left` and ends with `right` at the inner right edge. */
function expectSpread(row: string | undefined, left: string, right: string): void {
  expect(row).toBeDefined();
  expect(row!.startsWith(left)).toBe(true);
  expect(row!.endsWith(right)).toBe(true);
}

step("the composer reads:", async (ctx: World, expected: string) => {
  expect(block(await composerBody(ctx))).toBe(block(expected.split("\n")));
});

step("the composer is framed by a rounded border in the faint colour", async (ctx: World) => {
  const { x, y, width, height } = rectOf(ctx, "composer");
  for (const [cx, cy, glyph] of [
    [x, y, "╭"],
    [x + width - 1, y, "╮"],
    [x, y + height - 1, "╰"],
    [x + width - 1, y + height - 1, "╯"],
  ] as const) {
    const cell = await cellAt(ctx, cx, cy);
    expect(cell.text).toBe(glyph);
    expectColour(cell.span.fg, THEME.faint);
  }
});

step(
  "the composer is centred under the conversation, one column in from each side",
  async (ctx: World) => {
    const pane = rectOf(ctx, "conversationPane");
    const frame = rectOf(ctx, "composer");
    expect(frame.x).toBe(pane.x + 1);
    expect(frame.x + frame.width).toBe(pane.x + pane.width - 1);
    expect(frame.y).toBeGreaterThanOrEqual(pane.y + pane.height);
  },
);

step(
  "the composer shows the model, then the effort, then the access level, then plan or build",
  async (ctx: World) => {
    await snapshot(ctx);
    const [model, effort, access, mode] = [
      "composerModel",
      "composerEffort",
      "composerAccess",
      "composerMode",
    ].map((name) => rectOf(ctx, name));
    expect(new Set([model!.y, effort!.y, access!.y, mode!.y]).size).toBe(1);
    expect(model!.x).toBeLessThan(effort!.x);
    expect(effort!.x).toBeLessThan(access!.x);
    expect(access!.x).toBeLessThan(mode!.x);
  },
);

step(
  "the composer footer reads {string} with {string} at the right",
  async (ctx: World, left: string, right: string) => {
    const inner = await composerInner(ctx);
    expectSpread(
      inner.find((row) => row.includes(right)),
      left,
      right,
    );
  },
);

step(
  "the footer's separators are faint, its captions dim and its values in the text colour",
  async (ctx: World) => {
    const row = "effort Medium";
    expectColour((await cellOn(ctx, row, "│")).span.fg, THEME.faint);
    for (const caption of ["model", "effort", "^O", "^B"]) {
      const at = await textAt(ctx, `${caption} `);
      expectColour((await cellAt(ctx, at.x, at.y)).span.fg, THEME.dim);
    }
    for (const value of ["GPT-5", "Medium", composer(ctx).runtimeModeLabel, "Build"]) {
      const at = await textAt(ctx, value);
      expectColour((await cellAt(ctx, at.x, at.y)).span.fg, THEME.text);
    }
  },
);

step("{string} is in the {word} colour", async (ctx: World, text: string, name: string) => {
  const at = await textAt(ctx, text);
  expectColour((await cellAt(ctx, at.x, at.y)).span.fg, colour(name));
});

step("the primary action reads {string}", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(shownText(composer(ctx).footer.primary)).toBe(text);
  expect((await composerInner(ctx)).some((row) => row.trimEnd().endsWith(text))).toBe(true);
});

step(
  "the composer footer's first row reads {string} with {string} at the right",
  async (ctx: World, left: string, right: string) => {
    const inner = await composerInner(ctx);
    expectSpread(
      inner.find((row) => row.startsWith(left)),
      left,
      right,
    );
  },
);

step("its second row has {string} at the right", async (ctx: World, right: string) => {
  const inner = await composerInner(ctx);
  const first = inner.findIndex((row) => row.startsWith("model "));
  expect(inner[first + 1]!.endsWith(right)).toBe(true);
});

step("the prompt placeholder reads {string}", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(composer(ctx).placeholder).toBe(text);
  expect(findObject(ctx, "composerInput").get("placeholderText")).toBe(text);
  const words = text.split(" ").slice(0, 3).join(" ");
  expect((await composerBody(ctx)).join("\n")).toContain(words);
});

step(
  "under the composer {string} is on the left and {string} on the right in the dim colour",
  async (ctx: World, left: string, right: string) => {
    await settle(ctx);
    const frame = rectOf(ctx, "composer");
    const [row] = await objectRows(ctx, "composerContext");
    const context = rectOf(ctx, "composerContext");
    expect(context.y).toBe(frame.y + frame.height);
    const inner = [...row!].slice(1, -1).join("");
    expectSpread(inner, left, right);
    for (const text of [left, right]) {
      const at = await textAt(ctx, text);
      expect(at.y).toBe(context.y);
      expectColour((await cellAt(ctx, at.x, at.y)).span.fg, THEME.dim);
    }
  },
);

step("no new-thread form is shown", async (ctx: World) => {
  expect(() => findObject(ctx, "newThreadForm")).toThrow();
  expect(await snapshot(ctx)).not.toContain("─ New thread");
});

step("the user clicks {string}", async (ctx: World, text: string) => {
  // The app is up and connected before the user reaches for the mouse.
  await ui(ctx);
  await clickText(ctx, text);
  await settle(ctx);
});

step(
  "the picker offers {string} and {string}",
  async (ctx: World, first: string, second: string) => {
    await settle(ctx);
    const picker = ctx.host!.state.get("select") as {
      kind: string;
      options: Array<{ label: string }>;
    };
    expect(picker.kind).toBe("workspace");
    expect(picker.options.map((option) => option.label)).toEqual([first, second]);
    const screen = await snapshot(ctx);
    expect(screen).toContain(first);
    expect(screen).toContain(second);
  },
);

step("the branch picker opens", async (ctx: World) => {
  await settle(ctx);
  expect((ctx.host!.state.get("select") as { kind: string }).kind).toBe("branch");
});

step(
  "the thread works in the project's checkout on {string}",
  async (ctx: World, branch: string) => {
    ctx.fake!.setVcsStatus(vcsStatus({ refName: branch }));
    await settle(ctx);
  },
);

step(
  "the composer reads {string} in the accent colour, then the placeholder in the dim colour",
  async (ctx: World, caption: string) => {
    await settle(ctx);
    const row = rectOf(ctx, "composerCaption");
    const at = await textAt(ctx, caption.trimEnd());
    expect(at.y).toBe(row.y);
    expectColour((await cellAt(ctx, at.x, at.y)).span.fg, THEME.accent);
    const placeholder = composer(ctx).placeholder;
    const rest = await textAt(ctx, placeholder.slice(0, 12));
    expect(rest).toEqual({ x: at.x + [...caption].length, y: at.y });
    expectColour((await cellAt(ctx, rest.x, rest.y)).span.fg, THEME.dim);
  },
);

step(
  "the composer shows {string} with the {string} in the accent colour",
  async (ctx: World, chip: string, glyph: string) => {
    expect(await snapshot(ctx)).toContain(chip);
    expectColour((await cellOn(ctx, chip, glyph)).span.fg, THEME.accent);
  },
);

step("five images are attached", async (ctx: ComposerWorld) => {
  for (const name of ["one", "two", "three", "four", "five"]) {
    ctx.fake!.workspaceFiles.set(`${name}.png`, PNG);
    await attach(ctx, `${name}.png`);
  }
  expect(attachmentNames(ctx)).toHaveLength(5);
});

step(
  "the composer shows four of them and {string} in the dim colour",
  async (ctx: World, more: string) => {
    const screen = await snapshot(ctx);
    const shown = ["one", "two", "three", "four", "five"].filter((name) =>
      screen.includes(`× ${name}.png`),
    );
    expect(shown).toEqual(["one", "two", "three", "four"]);
    const at = await textAt(ctx, more);
    expectColour((await cellAt(ctx, at.x, at.y)).span.fg, THEME.dim);
  },
);

// --- A message on its way until its MC takes it

step("the user sends it before the MC answers", async (ctx: ComposerWorld) => {
  let release!: () => void;
  const answered = new Promise<void>((resolve) => {
    release = resolve;
  });
  ctx.releaseSend = release;
  ctx.cleanups.push(() => release());
  ctx.fake!.override("sendReply", () => answered.then(() => undefined));
  // The host does not settle while the send is out: settle only draws.
  ctx.held = (ctx.held ?? 0) + 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
});

step("the thread says the message is sending", async (ctx: World) => {
  await settle(ctx);
  expect(geometry(findObject(ctx, "sendingIndicator")).visible).toBe(true);
  expect(await snapshot(ctx)).toContain("Sending…");
});

step("the MC takes the message", async (ctx: ComposerWorld) => {
  ctx.releaseSend!();
  ctx.held = (ctx.held ?? 1) - 1;
  await settle(ctx);
});

step("the thread no longer says the message is sending", async (ctx: World) => {
  await settle(ctx);
  expect(geometry(findObject(ctx, "sendingIndicator")).visible).toBe(false);
  expect(await snapshot(ctx)).not.toContain("Sending…");
});

// --- Stopping the turn without a queued edit or the draft being in the way

step("the user is editing the queued message {string}", async (ctx: World, text: string) => {
  await updateThread(ctx, (detail) => ({
    ...detail,
    messages: [
      ...detail.messages,
      message("queued-a", "user", text, 6, {
        queued: { runId: "run-a", position: 1, held: false },
      } as never),
    ],
  }));
  ctx.host!.dispatch("composer.queue.edit", { runId: "run-a" });
  await settle(ctx);
  expect(composer(ctx).text).toBe(text);
});

step(/^the user stops the turn with (the palette|the leader and "i")$/, async (ctx: World, way) => {
  if (way === "the palette") await chooseCommand(ctx, "Stop the turn");
  else {
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "i");
  }
  await settle(ctx);
});

step(
  "the prompt is still editing the queued message {string}",
  async (ctx: World, text: string) => {
    await settle(ctx);
    expect(composer(ctx).text).toBe(text);
    expect(await snapshot(ctx)).toContain("editing queued message · Esc to cancel");
  },
);

step("the running turn ends", async (ctx: World) => {
  await updateThread(ctx, (detail) => ({
    ...detail,
    session: { ...(detail.session as object), status: "ready" } as never,
  }));
});

step("the palette offers {string}", async (ctx: World, name: string) => {
  // The leader opens it from a question's form too, where ^K is not bound.
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "k");
  await typeText(ctx, name);
  await settle(ctx);
  const palette = ctx.host!.state.get("palette") as { commands: Array<{ title: string }> };
  expect(palette.commands.map((command) => command.title)).toContain(name);
  await pressKey(ctx, "Esc");
});
