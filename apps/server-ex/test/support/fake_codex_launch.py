# What the fake Codex's launch arguments set (`-c key=value`, `--enable`, `--disable`),
# kept as Codex keeps them: a layer of configuration of their own, under what a thread's
# `config` sets. A key is split at each dot, a table set whole takes the place of the one
# there, and a feature switched on or off keeps the options it was given.
import copy, sys
try:
    import tomllib
except ImportError:  # a Python before 3.11: values are read as text
    tomllib = None

OPENS = ("thread/start", "thread/resume", "thread/fork")


def put(config, key, value):
    *path, last = key.split(".")
    for name in path:
        if not isinstance(config.get(name), dict):
            config[name] = {}
        config = config[name]
    if path == ["features"] and isinstance(value, bool) and isinstance(config.get(last), dict):
        config[last]["enabled"] = value
    else:
        config[last] = value


def parsed(text):
    try:
        return tomllib.loads(f"value = {text}")["value"]
    except (AttributeError, ValueError):
        return text.strip("\"'")


def launched(args):
    config = {}
    for option, value in zip(args, args[1:]):
        if option in ("-c", "--config"):
            key, _, text = value.partition("=")
            put(config, key.strip(), parsed(text.strip()))
        elif option in ("--enable", "--disable"):
            put(config, f"features.{value}", option == "--enable")
    return config


LAUNCHED = launched(sys.argv[1:])


def layers():
    """config/read's `layers`: the launch arguments' own."""
    if not LAUNCHED:
        return []
    return [{"name": {"type": "sessionFlags"}, "version": "1", "config": LAUNCHED}]


def opened(message):
    """For the trace entry of a request that opens a thread: the tables it ends up with."""
    if not LAUNCHED or message.get("method") not in OPENS:
        return {}
    config = copy.deepcopy(LAUNCHED)
    for key, value in (message["params"].get("config") or {}).items():
        put(config, key, value)
    return {"opened": {name: config.get(name) or {} for name in ("mcp_servers", "features")}}
