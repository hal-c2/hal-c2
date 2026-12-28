// composer/queue-and-steer.feature: an edit of a queued message holds the whole message, and
// what happens to it when the message leaves the queue under the edit.
import { expect } from "bun:test";

import type {
  ChatAttachment,
  KnownComposerContextRecord,
  OrchestrationThread,
} from "@hal-c2/contracts";
import type { OrchestrationShellSnapshot } from "../../../src/connection.ts";
import { formatComposerContextReference } from "@hal-c2/shared/composerContextReferences";

import { step } from "../../steps.ts";
import { fileLink } from "../../../src/fileMentions.ts";
import { formatAssistantCitationLink } from "../../../src/citation.ts";
import type { World } from "../world.ts";
import { pasteText, settle } from "../world.ts";
import { shell, thread } from "../fakeClient.ts";
import { message } from "../threadWorld.ts";
import {
  callsTo,
  composer,
  removeAttachment,
  seedLocalFiles,
  type ComposerWorld,
  updateThread,
} from "./composer.steps.ts";

interface EditWorld extends ComposerWorld {
  /** The prompt as the open edit left it, before its message left the queue. */
  recovered?: Array<{ how: string; state: Shown }>;
  choice?: { model: string | null; mode: string };
}

const file = (name: string, id = `thread-1-${name.replace(/\W/g, "-")}`) =>
  ({ type: "file", id, name, mimeType: "text/plain", sizeBytes: 12 }) as unknown as ChatAttachment;

const NOTE = {
  version: 1,
  contextId: "ctx_review1",
  label: "src/auth.ts L10-L14",
  kind: "review-comment",
  sectionId: "s1",
  sectionTitle: "Changes",
  filePath: "src/auth.ts",
  startIndex: 10,
  endIndex: 14,
  rangeLabel: "L10-L14",
  text: "Check the expiry too.",
  diff: "+const token = read();",
} as unknown as KnownComposerContextRecord;

const QUOTE = {
  version: 1,
  environmentId: "env-local",
  threadId: "t1",
  messageId: "m-reply",
  text: "The cart has no tax.",
  start: 0,
  end: 20,
  prefix: "",
  suffix: "",
  comment: "add it",
} as never;

/** `@src/cart.ts` as a message carries it. */
const MENTION = fileLink("src/cart.ts");
const RICH_TEXT = [
  `check ${MENTION}`,
  formatComposerContextReference(NOTE),
  formatAssistantCitationLink(QUOTE),
].join("\n\n");

const RUN = "run-edited";

/** The queued message, or the thread without it in its queue: started, or cancelled. */
async function queued(
  ctx: World,
  state: "queued" | "started" | "cancelled",
  fields: { text: string; attachments: ChatAttachment[]; context?: unknown },
) {
  await updateThread(
    ctx,
    (detail) =>
      ({
        ...detail,
        messages: [
          ...detail.messages.filter((m) => m.id !== "queued-edited"),
          ...(state === "cancelled"
            ? []
            : [
                message("queued-edited", "user", fields.text, 5, {
                  attachments: fields.attachments,
                  ...(fields.context ? { context: fields.context } : {}),
                  ...(state === "queued"
                    ? { queued: { runId: RUN, position: 1, held: false } }
                    : {}),
                } as never),
              ]),
        ],
      }) as unknown as OrchestrationThread,
  );
}

const RICH = {
  text: RICH_TEXT,
  attachments: [file("trace.log")],
  context: { version: 1, records: [NOTE] },
};

/** What the prompt shows of the message it holds. */
function shown(ctx: World) {
  const state = composer(ctx);
  return {
    text: state.text,
    mentions: state.references.map((entry) => entry.path),
    context: state.contexts.map((entry) => entry.kind),
    replies: state.citations.map((entry) => entry.commented),
    files: state.attachments.map((entry) => entry.name),
  };
}
type Shown = ReturnType<typeof shown>;

async function startEdit(ctx: World, text?: string) {
  ctx.host!.dispatch("composer.queue.edit", { runId: RUN });
  await settle(ctx);
  if (text !== undefined) ctx.host!.dispatch("composer.text.set", { text });
  await settle(ctx);
}

const EDITED = "check @src/cart.ts and the totals";

step(
  "the user is editing a queued message and the thread draft is empty",
  async (ctx: EditWorld) => {
    // What the user chose for the thread, which the edit must not touch.
    ctx.host!.dispatch("composer.interactionMode.set", { mode: "plan" });
    await settle(ctx);
    ctx.choice = { model: composer(ctx).selectedModel, mode: composer(ctx).interactionMode };
    expect(ctx.choice.mode).toBe("plan");
    expect(composer(ctx).text).toBe("");
    await queued(ctx, "queued", RICH);
    await startEdit(ctx, EDITED);
  },
);

