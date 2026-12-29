import {
  activeRuns,
  connectionChoices,
  openProposals,
  type FlowGraph,
  placeNewNode,
  readFlowGraph,
  readFlows,
} from "@hal-c2/client-runtime/state/flows";
import {
  EMPTY_STREAM_ENTITIES,
  foldStreamEntities,
  type StreamEntities,
} from "@hal-c2/client-runtime/state/stream-entities";
import {
  type Flow,
  type FlowEdge,
  type FlowNode,
  type FlowNodeAddResult,
  type FlowNodeTypeSpec,
  type FlowNodeTypesResult,
  type FlowRunNode,
  FLOWS_STREAM_ID,
  type FlowId,
  flowStreamId,
  type FlowIdResult,
  type FlowMermaidResult,
  type FlowNodeId,
  type PluginSettingField,
} from "@hal-c2/contracts";

import type { MermaidDiagrams } from "../mermaidDiagrams.ts";
import type {
  SectionHost,
  SectionItem,
  SectionTone,
  SettingsSection,
} from "../settingsSections.ts";
import { environmentOf, errorText, type Machine } from "./shared.ts";

// Flows: the terminal's outline of what the desktop draws as a canvas. A list of
// flows; a flow with its nodes in the order they run; a node's fields and
// connections; and a read-only picture of the graph the MC draws as text. Each
// machine's MC owns its flows: this follows every online machine's `flows` index
// and asks the machine whose index lists a flow (`flow.*`), as the desktop's Flows
// controller does. A machine the MC loses keeps its flows listed, unavailable,
// and is followed again once it is seen offline and back.

type View =
  | { readonly kind: "list" }
  | { readonly kind: "flow"; readonly flowId: FlowId }
  | { readonly kind: "node"; readonly flowId: FlowId; readonly nodeId: FlowNodeId }
  | { readonly kind: "picture"; readonly flowId: FlowId };

interface Option {
  /** What the option does, not where it sits: the selection follows it as the list changes. */
  readonly key: string;
  readonly label: string;
  readonly value?: string;
  readonly keywords?: string;
  readonly run: () => void;
}

interface Picker {
  readonly title: string;
  /** Read on every rebuild, so what arrives while the picker is open shows up. */
  readonly options: () => ReadonlyArray<Option>;
  /** What the picker says when it has nothing to offer. */
  readonly empty: () => string;
  /** Whether the user can narrow it by words; the words typed so far. */
  readonly query: string | null;
  /** The row to return to when the picker closes. */
  readonly from: string;
}

/** The order node types are offered in: what starts a flow first. */
const CATEGORIES = ["trigger", "read", "transform", "ai", "human", "effect", "control"];

const EDGE_REFUSALS: Record<string, string> = {
  cycle: "that would make a loop",
  type: "those ports carry different things",
  port: "that port is not there",
  node: "that node is not there",
};

/** Whether a stream's refusal says its machine is out of reach (the MC lost the member). */
const unreachable = (message: string) => message.startsWith("MC unavailable");

/** A machine's `flows` index, as far as it was followed. */
interface Index {
  entities: StreamEntities;
  problem: string | null;
  /** Ends its stream, while followed. */
  leave: (() => void) | null;
}

/** The MC's refusal in words. */
function refusal(cause: unknown): string {
  const detail = (
    cause as {
      readonly detail?: { _tag?: string; reason?: string; hold?: { readonly reason: string } };
    } | null
  )?.detail;
  if (detail?._tag === "FlowEdgeRefused") {
    return EDGE_REFUSALS[detail.reason ?? ""] ?? errorText(cause);
  }
  if (detail?._tag === "FlowHeld" && detail.hold) return detail.hold.reason;
  return errorText(cause);
}

const runTone = (status: string): SectionTone =>
  status === "failed"
    ? "error"
    : status === "completed"
      ? "success"
      : status === "running"
        ? "accent"
        : status === "waiting"
          ? "warning"
          : "dim";

/** A list as typed: entries separated by commas, or a JSON array when it starts with `[`. */
function readList(text: string): unknown {
  if (text.startsWith("[")) {
    try {
      return JSON.parse(text) as unknown;
    } catch {
      return null;
    }
  }
  return text
    .split(",")
    .map((entry) => entry.trim())
    .filter(Boolean);
}

/** Whether the entries joined with commas read back as the same list. */
const commaSafe = (entries: ReadonlyArray<unknown>) =>
  entries.every(
    (entry, at) =>
      typeof entry === "string" &&
      entry !== "" &&
      entry === entry.trim() &&
      !/[,\r\n]/.test(entry) &&
      !(at === 0 && entry.startsWith("[")),
  );

/** A config value as its one-line field holds it. */
export function fieldText(field: PluginSettingField, value: unknown): string {
  if (value === undefined || value === null || field.type === "secret") return "";
  if (field.type === "list") {
    if (!Array.isArray(value)) return String(value);
    return commaSafe(value) ? value.join(", ") : JSON.stringify(value);
  }
  if (field.type === "object") return JSON.stringify(value);
  // The field is one line, so a long text's line breaks are written `\n`.
  if (field.type === "longText") {
    return String(value).replaceAll("\\", "\\\\").replaceAll("\n", "\\n");
  }
  return String(value);
}

