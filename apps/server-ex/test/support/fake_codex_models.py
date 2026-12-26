# Model, check and config behaviour of the fake `codex app-server` (fake_codex.py
# calls `handle` before its own dispatch; True means the message was answered here).
#
# FAKE_CODEX_PROBE_DELAY_MS delays the initialize answer, a slow but healthy start.
# FAKE_CODEX_SERVICE_TIER is the `service_tier` config/read answers with.
# FAKE_CODEX_CONFIG is the whole config (JSON) it answers with instead; "error" fails it.
# config/read also has the `model_reasoning_summary` and `mcp_optional_startup_grace_ms` of
# the `.codex/config.toml` in the directory it asks about, and fails when either has no value,
# and the `features` of $CODEX_HOME/config.toml and the launch arguments.
# `includeLayers` also answers the launch arguments as a layer of their own.
# FAKE_CODEX_CATALOG plays Codex's shared model catalog (pingdotgg/t3code#18200):
# initialize reports CODEX_HOME as `codexHome`, model/list answers from
# `$CODEX_HOME/models_cache.json`, and the first model/list refreshes that file as the
# backend would for this process's originator: Ultrafast only for an account entitled
# to it (FAKE_ULTRAFAST_ENTITLED=1) on an app's originator, never the plain CLI's.
import json, os, re, time
import fake_codex_launch
import fake_codex_tools
from datetime import datetime, timezone

refreshed = False

def cache_path():
    return os.path.join(os.environ["CODEX_HOME"], "models_cache.json")

def refresh(models):
    originator = os.environ.get("CODEX_INTERNAL_ORIGINATOR_OVERRIDE") or "codex_cli_rs"
    entitled = os.environ.get("FAKE_ULTRAFAST_ENTITLED") == "1" and originator != "codex_cli_rs"
    tiers = ["priority", "ultrafast"] if entitled else ["priority"]
    fresh = [{**m, "serviceTiers": [{"id": t, "name": t, "description": ""} for t in tiers]} for m in models]
    with open(cache_path(), "w") as f:
        json.dump({"fetched_at": datetime.now(timezone.utc).isoformat(), "models": fresh}, f)

def config_path(cwd):
    return os.path.join(cwd or "/nonexistent", ".codex", "config.toml")

# How long Codex waits for MCP servers when its thread names no wait: what that directory's
# config.toml sets, or a second.
def startup_grace_ms(cwd):
    text = open(config_path(cwd)).read() if os.path.isfile(config_path(cwd)) else ""
    found = re.search(r"^mcp_optional_startup_grace_ms *= *(\d+)$", text, re.M)
    return int(found[1]) if found else 1000

def handle(method, mid, params, send):
    global refreshed
    if method == "initialize" and os.environ.get("FAKE_CODEX_PROBE_DELAY_MS"):
        time.sleep(int(os.environ["FAKE_CODEX_PROBE_DELAY_MS"]) / 1000)
    if method == "initialize" and os.environ.get("FAKE_CODEX_CATALOG"):
        send({"id": mid, "result": {"userAgent": "fake", "platformOs": "test", "codexHome": os.environ["CODEX_HOME"]}})
        return True
    if method == "model/list" and os.environ.get("FAKE_CODEX_CATALOG"):
        with open(cache_path()) as f:
            models = json.load(f)["models"]
        if not refreshed:
            refreshed = True
            refresh(models)
        send({"id": mid, "result": {"data": models, "nextCursor": None}})
        return True
    if method == "config/read":
        given = os.environ.get("FAKE_CODEX_CONFIG")
        if given == "error":
            send({"id": mid, "error": {"code": -32603, "message": "config"}})
            return True
        layers = {"layers": fake_codex_launch.layers()} if params.get("includeLayers") else {}
        if given:
            send({"id": mid, "result": {"config": json.loads(given), **layers}})
            return True
        tier = os.environ.get("FAKE_CODEX_SERVICE_TIER")
        config = {"service_tier": tier} if tier else {}
        path = config_path(params.get("cwd"))
        if os.path.isfile(path):
            for key in ("model_reasoning_summary", "mcp_optional_startup_grace_ms"):
                found = re.search(rf"^{key} *= *(.*)$", open(path).read(), re.M)
                if found and not found[1]:
                    send({"id": mid, "error": {"code": -32603, "message": "error loading config: missing value"}})
                    return True
                config[key] = json.loads(found[1]) if found else None
        features = fake_codex_tools.config(None).get("features")
        if features:
            config["features"] = features
        send({"id": mid, "result": {"config": config, **layers}})
        return True
    return False
