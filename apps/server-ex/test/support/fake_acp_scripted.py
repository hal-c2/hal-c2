# A scriptable fake ACP agent (Grok, OpenCode, Pi's adapter, ...) for the provider
# features. FAKE_DIR holds `config.json` (optional, read on every message so a step can
# change it between turns) and gets `log.jsonl`: one line for the start (argv, cwd,
# selected environment), then every message received.
#
# config.json:
#   agentName          agentInfo.name (default "Fake")
#   version            agentInfo.version (default "1.0.0")
#   initMeta           initialize result `_meta`
#   capabilities       merged into agentCapabilities
#   authRequired       session/new and session/resume fail with -32000
#   sessionError       session/new fails with this error object
#   sessionErrorOnce   the same, for the next session/new only (then removed)
#   sessionNewFirst    what the next session/new calls answer instead, one each and then
#                      gone: {"error": object} or {"configOptions": [...]}
#   resumeError        session/resume and session/load fail with this error object
#   configOptions      session/new's configOptions (default: one model "fake/one")
#   modes              session/new's modes
#   sessionModels      session/new's `models` (currentModelId, availableModels), as Grok reports them
#   rejectUnknownModels  session/set_config_option refuses a model configOptions lacks
#   modelOptions       {model: [configOption]} options that belong to a model (OpenCode's
#                      variants): setting the model swaps them in, at their currentValue,
#                      and drops those only other models have
#   rejectUnknownValues  session/set_config_option refuses a value its option does not offer
#   keepModelOptions   a model's own options keep what was set on them across model
#                      switches (back on a model, its variant is the one set there last)
#   turns              [{"match": substring, "steps": [...]}], first match wins, against
#                      what the user asked (`<user_request>` when the prompt carries
#                      HAL-C2's instructions, else the whole prompt), never the
#                      instructions themselves
#   sessionId          session/new's sessionId (default: a fake one)
#   deleteError        session/delete fails with this error object (it is answered at all
#                      only when `capabilities` offers it)
#   hangMethods        methods the agent never answers (it reads on regardless)
#   die                methods the agent dies on: it writes dieStderr to its error
#                      output and exits with dieExitCode (default 1)
#   initError          initialize fails with this error object
#   waitForFileOn      {method: file name}: that method is answered only once
#                      the file appears in FAKE_DIR
#   settleOptions      configOptions sent as a `config_option_update` just before
#                      session/new answers (a catalog still settling)
#   availableCommands  sent as an `available_commands_update` when a session opens
#   loadReplay         raw messages session/load sends before it answers (the history
#                      an agent replays)
#   googleAuth         Antigravity's Google sign-in (see fake_google_auth.py)
#   versionDelayMs / versionHang / versionExit
#                      how a `--version` invocation answers (Grok's health probe)
#   updatedVersion     an `update` invocation installs this version; with
#                      updateRequiresAllowScripts it does so only when
#                      npm_config_allow_scripts names the Grok package
#   delaysMs           {method: ms} a method is answered only after the delay
#   failInitializeTimes  the first N initialize calls (across processes) fail
#
# Turn steps: {"text": s}, {"thought": s}, {"update": sessionUpdate[, "sessionId": child's
# session, else the prompt's]}, {"request": {method,
# params}} (waits for the answer), {"permission": toolCall} (session/request_permission
# with allow_once/allow_always/reject_once; with "rule": name, OpenCode's own rule of that
# name in the `permission` of its `OPENCODE_CONFIG_CONTENT` decides first, asking only when
# it is "ask", the default; with "child": true it is a subagent's ask, which OpenCode 1's ACP
# never forwards, so the subagent waits forever, and OpenCode 2 sends on the prompt's
# session, naming the child in the call's `_meta`), {"waitCancel": true[, "after": [sessionUpdate]]}
# (the updates are sent once the cancel came, before the prompt ends), {"exit": code},
# {"error": {code, message}} (ends the prompt with it), {"stop": reason},
# {"send": message} (a raw message, such as OpenCode's `opencode/session/child_update`),
# {"echoOptions": true} (says "model: <model> at <effort>", the session's current values),
# {"reportOptions": true} (a `config_option_update` with the session's current options),
# {"hang": true} (never answers the prompt, even to a cancel),
# {"waitFile": name} (waits until that file appears in FAKE_DIR),
# {"writeFile": name} (leaves a file in the working folder), {"writeDir": name}
# (leaves an empty folder there), {"writeSession": true}
# (records a conversation for the working folder in $GEMINI_HOME, as Antigravity keeps one),
# {"kimiWire": {"agent": "main" | subagent id, "records": [record]}} (appends to an
# agent's record as Kimi Code keeps it:
# $KIMI_CODE_HOME/sessions/<workspace id>/<session id>/agents/<agent>/wire.jsonl).
#
# A `version` of 2.x run as `acp` is OpenCode 2: it refuses `--port` and `--hostname` as the
# real one does, has no HTTP server, and lists and forks its sessions over ACP. A fork
# copies a whole session and stays in that session's folder. `sessions.json` keeps each
# session's folder across processes; `forkError` fails session/fork with that error object.
import json, os, sys

