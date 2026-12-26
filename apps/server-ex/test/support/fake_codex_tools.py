# What a thread's configuration means for its work in the fake `codex app-server`
# (fake_codex.py): the environment of the commands it runs, and which MCP server a tool is
# called on. As in Codex, the layers are $CODEX_HOME/config.toml, over it the launch
# arguments and the thread's own `config`, which merge as fake_codex_launch.py says.
#
# A turn 'call tool {"tool": NAME, "arguments": {...}}' calls NAME on the first HTTP server
# that offers it and answers "called NAME: RESULT". Under FAKE_CODEX_CODE_MODE a server's
# tools are called from a script, unless it leaves them out of Code Mode: the turn then
# shows the script ("exec") and a "wait" for each time the model polls it.
#
# A turn "reason, then run a tool" reasons in two sections and runs a command. With the
# thread's `concurrent_reasoning_summaries` on, the command runs once the first section is
# there and each section comes whole, the second when the gate file "summary" exists;
# without it, the command waits for both, which come a few letters at a time.
import copy, json, os, threading, time, urllib.request
import fake_codex_launch
try:
    import tomllib
except ImportError:  # a Python before 3.11: only the other layers count
    tomllib = None

THREADS = {}  # each thread's `config`, by its id
POLL = 0.5  # seconds a script runs before the model gets it back to wait on
calls = 0
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # this machine's MC, never through a proxy


def opened(thread_id, params):
    THREADS[thread_id] = params.get("config") or {}


def merged(under, over):
    if not (isinstance(under, dict) and isinstance(over, dict)):
        return over
    return {**under, **{name: merged(under.get(name), value) for name, value in over.items()}}


def config(thread_id):
    path = os.path.join(os.environ.get("CODEX_HOME") or "", "config.toml")
    user = {}
    if tomllib and os.environ.get("CODEX_HOME") and os.path.exists(path):
        with open(path, "rb") as f:
            user = tomllib.load(f)
    session = copy.deepcopy(fake_codex_launch.LAUNCHED)
    for key, value in THREADS.get(thread_id, {}).items():
        fake_codex_launch.put(session, key, value)
    return merged(user, session)


def environment(thread_id):
    policy = config(thread_id).get("shell_environment_policy") or {}
    return {**os.environ, **{name: str(value) for name, value in (policy.get("set") or {}).items()}}


def offers(server, tool):
    return "url" in server and tool in server.get("enabled_tools", [tool]) and tool not in server.get("disabled_tools", [])


def request(server, tool, arguments):
    body = json.dumps({"jsonrpc": "2.0", "id": calls, "method": "tools/call",
                       "params": {"name": tool, "arguments": arguments}}).encode()
    asked = urllib.request.Request(server["url"], data=body, headers={
        "Content-Type": "application/json", "Accept": "application/json", **server.get("http_headers", {})})
    with DIRECT.open(asked, timeout=60) as reply:
        return json.loads(reply.read())["result"]


def item(ctx, send, event, fields):
    send({"method": f"item/{event}", "params": {**ctx, "item": fields}})


def play(text, ctx, send, say):
    """Plays a turn that calls a tool; True when the text asked for one."""
    global calls
    if text == "reason, then run a tool":
        reason(ctx, send)
        say(ctx, "say done")
        return True
    if not text.startswith("call tool "):
        return False
    asked = json.loads(text[len("call tool "):])
    tool, arguments = asked["tool"], asked.get("arguments") or {}
    servers = config(ctx["threadId"]).get("mcp_servers") or {}
    name = next((name for name, server in servers.items() if offers(server, tool)), None)
    if name is None:
        say(ctx, f"say no server offers {tool}")
        return True
    calls += 1
    if os.environ.get("FAKE_CODEX_CODE_MODE") and "code_mode" not in servers[name].get("omit_tools_from", []):
        result = scripted(ctx, send, servers[name], tool, arguments)
    else:
        call = {"type": "mcpToolCall", "id": f"call-{ctx['turnId']}-{calls}", "server": name, "tool": tool,
                "arguments": arguments, "status": "inProgress", "result": None, "error": None}
        item(ctx, send, "started", call)
        result = request(servers[name], tool, arguments)
        item(ctx, send, "completed", {**call, "result": result, "status": "failed" if result.get("isError") else "completed"})
    say(ctx, f"say called {tool}: {result['content'][0]['text']}")
    return True


SECTIONS = ("**Looking around**\n\nThe tests come first.", "**Deciding**\n\nOne file to change.")


def reason(ctx, send):
    beside = (config(ctx["threadId"]).get("features") or {}).get("concurrent_reasoning_summaries")
    thought = {"type": "reasoning", "id": f"think-{ctx['turnId']}", "summary": [], "content": []}
    part = {**ctx, "itemId": thought["id"]}

    def section(index):
        size = len(SECTIONS[index]) if beside else 5
        if index or not beside:
            send({"method": "item/reasoning/summaryPartAdded", "params": {**part, "summaryIndex": index}})
        for at in range(0, len(SECTIONS[index]), size):
            send({"method": "item/reasoning/summaryTextDelta", "params": {**part, "summaryIndex": index, "delta": SECTIONS[index][at:at + size]}})

    def tool():
        ran = {"type": "commandExecution", "id": f"ran-{ctx['turnId']}", "command": "ls test", "status": "inProgress"}
        item(ctx, send, "started", ran)
        item(ctx, send, "completed", {**ran, "status": "completed", "aggregatedOutput": "shop_test", "exitCode": 0})

    item(ctx, send, "started", thought)
    section(0)
    if beside:
        tool()
    gate = os.path.join(os.environ["FAKE_CODEX_GATE"], "summary")
    while not os.path.exists(gate):
        time.sleep(0.01)
    section(1)
    item(ctx, send, "completed", {**thought, "summary": list(SECTIONS)})
    if not beside:
        tool()


def scripted(ctx, send, server, tool, arguments):
    answer = []
    script = threading.Thread(target=lambda: answer.append(request(server, tool, arguments)), daemon=True)
    script.start()
    polls = 0
    while True:
        shown = {"type": "dynamicToolCall", "id": f"script-{ctx['turnId']}-{calls}-{polls}",
                 "tool": "wait" if polls else "exec", "arguments": {"tool": tool}, "status": "inProgress"}
        item(ctx, send, "started", shown)
        script.join(POLL)
        item(ctx, send, "completed", {**shown, "status": "completed", "success": True, "contentItems": []})
        polls += 1
        if not script.is_alive():
            return answer[0]
