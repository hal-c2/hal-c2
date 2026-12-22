// Steps for flows/tui.feature (@tui): the Flows page against a fake MC that
// holds flows, sends their streams and answers `flow.*` (`fakeFlows.ts`).
import { expect } from "bun:test";
import type { FlowNodeId, FlowRunNode } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { fakeFlows, NODE_TYPES, type FakeFlow, type FakeFlows } from "../fakeFlows.ts";
import {
  chooseRow,
  connected,
  fillField,
  linkMachine,
  mc,
  pageText,
  selectRow,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, settle, type World } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface FlowsWorld extends SettingsWorld {
  flows?: FakeFlows;
  /** The id each node was given, by the name the scenario calls it. */
  flowNodes?: Map<string, FlowNodeId>;
  /** Answer the call the MC is sitting on. */
  release?: () => Promise<void>;
}

const flows = (ctx: FlowsWorld) => ctx.flows!;
/** The MC of a scenario that has no "connected to an MC with flows" step of its own. */
const withFlows = (ctx: FlowsWorld) => {
  ctx.flows ??= fakeFlows(mc(ctx));
};
const only = (ctx: FlowsWorld): FakeFlow => [...flows(ctx).flows.values()][0]!;
const idOf = (ctx: FlowsWorld, name: string): FlowNodeId => {
  const id = ctx.flowNodes?.get(name);
  expect(id, `the scenario has no node "${name}"`).toBeDefined();
  return id!;
};
const nodeNamed = (ctx: FlowsWorld, name: string) =>
  only(ctx).nodes.find((node) => node.id === idOf(ctx, name))!;

function addNode(ctx: FlowsWorld, flow: FakeFlow, type: string, label?: string): FlowNodeId {
  const id = flows(ctx).addNode(flow, type, label);
  (ctx.flowNodes ??= new Map()).set(label ?? type, id);
  return id;
}

/** The page's lines with runs of blanks joined, the way a row reads. */
const lines = (ctx: FlowsWorld) =>
  sectionState(ctx).lines.map((line) => line.replace(/\s+/g, " ").trim());

async function expectLine(ctx: FlowsWorld, line: string): Promise<void> {
  await settle(ctx);
  expect(lines(ctx)).toContain(line);
}

/** The status the page gives the newest run, under its "Last run" heading. */
async function lastRunLine(ctx: FlowsWorld): Promise<string> {
  await settle(ctx);
  const shown = lines(ctx);
  return shown[shown.indexOf("Last run") + 1] ?? "";
}

const lastCall = (ctx: FlowsWorld, method: string) => {
  const call = mc(ctx).callsTo(method).at(-1);
  expect(call, `the MC was not asked ${method}`).toBeDefined();
  return call!.payload as Record<string, any>;
};

const answer = async (ctx: FlowsWorld, row: string, key: "y" | "n") => {
  await chooseRow(ctx, row);
  expect(sectionState(ctx).confirm).not.toBeNull();
  await pressKey(ctx, key);
  await settle(ctx);
};

step("the terminal client is connected to an MC with flows", async (ctx: FlowsWorld) => {
  ctx.flows = fakeFlows(mc(ctx));
  await connected(ctx);
});

step("the MC has a flow {string} that is on", (ctx: FlowsWorld, name: string) => {
  flows(ctx).add(name);
});

step("the MC has a flow {string} that is off", (ctx: FlowsWorld, name: string) => {
  flows(ctx).add(name, { enabled: false });
});

step(
  "the MC holds the flow {string} because {string}",
  (ctx: FlowsWorld, name: string, reason: string) => {
    flows(ctx).add(name, { held: { code: "pluginOff", reason } });
  },
);

step(
  "the MC has a flow {string} whose trigger says {string}",
  (ctx: FlowsWorld, name: string, triggerError: string) => {
    flows(ctx).add(name, { triggerError });
  },
);

step("the trigger of {string} reaches its source again", async (ctx: FlowsWorld, name: string) => {
  const held = flows(ctx).named(name);
  held.flow = { ...held.flow, triggerError: null };
  flows(ctx).changed();
  await settle(ctx);
});

step(
  "{string} runs {string}, then {string} labelled {string}, then {string}",
  (ctx: FlowsWorld, name: string, first: string, second: string, label: string, third: string) => {
    const flow = flows(ctx).named(name);
    const a = addNode(ctx, flow, first);
    const b = addNode(ctx, flow, second, label);
    const c = addNode(ctx, flow, third);
    flows(ctx).connect(flow, a, b);
    flows(ctx).connect(flow, b, c);
  },
);

step(
  "{string} also has an unconnected {string} node",
  async (ctx: FlowsWorld, name: string, type: string) => {
    addNode(ctx, flows(ctx).named(name), type);
    await settle(ctx);
  },
);

