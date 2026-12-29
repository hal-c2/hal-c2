# A configurable fake ACP agent for the provider features (`HalC2.Test.AcpFixtures`).
#
#   fake_acme_agent.py --control DIR --name NAME [--argv0 PATH] [agent args...]
#
# DIR/control.json holds each agent's behaviour under its NAME; every launch and
# request is appended to DIR/NAME.log as JSON lines, written before the answer, so
# a test reads it once the call it made has returned. A prompt's text picks what
# the turn does (see `prompt` below).
import subprocess
import base64, json, os, re, signal, sys, threading, time

argv = sys.argv[1:]
def opt(flag, default=None):
    if flag in argv:
        i = argv.index(flag)
        value = argv[i + 1]
        del argv[i:i + 2]
        return value
    return default

DIR = opt("--control")
NAME = opt("--name")
ARGV0 = opt("--argv0", sys.argv[0])
ARGS = list(argv)
try:
    CONTROL = json.load(open(os.path.join(DIR, "control.json"))).get(NAME, {})
except FileNotFoundError:
    CONTROL = {}
AUTH_FILE = os.path.join(DIR, NAME + ".auth")
# The page a browser sign-in opens; "loginUrl" gives another.
LOGIN_URL = CONTROL.get("loginUrl", "https://acme.test/login")
PROVIDERS_FILE = os.path.join(DIR, NAME + ".providers.json")
LOG_ENV = ["XAI_API_KEY", "ACME_MODE", "ACME_API_KEY", "OPENCODE_TOKEN"] + CONTROL.get("logEnv", [])

def log(entry):
    with open(os.path.join(DIR, NAME + ".log"), "a") as f:
        f.write(json.dumps(entry) + "\n")

log({"event": "launch", "pid": os.getpid(), "argv0": ARGV0, "args": ARGS, "cwd": os.getcwd(),
     "env": {k: os.environ[k] for k in LOG_ENV if k in os.environ}})

def signed_in():
    auth = CONTROL.get("auth")
    if auth is None:
        return True
    if auth.startswith("env:"):
        return os.environ.get(auth[4:], "") != ""
    return os.path.exists(AUTH_FILE)

# The terminal sign-in: `<agent> login` asks for a code and reports resizes, after
# control's "loginOutput".
if "login" in ARGS:
    signal.signal(signal.SIGWINCH, lambda *_: (sys.stdout.write("size %dx%d\n" % os.get_terminal_size()), sys.stdout.flush()))
    sys.stdout.buffer.write((CONTROL.get("loginOutput", "") + "Paste code: ").encode())
    sys.stdout.flush()
    while True:
        try:
            code = sys.stdin.readline().strip()
            break
        except InterruptedError:
            continue
    if code == "ok":
        open(AUTH_FILE, "w").write("signed in")
        print("Signed in.")
        sys.exit(0)
    sys.exit(1)

# SIGUSR1: writes DIR/NAME.stderr to the error output and exits with code 3, mid-turn.
def crash(*_):
    try:
        sys.stderr.write(open(os.path.join(DIR, NAME + ".stderr")).read())
        sys.stderr.flush()
    finally:
        os._exit(3)
signal.signal(signal.SIGUSR1, crash)

# SIGUSR2: the background agent of a held prompt finishes, and so does the prompt. For a
# "start an async shell" prompt the first one ends Copilot's reply, its shell running on,
# and the second ends the shell: the prompt is answered at last, and Copilot, idle once
# more, says "late".
def background_done(*_):
    global held, shell
    if shell:
        pid, sid, replied = shell
        shell = None if replied else (pid, sid, True)
        if not replied:
            say(sid, "the shell runs on", "shell-%s" % pid)
            return copilot_event(sid, "assistant.idle")
        log({"event": "shell exited"})
        send({"id": pid, "result": {"stopReason": "end_turn"}})
        copilot_event(sid, "assistant.idle")
        return say(sid, "late", "late-%s" % pid)
    if held:
        pid, sid = held
        held = None
        log({"event": "background done"})
        update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "bg-1", "status": "completed"})
        finish(pid, sid, "background done")
signal.signal(signal.SIGUSR2, background_done)

# "deaf": runs on when its input ends and when a SIGTERM comes, which it logs, so a stop has
# to kill it. A pipe's path in place of true gets a line at each SIGTERM.
def unheard(*_):
    log({"event": "signalled", "at": time.time()})
    if isinstance(CONTROL["deaf"], str):
        with open(CONTROL["deaf"], "w") as pipe:
            pipe.write("signalled\n")
if CONTROL.get("deaf"):
    signal.signal(signal.SIGTERM, unheard)

# What "start detached helpers" runs, in a session of its own: it logs a SIGTERM and ends,
# or with "stay" runs on, logging every 50 ms that it is still there.
HELPER = """
import json, signal, sys, time
def log(event):
    entry = {"event": event, "helper": sys.argv[2], "at": time.time()}
    with open(sys.argv[1], "a") as f:
        f.write(json.dumps(entry) + "\\n")
asked = []
signal.signal(signal.SIGTERM, lambda *_: asked.append(True))
print("up", flush=True)
while not asked:
    time.sleep(0.05)
log("asked")
while sys.argv[2] == "stay":
    time.sleep(0.05)
    log("alive")
"""

writing = threading.RLock()  # `keep_replaying` writes beside the main loop; a signal handler in it

# "generation": 2 is an agent of the protocol's second generation: it names itself under
# `info`, says its options' ids as `configId`, takes only that generation's methods,
# acknowledges a prompt at once and ends it by saying its session is idle. The rest of this
# file is written as the first generation: `newer` and the main loop translate.
SECOND = CONTROL.get("generation", 1) == 2
running = {}  # the second generation's prompts under way: request id -> session
NAMES = {"auth/login": "authenticate", "auth/logout": "logout"}

def newer(msg):
    if "method" not in msg and msg.get("id") in running:
        end = msg["result"] if "result" in msg else {"stopReason": "error", "error": msg["error"]}
        end = dict(end, sessionUpdate="state_update", state="idle")
        return {"method": "session/update", "params": {"sessionId": running.pop(msg["id"]), "update": end}}
    holder = msg.get("result") if "result" in msg else (msg.get("params") or {}).get("update")
    if isinstance(holder, dict) and "configOptions" in holder:
        holder["configOptions"] = [dict({k: v for k, v in o.items() if k != "id"}, configId=o["id"])
                                   for o in holder["configOptions"]]
    return msg

