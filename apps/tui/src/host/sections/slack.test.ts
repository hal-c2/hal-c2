import { describe, expect, it } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import type { Machine } from "./shared.ts";
import { slackSection } from "./slack.ts";

const LOCAL: Machine = {
  id: "here",
  label: "Here",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

/** The Slack page on a stub host whose `slack.connect` answers only when the test says. */
function slackPage() {
  const tracked: Promise<unknown>[] = [];
  let answerConnect: (status: Record<string, unknown>) => void = () => {};
  const answers = ["xoxb-good", "xapp-good"];
  const host = {
    client: {
      mcCall: (method: string) => {
        if (method === "slack.status") return Promise.resolve({ state: "off", tokensSet: false });
        if (method === "slack.connect") {
          return new Promise((resolve) => {
            answerConnect = resolve;
          });
        }
        return Promise.reject(new Error(`unexpected ${method}`));
      },
    },
    machines: () => Promise.resolve([LOCAL]),
    refresh: () => {},
    ask: (_field: unknown, submit: (text: string) => void) => submit(answers.shift() ?? ""),
    track: <T>(promise: Promise<T>) => {
      tracked.push(promise);
      return promise;
    },
    status: () => {},
  } as unknown as SectionHost;
  const section = slackSection(host);
  const settled = async () => {
    while (tracked.length > 0) await tracked.shift();
  };
  /** Waits for the last call tracked only, while an earlier one is still held. */
  const latest = () => tracked.pop()!;
  const rows = () =>
    section
      .page()
      .items.filter((item): item is Extract<SectionItem, { kind: "row" }> => item.kind === "row");
  const connect = (status: Record<string, unknown>) => answerConnect(status);
  return { section, settled, latest, rows, connect };
}

describe("slack settings", () => {
  it("keeps a connect's reply when the machine list changes while it is in flight", async () => {
    const { section, settled, latest, rows, connect } = slackPage();
    section.open(undefined);
    await settled();
    rows().find((row) => row.id === "connect")!.run!();
    expect(rows().find((row) => row.id === "status")?.value).toBe("Connecting…");
    section.machinesChanged!();
    await latest();
    connect({ state: "connected", team: "acme", bot: "HAL", tokensSet: true });
    await settled();
    expect(rows().find((row) => row.id === "status")?.value).toBe("Connected to acme as HAL");
    expect(rows().map((row) => row.id)).toContain("disconnect");
  });
});