step(
  "the flow {string} held for its aws.billing node reading with {string}",
  (ctx: FlowsWorld, name: string, connection: string) => {
    // The scenario's Background connected without flows: the fake joins the MC now.
    ctx.flows ??= fakeFlows(mc(ctx));
    const flow = flows(ctx).add(name);
    const nodeId = addNode(ctx, flow, "AWS Cost Explorer");
    flows(ctx).need(flow, {
      nodeId,
      permission: "aws:read",
      scope: { connections: [connection.toLowerCase()], ops: ["ce:GetCostAndUsage"] },
      consent: `AWS Cost Explorer may read billing data with ${connection}`,
    });
  },
);

step("the aws.billing node says {string}", async (ctx: FlowsWorld, said: string) => {
  await expectLine(ctx, said);
});

step("the user grants it", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Grant: AWS Cost Explorer");
});

step("the flow {string} is no longer held", async (ctx: FlowsWorld, name: string) => {
  await settle(ctx);
  expect(flows(ctx).named(name).flow.held).toBeNull();
  expect(lastCall(ctx, "flow.grant")).toMatchObject({ permission: "aws:read" });
  expect(pageText(ctx)).not.toContain("Held:");
  // The way back: the grant is listed with its revoke.
  expect(lines(ctx).some((line) => line.startsWith("Revoke: AWS Cost Explorer"))).toBe(true);
});

step("the user opens the flows from the command palette", async (ctx: FlowsWorld) => {
  await runPaletteCommand(ctx, "Open flows");
});

step("the user opens the flow {string}", async (ctx: FlowsWorld, name: string) => {
  await runPaletteCommand(ctx, "Open flows");
  await chooseRow(ctx, name);
  expect(sectionState(ctx).title).toBe(name);
});

step("the flows list shows {string} as {string}", async (ctx: FlowsWorld, name, state) => {
  expect(sectionState(ctx).title).toBe("Flows");
  await expectLine(ctx, `${name} ${state}`);
});

step("the flows list no longer shows {string}", async (ctx: FlowsWorld, name: string) => {
  await settle(ctx);
  expect(sectionState(ctx).title).toBe("Flows");
  expect(pageText(ctx)).not.toContain(name);
});

step("the flows are closed", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(sectionState(ctx).open).toBe(false);
});

step("the user creates a flow named {string}", async (ctx: FlowsWorld, name: string) => {
  await chooseRow(ctx, "New flow…");
  await fillField(ctx, name);
});

/** Make the MC sit on its answer to `method` until `release` runs it. */
function hold(ctx: FlowsWorld, method: string, answer: (payload: any) => unknown): void {
  const gate = Promise.withResolvers<void>();
  mc(ctx).on(method, async (payload) => {
    await gate.promise;
    return answer(payload);
  });
  ctx.held = (ctx.held ?? 0) + 1;
  ctx.release = async () => {
    ctx.held! -= 1;
    gate.resolve();
    await settle(ctx);
  };
}

step("the MC is slow to create flows", (ctx: FlowsWorld) => {
  hold(ctx, "flow.create", ({ name }) => ({ flowId: flows(ctx).add(name).flow.id }));
});

step("the MC is slow to add nodes", (ctx: FlowsWorld) => {
  hold(ctx, "flow.node.add", () => ({ nodeId: addNode(ctx, only(ctx), "Summarize") }));
});

step("the MC finishes adding the node", async (ctx: FlowsWorld) => {
  await ctx.release!();
});

step("the user opens {string} from the flows list", async (ctx: FlowsWorld, name: string) => {
  await chooseRow(ctx, name);
  expect(sectionState(ctx).title).toBe(name);
});

step("the MC finishes creating the flow", async (ctx: FlowsWorld) => {
  await ctx.release!();
});

step("the MC is slow to list its node types", (ctx: FlowsWorld) => {
  hold(ctx, "flow.nodeTypes", () => ({ nodeTypes: NODE_TYPES }));
});

// Leaving and coming back asks for the node types afresh.
step("the user opens the flow {string} again", async (ctx: FlowsWorld, name: string) => {
  ctx.host!.dispatch("section.close", {});
  await runPaletteCommand(ctx, "Open flows");
  await chooseRow(ctx, name);
  expect(sectionState(ctx).title).toBe(name);
});

step(
  "the user adds a node, searching for {string} before the types arrive",
  async (ctx: FlowsWorld, query: string) => {
    await chooseRow(ctx, "Add node…");
    await chooseRow(ctx, "Search…");
    await fillField(ctx, query);
  },
);

step("the page says it is loading the node types", (ctx: FlowsWorld) => {
  expect(pageText(ctx)).toContain("Loading the node types…");
});

step("the MC lists its node types", async (ctx: FlowsWorld) => {
  await ctx.release!();
});

