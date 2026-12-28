import { describe, expect, it } from "bun:test";

import { fitLabel, otherLabel, otherSenderOf } from "./sentByOthers.ts";

const PREFIX = "[Triggered by schedule task: PR dispatcher]\n\n";

const sent = (fields: object) =>
  otherSenderOf({
    id: "message-1",
    role: "user",
    text: "Look at the open pull requests.",
    createdBy: "user",
    creationSource: "web",
    ...fields,
  } as never);

describe("who sent a message", () => {
  it("is what the MC says", () => {
    expect(sent({ createdBy: "system", scheduledTaskId: "task-1" })).toEqual({
      kind: "automation",
      taskId: "task-1",
      prefix: "",
    });
    expect(sent({ createdBy: "agent", creationSource: "mcp", senderThreadId: "t2" })).toEqual({
      kind: "agent",
      threadId: "t2",
    });
    expect(sent({ createdBy: "agent", creationSource: "mcp" })).toEqual({
      kind: "agent",
      threadId: null,
    });
  });

  it("is nobody else for the user's words, HAL-C2's and the agent's replies", () => {
    expect(sent({})).toBeNull();
    expect(sent({ createdBy: "system", creationSource: "server" })).toBeNull();
    // What resumes a turn after the MC restarted (recovery.ex).
    expect(sent({ createdBy: "agent", creationSource: "server" })).toBeNull();
    expect(sent({ role: "assistant", createdBy: "agent" })).toBeNull();
  });

  it("reads the old prefix only where an automation can have written it", () => {
    const text = `${PREFIX}Look.`;
    expect(sent({ text, createdBy: "agent" })).toEqual({
      kind: "automation",
      taskId: null,
      prefix: PREFIX,
    });
    expect(sent({ text, id: "scheduled-task-message:task-1:1700000000000:scheduled" })).toEqual({
      kind: "automation",
      taskId: "task-1",
      prefix: PREFIX,
    });
    // The user may write those words.
    expect(sent({ text })).toBeNull();
    // Marked by a newer MC, they are part of the prompt.
    expect(sent({ text, scheduledTaskId: "task-1" })).toMatchObject({ prefix: "" });
  });
});

describe("what it is called", () => {
  const automation = { kind: "automation", taskId: "task-1", prefix: "" } as const;
  const agent = { kind: "agent", threadId: "t2" } as const;

  it("names the automation, or the first line of a prompt whose automation has no title", () => {
    expect(otherLabel(automation, "PR dispatcher", "Look.")).toEqual({
      name: "Automation",
      detail: "PR dispatcher",
    });
    expect(otherLabel(automation, null, "\n  \nLook.\nThen close.")).toEqual({
      name: "Automation",
      detail: "Look.",
    });
  });

  it("is one line without control characters, whatever the other side wrote", () => {
    const { name, detail } = otherLabel(
      agent,
      "Rev\u001b[31miew\r\nnotes",
      "a\u0007b\u001b]0;x\u0007c\nd",
    );
    for (const text of [name, detail]) expect(text).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
    expect(detail).not.toContain("d");
  });

  it("fits the line, and neither part takes the other's half", () => {
    const long = "x".repeat(80);
    const width = ({ name, detail }: { name: string; detail: string }) =>
      Bun.stringWidth(name) + (detail === "" ? 0 : 3 + Bun.stringWidth(detail));
    for (const cells of [12, 21, 40]) {
      for (const label of [
        { name: long, detail: long },
        { name: "Agent", detail: long },
        { name: long, detail: "ok" },
        { name: long, detail: "" },
        { name: "日本語の題名".repeat(9), detail: long },
      ]) {
        const fitted = fitLabel(label, cells);
        expect(width(fitted)).toBeLessThanOrEqual(cells);
        expect(fitted.name).not.toBe("");
        if (label.detail !== "") expect(fitted.detail).not.toBe("");
      }
    }
    expect(fitLabel({ name: long, detail: "ok" }, 40).detail).toBe("ok");
    expect(fitLabel({ name: "Agent", detail: long }, 40).name).toBe("Agent");
  });
});