import fake_death  # dies mid-turn when a step asks it to

DIR = os.environ["FAKE_DIR"]
LOG = os.path.join(DIR, "log.jsonl")
CONFIG = os.path.join(DIR, "config.json")
ENV_PREFIXES = ("PI_", "XAI_", "GROK_", "OPENCODE_", "FAKE_", "GEMINI_", "GOOGLE_",
                "ANTIGRAVITY_", "AGY_")


def log(entry):
    with open(LOG, "a") as f:
        f.write(json.dumps(entry) + "\n")


def config():
    try:
        with open(CONFIG) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def send(msg):
    msg["jsonrpc"] = "2.0"
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def update(sid, u):
    send({"method": "session/update", "params": {"sessionId": sid, "update": u}})


log({"start": {"argv": sys.argv, "cwd": os.getcwd(), "pid": os.getpid(),
               "env": {k: v for k, v in os.environ.items()
                       if k.startswith(ENV_PREFIXES) or k.upper().startswith("CHROME_") or k in (
                           "TMPDIR", "npm_config_allow_scripts")}}})

if len(sys.argv) > 1 and sys.argv[1] == "--version":
    import time
    cfg = config()
    if cfg.get("versionHang"):
        time.sleep(3600)
    time.sleep((cfg.get("versionDelayMs") or 0) / 1000.0)
    print("grok %s" % cfg.get("version", "1.0.0"))
    sys.exit(cfg.get("versionExit") or 0)

if len(sys.argv) > 1 and sys.argv[1] == "update":
    cfg = config()
    allowed = os.environ.get("npm_config_allow_scripts") == "@xai-official/grok"
    if cfg.get("updatedVersion") and (allowed or not cfg.get("updateRequiresAllowScripts")):
        cfg["version"] = cfg["updatedVersion"]
        with open(CONFIG, "w") as f:
            json.dump(cfg, f)
    sys.exit(0)


def opencode_two():
    return "acp" in sys.argv[1:] and str(config().get("version", "")).startswith("2.")


refused = [f for f in ("--port", "--hostname") if f in sys.argv[1:]]
if refused and opencode_two():
    sys.stderr.write("ERRORS\n" + "".join(
        "  Unrecognized flag: %s in command opencode acp\n" % f for f in refused))
    sys.exit(1)

cancelled = False


def kimi_wire(sid, wire):
    path = os.path.join(os.environ["KIMI_CODE_HOME"], "sessions", "workspace", sid,
                        "agents", wire["agent"])
    os.makedirs(path, exist_ok=True)
    with open(os.path.join(path, "wire.jsonl"), "a") as f:
        for r in wire["records"]:
            f.write(json.dumps(r, separators=(",", ":")) + "\n")


backlog = []  # messages read while a turn waited on something else
next_id = [0]


def read():
    if backlog:
        return backlog.pop(0)
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    msg = json.loads(line)
    log({"recv": msg})
    return msg


def wait_for(pred):
    """Reads until `pred(msg)`; session/cancel sets the flag, other messages wait."""
    global cancelled
    held = []
    while True:
        msg = read()
        if msg.get("method") == "session/cancel":
            cancelled = True
            if pred(msg):
                backlog[:0] = held
                return msg
            continue
        if pred(msg):
            backlog[:0] = held
            return msg
        held.append(msg)


def request(method, params):
    next_id[0] += 1
    rid = "fake-%d" % next_id[0]
    send({"id": rid, "method": method, "params": params})
    return wait_for(lambda m: m.get("id") == rid and m.get("method") is None)


def wait_file(name):
    """Polls until `name` appears in FAKE_DIR: how a step releases a held turn."""
    import time
    while not os.path.exists(os.path.join(DIR, name)):
        time.sleep(0.005)


def opencode_rule(name):
    """What OpenCode's own rule `name` says, from the config it was started with: a
    rule's value (or the "*" rule's), a pattern map's "*", or a global value; "ask" when
    none is set."""
    try:
        permission = json.loads(os.environ.get("OPENCODE_CONFIG_CONTENT") or "{}").get("permission")
    except (ValueError, AttributeError):
        permission = None
    rule = permission.get(name, permission.get("*")) if isinstance(permission, dict) \
        else permission
    if isinstance(rule, dict):
        rule = rule.get("*")
    return rule if isinstance(rule, str) else "ask"