step(
  "the choices offer {string} and keep the search {string}",
  (ctx: FlowsWorld, type: string, query: string) => {
    expect(lines(ctx)).toContain(`Search… ${query}`);
    expect(lines(ctx).some((line) => line.startsWith(`${type} `))).toBe(true);
  },
);

step("the choices leave out the node type {string}", (ctx: FlowsWorld, type: string) => {
  expect(lines(ctx).some((line) => line.startsWith(`${type} `))).toBe(false);
});

step("the MC is asked to create the flow {string}", (ctx: FlowsWorld, name: string) => {
  expect(lastCall(ctx, "flow.create")).toEqual({ name });
});

step("the outline of {string} says it has no nodes yet", async (ctx: FlowsWorld, name: string) => {
  await settle(ctx);
  expect(sectionState(ctx).title).toBe(name);
  expect(pageText(ctx)).toContain("No nodes yet.");
});

step("the user renames the flow to {string}", async (ctx: FlowsWorld, name: string) => {
  await chooseRow(ctx, "Name");
  await fillField(ctx, name);
});

step("the MC is asked to rename the flow to {string}", (ctx: FlowsWorld, name: string) => {
  expect(lastCall(ctx, "flow.rename")).toMatchObject({ name });
});

step("the outline is titled {string}", async (ctx: FlowsWorld, title: string) => {
  await settle(ctx);
  expect(sectionState(ctx).title).toBe(title);
});

step("the user asks to delete the flow and declines", async (ctx: FlowsWorld) => {
  await answer(ctx, "Delete flow…", "n");
});

step("the user asks to delete the flow and accepts", async (ctx: FlowsWorld) => {
  await answer(ctx, "Delete flow…", "y");
});

step("the MC is not asked to delete the flow", (ctx: FlowsWorld) => {
  expect(mc(ctx).callsTo("flow.delete")).toEqual([]);
});

step("the MC is asked to delete the flow", (ctx: FlowsWorld) => {
  expect(mc(ctx).callsTo("flow.delete")).toHaveLength(1);
});

step("the flow {string} is deleted on another client", async (ctx: FlowsWorld, name: string) => {
  flows(ctx).flows.delete(flows(ctx).named(name).flow.id);
  flows(ctx).changed();
  await settle(ctx);
});

step("the user turns the flow off", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Enabled");
});

step("the user turns the flow on", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Enabled");
});

step("the outline shows the flow as {string}", async (ctx: FlowsWorld, state: string) => {
  await expectLine(ctx, `Enabled ${state}`);
});

step("the user changes whether the flow keeps its trigger values", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Keep trigger values");
});

step(
  "the outline shows keeping trigger values as {string}",
  async (ctx: FlowsWorld, state: string) => {
    await expectLine(ctx, `Keep trigger values ${state}`);
  },
);

step("the user runs the flow now", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Run now");
});

step("the MC is asked to run the flow", (ctx: FlowsWorld) => {
  expect(lastCall(ctx, "flow.runNow")).toEqual({ flowId: only(ctx).flow.id });
});

step("the outline offers to cancel the run", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(pageText(ctx)).toContain("Cancel run");
});

step("the user cancels the run", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Cancel run");
});

step("the MC is asked to cancel the run", (ctx: FlowsWorld) => {
  expect(lastCall(ctx, "flow.run.cancel")).toEqual({
    flowId: only(ctx).flow.id,
    runId: only(ctx).runs[0]!.id,
  });
});

step("the outline no longer offers to cancel a run", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(pageText(ctx)).not.toContain("Cancel run");
});

step(
  "a run of {string} waits on the proposal {string}",
  (ctx: FlowsWorld, name: string, proposal: string) => {
    flows(ctx).run(flows(ctx).named(name), {
      id: "run-waiting",
      summary: "A message in #bugs",
      status: "waiting",
      nodes: { propose: { status: "waiting", proposal } },
    });
  },
);

step("the outline shows the proposal {string}", async (ctx: FlowsWorld, proposal: string) => {
  await expectLine(ctx, `Proposal: ${proposal}`);
});

step("the user approves the proposal", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Approve");
});

step("the user rejects the proposal", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Reject");
});

for (const [verb, decision] of [
  ["approve", "approved"],
  ["reject", "rejected"],
] as const) {
  step(`the MC is asked to ${verb} the proposal`, (ctx: FlowsWorld) => {
    expect(lastCall(ctx, "flow.run.decide")).toEqual({
      flowId: only(ctx).flow.id,
      runId: "run-waiting",
      nodeId: "propose",
      decision,
    });
  });
}

step("the outline no longer offers to decide a proposal", async (ctx: FlowsWorld) => {
  await settle(ctx);
  const shown = lines(ctx);
  expect(shown.some((line) => line.startsWith("Proposal:"))).toBe(false);
  expect(shown).not.toContain("Approve");
  expect(shown).not.toContain("Reject");
});