def send(msg):
    if SECOND:
        msg = newer(msg)
    msg["jsonrpc"] = "2.0"
    with writing:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()

def update(sid, u):
    send({"method": "session/update", "params": {"sessionId": sid, "update": u}})

# Updates given in the control, for the session `sid`; "_session" names another one, and
# "_meta" goes beside the update, where an agent marks a replay.
def updates(sid, given):
    for u in given:
        u = dict(u)
        params = {"sessionId": u.pop("_session", sid)}
        if "_meta" in u:
            params["_meta"] = u.pop("_meta")
        send({"method": "session/update", "params": dict(params, update=u)})

# "loadKeeps": updates a session/load goes on sending, every 20 ms, until a prompt comes.
prompted = threading.Event()

def keep_replaying(sid):
    while not prompted.wait(0.02):
        updates(sid, CONTROL["loadKeeps"])

def say(sid, text, mid="msg-1"):
    update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": mid, "content": {"type": "text", "text": text}})

# Copilot's own session events, which it sends only to a client that asked for them.
def copilot_event(sid, kind, **fields):
    if kind in copilot_events:
        send({"method": "github.com/copilot/sessionEvent", "params": dict(fields, sessionId=sid, type=kind)})

DEFAULT_MODELS = [["acme/fast", "Fast"], ["acme/smart", "Smart"]]
models = CONTROL.get("models", DEFAULT_MODELS)
model = models[0][0] if models else None

# "reasoning": {model: level} the level each model starts at, reported as Grok does (the
# models' `_meta.reasoningEffort`) and set with session/set_model's `_meta`. A session
# opens at its model's level, and "which model" says the level it runs at.
REASONING = CONTROL.get("reasoning")
level = (REASONING or {}).get(model)

# "modes": the agent's own session modes, the first being the one it starts in.
# "keepMode": the mode stays with the session, so a restarted agent resumes in it.
modes = CONTROL.get("modes", [])
mode = modes[0] if modes else None
MODE_FILE = os.path.join(DIR, NAME + ".mode")
if CONTROL.get("keepMode") and os.path.exists(MODE_FILE):
    mode = open(MODE_FILE).read()

# "legacyModes": older ACP session modes (`modes`, set by session/set_mode).
legacy_modes = CONTROL.get("legacyModes", [])
legacy_mode = legacy_modes[0] if legacy_modes else None

# "sessionOptions": more configOptions, as given; a set one keeps its new value.
extra_options = [dict(o) for o in CONTROL.get("sessionOptions", [])]

# "modelOptions": {model: [options]}, more of them that go with the model the session is
# on; each model's keep what was set. "which model" says the values the session runs at.
model_options = {m: [dict(o) for o in own] for m, own in CONTROL.get("modelOptions", {}).items()}

# "claims": the model a session says it is on until it is told one, whatever it runs
# (github/copilot-cli#5363).
claimed = CONTROL.get("claims")

# "claimsEffort": {model: level} the "effort" a session says a model runs at until it is
# told one there, whatever it runs at.
claimed_efforts = dict(CONTROL.get("claimsEffort", {}))

def own_options(m):
    claim = claimed_efforts.get(m)
    return [dict(o, currentValue=claim) if claim and o.get("id") == "effort" else o
            for o in model_options.get(m, [])]

def config_options():
    options = []
    if models and not CONTROL.get("legacyModels"):
        options.append({"id": "model", "name": "Model", "type": "select", "currentValue": claimed or model,
                        "options": [{"value": v, "name": n} for v, n in models]})
    if modes:
        options.append({"id": "mode", "name": "Mode", "category": "mode", "type": "select",
                        "currentValue": mode, "options": [{"value": v, "name": v} for v in modes]})
    return options + extra_options + own_options(claimed or model)

# "modelMeta": {model: {...}}, the `_meta` its models list (`models`) names with each.
def listed_models():
    return [dict({"modelId": v, "name": n}, _meta=CONTROL["modelMeta"].get(v, {})) for v, n in models]

def providers():
    try:
        return json.load(open(PROVIDERS_FILE))
    except FileNotFoundError:
        return CONTROL.get("providers", [
            {"providerId": "openai", "supported": ["openai"], "required": True,
             "current": {"apiType": "openai", "baseUrl": "https://api.openai.com/v1"}},
            {"providerId": "openrouter", "supported": ["openai"], "required": False,
             "current": {"apiType": "openai", "baseUrl": "https://openrouter.ai/api/v1"}}])

def save_providers(value):
    json.dump(value, open(PROVIDERS_FILE, "w"))

# "keepHistory": DIR/NAME.history.json holds every new session until it is deleted, and
# session/list lists them.
HISTORY_FILE = os.path.join(DIR, NAME + ".history.json")

def history():
    try:
        return json.load(open(HISTORY_FILE))
    except FileNotFoundError:
        return []

def save_history(value):
    json.dump(value, open(HISTORY_FILE, "w"))

sessions = 0
# With `loseSessions`, a launch that finds DIR/NAME.lost (which it removes) has lost
# every session an earlier launch made, and no later launch finds them either.
LOST_FILE = os.path.join(DIR, NAME + ".lost")
MADE_FILE = os.path.join(DIR, NAME + ".sessions")
GONE_FILE = os.path.join(DIR, NAME + ".gone")
CRASH_FILE = os.path.join(DIR, NAME + ".crash")
BUSY_FILE = os.path.join(DIR, NAME + ".busy")
# While DIR/NAME.option-error is present, setting an option other than the model is answered
# with the error code it holds.
OPTION_ERROR_FILE = os.path.join(DIR, NAME + ".option-error")
MODEL_ERROR_FILE = os.path.join(DIR, NAME + ".model-error")
# While DIR/NAME.uncancelled is present, session/cancel goes unheard.
UNCANCELLED_FILE = os.path.join(DIR, NAME + ".uncancelled")
lost = bool(CONTROL.get("loseSessions")) and os.path.exists(LOST_FILE)

def read_ids(path):
    try:
        return set(open(path).read().split())
    except OSError:
        return set()

if lost:
    os.remove(LOST_FILE)
    with open(GONE_FILE, "a") as f:
        f.write("".join(sid + "\n" for sid in read_ids(MADE_FILE)))
