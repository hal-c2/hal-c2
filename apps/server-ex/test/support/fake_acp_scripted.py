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
#   rejectUnknownModes   session/set_mode refuses a mode `modes` does not offer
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
#   sessionNothing     session/new answers with nothing (a null result)
#   deleteError        session/delete fails with this error object (it is answered at all
#                      only when `capabilities` offers it)
#   hangMethods        methods the agent never answers (it reads on regardless)
#   die                methods the agent dies on: it writes dieStderr to its error
#                      output and exits with dieExitCode (default 1); with dieTimes: N
#                      only the first N times (across processes); logs {"died": time}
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
#   skills / inspectOut / inspectHang / inspectExit
#                      how an `inspect --json` invocation answers (Grok's skill list): with
#                      these skills, or this text instead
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
# never forwards, so the subagent waits for an answer over HTTP, below, and OpenCode 2 sends
# on the prompt's session, naming the child in the call's `_meta`; `patterns`, what is asked
# about, `asks`, how many asks of the kind the subagent makes at once, and `missed`, asked
# just after the event streams ended, say how OpenCode 1 asks), {"waitCancel": true[, "after": [sessionUpdate]]}
# (the updates are sent once the cancel came, before the prompt ends; with "orPrompt": true
# the next prompt ends the wait too, unanswered, as one Grok said was complete; behind an
# `answer` it only waits), {"exit": code},
# {"error": {code, message}} (ends the prompt with it), {"stop": reason[, "usage": the
# tokens the prompt's reply reports][, "then": [raw messages sent right behind the reply]]},
# {"send": message} (a raw message, such as OpenCode's `opencode/session/child_update`),
# {"echoOptions": true} (says "model: <model> at <effort>", the session's current values),
# {"reportOptions": true} (a `config_option_update` with the session's current options),
# {"hang": true[, "after": [sessionUpdate]]} (never answers the prompt, even to a cancel; the
# updates are sent once that came),
# {"waitFile": name} (waits until that file appears in FAKE_DIR), {"event": type,
# "properties": {…}} (one of OpenCode 1's server, below, on its session's folder; "ROOT"
# stands for the prompt's session, "ses_child" is the subagent's), {"hangUp": true} (ends
# the server's event streams), {"followed": true} (waits until the MC follows them, and has
# asked what worked before), {"slowStatus": name} (its later answers to that wait for the
# file),
# {"helpers": name} (starts two programs that outlive a stop, one in the agent's process
# group and one in a session of its own, and writes their pids to that file in FAKE_DIR),
# {"shell": {"id": call, "command": text, "shell": shell id}} (a command OpenCode 2 moves to
# the background: a real program, which ends once a writer opened and closed the fifo named by
# the shell id in FAKE_DIR; `pid` in place of a program's own names any),
# {"writeFile": name} (leaves a file in the working folder), {"writeDir": name}
# (leaves an empty folder there), {"writeSession": true}
# (records a conversation for the working folder in $GEMINI_HOME, as Antigravity keeps one),
# {"recordSteps": [[type, text]]} (appends steps of those types to that conversation's
# database, as Antigravity keeps what a turn did: 14 the user's message, 17 an error),
# {"kimiWire": {"agent": "main" | subagent id, "records": [record]}} (appends to an
# agent's record as Kimi Code keeps it:
# $KIMI_CODE_HOME/sessions/<workspace id>/<session id>/agents/<agent>/wire.jsonl).
#
# A `version` of 2.x run as `acp` is OpenCode 2: it refuses `--port` and `--hostname` as the
# real one does, has no HTTP server, and lists and forks its sessions over ACP. A fork
# copies a whole session and stays in that session's folder. `sessions.json` keeps each
# session's folder across processes; `forkError` fails session/fork with that error object.
#
# Any other `acp --port P` is OpenCode 1: it serves its permission asks on that port
# (fake_opencode_asks.py), the main agent's too, and logs each answer it gets there as
# {"reply": {session, permission, reply, message}}. It serves what `event` steps tell of the
# sessions too. `asksFail` ({endpoint: status, or a list
# with one status a request, from the start of the program and again of each turn}) fails
# requests to it, and "hold" for a status leaves one unanswered until the file "answers" is
# there. Each is logged as {"unserved": endpoint, "status": status, "at": time}.
import json, os, queue, sqlite3, subprocess, sys, threading, time

sys.dont_write_bytecode = True  # its own modules leave no __pycache__ in the tree
import fake_death  # dies mid-turn when a step asks it to
import fake_hal_c2_call  # calls a HAL-C2 tool when the prompt asks for it
import fake_opencode_asks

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