step("the queued message starts or is cancelled elsewhere", async (ctx: EditWorld) => {
  ctx.recovered = [];
  for (const how of ["started", "cancelled"] as const) {
    await queued(ctx, how, RICH);
    ctx.recovered.push({ how, state: shown(ctx) });
    if (how === "started") {
      // Sent, the recovered edit is a message of its own with all it held.
      ctx.host!.dispatch("composer.submit");
      await settle(ctx);
      expect(shown(ctx)).toEqual({ text: "", mentions: [], context: [], replies: [], files: [] });
      await queued(ctx, "queued", RICH);
      await startEdit(ctx, EDITED);
    }
  }
});

step(
  "the draft recovers the edit with its mentions, context, replies and attachments",
  (ctx: EditWorld) => {
    const whole: Shown = {
      text: EDITED,
      mentions: ["src/cart.ts"],
      context: ["review-comment"],
      replies: [true],
      files: ["trace.log"],
    };
    expect(ctx.recovered).toEqual([
      { how: "started", state: whole },
      { how: "cancelled", state: whole },
    ]);
    const [, text, attachments] = callsTo(ctx, "sendReply")[0]!.args as [
      string,
      string,
      ReadonlyArray<{ id: string }>,
    ];
    expect(text).toBe(RICH_TEXT.replace(MENTION, `${MENTION} and the totals`));
    expect(attachments.map((entry) => entry.id)).toEqual([RICH.attachments[0]!.id]);
    expect(JSON.stringify(callsTo(ctx, "sendReply")[0]!.args)).toContain("Check the expiry too.");
    expect(callsTo(ctx, "editQueued")).toHaveLength(0);
  },
);

step("the thread keeps its chosen model and mode", (ctx: EditWorld) => {
  const { selectedModel: model, interactionMode: mode } = composer(ctx);
  expect({ model, mode: mode as string }).toEqual(ctx.choice!);
});

// --- Files on another machine --------------------------------------------------------------

/** The thread's row on one of a cluster's two machines. */
const onMachine = (label: string) =>
  ({
    ...shell(shell().threads.map((row) => ({ ...row, machine: label })) as never),
    machines: ["desk", "laptop"].map((id) => ({ id, label: id, online: true })),
  }) as unknown as OrchestrationShellSnapshot;

step(
  "a recovered queued edit contains a file uploaded to another environment",
  async (ctx: EditWorld) => {
    ctx.fake!.emitShell(onMachine("laptop"));
    await queued(ctx, "queued", RICH);
    await startEdit(ctx, EDITED);
    await queued(ctx, "cancelled", RICH);
    ctx.fake!.emitShell(onMachine("desk"));
    await settle(ctx);
    expect(shown(ctx).files).toEqual(["trace.log"]);
  },
);

step("the file must be uploaded again or reattached before sending", async (ctx: EditWorld) => {
  const before = shown(ctx);
  ctx.host!.dispatch("composer.submit");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(0);
  // Nothing the edit held is lost, and the user reads which file and what to do.
  expect(shown(ctx)).toEqual(before);
  expect(composer(ctx).noticeLines.join(" ")).toContain(
    "trace.log was uploaded to another machine. Remove it, or attach it again, then send.",
  );
  await removeAttachment(ctx, "trace.log");
  seedLocalFiles(ctx);
  await pasteText(ctx, "assets/logo.png");
  await settle(ctx);
  ctx.host!.dispatch("composer.submit");
  await settle(ctx);
  const sent = callsTo(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  expect((sent[0]!.args[2] as Array<{ name: string }>).map((entry) => entry.name)).toEqual([
    "logo.png",
  ]);
});

// --- A removed attachment --------------------------------------------------------------------

step(
  "{string} is queued with the attachment {string}",
  async (ctx: World, text: string, name: string) => {
    await queued(ctx, "queued", { text, attachments: [file(name)] });
  },
);

step("the user is editing it and removed {string}", async (ctx: World, name: string) => {
  await startEdit(ctx);
  expect(shown(ctx).files).toEqual([name]);
  await removeAttachment(ctx, name);
  expect(shown(ctx).files).toEqual([]);
});

step("the queued message starts running before the edit is saved", async (ctx: World) => {
  const detail = ctx.fake!.currentThread("t1") ?? thread();
  const was = detail.messages.find((m) => m.id === "queued-edited")!;
  await queued(ctx, "started", { text: was.text, attachments: [...(was.attachments ?? [])] });
});

step("the user is told the edit was kept in the composer", (ctx: World) => {
  expect((ctx.host!.state.get("status") as { text: string }).text).toBe(
    "The queued message is no longer queued. Your unsaved edit was kept in the composer.",
  );
});

step("the composer holds {string} without {string}", (ctx: World, text: string, name: string) => {
  expect(shown(ctx).text).toBe(text);
  expect(shown(ctx).files).not.toContain(name);
  expect(callsTo(ctx, "editQueued")).toHaveLength(0);
});