/** What the typed line means for the field, or why it cannot be sent. */
export function parseFieldText(
  field: PluginSettingField,
  text: string,
): { readonly value: unknown } | { readonly problem: string } {
  switch (field.type) {
    case "number": {
      if (text === "") return { value: null };
      const number = Number(text);
      return Number.isFinite(number)
        ? { value: number }
        : { problem: `${field.label} takes a number.` };
    }
    case "list": {
      const list = readList(text);
      return Array.isArray(list) && list.every((entry) => typeof entry === "string")
        ? { value: list }
        : { problem: `${field.label} takes a JSON list of text, like ["a, b", "c"].` };
    }
    case "object":
      if (text === "") return { value: null };
      try {
        return { value: JSON.parse(text) as unknown };
      } catch {
        return { problem: `${field.label} takes JSON.` };
      }
    case "longText":
      return {
        value: text.replace(/\\([\\n])/g, (_, escaped: string) => (escaped === "n" ? "\n" : "\\")),
      };
    default:
      return { value: text };
  }
}

function shownValue(field: PluginSettingField, value: unknown): string {
  if (value === undefined || value === null || value === "") return "Not set";
  if (field.type === "secret") return "Set";
  if (field.type === "boolean") return value === true ? "On" : "Off";
  if (field.type === "choice") {
    return field.options.find((option) => option.value === value)?.label ?? String(value);
  }
  return fieldText(field, value) || "Not set";
}

const flowState = (flow: Flow): string =>
  [
    flow.held
      ? `Held: ${flow.held.reason}`
      : flow.triggerError
        ? flow.triggerError
        : flow.enabled
          ? "On"
          : "Off",
    flow.owner.type === "plugin" ? `plugin ${flow.owner.pluginId}` : null,
  ]
    .filter(Boolean)
    .join(" · ");