step(
  "another client has already approved the proposal when the user decides",
  (ctx: FlowsWorld) => {
    // As the MC: the other client's answer lands first, and this one is refused.
    mc(ctx).on("flow.run.decide", ({ runId, nodeId }) => {
      const flow = only(ctx);
      flow.runs = flow.runs.map((each) =>
        each.id === runId
          ? {
              ...each,
              nodes: { ...each.nodes, [nodeId]: { ...each.nodes[nodeId]!, decision: "approved" } },
            }
          : each,
      );
      flows(ctx).changed();
      throw new Error("That proposal was decided already.");
    });
  },
);

step("the outline shows the last run as {string}", async (ctx: FlowsWorld, status: string) => {
  expect(await lastRunLine(ctx)).toStartWith(status);
});

step(
  "the last run of {string} completed {string} and failed {string} with {string}",
  (ctx: FlowsWorld, name: string, done: string, failed: string, error: string) => {
    flows(ctx).run(flows(ctx).named(name), {
      id: "run-last",
      summary: "A message in #bugs",
      status: "failed",
      nodes: {
        [idOf(ctx, done)]: { status: "completed" },
        [idOf(ctx, failed)]: { status: "failed", error },
      },
    });
  },
);

step(
  "the last run of {string} failed {string} and skipped {string}",
  (ctx: FlowsWorld, name: string, failed: string, skipped: string) => {
    flows(ctx).run(flows(ctx).named(name), {
      id: "run-last",
      summary: "A message in #bugs",
      status: "failed",
      nodes: {
        [idOf(ctx, failed)]: { status: "failed", error: "No text field." },
        [idOf(ctx, skipped)]: { status: "skipped" },
      },
    });
  },
);

step(
  "the outline lists {string}, {string}, {string} in that order",
  async (ctx: FlowsWorld, ...names: string[]) => {
    await expectOrder(ctx, names.slice(0, 3));
  },
);

step(
  "the outline lists {string}, {string} in that order",
  async (ctx: FlowsWorld, ...names: string[]) => {
    await expectOrder(ctx, names.slice(0, 2));
  },
);

async function expectOrder(ctx: FlowsWorld, names: string[]): Promise<void> {
  await settle(ctx);
  const listed = lines(ctx).filter((line) => /^\d+\. /.test(line));
  expect(listed).toHaveLength(names.length);
  names.forEach((name, at) => expect(listed[at]).toStartWith(name));
}

step("the outline shows {string} as {string}", async (ctx: FlowsWorld, node, state) => {
  await expectLine(ctx, `${node} ${state}`);
});

const setRunNodes = async (ctx: FlowsWorld, nodes: Record<string, FlowRunNode>) => {
  flows(ctx).run(only(ctx), {
    id: "run-live",
    summary: "A message in #bugs",
    status: "running",
    nodes,
  });
  await settle(ctx);
};

step("a run of {string} starts at {string}", async (ctx: FlowsWorld, _name, node: string) => {
  await setRunNodes(ctx, { [idOf(ctx, node)]: { status: "running" } });
});

step("the run moves on to {string}", async (ctx: FlowsWorld, node: string) => {
  const [first] = Object.keys(only(ctx).runs[0]!.nodes);
  await setRunNodes(ctx, {
    [first!]: { status: "completed" },
    [idOf(ctx, node)]: { status: "running" },
  });
});

step("the user opens the node {string}", async (ctx: FlowsWorld, name: string) => {
  await chooseRow(ctx, `. ${name}`);
  expect(sectionState(ctx).title).toEndWith(`. ${name}`);
});

step(
  "the last run of {string} completed {string} without keeping its {string}",
  (ctx: FlowsWorld, name: string, done: string, port: string) => {
    flows(ctx).run(flows(ctx).named(name), {
      id: "run-last",
      summary: "A message in #bugs",
      status: "completed",
      nodes: { [idOf(ctx, done)]: { status: "completed", notKept: [port] } },
    });
  },
);

step("the node's page says {string}", async (ctx: FlowsWorld, text: string) => {
  await settle(ctx);
  expect(pageText(ctx)).toContain(text);
});

step("the node's page is titled {string}", async (ctx: FlowsWorld, node: string) => {
  await settle(ctx);
  expect(sectionState(ctx).title).toBe(`${only(ctx).flow.name} · ${node}`);
});

step(
  "the user sets the node's {string} to {string}",
  async (ctx: FlowsWorld, row: string, value: string) => {
    await chooseRow(ctx, row);
    await fillField(ctx, value);
  },
);

step("the user toggles the node's {string}", async (ctx: FlowsWorld, row: string) => {
  await chooseRow(ctx, row);
});

