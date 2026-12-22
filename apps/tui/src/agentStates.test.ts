import { describe, expect, it } from "bun:test";
import * as NodeFS from "node:fs";

import { AGENT_STATES } from "./agentStates.ts";

const qml = NodeFS.readFileSync(
  new URL("../../../packages/qml/HalC2/Bricks/AgentState.qml", import.meta.url),
  "utf8",
);

describe("AGENT_STATES", () => {
  it("has the words and motion of the desktop's and the phone's map", () => {
    const entries = qml.matchAll(/^\s*(\w+): \{ word: qsTr\("([^"]+)"\).*?motion: "(\w+)".*\}/gm);
    const map = Object.fromEntries(
      [...entries].map(([, key, word, motion]) => [key, { word, motion }]),
    );
    expect(map).toEqual(AGENT_STATES);
  });
});
