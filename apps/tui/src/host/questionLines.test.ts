import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, thread } from "../../features/support/fakeClient.ts";
import { latestTurn, questionRequest } from "../../features/support/threadWorld.ts";
import { THEME } from "../theme.ts";
import type { TuiSelectState } from "./composerState.ts";
import { createHost } from "./host.ts";
import { questionLines } from "./questionLines.ts";
import { plainText } from "./styledText.ts";

const rows = (question: string, width: number, rtl = false) =>
  questionLines(question, width, rtl, THEME).lines.map((line) => plainText(line.text));

describe("a question's lines", () => {
  it("open the thread a link names, on the row that holds it alone", () => {
    const url = "hal-c2://thread/env-local/t9";
    const { lines } = questionLines(`Before I go on:\n[that thread](${url})?`, 40, false, THEME);
    expect(lines.map(({ action, payload }) => ({ action, payload }))).toEqual([
      { action: null, payload: null },
      { action: "link.open", payload: { url } },
    ]);
  });

  it("hold no control characters", () => {
    const text = rows("Run \u001b]0;owned\u0007 `rm\u001b[2J` or\u009b31m [this](a\u001b.md)?", 60);
    // eslint-disable-next-line no-control-regex
    expect(text.join("")).not.toMatch(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/);
  });

  it("keep the spaces of code, and cut a line too long for the card", () => {
    expect(rows("Keep this?\n```\nif x:\n    y()\n```", 40)).toContain("    y()");
    const cut = rows("word ".repeat(200), 20);
    expect(cut).toHaveLength(8);
    expect(cut.at(-1)).toBe("word word word …");
  });

  it("take no more cells than they need on a card that reads right to left", () => {
    expect(questionLines("Which tests?", 60, true, THEME).width).toBe("Which tests?".length);
    expect(questionLines("Which tests?", 60, false, THEME).width).toBe(60);
  });
});

it("a file only the question names opens from the palette", async () => {
  const question = "Does [the probe](docs/probe.md#L12) match?";
  const fake = fakeClient({
    detail: {
      ...thread(),
      session: { status: "running" },
      latestTurn: latestTurn("turn-1", 0),
      messages: [],
      activities: [questionRequest("req-1", [{ id: "q1", question, options: ["Yes"] }], 1)],
    } as unknown as OrchestrationThread,
  });
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => "2026-07-14T00:00:00.000Z",
  });
  fake.connect();
  host.dispatch("reference.open");
  const { options } = host.state.get("select") as TuiSelectState;
  expect(options.map(({ label }) => label)).toEqual(["docs/probe.md:12"]);
});