step(
  "the user chooses {string} for the node's {string}",
  async (ctx: FlowsWorld, option: string, row: string) => {
    await chooseRow(ctx, row);
    await chooseRow(ctx, option);
  },
);

step("the MC is asked to label the node {string}", (ctx: FlowsWorld, label: string) => {
  expect(lastCall(ctx, "flow.node.update")).toMatchObject({ label });
});

step("the MC is asked to clear the node's label", (ctx: FlowsWorld) => {
  expect(lastCall(ctx, "flow.node.update")).toMatchObject({ label: null });
});

const setting = (ctx: FlowsWorld, key: string) => nodeNamed(ctx, "Only bugs").config[key];

step(
  "the node's setting {string} is the text {string}",
  (ctx: FlowsWorld, key: string, value: string) => {
    expect(setting(ctx, key)).toBe(value);
  },
);

step(
  "the node's setting {string} is the number {int}",
  (ctx: FlowsWorld, key: string, value: number) => {
    expect(setting(ctx, key)).toBe(value);
  },
);

step("the node's setting {string} is on", (ctx: FlowsWorld, key: string) => {
  expect(setting(ctx, key)).toBe(true);
});

step(
  "the node {string} lists the channels {string} and {string}",
  (ctx: FlowsWorld, name: string, first: string, second: string) => {
    const flow = only(ctx);
    const node = nodeNamed(ctx, name);
    flow.nodes = flow.nodes.map((each) =>
      each === node ? { ...each, config: { ...each.config, channels: [first, second] } } : each,
    );
    flows(ctx).changed();
  },
);

step(
  "the user adds {string} to the list in the node's {string}",
  async (ctx: FlowsWorld, entry: string, row: string) => {
    await chooseRow(ctx, row);
    // The list is shown as JSON: the new entry goes inside its brackets.
    const shown = sectionState(ctx).input!.value;
    expect(shown).toEndWith("]");
    await fillField(ctx, `${shown.slice(0, -1)},${JSON.stringify(entry)}]`);
  },
);

step(
  "the node's setting {string} is the list {string}, {string} and {string}",
  (ctx: FlowsWorld, key: string, first: string, second: string, third: string) => {
    expect(setting(ctx, key)).toEqual([first, second, third]);
  },
);

step(
  "the node's setting {string} is the list {string} and {string}",
  (ctx: FlowsWorld, key: string, first: string, second: string) => {
    expect(setting(ctx, key)).toEqual([first, second]);
  },
);

step("the node's setting {string} holds two lines", (ctx: FlowsWorld, key: string) => {
  expect(setting(ctx, key)).toBe("First line\nSecond line");
});

step("the MC is not asked to change the node", (ctx: FlowsWorld) => {
  expect(mc(ctx).callsTo("flow.node.update")).toEqual([]);
});

step(
  "the user adds a node, searching for {string} and choosing {string}",
  async (ctx: FlowsWorld, query: string, type: string) => {
    await chooseRow(ctx, "Add node…");
    await chooseRow(ctx, "Search…");
    await fillField(ctx, query);
    await chooseRow(ctx, type);
  },
);

step(
  "the MC is asked to add a {string} node to the right of the others",
  (ctx: FlowsWorld, type: string) => {
    const asked = lastCall(ctx, "flow.node.add");
    expect(asked.type).toBe(type);
    const others = only(ctx).nodes.filter((node) => node.type !== type);
    expect(asked.position.x).toBeGreaterThan(Math.max(...others.map((node) => node.position.x)));
  },
);

step("the user asks to connect the node", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Connect…");
});

step("the choices include {string}", async (ctx: FlowsWorld, choice: string) => {
  await expectLine(ctx, choice);
});

step("the choices include nothing into {string}", async (ctx: FlowsWorld, node: string) => {
  await settle(ctx);
  expect(pageText(ctx)).not.toContain(`→ ${node}`);
});

step("the choices leave out {string}", async (ctx: FlowsWorld, choice: string) => {
  await settle(ctx);
  expect(lines(ctx)).not.toContain(choice);
});

step("the user picks the connection {string}", async (ctx: FlowsWorld, choice: string) => {
  await chooseRow(ctx, choice);
});

step("the user connects the node with {string}", async (ctx: FlowsWorld, choice: string) => {
  await chooseRow(ctx, "Connect…");
  await chooseRow(ctx, choice);
});

step("the MC refuses new connections as a loop", (ctx: FlowsWorld) => {
  flows(ctx).refuseEdges = "cycle";
});

step(
  "the MC is asked to connect {string} to {string}",
  (ctx: FlowsWorld, from: string, to: string) => {
    expect(lastCall(ctx, "flow.edge.connect")).toMatchObject({
      from: { nodeId: idOf(ctx, from) },
      to: { nodeId: idOf(ctx, to) },
    });
  },
);

