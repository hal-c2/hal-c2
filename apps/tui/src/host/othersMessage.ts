import type { OrchestrationThread } from "@hal-c2/contracts";

import { drawnMessageText } from "../orchestrationV2Adapter.ts";
import { fitLabel, otherLabel, type OtherSender } from "../sentByOthers.ts";
import type { Palette } from "../theme.ts";
import type { AutomationTitles } from "./automationTitles.ts";
import { onlyImages } from "./copiedImages.ts";
import { chunk, plainText, styled } from "./styledText.ts";
import type { TimelineLine } from "./timelineState.ts";

// How a message from an automation or another agent is drawn (`sentByOthers.ts` says which
// those are): one line that names it, which opens to the whole message and what can be done
// with it. The line stays on top while it is open, and folds it back.

interface Names {
  readonly threadTitle: (threadId: string) => string | null;
  readonly automations: Pick<AutomationTitles, "title" | "environmentId"> | null;
}

/** What the sender is called now; null when it is not known, or gone. */
export const titleOfSender = (sender: OtherSender, names: Names): string | null => {
  if (sender.kind === "agent")
    return sender.threadId === null ? null : names.threadTitle(sender.threadId);
  return sender.taskId === null ? null : (names.automations?.title(sender.taskId) ?? null);
};

/** The address "Open thread" follows: it also finds a thread the list left out. */
export const senderThreadLink = (threadId: string) =>
  `hal-c2://thread/${encodeURIComponent(threadId)}`;

/** Where the automation is edited (`section.open`); null for one deleted, or never named. */
export const openAutomation = (sender: OtherSender, names: Pick<Names, "automations">) => {
  if (sender.kind !== "automation" || sender.taskId === null) return null;
  if (names.automations?.title(sender.taskId) === null) return null;
  const environmentId = names.automations?.environmentId();
  return {
    id: "scheduledTasks",
    taskId: sender.taskId,
    ...(environmentId === undefined ? {} : { environmentId }),
  };
};

export function otherHeader(
  message: {
    readonly id: string;
    readonly sender: OtherSender;
    readonly title: string | null;
    readonly text: string;
    readonly attachments: number;
    readonly open: boolean;
  },
  width: number,
  palette: Palette,
): TimelineLine {
  const { attachments } = message;
  const files =
    attachments === 0 ? "" : ` · ${attachments} attachment${attachments === 1 ? "" : "s"}`;
  const label = otherLabel(message.sender, message.title, message.text);
  // Its first line stands right under the name while it is open.
  const titled = message.sender.kind === "automation" && message.title !== null;
  const { name, detail } = fitLabel(
    message.open && !titled ? { ...label, detail: "" } : label,
    width - 2 - Bun.stringWidth(files),
  );
  return {
    text: styled(
      chunk(message.open ? "▾ " : "▸ ", { fg: palette.dim }),
      chunk(name, { fg: palette.accent }),
      detail === "" ? null : chunk(` · ${detail}`),
      files === "" ? null : chunk(files, { fg: palette.dim }),
    ),
    action: "timeline.message.toggle",
    payload: { id: message.id },
    right: null,
    image: null,
    parts: null,
  };
}

/** What copying one takes (`timeline.copy`): its text, or its images when it has nothing else. */
export const copyOfMessage = (message: OrchestrationThread["messages"][number]) => {
  const text = drawnMessageText(message);
  const images = onlyImages(message, text);
  return { key: `${message.id}:message`, text, images, label: "Message" };
};

/** What an opened one offers, under its text. */
export function otherActions(
  message: OrchestrationThread["messages"][number],
  sender: OtherSender,
  queued: boolean,
  ctx: Names & { readonly palette: Palette; readonly copied: string | null },
): TimelineLine {
  const { palette } = ctx;
  const copied = ctx.copied === copyOfMessage(message).key;
  const automation = openAutomation(sender, ctx);
  const offered = [
    ...(automation
      ? [{ label: "Open automation", action: "section.open", payload: automation }]
      : []),
    ...(sender.kind === "agent" && sender.threadId !== null
      ? [
          {
            label: "Open thread",
            action: "link.open",
            payload: { url: senderThreadLink(sender.threadId) },
          },
        ]
      : []),
    {
      label: copied ? "✓ Copied" : "⧉ Copy",
      action: "timeline.copy",
      payload: copyOfMessage(message),
    },
    // A message still in the queue has no turn to go back to.
    ...(sender.kind === "automation" && !queued
      ? [
          {
            label: "✎ Edit from here",
            action: "checkpoint.edit.message",
            payload: { id: message.id },
          },
        ]
      : []),
  ];
  return {
    text: styled(chunk("")),
    action: null,
    payload: null,
    right: null,
    image: null,
    parts: offered.flatMap(({ label, action, payload }, index) => [
      ...(index === 0
        ? []
        : [{ text: styled(chunk(" · ", { fg: palette.dim })), action: "", payload: null }]),
      {
        text: styled(
          chunk(label, {
            fg: copied && action === "timeline.copy" ? palette.success : palette.dim,
          }),
        ),
        action,
        payload,
      },
    ]),
  };
}

/** The cells a line takes, by its parts when it has some. */
export const partsWidth = ({ text, parts }: TimelineLine): number =>
  parts
    ? parts.reduce((sum, part) => sum + Bun.stringWidth(plainText(part.text)), 0)
    : Bun.stringWidth(plainText(text));
