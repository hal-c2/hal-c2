// Loads HAL-C2's Pi extension the way Pi does, hands one event to the handlers it
// registered for it, and prints as JSON:
//   result    the last handler's result (`null` when they leave the event alone)
//   notices   what they told the user through `ctx.ui.notify`
//   confirms  what they asked the user through `ctx.ui.confirm`
//   tools     the tools the extension registered by then
//   active    the tools Pi declares to the model, by name
//   found     the tools Pi's `tool_search` can find, by name
//   timeouts  the time limits (ms) it set on its requests
// Usage:
//   bun pi_extension_harness.ts <extension.ts> <event name> <event json> <ctx json>
// The event name `run_tool` runs a registered tool instead: the event is its `name` and
// `params`, and what it throws is the result's `threw`.
// The ctx JSON is the handlers' `ctx`; `trusted` (default true) answers
// `ctx.isProjectTrusted()`, `confirmed` (default false) every `ctx.ui.confirm`, and
// `expire` (default false) makes each time limit pass at once. `search` is where a Pi
// with a `tool_search` says it is from; one without it is older than 0.99, and knows no
// tool exposure. `argv` is what Pi was started with, and `started` (default false) has
// the session start before the event. Pi itself is not
// installed here: `typebox`, the extension's only runtime import from Pi, becomes a
// stand-in that hands a schema back as it is, and the `pi` API records handlers and tools.
const [extension, name, event, ctxJson] = Bun.argv.slice(2);

const Type = { Unsafe: (schema: unknown) => schema, Object: () => ({ type: "object" }) };
Bun.plugin({
  name: "typebox stand-in",
  setup(build) {
    build.module("typebox", () => ({ exports: { Type }, loader: "object" }));
  },
});

type Handler = (event: unknown, ctx: unknown) => unknown;
type Tool = {
  name: string;
  exposure?: string;
  execute: (id: string, params: unknown, signal: AbortSignal) => Promise<unknown>;
};
const {
  trusted = true,
  confirmed = false,
  expire = false,
  search,
  argv = [],
  started = false,
  ...fields
} = JSON.parse(ctxJson);
process.argv.push(...argv);
const handlers = new Map<string, Handler[]>();
const tools = new Map<string, Tool>();
const active = new Set<string>(["read"]);
let loaded = false;
const api: Record<string, unknown> = {
  on: (event: string, handler: Handler) =>
    void handlers.set(event, [...(handlers.get(event) ?? []), handler]),
  registerTool: (tool: Tool) => {
    tools.set(tool.name, tool);
    if (search === undefined || (tool.exposure ?? "direct") === "direct") active.add(tool.name);
  },
  // Pi refuses these while an extension loads.
  getAllTools: () => {
    if (!loaded) throw new Error("Action methods cannot be called during extension loading.");
    const own = [...tools.values()].map((tool) => ({ ...tool, sourceInfo: { path: extension } }));
    return search === undefined
      ? own
      : [...own, { name: "tool_search", sourceInfo: { path: search } }];
  },
  getActiveTools: () => [...active],
  setActiveTools: (names: string[]) => {
    active.clear();
    for (const name of names) active.add(name);
  },
};
const pi = new Proxy(api, { get: (target, key) => target[String(key)] ?? (() => undefined) });

const notices: { message: string; type?: string }[] = [];
const confirms: { title: string; message: string }[] = [];
const ctx = {
  ...fields,
  hasUI: true,
  isProjectTrusted: () => trusted,
  ui: {
    notify: (message: string, type?: string) => void notices.push({ message, type }),
    confirm: async (title: string, message: string) => {
      confirms.push({ title, message });
      return confirmed;
    },
  },
};

const timeouts: number[] = [];
const timeout = AbortSignal.timeout.bind(AbortSignal);
AbortSignal.timeout = (ms: number) => {
  timeouts.push(ms);
  return timeout(expire ? 50 : ms);
};

async function run(): Promise<unknown> {
  const input = JSON.parse(event);
  if (name === "run_tool") {
    const tool = tools.get(input.name);
    if (tool === undefined) throw new Error(`the extension has no tool ${input.name}`);
    return tool
      .execute("call-1", input.params, new AbortController().signal)
      .catch((error: Error) => ({ threw: error.message }));
  }
  const registered = handlers.get(name) ?? [];
  if (registered.length === 0) throw new Error(`the extension does not handle ${name}`);
  if (started) {
    const start = { type: "session_start", reason: "startup" };
    for (const handler of handlers.get("session_start") ?? []) await handler(start, ctx);
  }
  let result: unknown = null;
  for (const handler of registered) result = (await handler(JSON.parse(event), ctx)) ?? result;
  return result;
}

const { default: register } = await import(extension);
await register(pi);
loaded = true;
const result = (await run()) ?? null;
const found = [...tools.values()].filter((tool) => search && tool.exposure === "deferred");
console.log(
  JSON.stringify({
    result,
    notices,
    confirms,
    tools: [...tools.values()],
    active: [...active],
    found: found.map((tool) => tool.name),
    timeouts,
  }),
);