step(
  "the node's page lists the connection {string}",
  async (ctx: FlowsWorld, connection: string) => {
    await expectLine(ctx, connection);
  },
);

step("the user disconnects {string}", async (ctx: FlowsWorld, connection: string) => {
  const edges = only(ctx).edges.map((edge) => ({ ...edge }));
  await chooseRow(ctx, "Disconnect…");
  await chooseRow(ctx, connection);
  expect(only(ctx).edges.length).toBe(edges.length - 1);
});

step(
  "the MC is asked to disconnect {string} from {string}",
  (ctx: FlowsWorld, from: string, to: string) => {
    const [edgeId, ...more] = lastCall(ctx, "flow.edge.disconnect").edgeIds as string[];
    expect(more).toEqual([]);
    // The edge is gone from the MC; the one left is not between these two.
    expect(only(ctx).edges.map((edge) => edge.id)).not.toContain(edgeId);
    expect(
      only(ctx).edges.some(
        (edge) => edge.from.nodeId === idOf(ctx, from) && edge.to.nodeId === idOf(ctx, to),
      ),
    ).toBe(false);
  },
);

step("the user asks to remove the node and accepts", async (ctx: FlowsWorld) => {
  await answer(ctx, "Remove node…", "y");
});

step("the MC is asked to remove the node {string}", (ctx: FlowsWorld, name: string) => {
  expect(lastCall(ctx, "flow.node.remove").nodeIds).toEqual([idOf(ctx, name)]);
});

step("the user opens the picture", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Picture");
});

step("the picture draws {string}", async (ctx: FlowsWorld, text: string) => {
  await settle(ctx);
  expect(sectionState(ctx).title).toEndWith("· picture");
  expect(pageText(ctx)).toContain(text);
});

step("the picture says {string}", async (ctx: FlowsWorld, text: string) => {
  await settle(ctx);
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain(text);
});

step("the flow gains a node {string} on another client", async (ctx: FlowsWorld, type: string) => {
  addNode(ctx, only(ctx), type);
  await settle(ctx);
});

step("the MC cannot draw diagrams because {string}", (ctx: FlowsWorld, reason: string) => {
  mc(ctx).on("mermaid.render", () => ({ status: "failed", kind: "flowchart", reason }));
});

step("the MC has the flow {string}", (ctx: FlowsWorld, name: string) => {
  expect(flows(ctx).named(name).flow.name).toBe(name);
});

step(
  "the flow {string} has a {string} node",
  (ctx: FlowsWorld, name: string, typeLabel: string) => {
    const type = NODE_TYPES.find((each) => each.label === typeLabel)!;
    expect(
      flows(ctx)
        .named(name)
        .nodes.map((node) => node.type),
    ).toContain(type.type);
  },
);

step(
  "the MC is slow to rename flows and then refuses because {string}",
  (ctx: FlowsWorld, reason: string) => {
    hold(ctx, "flow.rename", () => {
      throw new Error(reason);
    });
  },
);

step("the MC finishes renaming the flow", async (ctx: FlowsWorld) => {
  await ctx.release!();
});

step("the user closes the flows", async (ctx: FlowsWorld) => {
  ctx.host!.dispatch("section.close", {});
  await settle(ctx);
  expect(sectionState(ctx).open).toBe(false);
});

step("the status does not mention {string}", (ctx: FlowsWorld, text: string) => {
  const status = ctx.host!.state.get("status") as { text?: string } | undefined;
  expect(status?.text ?? "").not.toContain(text);
});

step("the user asks to delete the flow", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Delete flow…");
  expect(sectionState(ctx).confirm).not.toBeNull();
});

step("the user asks to remove the node", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Remove node…");
  expect(sectionState(ctx).confirm).not.toBeNull();
});

step("the page no longer asks a question", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(sectionState(ctx).confirm).toBeNull();
  expect(ctx.host!.state.get("mode")).toBe("section");
});

step("the node {string} is removed on another client", async (ctx: FlowsWorld, name: string) => {
  const flow = only(ctx);
  const id = idOf(ctx, name);
  flow.nodes = flow.nodes.filter((node) => node.id !== id);
  flow.edges = flow.edges.filter((edge) => edge.from.nodeId !== id && edge.to.nodeId !== id);
  flows(ctx).changed();
  await settle(ctx);
});

step("a run of {string} is going", (ctx: FlowsWorld, name: string) => {
  flows(ctx).run(flows(ctx).named(name), {
    id: "run-going",
    summary: "A message in #bugs",
    status: "running",
    nodes: {},
  });
});

step("the run will complete before the MC cancels it", (ctx: FlowsWorld) => {
  // As the MC: a run that ended stays as it ended, and the cancel still succeeds.
  mc(ctx).on("flow.run.cancel", ({ runId }) => {
    flows(ctx).run(only(ctx), {
      id: runId,
      summary: "A message in #bugs",
      status: "completed",
      nodes: {},
    });
    return {};
  });
});