def default_options():
    return [{"id": "model", "name": "Model", "type": "select", "currentValue": "fake/one",
             "options": [{"value": "fake/one", "name": "Fake/One"}]}]


def take_first(cfg):
    answer = cfg["sessionNewFirst"].pop(0)
    with open(CONFIG, "w") as f:
        json.dump(cfg, f)
    return answer


def user_request(text):
    """What the prompt asks of the agent: inside `<user_request>` when HAL-C2's
    injected instructions wrap it, else the whole prompt."""
    start = text.find("<user_request>")
    end = text.rfind("</user_request>")
    if start >= 0 and end > start:
        return text[start + len("<user_request>"):end]
    return text


def run_turn(mid, sid, text):
    global cancelled
    cancelled = False
    answered = False
    cfg = config()
    steps = None
    # Turn scripts match what the user asked, never the injected instructions:
    # a match phrase the shipped instructions happen to contain must not steer
    # a turn (main check run 49373550436: "in the background" hijacked "Next").
    asked = user_request(text)
    for turn in cfg.get("turns") or []:
        if turn.get("match", "") in asked:
            steps = turn.get("steps") or []
            break
    if steps is None:
        if "User message:" in text or "Return a JSON" in text:
            # Text generation: a tool it asks for is refused, then the JSON answer.
            steps = [{"permission": {"toolCallId": "tg-1", "title": "read", "kind": "read",
                                      "rawInput": {"path": "README.md"}}},
                     {"text": '{"title": "Fake title", "needsRefinement": false, '
                              '"subject": "Fake subject", "body": "", "branch": "fake-branch"}'}]
        else:
            steps = [{"text": "Hello from the fake agent"}]
    for step in steps:
        if "text" in step:
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-%s" % mid,
                         "content": {"type": "text", "text": step["text"]}})
        elif "thought" in step:
            update(sid, {"sessionUpdate": "agent_thought_chunk", "messageId": "th-%s" % mid,
                         "content": {"type": "text", "text": step["thought"]}})
        elif "update" in step:
            update(step.get("sessionId", sid), step["update"])
        elif "request" in step:
            params = dict(step["request"].get("params") or {})
            params.setdefault("sessionId", sid)
            request(step["request"]["method"], params)
        elif "permission" in step and step.get("rule") and \
                opencode_rule(step["rule"]) in ("allow", "deny"):
            log({"ruled": {step["rule"]: opencode_rule(step["rule"])}})
        elif "permission" in step and step.get("child") and \
                str(cfg.get("version", "1.0.0")).startswith("1."):
            log({"unrouted": step["permission"]})
            while True:
                read()
        elif "permission" in step:
            call = dict(step["permission"])
            request("session/request_permission", {
                "sessionId": call.pop("sessionId", sid), "toolCall": call,
                "options": [{"optionId": "once", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "always", "name": "Always allow", "kind": "allow_always"},
                            {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]})
        elif "waitCancel" in step:
            if not cancelled:
                wait_for(lambda m: m.get("method") == "session/cancel")
            for u in step.get("after") or []:
                update(sid, u)
            send({"id": mid, "result": {"stopReason": "cancelled"}})
            return
        elif "hang" in step:
            while True:
                read()
        elif "waitFile" in step:
            wait_file(step["waitFile"])
        elif "writeFile" in step:
            # Leaves a file in the session's working folder.
            path = os.path.join(os.getcwd(), step["writeFile"])
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("left behind\n")
        elif "writeDir" in step:
            # Leaves an empty folder in the session's working folder.
            os.makedirs(os.path.join(os.getcwd(), step["writeDir"]), exist_ok=True)
        elif "writeSession" in step:
            # Records a conversation in Antigravity's profile, as the CLI does for its cwd.
            conversations = os.path.join(os.environ["GEMINI_HOME"], "antigravity-acp", "conversations")
            os.makedirs(conversations, exist_ok=True)
            base = os.path.join(conversations, sid)
            with open(base + ".meta", "w") as f:
                json.dump({"cwd": os.getcwd()}, f)
            open(base + ".db", "w").close()
        elif "send" in step:
            send(dict(step["send"]))
        elif "answer" in step:
            # Answers the prompt; the steps after it are what a turn the agent wakes
            # itself for sends.
            send({"id": mid, "result": {"stopReason": "end_turn"}})
            answered = True
        elif "echoOptions" in step:
            now = {o["id"]: o.get("currentValue") for o in current_options(cfg)}
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-%s" % mid,
                         "content": {"type": "text", "text": "model: %s at %s" % (
                             now.get("model"), now.get("effort"))}})
        elif "reportOptions" in step:
            update(sid, {"sessionUpdate": "config_option_update",
                         "configOptions": current_options(cfg)})
        elif "exit" in step:
            sys.stdout.flush()
            os._exit(step["exit"])
        elif "error" in step:
            send({"id": mid, "error": step["error"]})
            return
        elif "kimiWire" in step:
            kimi_wire(sid, step["kimiWire"])
        elif "stop" in step:
            send({"id": mid, "result": {"stopReason": step["stop"]}})
            return
    if not answered:
        send({"id": mid, "result": {"stopReason": "cancelled" if cancelled else "end_turn"}})