gone = read_ids(GONE_FILE)
mine = set()
copilot_events = []  # the session events the client asked for
shell = None         # a prompt whose async shell runs: (id, session, whether the reply is done)
held = None          # a prompt held until session/cancel: (id, session)
asked = {}           # our request id -> (kind, prompt id, session)
answers = {}         # replies collected for a "read file" turn
permits = {}         # "permit" turns: prompt id -> the request spec and its answers
last = []            # what a held "script" turn still sends once it is cancelled
script = None        # a "script" turn: its prompt id, session, steps left, and the answer it waits on
known = {}           # what the client answered each named step of the scripts so far
authenticating = None

def mode_entry(m):
    # `modeDescriptions` may hold null, as some agents send.
    entry = {"id": m, "name": m.capitalize()}
    if m in CONTROL.get("modeDescriptions", {}):
        entry["description"] = CONTROL["modeDescriptions"][m]
    return entry

def finish(pid, sid, text, reason="end_turn"):
    if text:
        say(sid, text, "msg-%d-%s" % (os.getpid(), pid))
    result = {"stopReason": reason}
    if CONTROL.get("promptUsage"):
        result["usage"] = CONTROL["promptUsage"]
    send({"id": pid, "result": result})

def title_json(text):
    keys = re.search(r"Return a JSON object with keys?: ([A-Za-z, ]+)\.", text)
    keys = [k.strip() for k in keys.group(1).split(",")] if keys else ["title", "needsRefinement"]
    return json.dumps({k: (False if k == "needsRefinement" else "%s %s" % (NAME, k)) for k in keys})

# A string "$name" in a step is the terminal that step made.
def filled(value):
    if isinstance(value, dict):
        return {k: filled(v) for k, v in value.items()}
    if isinstance(value, list):
        return [filled(v) for v in value]
    if isinstance(value, str) and value[:1] == "$" and value[1:] in known:
        return (known[value[1:]]["result"] or {}).get("terminalId", value)
    return value

# Runs a script on until a step waits on an answer of the client's. A step is one of
#   {"ask": METHOD, "params": {...}, "as": NAME, "on": bool}  a client request; "on" goes on
#                                                             without its answer
#   {"await": NAME}      waits for the answer of a step that went on
#   {"permit": {...}, "options": [...], "bare": bool, "as": NAME}  announces the tool call and
#                        asks permission for it, "bare" by its id alone
#   {"update": {...}}    a session update; "session" names a session other than the prompt's
#   {"notify": METHOD, "params": {...}}  a notification by any other method, of the session
#   {"hear": PIPE}       waits until a command writes a line to the pipe
#   {"tell": PIPE}       writes a line to the pipe
#   {"exit": CODE}       the agent's process ends
#   {"hold": true}       leaves the turn open until session/cancel, once the answers are in
#                        the log and the thread shows the command "held"; "last": [...] is
#                        the session updates it still sends then
# and the turn ends with a "script" entry in the log: each answer, and when it came.
def run_script():
    global held, last, script
    pid, sid = script["pid"], script["sid"]
    while script["steps"]:
        step = script["steps"].pop(0)
        name = step.get("as")
        if "ask" in step or "permit" in step:
            rid = "script-%s-%s" % (pid, name)
            asked[rid] = ("script", pid, name)
            known.pop(name, None)
        if "ask" in step:
            log({"event": "asked", "as": name, "at": time.time()})
            send({"id": rid, "method": step["ask"], "params": dict({"sessionId": sid}, **filled(step.get("params", {})))})
        elif "permit" in step:
            call = dict({"toolCallId": rid}, **step["permit"])
            update(sid, dict(call, sessionUpdate="tool_call", status="pending"))
            send({"id": rid, "method": "session/request_permission",
                  "params": {"sessionId": sid, "options": step["options"],
                             "toolCall": {"toolCallId": call["toolCallId"]} if step.get("bare") else call}})
        elif "update" in step:
            update(step.get("session", sid), filled(step["update"]))
        elif "notify" in step:
            send({"method": step["notify"], "params": dict({"sessionId": sid}, **step.get("params", {}))})
        elif "hear" in step:
            open(step["hear"]).readline()
        elif "tell" in step:
            open(step["tell"], "w").write("\n")
        elif "exit" in step:
            os._exit(step["exit"])
        elif "hold" in step:
            log({"event": "script", "answers": known})
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "held-%s" % pid, "title": "Hold",
                         "kind": "execute", "status": "completed", "rawInput": {"command": "held"}})
            held, last, script = (pid, sid), step.get("last", []), None
            return
        name = step.get("await") or (name if not step.get("on") else None)
        if name and name not in known:
            script["waiting"] = name
            return
    script = None
    log({"event": "script", "answers": known})
    finish(pid, sid, "script done")