step("the outline offers to cancel the {string} run", async (ctx: FlowsWorld, status: string) => {
  await settle(ctx);
  expect(lines(ctx).some((line) => line.startsWith(`Cancel run ${status} `))).toBe(true);
});

step("the MC is slow to send the nodes of {string}", (ctx: FlowsWorld, name: string) => {
  const release = flows(ctx).holdStream(`flow:${flows(ctx).named(name).flow.id}`);
  ctx.release = async () => {
    release();
    await settle(ctx);
  };
});

step("the MC sends the nodes of the flow", async (ctx: FlowsWorld) => {
  await ctx.release!();
});

step("the outline does not offer to add a node", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(pageText(ctx)).toContain("Loading the nodes…");
  expect(pageText(ctx)).not.toContain("Add node…");
});

step("the outline offers to add a node", async (ctx: FlowsWorld) => {
  await settle(ctx);
  expect(pageText(ctx)).toContain("Add node…");
});

step("{string} also feeds {string}", async (ctx: FlowsWorld, from: string, to: string) => {
  flows(ctx).connect(only(ctx), idOf(ctx, from), idOf(ctx, to));
  await settle(ctx);
});

step("the user asks to disconnect the node", async (ctx: FlowsWorld) => {
  await chooseRow(ctx, "Disconnect…");
});

/** The page's line for the connection between two named nodes. */
const connectionLine = (ctx: FlowsWorld, from: string, to: string) => {
  const line = lines(ctx).find((each) =>
    new RegExp(`\\d+\\. ${from} · .* → \\d+\\. ${to} · `).test(each),
  );
  expect(line, `no connection from ${from} to ${to}:\n${pageText(ctx)}`).toBeDefined();
  return line!;
};

step(
  "the user moves to the connection from {string} to {string}",
  async (ctx: FlowsWorld, from: string, to: string) => {
    await selectRow(ctx, connectionLine(ctx, from, to));
  },
);

step(
  "the connection from {string} to {string} is removed on another client",
  async (ctx: FlowsWorld, from: string, to: string) => {
    const flow = only(ctx);
    flow.edges = flow.edges.filter(
      (edge) => !(edge.from.nodeId === idOf(ctx, from) && edge.to.nodeId === idOf(ctx, to)),
    );
    flows(ctx).changed();
    await settle(ctx);
  },
);