SESSIONS = os.path.join(DIR, "sessions.json")


def folders():
    """Each session's working folder, as every process of this agent knows them."""
    try:
        with open(SESSIONS) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def keep_folder(sid, cwd):
    known = folders()
    known[sid] = cwd
    with open(SESSIONS, "w") as f:
        json.dump(known, f)


sessions = 0
chosen = {}  # configId -> value this process's session/set_config_option set
kept = {}  # model -> {configId: value} its own options were left at (keepModelOptions)


def current_options(cfg):
    options = cfg.get("configOptions", default_options())
    models = cfg.get("modelOptions") or {}
    if chosen.get("model") in models:
        owned = {o["id"]: o for o in models[chosen["model"]]}
        gone = {o["id"] for of in models.values() for o in of} - set(owned)
        options = [owned.get(o.get("id"), o) for o in options if o.get("id") not in gone]
    return [dict(o, currentValue=chosen[o["id"]]) if o.get("id") in chosen else o for o in options]


while True:
    msg = read()
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    cfg = config()
    if method in (cfg.get("die") or []):
        sys.stderr.write(cfg.get("dieStderr", ""))
        sys.stderr.flush()
        sys.stdout.flush()
        os._exit(cfg.get("dieExitCode", 1))
    if method in (cfg.get("hangMethods") or []):
        continue
    gate = (cfg.get("waitForFileOn") or {}).get(method)
    if gate:
        wait_file(gate)
    if cfg.get("googleAuth"):
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        sys.dont_write_bytecode = True  # no __pycache__ in the source tree
        import fake_google_auth
        if fake_google_auth.handle(msg, cfg, send):
            continue
    delay = (cfg.get("delaysMs") or {}).get(method)
    if delay:
        import time
        time.sleep(delay / 1000.0)
    if method == "initialize" and cfg.get("failInitializeTimes"):
        marker = os.path.join(DIR, "init-failures")
        try:
            with open(marker) as f:
                seen = int(f.read().strip() or 0)
        except OSError:
            seen = 0
        if seen < cfg["failInitializeTimes"]:
            with open(marker, "w") as f:
                f.write(str(seen + 1))
            send({"id": mid, "error": cfg.get("initError") or
                  {"code": -32002, "message": "initialize failed"}})
            continue
    if method == "initialize" and cfg.get("initError"):
        send({"id": mid, "error": cfg["initError"]})
    elif method == "initialize":
        caps = {"loadSession": True, "sessionCapabilities": {"resume": {}},
                "promptCapabilities": {"image": False}}
        if opencode_two():
            caps["sessionCapabilities"].update({"list": {}, "fork": {}})
        caps.update(cfg.get("capabilities") or {})
        result = {"protocolVersion": 1,
                  "agentInfo": {"name": cfg.get("agentName", "Fake"),
                                "version": cfg.get("version", "1.0.0")},
                  "authMethods": cfg.get("authMethods", []), "agentCapabilities": caps}
        if cfg.get("initMeta") is not None:
            result["_meta"] = cfg["initMeta"]
        send({"id": mid, "result": result})
    elif method in ("session/new", "session/resume", "session/load") and cfg.get("authRequired"):
        send({"id": mid, "error": {"code": -32000, "message": "Authentication required"}})
    elif method in ("session/resume", "session/load") and cfg.get("resumeError"):
        send({"id": mid, "error": cfg["resumeError"]})
    elif method == "session/new" and cfg.get("sessionError"):
        send({"id": mid, "error": cfg["sessionError"]})
    elif method == "session/new" and cfg.get("sessionErrorOnce"):
        error = cfg.pop("sessionErrorOnce")
        with open(CONFIG, "w") as f:
            json.dump(cfg, f)
        send({"id": mid, "error": error})
    elif (method == "session/new" and cfg.get("sessionNewFirst")
          and "error" in cfg["sessionNewFirst"][0]):
        send({"id": mid, "error": take_first(cfg)["error"]})
    elif method == "session/list" and opencode_two():
        send({"id": mid, "result": {"sessions": [
            {"sessionId": sid, "cwd": cwd} for sid, cwd in folders().items()
            if params.get("cwd") in (None, cwd)]}})
    elif method == "session/fork" and cfg.get("forkError"):
        send({"id": mid, "error": cfg["forkError"]})
    elif method == "session/fork" and opencode_two():
        cwd = folders().get(params.get("sessionId"))
        if cwd is None:
            send({"id": mid, "error": {
                "code": -32602,
                "message": "Invalid params: session not found: %s" % params.get("sessionId")}})
        else:
            sessions += 1
            sid = "fake-fork-%d-%d" % (os.getpid(), sessions)
            keep_folder(sid, cwd)
            send({"id": mid, "result": {"sessionId": sid,
                                        "configOptions": current_options(cfg)}})
    elif method in ("session/new", "session/resume", "session/load"):
        sessions += 1
        if method == "session/new":
            chosen = {}
            kept = {}
        result = {"configOptions": cfg.get("configOptions", default_options())}
        if method == "session/new" and cfg.get("sessionNewFirst"):
            result.update(take_first(cfg))
        if cfg.get("modes") is not None:
            result["modes"] = cfg["modes"]
        if cfg.get("sessionModels") is not None:
            result["models"] = cfg["sessionModels"]
        if method == "session/new":
            result["sessionId"] = cfg.get("sessionId") or "fake-session-%d-%d" % (os.getpid(), sessions)
            if "acp" in sys.argv[1:]:
                keep_folder(result["sessionId"], params.get("cwd"))
        sid = result.get("sessionId") or params.get("sessionId")
        if cfg.get("settleOptions") is not None:
            update(sid, {"sessionUpdate": "config_option_update",
                         "configOptions": cfg["settleOptions"]})
        # What a load replays of the session, as raw messages, ahead of its reply.
        if method == "session/load":
            for m in cfg.get("loadReplay") or []:
                send(m)
        send({"id": mid, "result": result})
        if cfg.get("availableCommands") is not None:
            update(sid, {"sessionUpdate": "available_commands_update",
                         "availableCommands": cfg["availableCommands"]})
    elif (method == "session/set_config_option" and cfg.get("rejectUnknownModels")
          and params.get("configId") == "model"
          and params.get("value") not in [o["value"] for o in next(
              (c for c in cfg.get("configOptions", default_options()) if c["id"] == "model"),
              {"options": []})["options"]]):
        send({"id": mid, "error": {"code": -32602, "message": "Model not found: %s" % params.get("value")}})
    elif (method == "session/set_config_option" and cfg.get("rejectUnknownValues")
          and any(o.get("id") == params.get("configId") and "options" in o
                  and params.get("value") not in [c["value"] for c in o["options"]]
                  for o in current_options(cfg))):
        send({"id": mid, "error": {"code": -32602, "message": "Invalid value: %s" % params.get("value")}})
    elif method in ("session/set_config_option", "session/set_mode", "session/set_model"):
        # An option set is its current value from then on, as an agent reports it; a
        # model brings its own options at their own values.
        if method == "session/set_config_option":
            if params.get("configId") == "model":
                owned = cfg.get("modelOptions") or {}
                if cfg.get("keepModelOptions"):
                    was = {o["id"]: o.get("currentValue") for o in current_options(cfg)}["model"]
                    kept[was] = {o["id"]: chosen[o["id"]] for o in owned.get(was, [])
                                 if o["id"] in chosen}
                for o in owned.get(params.get("value"), []):
                    chosen.pop(o["id"], None)
                if cfg.get("keepModelOptions"):
                    chosen.update(kept.get(params.get("value"), {}))
            chosen[params.get("configId")] = params.get("value")
        send({"id": mid, "result": {"configOptions": current_options(cfg)}})
    elif method == "session/prompt":
        text = "\n".join(b.get("text", "") for b in params.get("prompt") or [])
        run_turn(mid, params.get("sessionId"), text)
    elif method == "session/delete" and "delete" in (
            (cfg.get("capabilities") or {}).get("sessionCapabilities") or {}):
        send({"id": mid, "error": cfg["deleteError"]} if cfg.get("deleteError") else
             {"id": mid, "result": {}})
    elif mid is not None and method is not None:
        send({"id": mid, "error": {"code": -32601, "message": method}})