def prompt(pid, sid, text):
    global held, legacy_mode, script, shell
    # With DIR/NAME.crash present (which it removes), the agent exits as the prompt arrives,
    # before its session holds any of it.
    if os.path.exists(CRASH_FILE):
        os.remove(CRASH_FILE)
        os._exit(1)
    # Closes its output and keeps running, deaf to its input (upstream #21323).
    if "close output" in text and "<conversation_history>" not in text:
        log({"event": "closed", "at": time.time()})
        sys.stdout.close()
        os.close(1)
        signal.signal(signal.SIGTERM, lambda *_: (log({"event": "signalled", "signal": "TERM"}), sys.exit(143)))
        time.sleep(60)
        sys.exit(0)
    # "stop reading": answers, then closes its input and runs on with its output open,
    # as an agent that stopped reading does (upstream #27924): the MC's next write fails.
    if "stop reading" in text and "<conversation_history>" not in text:
        finish(pid, sid, "no longer reading")
        os.close(0)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
        while True:
            time.sleep(1)
    # "refuse {...}": answers the prompt with that error.
    m = re.search(r"refuse (\{.*\})", text)
    if m and "<conversation_history>" not in text:
        return send({"id": pid, "error": json.loads(m.group(1))})
    # "fail without a code": answers the prompt with an error that has no JSON-RPC code.
    if "fail without a code" in text:
        return send({"id": pid, "error": {"message": "Prompt refused"}})
    # "crash": writes control's "stderr" to its error output and exits with "exitCode".
    if "crash" in text:
        sys.stderr.write(CONTROL.get("stderr", ""))
        sys.stderr.flush()
        os._exit(CONTROL.get("exitCode", 1))
    if "Return a JSON object" in text or "Return JSON with keys" in text:
        return finish(pid, sid, "Here it is: " + title_json(text))
    # "script [...]": does each step in turn (`run_script`).
    m = re.search(r"script (\[.*\])", text)
    if m and "<conversation_history>" not in text:
        script = {"pid": pid, "sid": sid, "steps": json.loads(m.group(1)), "waiting": None}
        return run_script()
    # "switch yourself to MODE": changes its older session mode on its own, as an agent
    # leaving plan mode does, and says so. "say your mode" names the mode it is in.
    m = re.search(r"switch yourself to (\S+)", text)
    if m and legacy_modes and "<conversation_history>" not in text:
        legacy_mode = m.group(1)
        update(sid, {"sessionUpdate": "current_mode_update", "currentModeId": legacy_mode})
        return finish(pid, sid, "mode: " + legacy_mode)
    if "say your mode" in text:
        return finish(pid, sid, "mode: %s" % legacy_mode)
    # "leave one behind": starts a helper that ignores SIGTERM and outlives the agent.
    if "leave one behind" in text and "<conversation_history>" not in text:
        stubborn = ["sh", "-c", "trap '' TERM; echo up; exec sleep 60 >&-"]
        helper = subprocess.Popen(stubborn, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        helper.stdout.readline()
        log({"event": "helper", "pid": helper.pid, "pgid": os.getpgrp()})
        finish(pid, sid, "helper left")
        return
    # "start detached helpers": one that ends when asked to, and one that does not (`HELPER`).
    if "start detached helpers" in text and "<conversation_history>" not in text:
        for kind in ("go", "stay"):
            helper = subprocess.Popen(
                [sys.executable, "-c", HELPER, os.path.join(DIR, NAME + ".log"), kind],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, start_new_session=True)
            helper.stdout.readline()
            log({"event": "helper", "helper": kind, "pid": helper.pid, "pgid": os.getpgid(helper.pid)})
        return finish(pid, sid, "helpers started")
    # "start a helper": runs a helper that exits at once, so its pid is free for reuse.
    if "start a helper" in text and "<conversation_history>" not in text:
        helper = subprocess.Popen(["true"])
        helper.wait()
        log({"event": "helper", "pid": helper.pid, "pgid": os.getpgrp()})
        finish(pid, sid, "helper done")
        return
    # "start a background agent": one works on, holding the prompt until SIGUSR2.
    if "start a background agent" in text and "<conversation_history>" not in text:
        update(sid, {"sessionUpdate": "tool_call", "toolCallId": "bg-1", "title": "Background agent",
                     "kind": "other", "status": "in_progress"})
        held = (pid, sid)
        return
    # "start an async shell": Copilot starts on the prompt, runs a shell in the background,
    # and one of its subagents goes idle; SIGUSR2 ends the reply (`background_done`).
    if "start an async shell" in text and "<conversation_history>" not in text:
        copilot_event(sid, "assistant.turn_start")
        copilot_event(sid, "assistant.idle", agentId="sub-1")
        update(sid, {"sessionUpdate": "tool_call", "toolCallId": "shell-1", "title": "npm run dev",
                     "kind": "execute", "status": "completed", "rawInput": {"command": "npm run dev"}})
        shell = (pid, sid, False)
        return
    # "wait", with a call for fake_hal_c2_call.py: makes it over this connection, as an agent
    # that carries MCP over ACP does (control's "mcpOverAcp").
    if "wait" in text:
        held = (pid, sid)
        if CONTROL.get("mcpOverAcp") and "HAL-C2 waits for" in text:
            sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
            import fake_hal_c2_call
            call, path = fake_hal_c2_call.asked(text)
            asked["mcp-connect"] = ("connected", call, path)
            send({"id": "mcp-connect", "method": "mcp/connect", "params": {"serverId": "hal-c2"}})
        return
    if "approve" in text or "edit file" in text:
        edit = "edit file" in text
        asked["perm-%s" % pid] = ("permission", pid, sid)
        call = {"toolCallId": "call-%s" % pid, "title": "edit a.txt" if edit else "ls",
                "kind": "edit" if edit else "execute",
                "rawInput": {"path": "a.txt"} if edit else {"command": "ls"}}
        update(sid, dict(call, sessionUpdate="tool_call", status="pending"))
        send({"id": "perm-%s" % pid, "method": "session/request_permission", "params": {"sessionId": sid,
              "toolCall": call,
              "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                          {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
        return
    if "open bad url" in text:
        send({"id": "url-bad", "method": "elicitation/create", "params": {"mode": "url",
              "url": "file:///etc/passwd", "elicitationId": "bad", "message": "Sign in to Acme"}})
        return finish(pid, sid, "asked for bad")
    if "open anonymous url" in text:
        send({"id": "url-anon", "method": "elicitation/create", "params": {"mode": "url",
              "url": "https://acme.test/anon", "elicitationId": "", "message": "Sign in to Acme"}})
        return finish(pid, sid, "asked for anon")
    if "open long url" in text:
        send({"id": "url-long", "method": "elicitation/create", "params": {"mode": "url",
              "url": "https://acme.test/long", "elicitationId": "x" * 300, "message": "m" * 2000}})
        return finish(pid, sid, "asked for long")
    m = re.search(r"open url (\S+)", text)
    if m:
        send({"id": "url-" + m.group(1), "method": "elicitation/create", "params": {"mode": "url",
              "url": "https://acme.test/" + m.group(1), "elicitationId": m.group(1), "message": "Sign in to Acme"}})
        return finish(pid, sid, "asked for " + m.group(1))
    # "say N characters": one text update that long.
    m = re.search(r"say (\d+) characters", text)
    if m and "<conversation_history>" not in text:
        say(sid, "x" * int(m.group(1)), "long-%s" % pid)
        return finish(pid, sid, "")
    # "stop because REASON": some text, then the prompt ends with that stop reason.
    m = re.search(r"stop because (\w+)", text)
    if m and "<conversation_history>" not in text:
        return finish(pid, sid, "as far as it got", m.group(1))
    # "print [...]": writes each string to the output as it is, then ends the turn, or
    # holds it as a "wait" prompt does when the text says "then hold".
    m = re.search(r"print (\[.*\])", text)
    if m and "<conversation_history>" not in text:
        for raw in json.loads(m.group(1)):
            sys.stdout.write(raw + "\n")
        sys.stdout.flush()
        if "then hold" in text:
            held = (pid, sid)
            return
        return finish(pid, sid, "printed")
    # "updates [...]": sends each session update as given, then ends the turn (without a stop
    # reason when the text says "then answer nothing"), or holds it as
    # "print" does.
    m = re.search(r"updates (\[.*\])", text)
    if m and "<conversation_history>" not in text:
        updates(sid, json.loads(m.group(1)))
        if "then answer nothing" in text:
            return send({"id": pid, "result": {}})
        if "then hold" in text:
            held = (pid, sid)
            return
        return finish(pid, sid, "")
    # "permit {toolCall, options, then}": one permission request as given; once it is
    # answered, the client request "then" names (if any), and the turn ends saying both.
    # With "bare", the request names the announced call by its id alone.
    m = re.search(r"permit (\{.*\})", text)
    if m and "<conversation_history>" not in text:
        spec = json.loads(m.group(1))
        asked["permit-%s" % pid] = ("permit", pid, sid)
        permits[pid] = spec
        call = dict(spec["toolCall"], toolCallId="call-%s" % pid)
        update(sid, dict(call, sessionUpdate="tool_call", status="pending"))
        send({"id": "permit-%s" % pid, "method": "session/request_permission",
              "params": {"sessionId": sid, "options": spec["options"],
                         "toolCall": {"toolCallId": call["toolCallId"]} if spec.get("bare") else call}})
        return
    m = re.search(r"ask (\S+) (\{.*\})", text)
    if m:
        # One client request; the turn ends with its answer.
        asked["ask-%s" % pid] = ("ask", pid, sid)
        send({"id": "ask-%s" % pid, "method": m.group(1),
              "params": dict(json.loads(m.group(2)), sessionId=sid)})
        return
    if "read file" in text:
        # A file outside the workspace, and a terminal.
        answers[pid] = {}
        asked["fs-%s" % pid] = ("fs", pid, sid)
        asked["term-%s" % pid] = ("terminal", pid, sid)
        send({"id": "fs-%s" % pid, "method": "fs/read_text_file", "params": {"sessionId": sid, "path": "/etc/hosts"}})
        send({"id": "term-%s" % pid, "method": "terminal/create", "params": {"sessionId": sid, "command": "ls"}})
        return
    m = re.search(r"change and read (\S+)", text)
    if m:
        # Asks to edit a file, and while that waits reads a workspace file.
        asked["perm-%s" % pid] = ("permission", pid, sid)
        asked["read-%s" % pid] = ("read", pid, sid)
        call = {"toolCallId": "call-%s" % pid, "title": "edit a.txt", "kind": "edit", "rawInput": {"path": "a.txt"}}
        update(sid, dict(call, sessionUpdate="tool_call", status="pending"))
        send({"id": "perm-%s" % pid, "method": "session/request_permission", "params": {"sessionId": sid,
              "toolCall": call,
              "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                          {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
        send({"id": "read-%s" % pid, "method": "fs/read_text_file",
              "params": {"sessionId": sid, "path": os.path.join(os.getcwd(), m.group(1))}})
        return
    if "own terminal" in text:
        # ACP v2: a command in a terminal the agent owns, its output in two chunks.
        b64 = lambda s: base64.b64encode(s.encode()).decode()
        update(sid, {"sessionUpdate": "terminal_update", "terminalId": "term-1", "command": "npm test",
                     "cwd": os.getcwd()})
        update(sid, {"sessionUpdate": "terminal_output_chunk", "terminalId": "term-1", "data": b64("running 2 tests\n")})
        update(sid, {"sessionUpdate": "terminal_output_chunk", "terminalId": "term-1", "data": b64("1 failed\n")})
        update(sid, {"sessionUpdate": "terminal_update", "terminalId": "term-1", "exitStatus": {"exitCode": 1}})
        return finish(pid, sid, "ran it")
    if "withdraw commands" in text and "<conversation_history>" not in text:
        update(sid, {"sessionUpdate": "available_commands_update", "availableCommands": []})
        return finish(pid, sid, "no commands")
    if "offer commands" in text:
        update(sid, {"sessionUpdate": "available_commands_update", "availableCommands": CONTROL.get("commands", [])})
        if "then stop" in text:
            return finish(pid, sid, "offered")
        held = (pid, sid)
        return
    m = re.search(r"write (\S+)", text)
    if m:
        with open(os.path.join(os.getcwd(), m.group(1)), "w") as f:
            f.write(text + "\n")
        return finish(pid, sid, "wrote " + m.group(1))
    if "which model" in text:
        # A session handed the thread so far says how many turns it was given, even
        # when none of them asked "which model" (a refused turn, say): only a session
        # handed nothing says nothing of it.
        handed = text.count("User: which model") if "<conversation_history>" in text else None
        at = " at %s" % level if REASONING else ""
        at += "".join(" at %s" % o["currentValue"] for o in model_options.get(model, []))
        given = " with %d earlier turns" % handed if handed is not None else ""
        return finish(pid, sid, "model: %s" % model + at + given)
    if "report" in text:
        return finish(pid, sid, json.dumps({"argv0": ARGV0, "args": ARGS, "session": sid, "model": model,
                      "env": {k: os.environ[k] for k in LOG_ENV if k in os.environ}}))
    if "plan" in text:
        update(sid, {"sessionUpdate": "plan", "entries": [
            {"content": "Read the code", "priority": "high", "status": "completed"},
            {"content": "Fix the bug", "priority": "high", "status": "in_progress"}]})
        update(sid, {"sessionUpdate": "usage_update", "used": 1200, "size": 200000})
        return finish(pid, sid, "planned")
    if "new model" in text:
        models.append(["acme/huge", "Huge"])
        update(sid, {"sessionUpdate": "config_option_update", "configOptions": config_options()})
        return finish(pid, sid, "added a model")
    if "image" in text:
        update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-1",
                     "content": {"type": "image", "mimeType": "image/png", "data": "iVBORw0KGgo="}})
        return finish(pid, sid, "")
    finish(pid, sid, "Hello from %s" % NAME)

# "reopen": false, an agent that can neither resume nor load a session it made; "resume":
# false, one that can only load it; "delete": false, one that does not say it can delete one.
def initialize_result():
    if CONTROL.get("reopen", True):
        caps = {"loadSession": True, "sessionCapabilities": {"resume": {}, "list": {}, "delete": {}}}
    else:
        caps = {"sessionCapabilities": {"list": {}, "delete": {}}}
    if not CONTROL.get("resume", True):
        caps["sessionCapabilities"].pop("resume", None)
    if not CONTROL.get("delete", True):
        caps["sessionCapabilities"].pop("delete")
    if CONTROL.get("providerConfig", True):
        caps["providers"] = {}
    if CONTROL.get("logout", True):
        caps["auth"] = {"logout": {}}
    if CONTROL.get("mcpOverAcp"):
        caps["mcpCapabilities"] = {"acp": True}
    # "kiro": what Kiro says of its extensions. The ones it names it answers with
    # "kiroAnswer".
    if "kiro" in CONTROL:
        caps["_meta"] = {"kiro": CONTROL["kiro"]}
    # "mcpHttp": it takes MCP servers over HTTP.
    if CONTROL.get("mcpHttp"):
        caps["mcpCapabilities"] = {"http": True}
    if SECOND:
        session = {"delete": {}} if CONTROL.get("delete", True) else {}
        newer_caps = dict({"session": session}, **{k: caps[k] for k in ("providers",) if k in caps})
        return {"protocolVersion": CONTROL.get("protocolVersion", 2),
                "info": {"name": NAME, "version": CONTROL.get("version", "1.2.3")}, "capabilities": newer_caps,
                "authMethods": [dict({k: v for k, v in m.items() if k != "id"}, methodId=m["id"],
                                     type=m.get("type", "agent")) for m in CONTROL.get("methods", [])]}
    return {"protocolVersion": CONTROL.get("protocolVersion", 1), "agentInfo": {"name": NAME, "version": CONTROL.get("version", "1.2.3")},
            "authMethods": CONTROL.get("methods", []), "agentCapabilities": caps}

# "cues": a pipe that directs a "wait" turn while it runs. Each line is a list of session
# updates, sent as given, or the string "end", which ends the turn.
def take_cues():
    global held
    while True:
        with open(CONTROL["cues"]) as pipe:
            for cue in map(json.loads, pipe):
                # Directed as soon as the prompt was logged, which is before it is held.
                while held is None:
                    time.sleep(0.01)
                pid, sid = held
                if cue == "end":
                    held = None
                    finish(pid, sid, "")
                else:
                    for u in cue:
                        update(sid, u)

if CONTROL.get("cues"):
    threading.Thread(target=take_cues, daemon=True).start()

formed = {}
for line in sys.stdin:
    msg = json.loads(line)
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    log({"event": "request" if method else "response", "method": method, "id": mid, "pid": os.getpid(),
         "params": params, "result": msg.get("result"), "error": msg.get("error"), "hasId": "id" in msg})

    if SECOND:
        if method in ("authenticate", "logout", "session/load", "session/set_model"):
            send({"id": mid, "error": {"code": -32601, "message": "Method not found: " + method}})
            continue
        method = "session/load" if "replayFrom" in params else NAMES.get(method, method)

    # "maxId": the largest request id it can read; a request with a larger one is lost on it.
    if isinstance(mid, int) and mid > CONTROL.get("maxId", mid):
        continue

    # "tells": {method: pipe}, a line written to the pipe as the request comes; the pipe is
    # held open, so who reads it also learns when this agent ends.
    if method in CONTROL.get("tells", {}):
        told = open(CONTROL["tells"][method], "w")
        told.write(method + "\n")
        told.flush()

    # Requests left unanswered, or answered with an error.
    if method in CONTROL.get("silent", []):
        continue
    # With DIR/NAME.busy present it is still at its last turn and takes no prompt.
    if method == "session/prompt" and os.path.exists(BUSY_FILE):
        send({"id": mid, "error": {"code": -32603, "message": "Agent is already processing. Use "
              "steer() or followUp() to queue messages, or wait for completion."}})
        continue
    if method == "session/prompt" and CONTROL.get("promptError"):
        send({"id": mid, "error": {"code": -32603, "message": CONTROL["promptError"]}})
        continue
    if method in CONTROL.get("fail", []):
        send({"id": mid, "error": {"code": -32603, "message": "acme could not do " + method}})
        continue
    # "die": writes control's "stderr" to its error output and exits with "exitCode", or
    # ends by the signal "dieBy" names.
    if method in CONTROL.get("die", []):
        sys.stderr.write(CONTROL.get("stderr", ""))
        sys.stderr.flush()
        if CONTROL.get("dieBy"):
            os.kill(os.getpid(), signal.Signals[CONTROL["dieBy"]])
        os._exit(CONTROL.get("exitCode", 1))

    if method is None:
        kind, pid, sid = asked.pop(mid, (None, None, None))
        if mid in ("auth-form", "probe-form"):
            # "formOnAuthenticate" and "formOnSession" make the agent ask a form first and wait for its answer.
            held_mid, held_method = formed.pop(mid)
            if held_method == "authenticate":
                authenticating = held_mid
                send({"id": "auth-url", "method": "elicitation/create", "params": {"mode": "url",
                      "url": LOGIN_URL, "elicitationId": "login-1", "message": "Sign in to Acme"}})
            else:
                sessions += 1
                sid = "%s-%d-%d" % (NAME, os.getpid(), sessions)
                mine.add(sid)
                send({"id": held_mid, "result": {"sessionId": sid, "configOptions": config_options()}})
        elif mid == "auth-url":
            if (msg.get("result") or {}).get("action") == "accept":
                open(AUTH_FILE, "w").write("signed in")
                send({"id": authenticating, "result": {}})
            else:
                send({"id": authenticating, "error": {"code": -32000, "message": "declined"}})
        elif kind == "connected":
            connection = msg["result"]["connectionId"]
            asked["mcp-call"] = ("called", pid, sid)
            send({"id": "mcp-call", "method": "mcp/message", "params": {
                "connectionId": connection, "method": "tools/call", "params": pid}})
        elif kind == "called":
            import fake_hal_c2_call
            fake_hal_c2_call.heard(sid, {"failed": msg["error"]} if "error" in msg else {"answer": msg["result"]})
            # control's "mcpGoesOn": it goes on with the connection, closes it, tries it once
            # more, and ends its turn.
            if CONTROL.get("mcpGoesOn"):
                asked["mcp-on"] = ("went on", None, None)
                send({"id": "mcp-on", "method": "mcp/message", "params": {
                    "connectionId": connection, "method": "tools/list"}})
        elif kind == "went on":
            asked["mcp-off"] = ("closed", None, None)
            send({"id": "mcp-off", "method": "mcp/disconnect", "params": {"connectionId": connection}})
        elif kind == "closed":
            asked["mcp-gone"] = ("gone", None, None)
            send({"id": "mcp-gone", "method": "mcp/message", "params": {
                "connectionId": connection, "method": "tools/list"}})
        elif kind == "gone":
            finish(*held, "done")
            held = None
        elif kind == "permission":
            allowed = msg["result"]["outcome"].get("optionId") == "allow"
            finish(pid, sid, "allowed" if allowed else "denied")
        elif kind == "permit":
            spec = permits[pid]
            spec["answer"] = msg.get("result") or msg.get("error")
            if spec.get("then"):
                asked["then-%s" % pid] = ("then", pid, sid)
                send({"id": "then-%s" % pid, "method": spec["then"],
                      "params": {"sessionId": sid, "command": "ls"}})
            else:
                finish(pid, sid, "permit: %s" % json.dumps(permits.pop(pid)))
        elif kind == "then":
            spec = permits.pop(pid)
            spec["then_answer"] = msg.get("result") or msg.get("error")
            finish(pid, sid, "permit: %s" % json.dumps(spec))
        elif kind == "script":
            known[sid] = {"result": msg.get("result"), "error": msg.get("error"), "at": time.time()}
            if script and script["waiting"] == sid:
                script["waiting"] = None
                run_script()
        elif kind == "ask":
            finish(pid, sid, "answer: %s" % json.dumps(msg.get("result") or msg.get("error")))
        elif kind == "read":
            say(sid, "read: %s\n\n" % json.dumps(msg.get("result") or msg.get("error")), "read-%s" % pid)
        elif kind in ("fs", "terminal"):
            err = msg.get("error") or {}
            answers[pid][kind] = "%s %s" % (err.get("code"), err.get("message"))
            if len(answers[pid]) == 2:
                got = answers.pop(pid)
                finish(pid, sid, "fs: %s; terminal: %s" % (got["fs"], got["terminal"]))
        continue

    if method == "initialize":
        asked_for = (params.get("clientCapabilities") or {}).get("_meta") or {}
        copilot_events = (asked_for.get("github.com/copilot") or {}).get("events", [])
        if CONTROL.get("initializeError"):
            send({"id": mid, "error": {"code": -32000, "message": CONTROL["initializeError"]}})
        else:
            send({"id": mid, "result": initialize_result()})
    elif (method == "authenticate" and CONTROL.get("formOnAuthenticate")) or (
            method == "session/new" and CONTROL.get("formOnSession") and signed_in()):
        key = "auth-form" if method == "authenticate" else "probe-form"
        formed[key] = (mid, method)
        send({"id": key, "method": "elicitation/create", "params": {"mode": "form", "message": "Your name?",
              "requestedSchema": {"type": "object", "properties": {"name": {"type": "string"}}}}})
    elif method == "authenticate":
        failure = CONTROL.get("authenticateError")
        if failure:
            send({"id": mid, "error": {"code": -32000, "message": failure}})
        elif CONTROL.get("signsInAlone"):
            # Without asking the user anything; "forgets" says it did and is still signed out.
            if CONTROL["signsInAlone"] != "forgets":
                open(AUTH_FILE, "w").write("signed in")
            send({"id": mid, "result": {}})
        else:
            authenticating = mid
            send({"id": "auth-url", "method": "elicitation/create", "params": {"mode": "url",
                  "url": LOGIN_URL, "elicitationId": "login-1", "message": "Sign in to Acme"}})
    elif method in ("session/new", "session/resume", "session/load") and not signed_in():
        send({"id": mid, "error": {"code": -32000, "message": "Authentication required"}})
    elif method == "session/new" and CONTROL.get("sessionError"):
        # -32000 says signed out; "sessionErrorCode" makes it another failure.
        send({"id": mid, "error": {"code": CONTROL.get("sessionErrorCode", -32000), "message": CONTROL["sessionError"]}})
    elif method in ("session/resume", "session/load") and (
        (lost and params.get("sessionId") not in mine) or params.get("sessionId") in gone):
        send({"id": mid, "error": {"code": -32002, "message": "Session not found"}})
    elif method in ("session/new", "session/resume", "session/load"):
        # `sessionHold` names a pipe that, while it exists, a session's opening waits
        # on until a line is written to it; what the MC sends meanwhile waits unread.
        if CONTROL.get("sessionHold") and os.path.exists(CONTROL["sessionHold"]):
            open(CONTROL["sessionHold"]).readline()
        sessions += 1
        sid = params.get("sessionId") or "%s-%d-%d" % (NAME, os.getpid(), sessions)
        mine.add(sid)
        # "early": updates a session's opening sends ahead of its answer, which still says the
        # mode before them. "loadReplay": what session/load replays, unanswered when
        # "loadAnswers" is false.
        answered_mode = legacy_mode
        updates(sid, CONTROL.get("early", []))
        for u in CONTROL.get("early", []):
            legacy_mode = u.get("currentModeId", legacy_mode)
        if method == "session/load":
            updates(sid, CONTROL.get("loadReplay", []))
            if CONTROL.get("loadKeeps"):
                threading.Thread(target=keep_replaying, args=(sid,), daemon=True).start()
            if not CONTROL.get("loadAnswers", True):
                continue
        if CONTROL.get("loseSessions"):
            with open(MADE_FILE, "a") as f:
                f.write(sid + "\n")
        result = {"configOptions": config_options()}
        if CONTROL.get("legacyModels") and not (method != "session/new" and CONTROL.get("resumeWithoutModels")):
            result["models"] = {"currentModelId": model,
                                "availableModels": [{"modelId": v, "name": n} for v, n in models]}
        if CONTROL.get("modelMeta"):
            result["models"] = {"currentModelId": model, "availableModels": listed_models()}
        if REASONING:
            level = REASONING.get(model)
            result["models"] = {"currentModelId": model, "availableModels": [
                {"modelId": v, "name": n, "_meta": {"reasoningEffort": REASONING[v]} if v in REASONING else {}}
                for v, n in models]}
        # "modelsAsList": a model list with no object around it, as ACP does not have it.
        if CONTROL.get("modelsAsList"):
            result["models"] = [{"modelId": v, "name": n} for v, n in models]
        if legacy_modes:
            result["modes"] = {"currentModeId": answered_mode,
                               "availableModes": [mode_entry(m) for m in legacy_modes]}
        # "quietResume": a resumed session says nothing of its options.
        if CONTROL.get("quietResume") and method != "session/new":
            result = {}
        if method == "session/new":
            result["sessionId"] = sid
            if CONTROL.get("keepHistory"):
                save_history(history() + [{"sessionId": sid, "cwd": os.getcwd(), "title": sid}])
        send({"id": mid, "result": result})
        # "announceCommands": a new session's commands follow it, that many seconds later.
        if method == "session/new" and CONTROL.get("announceCommands") is not None:
            time.sleep(CONTROL["announceCommands"])
            update(sid, {"sessionUpdate": "available_commands_update", "availableCommands": CONTROL.get("commands", [])})
    elif method == "session/set_mode" and legacy_modes:
        legacy_mode = params["modeId"]
        send({"id": mid, "result": {}})
    elif method == "session/set_config_option":
        # "beforeSet": session updates that come ahead of the answer.
        updates(params["sessionId"], CONTROL.get("beforeSet", []))
        if CONTROL.get("legacyModels") and params.get("configId") == "model":
            send({"id": mid, "error": {"code": -32601, "message": "Use session/set_model"}})
            continue
        # "refuseModels": models the session will not switch to, with the error "refuseCode".
        if params.get("configId") == "model" and params["value"] in CONTROL.get("refuseModels", []):
            send({"id": mid, "error": {"code": CONTROL.get("refuseCode", -32000), "message": "model not available"}})
            continue
        # DIR/NAME.model-error: the code it refuses every model with while the file is there.
        if params.get("configId") == "model" and os.path.exists(MODEL_ERROR_FILE):
            send({"id": mid, "error": {"code": int(open(MODEL_ERROR_FILE).read()), "message": "model not available"}})
            continue
        if params.get("configId") != "model" and os.path.exists(OPTION_ERROR_FILE):
            send({"id": mid, "error": {"code": int(open(OPTION_ERROR_FILE).read()), "message": "option not set"}})
            continue
        if params.get("configId") == "model":
            model, claimed = params["value"], None
            level = (REASONING or {}).get(model)
            # "takeThenFail": models the session switches to and answers with an error.
            if model in CONTROL.get("takeThenFail", []):
                send({"id": mid, "error": {"code": -32000, "message": "switch timed out"}})
                continue
        if params.get("configId") == "mode":
            mode = params["value"]
            if CONTROL.get("keepMode"):
                open(MODE_FILE, "w").write(mode)
        for option in extra_options + model_options.get(model, []):
            if option.get("id") == params.get("configId"):
                option["currentValue"] = params["value"]
        if params.get("configId") == "effort":
            claimed_efforts.pop(model, None)
        send({"id": mid, "result": {"configOptions": config_options()}})
    elif method == "session/set_model" and (REASONING or CONTROL.get("legacyModels")) and \
            params["modelId"] in CONTROL.get("refuseModels", []):
        send({"id": mid, "error": {"code": CONTROL.get("refuseCode", -32000), "message": "model not available"}})
    elif method == "session/set_model" and CONTROL.get("legacyModels"):
        model = params["modelId"]
        send({"id": mid, "result": {}})
    elif method == "session/set_model" and REASONING:
        model = params["modelId"]
        level = (params.get("_meta") or {}).get("reasoningEffort") or REASONING.get(model)
        if model in CONTROL.get("takeThenFail", []):
            send({"id": mid, "error": {"code": -32000, "message": "switch timed out"}})
        else:
            send({"id": mid, "result": {}})
    elif method == "session/prompt":
        prompted.set()
        if SECOND:
            send({"id": mid, "result": {}})
            running[mid] = params["sessionId"]
        text = "\n".join(b.get("text", "") for b in params["prompt"])
        # HAL-C2's instructions ride a session's first prompts in a wrapper; only the
        # user's own request picks the script, never words like "approve" in them.
        wrapped = re.search(r"<user_request>\n(.*)\n</user_request>\Z", text, flags=re.S)
        prompt(mid, params["sessionId"], wrapped.group(1) if wrapped else text)
    elif method == "session/cancel":
        if held and not os.path.exists(UNCANCELLED_FILE):
            for u in last:
                update(held[1], u)
            last = []
            send({"id": held[0], "result": {"stopReason": "cancelled"}})
            # "late": updates that still come for the cancelled turn.
            updates(held[1], CONTROL.get("late", []))
            held = None
    elif method == "session/list":
        # `sessions`, `pageSize` at a time; the cursor is where the next page starts.
        listed = CONTROL.get("sessions", []) + history()
        start = int(params.get("cursor") or 0)
        size = CONTROL.get("pageSize", len(listed) or 1)
        more = start + size < len(listed)
        send({"id": mid, "result": {"nextCursor": str(start + size) if more else None,
                                    "sessions": listed[start:start + size]}})
    elif method == "session/delete":
        if CONTROL.get("keepHistory"):
            save_history([s for s in history() if s["sessionId"] != params.get("sessionId")])
        send({"id": mid, "result": {}})
    elif method == "providers/list":
        send({"id": mid, "result": {"providers": providers()}})
    elif method == "providers/set":
        current = providers()
        for p in current:
            if p["providerId"] == params.get("providerId"):
                p["current"] = {"apiType": params.get("apiType"), "baseUrl": params.get("baseUrl"),
                                "headers": params.get("headers") or {}}
        save_providers(current)
        send({"id": mid, "result": {}})
    elif method == "providers/disable":
        save_providers([dict(p, current=None) if p["providerId"] == params.get("providerId") else p
                        for p in providers()])
        send({"id": mid, "result": {}})
    elif method == "logout":
        # `logoutHold` names a pipe the sign-out waits on until a line is written to it.
        if CONTROL.get("logoutHold"):
            open(CONTROL["logoutHold"]).readline()
        if CONTROL.get("logoutError"):
            send({"id": mid, "error": {"code": -32000, "message": CONTROL["logoutError"]}})
            continue
        if os.path.exists(AUTH_FILE):
            os.remove(AUTH_FILE)
        send({"id": mid, "result": {}})
    elif method in CONTROL.get("kiro", {}).get("extensionMethods", []):
        send({"id": mid, "result": CONTROL.get("kiroAnswer", {"success": True})})
    elif mid is not None:
        send({"id": mid, "error": {"code": -32601, "message": method}})

while CONTROL.get("deaf"):
    signal.pause()