def background_shell(sid, shell):
    """Runs a command as OpenCode 2 does one it moves to the background."""
    fifo = os.path.join(DIR, shell["shell"])
    pid = shell.get("pid")
    if pid is None:
        os.mkfifo(fifo)
        program = subprocess.Popen(["cat", fifo], stdin=subprocess.DEVNULL,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        threading.Thread(target=program.wait, daemon=True).start()  # an ended one is gone
        pid = program.pid
    call = {"toolCallId": shell["id"], "title": "shell", "kind": "execute",
            "rawInput": {"command": shell["command"]}}
    update(sid, {"sessionUpdate": "tool_call", "status": "in_progress", **call})
    said = ("Command moved to the background (shell ID: %s).\nPID: %s\nOutput is streaming "
            "to: %s.log" % (shell["shell"], pid, fifo))
    update(sid, {"sessionUpdate": "tool_call_update", "status": "completed", **call,
                 "content": [{"type": "content", "content": {"type": "text", "text": said}}],
                 "rawOutput": {"output": said, "metadata": {
                     "status": "running", "shellID": shell["shell"], "truncated": False,
                     "pid": pid}}})


def update(sid, u):
    send({"method": "session/update", "params": {"sessionId": sid, "update": u}})


log({"start": {"argv": sys.argv, "cwd": os.getcwd(), "pid": os.getpid(), "at": time.time(),
               "env": {k: v for k, v in os.environ.items()
                       if k.startswith(ENV_PREFIXES) or k.upper().startswith("CHROME_") or k in (
                           "TMPDIR", "npm_config_allow_scripts")}}})

if len(sys.argv) > 1 and sys.argv[1] == "--version":
    cfg = config()
    if cfg.get("versionHang"):
        time.sleep(3600)
    time.sleep((cfg.get("versionDelayMs") or 0) / 1000.0)
    print("grok %s" % cfg.get("version", "1.0.0"))
    sys.exit(cfg.get("versionExit") or 0)

if sys.argv[1:] == ["inspect", "--json"]:
    cfg = config()
    if cfg.get("inspectHang"):
        time.sleep(3600)
    print(cfg.get("inspectOut") or json.dumps({"cwd": os.getcwd(), "skills": cfg.get("skills", [])}))
    sys.exit(cfg.get("inspectExit") or 0)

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
# With OpenCode 1's asks served, the lines of stdin (None at its end) and, as
# {"replied": id}, each answer an ask got over HTTP.
inbox = queue.Queue()
asks = None
prompted = None  # the session of the turn
failed = {}  # endpoint -> how many of its requests this turn came for `asksFail`


def read():
    if backlog:
        return backlog.pop(0)
    line = inbox.get() if asks else sys.stdin.readline()
    if isinstance(line, dict):
        return line
    if not line:
        sys.exit(0)
    msg = json.loads(line)
    log({"recv": msg})
    return msg


def serve_asks(port):
    def fails(endpoint):
        status = (config().get("asksFail") or {}).get(endpoint)
        if isinstance(status, list):
            failed[endpoint] = nth = failed.get(endpoint, 0) + 1
            status = status[nth - 1] if nth <= len(status) else None
        if status:
            log({"unserved": endpoint, "status": status, "at": time.time()})
        if status == "hold":
            return wait_file("answers")
        return status

    def replied(ask, reply, message):
        log({"reply": {"session": ask["sessionID"], "permission": ask["permission"],
                       "reply": reply, "message": message}})
        inbox.put({"replied": ask["id"]})

    def lines():
        # Read raw: a thread waiting in sys.stdin would hold its lock as the process ends.
        rest = b""
        while True:
            data = os.read(0, 65536)
            *whole, rest = (rest + data).split(b"\n")
            for line in whole:
                inbox.put(line.decode())
            if not data:
                return inbox.put(None)

    served = fake_opencode_asks.Asks(folder, replied, fails)
    fake_opencode_asks.serve(served, port)
    threading.Thread(target=lines, daemon=True).start()
    return served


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


CHILD = "ses_child"  # the subagent's session, whose asks OpenCode 1's ACP leaves out


def folder(sid):
    """The folder `sid` runs in, which for the subagent's is the one of the turn's session."""
    return folders().get(prompted if sid == CHILD else sid, os.getcwd())


def ask_over_http(session, step):
    return asks.ask(session, step.get("rule") or step["permission"].get("name") or "bash",
                    step.get("patterns") or ["*"], step.get("missed", False))


def default_options():
    return [{"id": "model", "name": "Model", "type": "select", "currentValue": "fake/one",
             "options": [{"value": "fake/one", "name": "Fake/One"}]}]


def take_first(cfg):
    answer = cfg["sessionNewFirst"].pop(0)
    with open(CONFIG, "w") as f:
        json.dump(cfg, f)
    return answer


def record_steps(sid, steps):
    """Appends steps to the conversation's database in Antigravity's profile."""
    conversations = os.path.join(os.environ["GEMINI_HOME"], "antigravity-acp", "conversations")
    os.makedirs(conversations, exist_ok=True)
    db = sqlite3.connect(os.path.join(conversations, sid + ".db"))
    db.execute("PRAGMA journal_mode = WAL")
    db.execute("CREATE TABLE IF NOT EXISTS steps "
               "(idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)")
    first = db.execute("SELECT COALESCE(MAX(idx), -1) + 1 FROM steps").fetchone()[0]
    db.executemany("INSERT INTO steps VALUES (?, ?, ?)",
                   [(first + n, kind, text.encode()) for n, (kind, text) in enumerate(steps)])
    db.commit()
    db.close()


def user_request(text):
    """What the prompt asks of the agent: inside `<user_request>` when HAL-C2's
    injected instructions wrap it, else the whole prompt."""
    start = text.find("<user_request>")
    end = text.rfind("</user_request>")
    if start >= 0 and end > start:
        return text[start + len("<user_request>"):end]
    return text


def run_turn(mid, sid, text):
    global cancelled, prompted
    cancelled = False
    prompted = sid
    failed.clear()
    answered = False
    cfg = config()
    steps = None
    # Turn scripts match what the user asked, never the injected instructions:
    # a match phrase the shipped instructions happen to contain must not steer
    # a turn (main check run 49373550436: "in the background" hijacked "Next").
    asked = user_request(text)
    fake_hal_c2_call.begin_acp(asked)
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
        elif "permission" in step and step.get("child") and not opencode_two():
            log({"unrouted": step["permission"]})
            if asks is None:
                while True:
                    read()
            waiting = [ask_over_http(CHILD, step) for _ in range(step.get("asks", 1))]
            while waiting and not cancelled:
                got = wait_for(lambda m: m.get("replied") in waiting
                               or m.get("method") == "session/cancel")
                waiting = [id for id in waiting if id != got.get("replied")]
            for id in waiting:
                asks.settle(id, "reject")
        elif "permission" in step:
            call = dict(step["permission"])
            waiting = asks and ask_over_http(call.get("sessionId", sid), step)
            request("session/request_permission", {
                "sessionId": call.pop("sessionId", sid), "toolCall": call,
                "options": [{"optionId": "once", "name": "Allow once", "kind": "allow_once"},
                            {"optionId": "always", "name": "Always allow", "kind": "allow_always"},
                            {"optionId": "reject", "name": "Reject", "kind": "reject_once"}]})
            if waiting:
                asks.settle(waiting, "once")
        elif "waitCancel" in step:
            ends = ("session/cancel", "session/prompt")[:2 if step.get("orPrompt") else 1]
            if not cancelled:
                msg = wait_for(lambda m: m.get("method") in ends)
                if msg["method"] == "session/prompt":
                    backlog.insert(0, msg)
                    return
            for u in step.get("after") or []:
                update(sid, u)
            if not answered:
                send({"id": mid, "result": {"stopReason": "cancelled"}})
                return
        elif "hang" in step:
            if "after" in step:
                wait_for(lambda m: m.get("method") == "session/cancel")
                for u in step["after"]:
                    update(sid, u)
            while True:
                read()
        elif "waitFile" in step:
            wait_file(step["waitFile"])
        elif "event" in step:
            of = json.loads(json.dumps(step["properties"]).replace('"ROOT"', json.dumps(sid)))
            session = (of.get("info") or of.get("part") or of)["sessionID"]
            asks.happened(session, step["event"], of)
        elif "hangUp" in step:
            asks.hang_up()
        elif "slowStatus" in step:
            asks.answering = lambda name=step["slowStatus"]: wait_file(name)
        elif "followed" in step:
            asks.followed.wait(30)
        elif "helpers" in step:
            pids = [subprocess.Popen(["sleep", "600"], stdin=subprocess.DEVNULL,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     start_new_session=own).pid for own in (False, True)]
            with open(os.path.join(DIR, step["helpers"]), "w") as f:
                f.write(" ".join(map(str, pids)))
        elif "shell" in step:
            background_shell(sid, step["shell"])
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
        elif "recordSteps" in step:
            record_steps(sid, step["recordSteps"])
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
            send({"id": mid, "result": {"stopReason": step["stop"], **(
                {"usage": step["usage"]} if "usage" in step else {})}})
            for msg in step.get("then", []):
                send(dict(msg))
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


def dies(cfg):
    """Whether `die` still holds: always, or the first `dieTimes` times."""
    if cfg.get("dieTimes") is None:
        return True
    marker = os.path.join(DIR, "deaths")
    seen = os.path.getsize(marker) if os.path.exists(marker) else 0
    if seen >= cfg["dieTimes"]:
        return False
    with open(marker, "a") as f:
        f.write(".")
    return True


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


if "acp" in sys.argv[1:] and fake_opencode_asks.port():
    asks = serve_asks(fake_opencode_asks.port())

while True:
    msg = read()
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    cfg = config()
    if method in (cfg.get("die") or []) and dies(cfg):
        log({"died": time.time()})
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
        import fake_google_auth
        if fake_google_auth.handle(msg, cfg, send):
            continue
    delay = (cfg.get("delaysMs") or {}).get(method)
    if delay:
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
    elif method == "session/new" and cfg.get("sessionNothing"):
        send({"id": mid, "result": None})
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
    elif (method == "session/set_mode" and cfg.get("rejectUnknownModes")
          and params.get("modeId") not in [m["id"] for m in (cfg.get("modes") or {}).get(
              "availableModes", [])]):
        send({"id": mid, "error": {"code": -32602, "message": "Invalid mode: %s" % params.get("modeId")}})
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