export function flowsSection(
  host: SectionHost,
  options: { readonly diagrams: MermaidDiagrams },
): SettingsSection {
  const { client } = host;
  let view: View = { kind: "list" };
  let picker: Picker | null = null;
  /** This machine first, then the rest of its cluster; empty until read. */
  let machines: ReadonlyArray<Machine> = [];
  /** Each machine's index, by environment: one offline keeps what it listed. */
  const indexes = new Map<string, Index>();
  /**
   * The machines whose streams the MC dropped (it lost them). They are followed again
   * once seen offline and back, so a member still listed online is not asked in a loop.
   */
  const lost = new Set<string>();
  let content: StreamEntities = EMPTY_STREAM_ENTITIES;
  let contentProblem: string | null = null;
  let graph: FlowGraph = readFlowGraph(content);
  /** The flow whose stream is followed, the machine that keeps it, and whether it is. */
  let followed: FlowId | null = null;
  let followedOn: string | null = null;
  /** The machine whose node types `types` are. */
  let typesOf: string | null = null;
  /** Whether the index has listed the open flow, so that its going means it was deleted. */
  let listed = false;
  let types = new Map<string, FlowNodeTypeSpec>();
  let typesProblem: string | null = null;
  /** The MC's Mermaid source of the open flow, and the graph it was asked for. */
  let picture: { source: string | null; problem: string | null; shape: string } | null = null;
  let leaveFlow: (() => void) | null = null;
  let unlisten: (() => void) | null = null;
  let generation = 0;

  const follow = (
    machine: Machine,
    stream: string,
    apply: (entities: StreamEntities) => void,
    fail: (message: string) => void,
  ) => {
    let entities = EMPTY_STREAM_ENTITIES;
    let live = true;
    const stop = client.subscribeMcStream(
      stream,
      (frame) => {
        if (!live) return;
        entities = foldStreamEntities(entities, frame);
        apply(entities);
        host.refresh();
      },
      (message) => {
        if (!live) return;
        fail(message);
        host.refresh();
      },
      environmentOf(machine),
    );
    return () => {
      live = false;
      stop();
    };
  };

  const local = () => machines[0];
  const machineNamed = (id: string | null) => machines.find((machine) => machine.id === id);
  /** Whether a machine's flows can be asked about now. */
  const available = (machine: Machine) => machine.online && !lost.has(machine.id);

  /** Every machine's flows, this machine's first, each with the machine that keeps it. */
  const flows = () =>
    machines.flatMap((machine) =>
      readFlows(indexes.get(machine.id)?.entities ?? EMPTY_STREAM_ENTITIES).map((flow) => ({
        flow,
        machine,
      })),
    );
  const listedOf = (flowId: string) => flows().find((each) => each.flow.id === flowId);
  const flowOf = (flowId: string) => listedOf(flowId)?.flow;
  /** The machine whose index lists the flow; the open flow's before its index does. */
  const machineOf = (flowId: string): Machine | undefined =>
    listedOf(flowId)?.machine ?? (flowId === followed ? machineNamed(followedOn) : undefined);

  /** A node as the outline numbers it, so two of one type are told apart. */
  const numbered = (node: FlowNode) =>
    `${graph.nodes.findIndex((each) => each.id === node.id) + 1}. ${nameOf(node)}`;
  const nameOf = (node: FlowNode) => node.label ?? types.get(node.type)?.label ?? node.type;

  const edgeText = (edge: FlowEdge) => {
    const end = (ref: FlowEdge["from"], side: "inputs" | "outputs") => {
      const node = graph.nodes.find((candidate) => candidate.id === ref.nodeId)!;
      const port = types.get(node.type)?.[side].find((candidate) => candidate.id === ref.port);
      return `${numbered(node)} · ${port?.label ?? ref.port}`;
    };
    return `${end(edge.from, "outputs")} → ${end(edge.to, "inputs")}`;
  };

  /**
   * Ask the machine that keeps the payload's flow (`to` for a new one): an answer that
   * arrives after the user left is dropped.
   */
  const call = <T>(
    method: string,
    payload: Record<string, unknown>,
    failure: string,
    done?: (result: T) => void,
    to?: Machine,
  ) => {
    const asked = generation;
    const machine =
      to ?? (typeof payload.flowId === "string" ? machineOf(payload.flowId) : undefined);
    void host.track(
      client.mcCall<T>(method, payload, machine ? environmentOf(machine) : undefined).then(
        (result) => {
          if (asked !== generation) return;
          done?.(result);
          host.refresh();
        },
        (cause: unknown) => {
          if (asked !== generation) return;
          host.status(`${failure}: ${refusal(cause)}`, "error");
        },
      ),
    );
  };

  /** The node types the machine offers: each runs its own plugins. */
  const loadTypes = (machine: Machine) => {
    const asked = generation;
    if (typesOf !== machine.id) {
      types = new Map();
      typesProblem = null;
      typesOf = machine.id;
    }
    void host.track(
      client.mcCall<FlowNodeTypesResult>("flow.nodeTypes", {}, environmentOf(machine)).then(
        (result) => {
          if (asked !== generation || typesOf !== machine.id) return;
          types = new Map(result.nodeTypes.map((type) => [type.type, type]));
          typesProblem = null;
          host.refresh();
        },
        (cause: unknown) => {
          if (asked !== generation || typesOf !== machine.id) return;
          typesProblem = errorText(cause);
          host.refresh();
        },
      ),
    );
  };

  /** What the picture shows of the graph: run progress alone does not redraw it. */
  const shapeOf = () =>
    JSON.stringify([
      graph.nodes.map((node) => [node.id, node.type, node.label]),
      graph.edges.map((edge) => [edge.from, edge.to]),
    ]);

  const drawPicture = (flowId: FlowId) => {
    const asked = { source: picture?.source ?? null, problem: null, shape: shapeOf() };
    picture = asked;
    const machine = machineOf(flowId);
    void host.track(
      client
        .mcCall<FlowMermaidResult>(
          "flow.mermaid",
          { flowId },
          machine ? environmentOf(machine) : undefined,
        )
        .then(
          (result) => {
            if (picture !== asked) return;
            picture = { ...asked, source: result.text };
            // Asks the MC to draw it, so `settled` can wait for the drawing.
            options.diagrams.get(result.text);
            void host.track(options.diagrams.settled());
            host.refresh();
          },
          (cause: unknown) => {
            if (picture !== asked) return;
            picture = { ...asked, problem: refusal(cause) };
            host.refresh();
          },
        ),
    );
  };

  const dropFlow = () => {
    leaveFlow?.();
    leaveFlow = null;
    followed = null;
    followedOn = null;
    content = EMPTY_STREAM_ENTITIES;
    contentProblem = null;
    graph = readFlowGraph(content);
    picture = null;
    listed = false;
  };

  const openList = (select?: string) => {
    dropFlow();
    view = { kind: "list" };
    picker = null;
    host.refresh();
    if (select) host.select(select);
  };

  /**
   * Follow the open flow's stream on its machine while that machine is reachable. One
   * the MC lost keeps what it showed, and is followed again (from a fresh snapshot)
   * once its machine is back.
   */
  const followFlow = () => {
    const machine = machineNamed(followedOn);
    const flowId = followed;
    if (!machine || !flowId || leaveFlow || !available(machine)) return;
    // The refusal may come before `follow` returns.
    let ended = false;
    let stop: (() => void) | null = null;
    stop = follow(
      machine,
      flowStreamId(flowId),
      (entities) => {
        const open = view.kind === "node" ? view.nodeId : null;
        const shown = (at: FlowGraph) => at.nodes.some((node) => node.id === open);
        const had = shown(graph);
        content = entities;
        contentProblem = null;
        graph = readFlowGraph(content);
        // A question, field or pick list open on a node's page was about the node that is gone.
        if (had && !shown(graph)) {
          host.dismiss();
          picker = null;
        }
        if (view.kind === "picture" && picture && picture.shape !== shapeOf()) {
          drawPicture(flowId);
        }
      },
      (message) => {
        if (unreachable(message)) {
          // What the flow showed stays; its machine is followed again when back.
          ended = true;
          if (stop && leaveFlow === stop) leaveFlow = null;
          stop?.();
          lose(machine);
        } else contentProblem = message;
      },
    );
    if (ended) stop();
    else leaveFlow = stop;
  };

  /** Open a flow on the machine that keeps it (`on` for one its index does not list yet). */
  const openFlow = (flowId: FlowId, select?: string, on?: Machine) => {
    view = { kind: "flow", flowId };
    picker = null;
    const machine = on ?? machineOf(flowId) ?? local();
    if (machine && (followed !== flowId || followedOn !== machine.id)) {
      dropFlow();
      followed = flowId;
      followedOn = machine.id;
      listed = flowOf(flowId) !== undefined;
      if (available(machine)) loadTypes(machine);
      followFlow();
    }
    host.refresh();
    if (select) host.select(select);
  };

  const openNode = (flowId: FlowId, nodeId: FlowNodeId) => {
    view = { kind: "node", flowId, nodeId };
    picker = null;
    host.refresh();
  };

  /** The options the picker's words leave. */
  const matches = (open: Picker) => {
    const words = (open.query ?? "").toLowerCase().split(/\s+/).filter(Boolean);
    return open.options().filter((option) => {
      const text = `${option.label} ${option.value ?? ""} ${option.keywords ?? ""}`.toLowerCase();
      return words.every((word) => text.includes(word));
    });
  };

  const pickId = (option: Option) => `pick:${option.key}`;

  /** Select the first option (or the search, when there is none yet). */
  const selectFirst = (open: Picker) => {
    const first = matches(open)[0];
    host.select(first ? pickId(first) : "pick:search");
  };

  const pick = (next: Omit<Picker, "from">, from: string) => {
    picker = { ...next, from };
    host.refresh();
    if (next.query === null) selectFirst(picker);
    else host.select("pick:search");
  };

  const closePicker = () => {
    const from = picker?.from;
    picker = null;
    host.refresh();
    if (from) host.select(from);
  };

  /** Make a flow on a machine: this one unless the user picked another. */
  const create = (machine: Machine | undefined = local()) =>
    host.ask({ label: "Name", placeholder: "Triage new issues" }, (name) => {
      if (name === "" || !machine) return;
      const asked = view;
      call<FlowIdResult>(
        "flow.create",
        { name },
        "Could not create the flow",
        (result) => {
          // Only while the user is still where they asked from.
          if (view === asked) openFlow(result.flowId, undefined, machine);
        },
        machine,
      );
    });

  const createOn = () =>
    pick(
      {
        title: "New flow on",
        query: null,
        empty: () => "No machine is reachable.",
        options: () =>
          machines.filter(available).map((machine) => ({
            key: `machine:${machine.id}`,
            label: machine.label,
            run: () => create(machine),
          })),
      },
      "newOn",
    );

  const rename = (flow: Flow) =>
    host.ask({ label: "Name", value: flow.name }, (name) => {
      if (name === "" || name === flow.name) return;
      call("flow.rename", { flowId: flow.id, name }, "Could not rename the flow");
    });

  const remove = (flow: Flow) =>
    host.confirm(`Delete “${flow.name}” and its run history?`, () =>
      call("flow.delete", { flowId: flow.id }, "Could not delete the flow", () => {
        host.status(`Deleted “${flow.name}”.`, "success");
        if (view.kind !== "list" && view.flowId === flow.id) openList();
      }),
    );

  const addNode = (flowId: FlowId) =>
    pick(
      {
        title: "Add a node",
        query: "",
        empty: () =>
          typesProblem ?? (types.size === 0 ? "Loading the node types…" : "No node matches."),
        options: () =>
          [...types.values()]
            .toSorted(
              (a, b) =>
                CATEGORIES.indexOf(a.category) - CATEGORIES.indexOf(b.category) ||
                a.label.localeCompare(b.label),
            )
            .map((type) => ({
              key: `type:${type.type}`,
              label: type.label,
              value: `${type.category} · ${type.description}`,
              keywords: `${type.type} ${type.pluginId ?? ""}`,
              run: () => {
                const asked = view;
                call<FlowNodeAddResult>(
                  "flow.node.add",
                  { flowId, type: type.type, position: placeNewNode(graph.nodes) },
                  "Could not add the node",
                  (result) => {
                    if (view === asked) openNode(flowId, result.nodeId);
                  },
                );
              },
            })),
      },
      "add",
    );

  const update = (flowId: FlowId, nodeId: FlowNodeId, patch: Record<string, unknown>) =>
    call("flow.node.update", { flowId, nodeId, ...patch }, "Could not change the node");

  const editLabel = (flowId: FlowId, node: FlowNode) =>
    host.ask(
      { label: "Label", value: node.label ?? "", placeholder: types.get(node.type)?.label ?? "" },
      (text) => {
        if (text === (node.label ?? "")) return;
        update(flowId, node.id, { label: text === "" ? null : text });
      },
    );

  const editField = (flowId: FlowId, node: FlowNode, field: PluginSettingField) => {
    const value = node.config[field.key] ?? ("default" in field ? field.default : undefined);
    const set = (next: unknown) => update(flowId, node.id, { config: { [field.key]: next } });
    if (field.type === "boolean") {
      set(value !== true);
      return;
    }
    if (field.type === "choice") {
      pick(
        {
          title: field.label,
          query: null,
          empty: () => "Nothing to choose.",
          options: () =>
            field.options
              .filter((option) => option.disabled !== true)
              .map((option) => ({
                key: `choice:${option.value}`,
                label: option.label,
                run: () => set(option.value),
              })),
        },
        `config:${field.key}`,
      );
      return;
    }
    const shown = fieldText(field, value);
    const long = field.type === "longText";
    const label = long ? `${field.label} (\\n starts a line)` : field.label;
    // A long text keeps the spaces it starts or ends with; other fields are trimmed.
    host.ask({ label, value: shown, trim: !long, secret: field.type === "secret" }, (text) => {
      // An untouched field is not sent: it may hold a default, or a secret not shown.
      if (text === (long ? shown : shown.trim())) return;
      const parsed = parseFieldText(field, text);
      if ("problem" in parsed) host.status(parsed.problem, "warning");
      else set(parsed.value);
    });
  };

  const connect = (flowId: FlowId, node: FlowNode) =>
    pick(
      {
        title: `Connect ${numbered(node)}`,
        query: null,
        empty: () =>
          typesProblem ??
          (types.size === 0
            ? "Loading the node types…"
            : "No other node has a port that fits this one's."),
        options: () =>
          connectionChoices(graph, types, node.id).map(({ from, to }) => ({
            key: `edge:${from.node.id}:${from.port.id}>${to.node.id}:${to.port.id}`,
            label: `${numbered(from.node)} · ${from.port.label} → ${numbered(to.node)} · ${to.port.label}`,
            run: () =>
              call(
                "flow.edge.connect",
                {
                  flowId,
                  from: { nodeId: from.node.id, port: from.port.id },
                  to: { nodeId: to.node.id, port: to.port.id },
                },
                "Could not connect",
              ),
          })),
      },
      "connect",
    );

  const disconnect = (flowId: FlowId, node: FlowNode) =>
    pick(
      {
        title: `Disconnect ${numbered(node)}`,
        query: null,
        empty: () => "This node has no connections.",
        options: () =>
          graph.edges
            .filter((edge) => edge.from.nodeId === node.id || edge.to.nodeId === node.id)
            .map((edge) => ({
              key: `edge:${edge.id}`,
              label: edgeText(edge),
              run: () =>
                call(
                  "flow.edge.disconnect",
                  { flowId, edgeIds: [edge.id] },
                  "Could not disconnect",
                ),
            })),
      },
      "disconnect",
    );

  const removeNode = (flowId: FlowId, node: FlowNode) =>
    host.confirm(`Remove ${numbered(node)} and its connections?`, () =>
      call("flow.node.remove", { flowId, nodeIds: [node.id] }, "Could not remove the node", () => {
        if (view.kind === "node" && view.nodeId === node.id) openFlow(flowId, "add");
      }),
    );

  const listItems = (): SectionItem[] => {
    const known = flows();
    const here = local();
    const items: SectionItem[] = [];
    // A machine is named once there is more than one, as the desktop's list does.
    const many = machines.length > 1;
    for (const machine of machines) {
      const problem = indexes.get(machine.id)?.problem;
      if (problem) {
        items.push({
          kind: "note",
          text: many ? `${machine.label}: ${problem}` : problem,
          tone: "error",
        });
      }
    }
    const hereIndex = here ? indexes.get(here.id) : undefined;
    if (!hereIndex?.problem && !hereIndex?.entities.ready && known.length === 0) {
      items.push({ kind: "note", text: "Loading flows…" });
    } else if (known.length === 0) {
      items.push({
        kind: "note",
        text: "No flows yet. A flow runs steps when something happens: a timer, a message, or you.",
      });
    }
    for (const { flow, machine } of known) {
      const reachable = available(machine);
      items.push({
        kind: "row",
        id: `flow:${flow.id}`,
        label: flow.name,
        value: [many ? machine.label : null, reachable ? flowState(flow) : "unavailable"]
          .filter(Boolean)
          .join(" · "),
        tone: !reachable
          ? "dim"
          : flow.held || flow.triggerError
            ? "warning"
            : flow.enabled
              ? "success"
              : "dim",
        run: () => openFlow(flow.id),
      });
    }
    items.push(
      { kind: "blank" },
      { kind: "row", id: "new", label: "New flow…", run: () => create() },
    );
    if (machines.filter(available).length > 1) {
      items.push({ kind: "row", id: "newOn", label: "New flow on…", run: createOn });
    }
    return items;
  };

  const flowItems = (flow: Flow): SectionItem[] => {
    const items: SectionItem[] = [];
    const machine = machineOf(flow.id);
    if (machine && !available(machine)) {
      items.push({
        kind: "note",
        text: `${machine.label} is offline: this is what it last showed.`,
        tone: "warning",
      });
    }
    if (flow.owner.type === "plugin") {
      items.push({ kind: "note", text: `Provided by the ${flow.owner.pluginId} plugin.` });
    }
    if (flow.held) {
      items.push({ kind: "note", text: `Held: ${flow.held.reason}`, tone: "warning" });
      // A node waiting on a grant says what it may do; the row lets it.
      for (const need of flow.held.missing ?? []) {
        items.push(
          { kind: "note", text: need.consent },
          {
            kind: "row",
            id: `grant:${need.nodeId}:${need.permission}`,
            label: `Grant: ${need.consent}`,
            tone: "warning",
            run: () =>
              call(
                "flow.grant",
                {
                  flowId: flow.id,
                  nodeId: need.nodeId,
                  permission: need.permission,
                  scope: need.scope,
                },
                "Could not grant it",
                () => host.status("Granted.", "success"),
              ),
          },
        );
      }
    }
    // The way back: a grant given stays listed until it is revoked.
    for (const grant of graph.grants) {
      const node = graph.nodes.find((each) => each.id === grant.nodeId);
      items.push({
        kind: "row",
        id: `revoke:${grant.id}`,
        label: `Revoke: ${node ? nameOf(node) : grant.nodeId} · ${grant.permission}`,
        run: () =>
          call(
            "flow.revoke",
            { flowId: flow.id, nodeId: grant.nodeId, permission: grant.permission },
            "Could not revoke it",
            () => host.status("Revoked.", "success"),
          ),
      });
    }
    if (flow.triggerError) {
      items.push({ kind: "note", text: flow.triggerError, tone: "warning" });
    }
    items.push({
      kind: "row",
      id: "run",
      label: "Run now",
      run: () =>
        // The MC may queue the run behind another: the outline shows which.
        call("flow.runNow", { flowId: flow.id }, "Could not run the flow", () =>
          host.status("Run requested.", "success"),
        ),
    });
    for (const run of activeRuns(graph)) {
      items.push({
        kind: "row",
        id: `cancel:${run.id}`,
        label: "Cancel run",
        value: `${run.status} · ${run.trigger.summary}`,
        tone: runTone(run.status),
        run: () =>
          call(
            "flow.run.cancel",
            { flowId: flow.id, runId: run.id },
            "Could not cancel the run",
            // A run that ended first stays as it ended: "Last run" shows which.
            () => host.status("Cancel requested.", "success"),
          ),
      });
    }
    // A run waiting on a proposal goes on once someone approves or rejects it;
    // the MC takes the first answer and refuses the rest.
    for (const proposal of openProposals(graph)) {
      const key = `${proposal.run.id}:${proposal.nodeId}`;
      const decide = (decision: "approved" | "rejected", said: string) =>
        call(
          "flow.run.decide",
          { flowId: flow.id, runId: proposal.run.id, nodeId: proposal.nodeId, decision },
          "Could not decide the proposal",
          () => host.status(said, "success"),
        );
      items.push(
        { kind: "note", text: `Proposal: ${proposal.text}`, tone: "warning" },
        {
          kind: "row",
          id: `approve:${key}`,
          label: "Approve",
          run: () => decide("approved", "Approved."),
        },
        {
          kind: "row",
          id: `reject:${key}`,
          label: "Reject",
          run: () => decide("rejected", "Rejected."),
        },
      );
    }
    items.push(
      {
        kind: "row",
        id: "enabled",
        label: "Enabled",
        value: flow.enabled ? "On" : "Off",
        run: () =>
          call(
            "flow.setEnabled",
            { flowId: flow.id, enabled: !flow.enabled },
            "Could not change the flow",
          ),
      },
      {
        kind: "row",
        id: "keepTriggerValues",
        label: "Keep trigger values",
        value: flow.keepTriggerValues === false ? "Off" : "On",
        run: () =>
          call(
            "flow.setKeepTriggerValues",
            { flowId: flow.id, keepTriggerValues: flow.keepTriggerValues === false },
            "Could not change the flow",
          ),
      },
      { kind: "row", id: "rename", label: "Name", value: flow.name, run: () => rename(flow) },
      { kind: "row", id: "delete", label: "Delete flow…", run: () => remove(flow) },
      { kind: "blank" },
      { kind: "heading", text: "Last run" },
    );
    const last = graph.runs[0];
    if (!last) items.push({ kind: "note", text: "No runs yet." });
    else {
      items.push({
        kind: "note",
        text: `${last.status} · ${last.trigger.summary}`,
        tone: runTone(last.status),
      });
      if (last.error) items.push({ kind: "note", text: last.error, tone: "error" });
    }
    items.push({ kind: "blank" }, { kind: "heading", text: "Nodes" });
    if (contentProblem) items.push({ kind: "note", text: contentProblem, tone: "error" });
    else if (!content.ready) items.push({ kind: "note", text: "Loading the nodes…" });
    else if (graph.nodes.length === 0) {
      items.push({ kind: "note", text: "No nodes yet. Start with a trigger." });
    }
    for (const node of graph.nodes) {
      const status = last?.nodes[node.id]?.status;
      const type = types.get(node.type);
      const unknown = types.size > 0 && !type;
      // A node without a label of its own is already named by its type.
      const kind = node.label === null ? null : (type?.label ?? node.type);
      items.push({
        kind: "row",
        id: `node:${node.id}`,
        label: numbered(node),
        value: [kind, unknown ? "unavailable" : null, status].filter(Boolean).join(" · "),
        tone: unknown ? "warning" : status ? runTone(status) : "dim",
        run: () => openNode(flow.id, node.id),
      });
    }
    // A new node goes beside the others, so it waits until they are known.
    if (content.ready && !contentProblem) {
      items.push({ kind: "row", id: "add", label: "Add node…", run: () => addNode(flow.id) });
    }
    items.push({
      kind: "row",
      id: "picture",
      label: "Picture",
      run: () => {
        view = { kind: "picture", flowId: flow.id };
        picture = null;
        drawPicture(flow.id);
        host.refresh();
      },
    });
    return items;
  };

  const runNodeItems = (state: FlowRunNode): SectionItem[] => [
    { kind: "heading", text: "Last run" },
    { kind: "note", text: state.status, tone: runTone(state.status) },
    ...(state.error ? [{ kind: "note", text: state.error, tone: "error" } as const] : []),
    ...(state.preview ? [{ kind: "note", text: state.preview } as const] : []),
    ...(state.notKept?.length
      ? [{ kind: "note", text: `Not kept: ${state.notKept.join(", ")}`, tone: "dim" } as const]
      : []),
    { kind: "blank" },
  ];

  const nodeItems = (flowId: FlowId, node: FlowNode): SectionItem[] => {
    const type = types.get(node.type);
    const items: SectionItem[] = [];
    if (type) items.push({ kind: "note", text: type.description });
    else {
      items.push({
        kind: "note",
        text: typesProblem ?? `This MC offers no “${node.type}” node right now.`,
        tone: "warning",
      });
    }
    items.push({ kind: "blank" });
    const state = graph.runs[0]?.nodes[node.id];
    if (state) items.push(...runNodeItems(state));
    items.push({
      kind: "row",
      id: "label",
      label: "Label",
      value: node.label ?? type?.label ?? node.type,
      run: () => editLabel(flowId, node),
    });
    if (type && type.config.length > 0) {
      items.push({ kind: "blank" }, { kind: "heading", text: "Settings" });
      for (const field of type.config) {
        const value = node.config[field.key] ?? ("default" in field ? field.default : undefined);
        items.push({
          kind: "row",
          id: `config:${field.key}`,
          label: field.label,
          value: shownValue(field, value),
          run: () => editField(flowId, node, field),
        });
        if (field.description) {
          items.push({ kind: "note", text: field.description, indent: 2 });
        }
      }
    }
    items.push({ kind: "blank" }, { kind: "heading", text: "Connections" });
    const edges = graph.edges.filter(
      (edge) => edge.from.nodeId === node.id || edge.to.nodeId === node.id,
    );
    if (edges.length === 0) items.push({ kind: "note", text: "Not connected." });
    for (const edge of edges) items.push({ kind: "note", text: edgeText(edge), tone: "text" });
    items.push({ kind: "row", id: "connect", label: "Connect…", run: () => connect(flowId, node) });
    if (edges.length > 0) {
      items.push({
        kind: "row",
        id: "disconnect",
        label: "Disconnect…",
        run: () => disconnect(flowId, node),
      });
    }
    items.push(
      { kind: "blank" },
      {
        kind: "row",
        id: "remove",
        label: "Remove node…",
        run: () => removeNode(flowId, node),
      },
    );
    return items;
  };

  const pictureItems = (): SectionItem[] => {
    if (picture?.problem) return [{ kind: "note", text: picture.problem, tone: "error" }];
    const source = picture?.source;
    const answer = source == null ? undefined : options.diagrams.get(source);
    if (source == null || !answer) return [{ kind: "note", text: "Drawing the picture…" }];
    // A line is a row, so ↑/↓ scroll a picture taller than the pane.
    const lines = (text: string): SectionItem[] =>
      text.split("\n").map((line, at) => ({
        kind: "row",
        id: `line:${at}`,
        label: line,
        clip: true,
      }));
    if (answer.status === "drawn") return lines(answer.text ?? "");
    return [{ kind: "note", text: answer.reason, tone: "warning" }, ...lines(source)];
  };

  const pickerItems = (open: Picker): SectionItem[] => {
    const shown = matches(open);
    const items: SectionItem[] = [];
    if (open.query !== null) {
      items.push({
        kind: "row",
        id: "pick:search",
        label: "Search…",
        value: open.query,
        run: () =>
          host.ask({ label: "Search", value: open.query ?? "" }, (query) => {
            if (!picker) return;
            picker = { ...picker, query };
            host.refresh();
            selectFirst(picker);
          }),
      });
    }
    if (shown.length === 0) items.push({ kind: "note", text: open.empty() });
    for (const option of shown) {
      items.push({
        kind: "row",
        id: pickId(option),
        label: option.label,
        ...(option.value === undefined ? {} : { value: option.value }),
        clip: true,
        run: () => {
          closePicker();
          option.run();
        },
      });
    }
    return items;
  };

  /** The MC dropped a machine's streams: keep what they had, and read the machines again. */
  function lose(machine: Machine): void {
    lost.add(machine.id);
    const index = indexes.get(machine.id);
    index?.leave?.();
    if (index) index.leave = null;
    load();
  }

  /** Follow a machine's index; what arrives replaces what it listed. */
  const followIndex = (machine: Machine, index: Index) => {
    // The refusal may come before `follow` returns.
    let ended = false;
    let stop: (() => void) | null = null;
    stop = follow(
      machine,
      FLOWS_STREAM_ID,
      (entities) => {
        index.entities = entities;
        index.problem = null;
        if (view.kind === "list" || !entities.ready || followedOn !== machine.id) return;
        const { flowId } = view;
        if (readFlows(entities).some((flow) => flow.id === flowId)) listed = true;
        else if (listed) {
          // A question or field open on the page was about the flow that is gone.
          host.dismiss();
          host.status("The flow was deleted.", "info");
          openList();
        }
      },
      (message) => {
        if (unreachable(message)) {
          ended = true;
          if (stop && index.leave === stop) index.leave = null;
          stop?.();
          lose(machine);
        } else index.problem = message;
      },
    );
    if (ended) stop();
    else index.leave = stop;
  };

  /**
   * Make what is followed match the machines: each reachable machine's index and the
   * open flow's stream. A machine seen offline may be followed again once it is back;
   * one that left the cluster takes its flows with it, and its open flow closes.
   */
  const sync = (next: ReadonlyArray<Machine>) => {
    machines = next.map((machine) =>
      machine.local ? { ...machine, label: "This machine" } : machine,
    );
    for (const [id, index] of indexes) {
      const machine = machineNamed(id);
      if (machine?.online) continue;
      index.leave?.();
      index.leave = null;
      if (!machine) indexes.delete(id);
    }
    for (const id of lost) if (!machineNamed(id)?.online) lost.delete(id);
    for (const machine of machines) {
      if (!available(machine)) continue;
      const index = indexes.get(machine.id) ?? {
        entities: EMPTY_STREAM_ENTITIES,
        problem: null,
        leave: null,
      };
      indexes.set(machine.id, index);
      if (!index.leave) followIndex(machine, index);
    }
    if (followed && !machineNamed(followedOn)) {
      if (view.kind !== "list") host.status("That machine left the cluster.", "info");
      openList();
      return;
    }
    const open = machineNamed(followedOn);
    if (open && !available(open)) {
      leaveFlow?.();
      leaveFlow = null;
    } else if (open) {
      if (typesOf !== open.id || typesProblem !== null) loadTypes(open);
      followFlow();
    }
    host.refresh();
  };

  let machinesAsked = 0;
  /** Read the machines again and follow what they say. */
  function load(): void {
    const asked = ++machinesAsked;
    const at = generation;
    void host.track(
      host.machines().then((next) => {
        if (asked !== machinesAsked || at !== generation) return;
        sync(next);
      }),
    );
  }

  const leave = () => {
    generation += 1;
    for (const index of indexes.values()) index.leave?.();
    indexes.clear();
    lost.clear();
    machines = [];
    unlisten?.();
    unlisten = null;
    dropFlow();
    typesOf = null;
    view = { kind: "list" };
    picker = null;
  };

  return {
    id: "flows",
    commands: () => [
      {
        id: "section.flows",
        title: "Open flows",
        keywords: "nodes automation graph pipeline trigger run outline",
        action: "section.open",
        payload: { id: "flows" },
      },
    ],
    open: () => {
      leave();
      types = new Map();
      typesProblem = null;
      unlisten = options.diagrams.listen(() => host.refresh());
      load();
    },
    close: leave,
    /** A machine came, went or changed: follow each reachable one's flows. */
    machinesChanged: load,
    page: () => {
      if (picker) return { title: picker.title, items: pickerItems(picker) };
      if (view.kind === "list") return { title: "Flows", items: listItems() };
      const flow = flowOf(view.flowId);
      const title = flow?.name ?? "Flow";
      if (view.kind === "picture") return { title: `${title} · picture`, items: pictureItems() };
      if (view.kind === "node") {
        const nodeId = view.nodeId;
        const node = graph.nodes.find((candidate) => candidate.id === nodeId);
        return node
          ? { title: `${title} · ${numbered(node)}`, items: nodeItems(view.flowId, node) }
          : { title, items: [{ kind: "note", text: "This node is not in the flow." }] };
      }
      return {
        title,
        items: flow ? flowItems(flow) : [{ kind: "note", text: "Loading the flow…" }],
      };
    },
    back: () => {
      if (picker) {
        closePicker();
        return true;
      }
      if (view.kind === "list") return false;
      if (view.kind === "flow") openList(`flow:${view.flowId}`);
      else openFlow(view.flowId, view.kind === "node" ? `node:${view.nodeId}` : "picture");
      return true;
    },
  };
}
