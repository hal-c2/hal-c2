# Codex's effective config, as the real app-server builds it: the launch arguments'
# `-c key=value` overrides first, then a thread's `config` param on thread/start,
# thread/resume and thread/fork, each key applied the same way. A key is a dotted path:
# its last part is set, replacing what was there, so a nested table replaces the table
# before it while a dotted key merges into it.
#
# What a thread then has: `env(thread)` is what a command its agent runs sees through
# `shell_environment_policy.set`; `servers(thread)` is its MCP servers, each with the
# tools the model calls directly and those it reaches through Code Mode.
import copy, json, os, sys, tomllib

threads = {}


def _value(raw):
    try:
        return tomllib.loads(f"v = {raw}")["v"]
    except tomllib.TOMLDecodeError:
        return raw


def overrides(argv):
    """The `-c`/`--config` overrides in `argv`, as (key, value) pairs in order."""
    found, i = [], 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-c", "--config") and i + 1 < len(argv):
            found.append(argv[i + 1])
            i += 2
            continue
        if arg.startswith(("--config=", "-c=")):
            found.append(arg.partition("=")[2])
        # `--enable X` and `--disable X` are `-c features.X=true|false`.
        if arg in ("--enable", "--disable") and i + 1 < len(argv):
            found.append(f"features.{argv[i + 1]}={'true' if arg == '--enable' else 'false'}")
            i += 2
            continue
        i += 1
    pairs = []
    for override in found:
        key, _, raw = override.partition("=")
        pairs.append((key.strip(), _value(raw.strip())))
    return pairs


def apply(config, key, value):
    node = config
    *path, last = key.split(".")
    for part in path:
        if not isinstance(node.get(part), dict):
            node[part] = {}
        node = node[part]
    node[last] = copy.deepcopy(value)
    return config


def launch():
    config = {}
    for key, value in overrides(sys.argv[1:]):
        apply(config, key, value)
    return config


def open_thread(thread_id, params):
    config = launch()
    for key, value in (params.get("config") or {}).items():
        apply(config, key, value)
    threads[thread_id] = config
    # FAKE_CODEX_CONFIG_LOG collects each opened thread's effective config.
    log = os.environ.get("FAKE_CODEX_CONFIG_LOG")
    if log:
        with open(log, "a") as f:
            f.write(json.dumps({"thread": thread_id, "config": config}) + "\n")


def carry(source, thread_id):
    """A thread rolled back keeps the config it was opened with."""
    threads[thread_id] = config(source)


def config(thread_id):
    return threads.get(thread_id) or launch()


def env(thread_id):
    return dict(((config(thread_id).get("shell_environment_policy") or {}).get("set")) or {})


# Code Mode: Codex reaches a server's tools through a script unless the server omits
# them from it. `FAKE_CODEX_SERVER_TOOLS` names each server's tools (JSON); HAL-C2's own
# servers have their real names.
HAL_C2_TOOLS = ["hal_c2_thread_wait", "delegate_task", "hal_c2_thread_read", "hal_c2_thread_send"]


def servers(thread_id):
    listed = json.loads(os.environ.get("FAKE_CODEX_SERVER_TOOLS") or "{}")
    found = {}
    for name, server in (config(thread_id).get("mcp_servers") or {}).items():
        if not isinstance(server, dict) or server.get("enabled") is False:
            continue
        if not server.get("url") and not server.get("command"):
            raise ValueError(f"invalid transport in `mcp_servers.{name}`")
        tools = listed.get(name) or (HAL_C2_TOOLS if name.startswith("hal-c2") else ["search"])
        if "enabled_tools" in server:
            tools = [tool for tool in tools if tool in server["enabled_tools"]]
        tools = [tool for tool in tools if tool not in server.get("disabled_tools", [])]
        # With Code Mode on, the model reaches a server's tools through a script it
        # writes, unless the server keeps them out of it.
        code_mode = (config(thread_id).get("features") or {}).get("code_mode") is True
        direct = not code_mode or "code_mode" in server.get("omit_tools_from", [])
        found[name] = {"tools": tools, "direct": direct}
    return found


def omitted(thread_id, name):
    """Where server `name` keeps its tools out of (`omit_tools_from`)."""
    server = (config(thread_id).get("mcp_servers") or {}).get(name) or {}
    return server.get("omit_tools_from", [])