step("the user picks the selected choice", async (ctx: FlowsWorld) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

// --- Flows across a cluster (flows/cluster.feature) ------------------------------------------

/** The machine's environment, as the scenario's cluster lists it. */
const machineId = (ctx: FlowsWorld, label: string) => {
  const link = ctx.settingsFixture?.links.find((known) => known.label === label);
  expect(link, `no machine "${label}" in the cluster`).toBeDefined();
  return link!.id;
};

/** Take a machine off or back: the MC drops or serves its streams, and says the cluster changed. */
async function setOnline(ctx: FlowsWorld, label: string, online: boolean): Promise<void> {
  const id = machineId(ctx, label);
  if (online) flows(ctx).comeBack(id);
  else flows(ctx).goOffline(id);
  linkMachine(ctx, label, online);
  (ctx as World).fake!.emitCluster();
  await settle(ctx);
}

async function showList(ctx: FlowsWorld): Promise<void> {
  await settle(ctx);
  if (sectionState(ctx).title !== "Flows") await runPaletteCommand(ctx, "Open flows");
  expect(sectionState(ctx).title).toBe("Flows");
}

step("the machine {string} is in this machine's cluster", (ctx: FlowsWorld, label: string) => {
  ctx.flows ??= fakeFlows(mc(ctx));
  linkMachine(ctx, label);
});

step("the flow {string} on {string}", (ctx: FlowsWorld, name: string, label: string) => {
  flows(ctx).add(name, {}, machineId(ctx, label));
});

step("the user opens the Flows section", async (ctx: FlowsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Open flows");
  await settle(ctx);
});

step(
  /^the flow "([^"]+)" is listed on "([^"]+)"(?: as (available|unavailable))?$/,
  async (ctx: FlowsWorld, name: string, label: string, availability?: string) => {
    await showList(ctx);
    const row = lines(ctx).find((line) => line.startsWith(`${name} `));
    expect(row, `the list has no flow "${name}":\n${pageText(ctx)}`).toBeDefined();
    expect(row).toContain(label);
    if (availability === "unavailable") expect(row).toContain("unavailable");
    if (availability === "available") expect(row).not.toContain("unavailable");
    expect(flows(ctx).named(name).environmentId).toBe(machineId(ctx, label));
  },
);

step(
  "the user renames the flow {string} to {string}",
  async (ctx: FlowsWorld, name: string, next: string) => {
    await showList(ctx);
    await chooseRow(ctx, name);
    expect(sectionState(ctx).title).toBe(name);
    await chooseRow(ctx, "Name");
    await fillField(ctx, next);
  },
);

step("the machine {string} was asked to rename the flow", (ctx: FlowsWorld, label: string) => {
  const asked = mc(ctx).callsTo("flow.rename");
  expect(asked.map((call) => call.environmentId)).toContain(machineId(ctx, label));
});

step("this machine was not asked to rename it", (ctx: FlowsWorld) => {
  const asked = mc(ctx).callsTo("flow.rename");
  expect(asked.filter((call) => call.environmentId === undefined)).toEqual([]);
});

step(
  "the user creates a flow {string} on {string}",
  async (ctx: FlowsWorld, name: string, label: string) => {
    await showList(ctx);
    await chooseRow(ctx, "New flow on…");
    await chooseRow(ctx, label);
    await fillField(ctx, name);
    expect(lastCall(ctx, "flow.create")).toMatchObject({ name });
    expect(mc(ctx).callsTo("flow.create").at(-1)!.environmentId).toBe(machineId(ctx, label));
  },
);

step("the machine {string} goes offline", async (ctx: FlowsWorld, label: string) => {
  await setOnline(ctx, label, false);
});

step("the machine {string} comes back", async (ctx: FlowsWorld, label: string) => {
  await setOnline(ctx, label, true);
  // Followed again once it is back.
  expect(flows(ctx).followers(machineId(ctx, label), "flows")).toBe(1);
});

// The MC's own words for a run that would close a loop of waits (flows/nodes/control.ex).
const DEADLOCK =
  "Waiting for a would never end: the run holding it waits for b, which this run holds.";

step('two flows taking the keys "a" and "b" in opposite orders', (ctx: FlowsWorld) => {
  withFlows(ctx);
  for (const [name, first, second] of [
    ["Keys a then b", "a", "b"],
    ["Keys b then a", "b", "a"],
  ] as const) {
    const flow = flows(ctx).add(name);
    flows(ctx).addNode(flow, "Lock", `Take ${first}`);
    flows(ctx).addNode(flow, "Lock", `Take ${second}`);
  }
});

step("a run of each holds its first key", (ctx: FlowsWorld) => {
  // The MC fails the run that closes the loop and lets the other one through.
  const first = flows(ctx).named("Keys a then b");
  const second = flows(ctx).named("Keys b then a");
  flows(ctx).run(first, {
    id: "run-ab",
    summary: "Issue 12",
    status: "completed",
    nodes: Object.fromEntries(first.nodes.map((node) => [node.id, { status: "completed" }])),
  });
  flows(ctx).run(second, {
    id: "run-ba",
    summary: "Issue 12",
    status: "failed",
    nodes: {
      [second.nodes[0]!.id]: { status: "completed" },
      [second.nodes[1]!.id]: { status: "failed", error: DEADLOCK },
    },
  });
});

step(
  "the run that would wait on the other fails with {string}",
  async (ctx: FlowsWorld, error: string) => {
    await runPaletteCommand(ctx, "Open flows");
    await chooseRow(ctx, "Keys b then a");
    await expectLine(ctx, "2. Take a Lock · failed");
    expect(await lastRunLine(ctx)).toStartWith("failed");
    await chooseRow(ctx, ". Take a");
    await settle(ctx);
    // The page wraps a long error across lines.
    expect(pageText(ctx).replace(/\s+/g, " ")).toContain(error);
  },
);

step("the other run goes on and completes", async (ctx: FlowsWorld) => {
  await pressKey(ctx, "escape");
  await pressKey(ctx, "escape");
  await settle(ctx);
  await chooseRow(ctx, "Keys a then b");
  await expectLine(ctx, "1. Take a Lock · completed");
  await expectLine(ctx, "2. Take b Lock · completed");
  expect(await lastRunLine(ctx)).toStartWith("completed");
});

step("a flow with a for-each node", (ctx: FlowsWorld) => {
  withFlows(ctx);
  const flow = flows(ctx).add("Each issue");
  addNode(ctx, flow, "For each", "Each item");
});

step("the user sets the for each to run a lock for each item", async (ctx: FlowsWorld) => {
  await runPaletteCommand(ctx, "Open flows");
  await chooseRow(ctx, "Each issue");
  await chooseRow(ctx, ". Each item");
  await chooseRow(ctx, "Node type");
  await fillField(ctx, "lock");
});

step("the request is refused with {string}", async (ctx: FlowsWorld, message: string) => {
  await settle(ctx);
  const status = ctx.host!.state.get("status") as { text?: string } | undefined;
  expect(status?.text ?? "").toContain(message);
  expect(nodeNamed(ctx, "Each item").config.type).toBeUndefined();
});
