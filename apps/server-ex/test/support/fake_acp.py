# Fake ACP agent (like `opencode acp`) for tests. A prompt containing "wait" runs
# until session/cancel, or until another prompt joins it (one that also says "ends as
# steered" ends just before, or "fails as steered" fails just before, so the joining
# prompt runs a loop of its own: one that says "its loop fails" fails, "keeps working"
# writes a paragraph and waits as a "wait" prompt does, so the next one joins it or, as
# above, ends or fails it). Each steer answers with a message of its own. A "wait"
# prompt that also says "ignores the stop" leaves session/cancel unanswered, as OpenCode 2
# may (upstream #34840), until it finishes on its own (`stop_waiting`). A prompt
# saying "never answered" is never answered; one that "is refused" fails as it joins a
# waiting turn, which works on; one with a call for fake_hal_c2_call.py makes it as it waits;
# "approve" asks permission for a command
# first, offering "Always allow" unless the prompt says "once only". Title and commit prompts (without
# FAKE_TEXT_LOG) ask to run a tool, then answer JSON naming the permission outcome.
# With FAKE_ACP_LOG set, every permission answer is appended to that file as a JSON line;
# FAKE_ACP_TRACE collects the argv and every message read. What a `<FAKE_ACP_TRACE>.cancel` file
# holds is how a waiting prompt ends at session/cancel (`cancel_reason`).
#
# With `--port P` (`opencode acp --port`) it also serves OpenCode's HTTP API on
# 127.0.0.1:P for the `opencode` user and OPENCODE_SERVER_PASSWORD, over sessions kept
# as JSON files in FAKE_ACP_SESSIONS (shared by every fake; a private directory without
# it): each prompt adds a user message, and each turn's end an assistant message.
# GET /session/:id/message[?limit=n], PATCH /session/:id ({title}) and POST /session/:id/fork ({messageID}: the
# messages before it, with new ids, less any marked "lostOnFork") are served; each request is traced as
# {"http": {method, path, body}}. So are, untraced, OpenCode's permission asks, of which it
# has none (fake_opencode_asks.py).
#
# FAKE_ACP_VERSION is the version it reports, "1.18.0" without it. A "2.x" is OpenCode 2:
# it refuses `--port` and `--hostname`, has no HTTP API, names its sessions itself and
# forks one over ACP (`session/fork`: all of it, with new ids).
import base64, errno, fcntl, json, os, re, signal, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# With FAKE_AUTH_FILE set, sessions need a sign-in, which creates that file: the
# "browser" method asks the client to open a URL; "cli" runs `fake_acp.py login`.
AUTH_FILE = os.environ.get("FAKE_AUTH_FILE")
if len(sys.argv) > 1 and sys.argv[1] == "login":
    sys.stdout.write("Paste code: ")
    sys.stdout.flush()
    code = sys.stdin.readline().strip()
    if code == "ok":
        open(AUTH_FILE, "w").write("signed in")
        print("Signed in.")
        sys.exit(0)
    sys.exit(1)

# With FAKE_ACP_STATE set (a JSON file), the agent remembers across runs what it was
# asked: every method ("calls"), deleted sessions, and its configured model provider
# ("provider", none until set; "headers" as last set).
STATE = os.environ.get("FAKE_ACP_STATE")

def load_state():
    try:
        return json.load(open(STATE))
    except (OSError, ValueError):
        return {"calls": [], "deleted": [], "provider": None}

# The MC can run two of these on one state at once (a probe beside a provider call),
# so each change is read, made and written under a lock, through a file of its own.
def change_state(change):
    with open(STATE + ".lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = load_state()
        change(state)
        written = "%s.%d.tmp" % (STATE, os.getpid())
        with open(written, "w") as f:
            json.dump(state, f)
        os.replace(written, STATE)
        return state

# With FAKE_ACP_TRACE set, the argv and every message read are appended to it as JSON lines.
TRACE = os.environ.get("FAKE_ACP_TRACE")
LOCK = threading.RLock()
def trace(entry):
    if TRACE:
        with LOCK, open(TRACE, "a") as f:
            f.write(json.dumps(entry) + "\n")

def send(msg):
    msg["jsonrpc"] = "2.0"
    with LOCK:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()

# --- OpenCode's sessions and HTTP API (`--port`) ---------------------------------

VERSION = os.environ.get("FAKE_ACP_VERSION") or "1.18.0"
OPENCODE_2 = VERSION.startswith("2.") and sys.argv[1:2] == ["acp"]
if OPENCODE_2:
    for arg in sys.argv[2:]:
        if arg.startswith("--") and arg != "--login":
            trace({"refused": sys.argv[1:]})
            sys.stderr.write("ERRORS\n  Unrecognized flag: %s in command opencode acp\n" % arg)
            sys.exit(1)

# The session of the subagent an "in the background" prompt spawns.
CHILD = "0f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"
PORT = int(sys.argv[sys.argv.index("--port") + 1]) if "--port" in sys.argv else None
# Whether sessions keep their messages and title.
KEEPS = PORT or VERSION.startswith("2.")
SESSIONS = os.environ.get("FAKE_ACP_SESSIONS") or (KEEPS and tempfile.mkdtemp())
ids = [0]

def new_id(prefix):
    with LOCK:
        ids[0] += 1
        return "%s_%020d%06d" % (prefix, time.time_ns(), ids[0])

def messages(sid):
    try:
        with open(os.path.join(SESSIONS, "%s.json" % sid)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return []

def save(sid, msgs):
    os.makedirs(SESSIONS, exist_ok=True)
    path = os.path.join(SESSIONS, "%s.json" % sid)
    with open(path + ".tmp", "w") as f:
        json.dump(msgs, f)
    os.replace(path + ".tmp", path)

def directory_file(sid):
    return os.path.join(SESSIONS, "%s.dir" % sid)

# Whether the store has `sid`, with or without messages.
def known(sid):
    return os.path.exists(os.path.join(SESSIONS, "%s.json" % sid)) or os.path.exists(directory_file(sid))

def set_directory(sid, cwd):
    os.makedirs(SESSIONS, exist_ok=True)
    with open(directory_file(sid), "w") as f:
        f.write(cwd)

# OpenCode's own commands over those sessions (`fake_opencode_cli.py`).
if sys.argv[1:2] and sys.argv[1] in ("api", "db", "export", "import", "session") and os.environ.get("FAKE_ACP_SESSIONS"):
    sys.dont_write_bytecode = True
    import fake_opencode_cli
    fake_opencode_cli.run(sys.argv[1:])

# A session's title, in <id>.title: PATCH /session/:id sets it, and a session still
# untitled at a prompt gets one of OpenCode's own, as its title model writes. A title
# saying "unwritable" is refused.
def set_title(sid, title):
    os.makedirs(SESSIONS, exist_ok=True)
    with open(os.path.join(SESSIONS, "%s.title" % sid), "w") as f:
        f.write(title)

def add_message(sid, role, text):
    if KEEPS:
        with LOCK:
            save(sid, messages(sid) + [{"info": {"id": new_id("msg"), "role": role, "sessionID": sid},
                                        "parts": [{"type": "text", "text": text}]}])

def end_prompt(pid, sid, reason="end_turn"):
    """Ends a prompt once the turn's answer is in the session."""
    add_message(sid, "assistant", "")
    send({"id": pid, "result": {"stopReason": reason}})

class Api(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, method):
        # A session that is not in the store can be neither read nor forked.
        parts = self.path.partition("?")[0].strip("/").split("/")
        reads = method == "GET" and len(parts) == 2 and parts[1] != "status"
        if parts[0] == "session" and (reads or parts[2:] == ["fork"]) and not known(parts[1]):
            self.rfile.read(int(self.headers.get("content-length") or 0))
            return self.reply(404, {"message": "Session not found: %s" % parts[1]})
        if asks.handle(self, method):
            return
        length = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        trace({"http": {"method": method, "path": self.path, "body": body}})
        password = os.environ.get("OPENCODE_SERVER_PASSWORD", "")
        wanted = "Basic " + base64.b64encode(("opencode:" + password).encode()).decode()
        if self.headers.get("authorization") != wanted:
            return self.reply(401, {"message": "Unauthorized"})
        path, _, query = self.path.partition("?")
        parts = path.strip("/").split("/")
        if len(parts) == 2 and parts[0] == "session" and method == "PATCH":
            if "unwritable" in ((body or {}).get("title") or ""):
                return self.reply(500, {"data": {"message": "title not saved"}})
            set_title(parts[1], (body or {}).get("title"))
            return self.reply(200, {"id": parts[1], "title": (body or {}).get("title")})
        if len(parts) != 3 or parts[0] != "session":
            return self.reply(404, {"message": "not found"})
        sid, action = parts[1], parts[2]
        if action == "message" and method == "GET":
            limit = dict(q.split("=", 1) for q in query.split("&") if "=" in q).get("limit")
            with LOCK:
                msgs = messages(sid)
            return self.reply(200, msgs[-int(limit):] if limit else msgs)
        if action == "fork" and method == "POST":
            before = (body or {}).get("messageID")
            with LOCK:
                kept = []
                for msg in messages(sid):
                    if msg["info"]["id"] == before:
                        break
                    # A message marked "lostOnFork" is not copied: an OpenCode whose fork
                    # did not keep what it was asked to.
                    if not msg["info"].get("lostOnFork"):
                        kept.append(msg)
                fork = new_id("ses")
                for msg in kept:
                    msg["info"] = dict(msg["info"], id=new_id("msg"), sessionID=fork)
                save(fork, kept)
            return self.reply(200, {"id": fork})
        return self.reply(404, {"message": "not found"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PATCH(self):
        self.handle_any("PATCH")

if PORT:
    sys.dont_write_bytecode = True
    import fake_opencode_asks
    asks = fake_opencode_asks.Asks(lambda sid: os.getcwd(), messages=False)
    api = ThreadingHTTPServer(("127.0.0.1", PORT), Api)
    threading.Thread(target=api.serve_forever, daemon=True).start()

# A waiting prompt notes this process's pid in `<FAKE_ACP_TRACE>.waiting`; SIGUSR1 then fails
# it with the JSON-RPC error in `<FAKE_ACP_TRACE>.stop`, as OpenCode fails a prompt whose
# model request failed. With `<FAKE_ACP_TRACE>.finish` there (removed), it instead ends its
# turn, answering "late: " and its prompt if it ignored the stop, else "late: done".
def stop_waiting(*_):
    global waiting
    if waiting and TRACE and os.path.exists(TRACE + ".finish"):
        os.remove(TRACE + ".finish")
        update(waiting[1], {"sessionUpdate": "agent_message_chunk", "messageId": "msg-late-%s" % waiting[0],
                            "content": {"type": "text", "text": "late: " + (stubborn or "done")}})
        end_prompt(waiting[0], waiting[1])
        waiting = None
    elif waiting and TRACE and os.path.exists(TRACE + ".stop"):
        with open(TRACE + ".stop") as f:
            send({"id": waiting[0], "error": json.load(f)})
        waiting = None

def cancel_reason():
    """How a waiting prompt ends at session/cancel: "cancelled", or what
    `<FAKE_ACP_TRACE>.cancel` holds (nothing: the cancel goes unanswered)."""
    if TRACE and os.path.exists(TRACE + ".cancel"):
        with open(TRACE + ".cancel") as f:
            return f.read()
    return "cancelled"

def note_waiting():
    if TRACE:
        with open(TRACE + ".waiting", "w") as f:
            f.write(str(os.getpid()))

signal.signal(signal.SIGUSR1, stop_waiting)

def steered_end(text):
    """How a waiting prompt's loop ends as a steer lands, if it does."""
    return "ends" if "ends as steered" in text else "fails" if "fails as steered" in text else None

def update(sid, u):
    send({"method": "session/update", "params": {"sessionId": sid, "update": u}})

# `--instance <id>` names the provider instance this fake stands in for, in the
# $FAKE_TEXT_LOG entries it writes for text generation title prompts.
INSTANCE = sys.argv[sys.argv.index("--instance") + 1] if "--instance" in sys.argv else "opencode"

sessions = 0
cwds = {}           # session id -> the cwd it was opened in
titling = None      # a title prompt waiting on its tool requests: {pid, sid, text, answers}
model = "fake/one"  # the session's model, as set_config_option leaves it
waiting = None      # prompt request id held until cancel
stubborn = None     # the waiting prompt's text, if it ignores the stop
pending = None      # (prompt id, session id) waiting on a permission answer
asked = 0           # permission requests so far, numbering their ids

def finish_turn(pid, sid, allowed=True):
    update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "call-1", "status": "completed",
                 "rawInput": {"command": "ls"},
                 "content": [{"type": "content", "content": {"type": "text", "text": "a.txt\n"}}]})
    text = "Hello from acp" if allowed else "not allowed"
    for part in [text[:5], text[5:]]:
        update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-1", "content": {"type": "text", "text": part}})
    end_prompt(pid, sid)

def agent_rules():
    # The permission rules of the agent OpenCode's own configuration makes the default.
    config = json.loads(os.environ.get("OPENCODE_CONFIG_CONTENT") or "{}")
    return config.get("agent", {}).get(config.get("default_agent"), {}).get("permission")

def answer_title():
    # Text generation: log what the agent was allowed, then answer the schema's keys.
    global titling
    pid, sid, text, answers = titling["pid"], titling["sid"], titling["text"], titling["answers"]
    titling_images = titling.get("images", [])
    titling = None
    cwd = cwds.get(sid, os.getcwd())
    with open(os.environ["FAKE_TEXT_LOG"], "a") as f:
        f.write(json.dumps({"acp": INSTANCE, "argv": sys.argv[1:], "cwd": cwd, "listing": os.listdir(cwd),
                            "prompt": text, "model": model, "refused": answers,
                            "rules": agent_rules(),
                            "account": os.environ.get("FAKE_CURSOR_ACCOUNT"),
                            "images": titling_images}) + "\n")
    out = {"title": "%s title" % INSTANCE, "needsRefinement": False}
    out.update(json.loads(os.environ.get("FAKE_TEXT_ANSWER") or "{}"))
    # $FAKE_TEXT_RAW (a JSON string) is what the agent says instead of the keys; "" says nothing.
    raw = os.environ.get("FAKE_TEXT_RAW")
    said = json.loads(raw) if raw is not None else json.dumps(out)
    if said != "":
        update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-1",
                     "content": {"type": "text", "text": said}})
    # $FAKE_TEXT_STOP ends the run badly after the answer: "cancelled", or "error".
    ending = os.environ.get("FAKE_TEXT_STOP")
    if ending == "error":
        send({"id": pid, "error": {"code": -32000, "message": "internal failure"}})
    else:
        send({"id": pid, "result": {"stopReason": ending or "end_turn"}})

# The network namespace it runs in: the agent sandbox gives it one of its own.
def netns():
    try:
        return os.readlink("/proc/self/ns/net")
    except OSError:
        return None

trace({"argv": sys.argv[1:], "cwd": os.getcwd(), "netns": netns(),
       "env": {"OPENCODE_DISABLE_PROJECT_CONFIG": os.environ.get("OPENCODE_DISABLE_PROJECT_CONFIG")}})
for line in sys.stdin:
    msg = json.loads(line)
    trace({"in": msg})
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    if STATE and method:
        state = change_state(lambda state: state["calls"].append(method))
    else:
        state = load_state() if STATE else None
    if method is None and titling and mid in ("tg-perm", "tg-read"):
        titling["answers"][mid] = msg.get("result") or {"error": msg.get("error")}
        if len(titling["answers"]) == 2:
            answer_title()
        continue
    if method is None and mid == "ask":
        # The client's answer to the request a prompt asked for; the trace has it.
        send({"id": pending[0], "result": {"stopReason": "end_turn"}})
        continue
    if method is None and mid == "perm-text":
        # Text generation's answer says what became of the tool it asked for.
        pid, sid = pending
        outcome = msg["result"]["outcome"]["outcome"] if "result" in msg else "error"
        answer = json.dumps({"title": "ACP title, tool " + outcome, "needsRefinement": False,
                             "subject": "ACP subject, tool " + outcome, "body": "ACP body"})
        update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-1", "content": {"type": "text", "text": answer}})
        send({"id": pid, "result": {"stopReason": "end_turn"}})
        continue
    if method is None and str(mid).startswith("perm-"):
        outcome = msg["result"]["outcome"]
        if os.environ.get("FAKE_ACP_LOG"):
            with open(os.environ["FAKE_ACP_LOG"], "a") as f:
                f.write(json.dumps({"method": "response", "params": {"id": mid, "result": msg["result"]}}) + "\n")
        pid, sid = pending
        finish_turn(pid, sid, outcome.get("optionId") in ("allow", "always"))
        continue
    if method is None and mid == "elic-1":
        if msg["result"]["action"] == "accept":
            open(AUTH_FILE, "w").write("signed in")
            send({"id": authenticating, "result": {}})
        else:
            send({"id": authenticating, "error": {"code": -32000, "message": (open(AUTH_FILE + ".decline").read() if os.path.exists(AUTH_FILE + ".decline") else "declined")}})
        continue
    if method == "authenticate":
        authenticating = mid
        send({"id": "elic-1", "method": "elicitation/create", "params": {"mode": "url",
              "url": "https://example.com/login", "elicitationId": "e1", "message": "Sign in"}})
        continue
    if method in ("session/new", "session/resume", "session/list") and AUTH_FILE and not os.path.exists(AUTH_FILE):
        send({"id": mid, "error": {"code": -32000, "message": "Authentication required"}})
        continue
    if method in ("session/new", "session/resume", "session/load", "session/prompt") and os.environ.get("FAKE_ACP_LOG"):
        with open(os.environ["FAKE_ACP_LOG"], "a") as f:
            f.write(json.dumps({"method": method, "params": params}) + "\n")
    # FAKE_ACP_HOLD_OPEN names a file: while it exists, a session opening is not answered
    # (the fake notes it waits in `<file>.waiting`), as an agent slow to open one.
    hold = os.environ.get("FAKE_ACP_HOLD_OPEN")
    if hold and method in ("session/new", "session/resume", "session/load") and os.path.exists(hold):
        open(hold + ".waiting", "w").close()
        while os.path.exists(hold):
            time.sleep(0.02)
        os.remove(hold + ".waiting")
    if method == "initialize":
        if os.environ.get("FAKE_ACP_LOG"):
            with open(os.environ["FAKE_ACP_LOG"], "a") as f:
                f.write(json.dumps({"method": "env", "params": {k: v for k, v in os.environ.items() if k.startswith("HAL_C2_ACP_MCP_")}, "capabilities": params.get("clientCapabilities")}) + "\n")
        send({"id": mid, "result": {"protocolVersion": 1, "agentInfo": {"name": "Fake", "version": VERSION},
              "authMethods": [{"id": "browser", "name": "Browser login"},
                              {"id": "cli", "name": "CLI login", "type": "terminal", "args": ["login"]}],
              # FAKE_ACP_CAPS: a JSON object of agentCapabilities to report instead.
              "agentCapabilities": json.loads(os.environ.get("FAKE_ACP_CAPS", "null")) or {"loadSession": True,
                  "sessionCapabilities": {"resume": {}, "list": {}, "delete": {}, **({"fork": {}} if OPENCODE_2 else {})},
                  "providers": {}, "auth": {"logout": {}}}}})
    elif OPENCODE_2 and method in ("session/fork", "session/resume") \
            and not os.path.exists(directory_file(params["sessionId"])):
        send({"id": mid, "error": {"code": -32602, "message": "session not found: %s" % params["sessionId"]}})
    elif OPENCODE_2 and method == "session/fork":
        # A fork belongs to its source's folder, whatever `cwd` says.
        source, fork = params["sessionId"], new_id("ses")
        save(fork, [dict(m, info=dict(m["info"], id=new_id("msg"), sessionID=fork)) for m in messages(source)])
        with open(directory_file(source)) as f:
            set_directory(fork, f.read())
        cwds[fork] = params.get("cwd") or os.getcwd()
        send({"id": mid, "result": {"sessionId": fork, "configOptions": []}})
    elif method in ("session/new", "session/resume"):
        sessions += 1
        # Sessions every fake keeps in one place need ids no other fake gives.
        new = "acp-%d-%d" % (os.getpid(), sessions) if os.environ.get("FAKE_ACP_SESSIONS") else "acp-%d" % sessions
        sid = params.get("sessionId") or new
        # FAKE_ACP_MODELS: a JSON list of model names to offer instead of the fake's own.
        names = json.loads(os.environ.get("FAKE_ACP_MODELS", "null")) or ["Fake/One", "Fake/Two"]
        options = [{"value": n.lower().replace(" ", "-"), "name": n} for n in names]
        result = {"configOptions": [{"id": "model", "currentValue": options[0]["value"], "options": options}]}
        # FAKE_ACP_NO_MODEL_SWITCH: the session offers no way to switch models.
        if os.environ.get("FAKE_ACP_NO_MODEL_SWITCH"): result = {}
        if method == "session/new": result["sessionId"] = sid
        cwds[sid] = params.get("cwd") or os.getcwd()
        # A session in the shared store belongs to the directory it was opened in.
        if method == "session/new" and SESSIONS:
            set_directory(sid, cwds[sid])
        send({"id": mid, "result": result})
    # FAKE_ACP_REFUSE_MODEL: a model the session will not switch to.
    elif method == "session/set_config_option" and params.get("configId") == "model" \
            and params.get("value") == os.environ.get("FAKE_ACP_REFUSE_MODEL"):
        send({"id": mid, "error": {"code": -32000, "message": "model not available"}})
    elif method == "session/set_config_option":
        if params.get("configId") == "model": model = params["value"]
        send({"id": mid, "result": {"configOptions": []}})
    elif method == "session/prompt":
        sid = params["sessionId"]
        # OpenCode 1 takes a prompt with nothing in it as going on: its loop runs on the
        # session's history with no new user message.
        if not params["prompt"]:
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-continued-%s" % mid,
                         "content": {"type": "text", "text": "continued the stopped turn"}})
            end_prompt(mid, sid)
            continue
        text = params["prompt"][0]["text"]
        prompt_images = [{"mimeType": b.get("mimeType"), "bytes": len(b.get("data") or "")}
                         for b in params["prompt"] if b.get("type") == "image"]
        # FAKE_ACP_INPUT_LOG names a file each prompt's text is appended to, as JSON.
        if os.environ.get("FAKE_ACP_INPUT_LOG"):
            with open(os.environ["FAKE_ACP_INPUT_LOG"], "a") as input_log:
                input_log.write(json.dumps(text) + "\n")
        # HAL-C2's instructions ride a session's first prompts in a wrapper; only
        # the user's own request picks the script, never words like "wait" in them,
        # and only it is kept as the session's history.
        wrapped = re.search(r"<user_request>\n(.*)\n</user_request>\Z", text, flags=re.S)
        if wrapped: text = wrapped.group(1)
        # A delegated subagent's task follows the MC's worker preamble, whose words
        # ("waiting", ...) must not pick the script.
        text = re.sub(r"\AYou are a HAL-C2 worker delegated by .*?\nTask:\n", "", text, flags=re.S)
        add_message(sid, "user", text)
        if KEEPS and not os.path.exists(os.path.join(SESSIONS, "%s.title" % sid)):
            set_title(sid, "OpenCode's own title")
        if "never answered" in text:
            continue
        if waiting and waiting[1] == sid and "is refused" in text:
            # The prompt never reaches the running loop, which works on: the paragraph it
            # writes next says the refusal is out.
            send({"id": mid, "error": {"code": -32603, "message": "The steer was refused"}})
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-on-%s" % mid,
                         "content": {"type": "text", "text": "working on\n\n"}})
            continue
        # Output that is not a protocol message.
        if "stray output" in text:
            with LOCK:
                sys.stdout.write("stray\n")
                sys.stdout.flush()
        if waiting and waiting[1] == sid and waiting[2]:
            # The loop ended (or failed) as the prompt landed: OpenCode answers it in a
            # loop of its own, after the first one's answer.
            if waiting[2] == "fails":
                send({"id": waiting[0], "error": {"code": -32603, "message": "The first loop failed"}})
            else:
                end_prompt(waiting[0], sid)
            waiting = None
            if "its loop fails" in text:
                send({"id": mid, "error": {"code": -32603, "message": "The steer's loop failed"}})
                continue
            # A loop that keeps working has written a paragraph so far, which the thread shows.
            answer = "steered: " + text + ("\n\n" if "keeps working" in text else "")
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-steer-%s" % mid, "content": {"type": "text", "text": answer}})
            if "keeps working" in text:
                waiting = (mid, sid, steered_end(text))
            else:
                end_prompt(mid, sid)
            continue
        if waiting and waiting[1] == sid:
            # A prompt during a waiting turn joins it, as OpenCode's running loop takes
            # it: the turn answers it, then both prompts end.
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-steer-%s" % mid, "content": {"type": "text", "text": "steered: " + text}})
            end_prompt(waiting[0], sid)
            send({"id": mid, "result": {"stopReason": "end_turn"}})
            waiting = None
            continue
        update(sid, {"sessionUpdate": "agent_thought_chunk", "messageId": "th-1", "content": {"type": "text", "text": "Let me look."}})
        update(sid, {"sessionUpdate": "tool_call", "toolCallId": "call-1", "title": "bash", "kind": "execute", "status": "pending", "rawInput": {}})
        if "Return JSON with keys title and needsRefinement." in text and os.environ.get("FAKE_TEXT_LOG") and os.environ.get("FAKE_TEXT_HANG"):
            # A title writer that never answers: its pid and folder go to the log.
            with open(os.environ["FAKE_TEXT_LOG"], "a") as f:
                f.write(json.dumps({"acp": INSTANCE, "pid": os.getpid(), "cwd": cwds.get(sid, os.getcwd()), "hung": True}) + "\n")
            # $FAKE_TEXT_STARTED names a fifo that gets a byte once the log is written.
            if os.environ.get("FAKE_TEXT_STARTED"):
                # Non-blocking, retried briefly: with no reader attached the test fails on
                # its own assertion instead of hanging this process in open().
                for _ in range(50):
                    try:
                        fd = os.open(os.environ["FAKE_TEXT_STARTED"], os.O_WRONLY | os.O_NONBLOCK)
                        os.write(fd, b"started")
                        os.close(fd)
                        break
                    except OSError as e:
                        if e.errno != errno.ENXIO:
                            break
                        time.sleep(0.1)
            continue
        request = re.fullmatch(r"ask (\S+) (\{.*\})", text)
        if request:
            # "ask <method> <params>": one request to the client, whose answer ends the turn.
            pending = (mid, sid)
            send({"id": "ask", "method": request.group(1), "params": dict(json.loads(request.group(2)), sessionId=sid)})
        elif "Return JSON with keys title and needsRefinement." in text and os.environ.get("FAKE_TEXT_LOG"):
            # A title writer that tries a command and a file read first.
            titling = {"pid": mid, "sid": sid, "text": text, "answers": {}, "images": prompt_images}
            send({"id": "tg-perm", "method": "session/request_permission", "params": {"sessionId": sid,
                  "toolCall": {"toolCallId": "call-1", "title": "ls", "kind": "execute", "rawInput": {"command": "ls"}},
                  "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                              {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
            send({"id": "tg-read", "method": "fs/read_text_file", "params": {"sessionId": sid, "path": "/etc/hostname"}})
        elif "Return a JSON object with key: branch." in text:
            # Text generation: the JSON comes wrapped in prose, in pieces.
            answer = 'Sure: {"branch": "ACP branch %s in %s"} done' % (model, os.path.basename(os.getcwd()))
            for part in [answer[:12], answer[12:]]:
                update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "msg-1", "content": {"type": "text", "text": part}})
            send({"id": mid, "result": {"stopReason": "end_turn"}})
        elif "Return JSON with keys title and needsRefinement" in text or "Return a JSON object with keys: subject" in text:
            # A title or commit message: asks to run a tool first, then answers.
            pending = (mid, sid)
            send({"id": "perm-text", "method": "session/request_permission", "params": {"sessionId": sid,
                  "toolCall": {"toolCallId": "call-1", "title": "ls", "kind": "execute", "rawInput": {"command": "ls"}},
                  "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}]}})
        elif "write the plan down" in text:
            # Cursor's createPlan tool, as cursor-acp passes it on: named after the SDK's
            # tool, with its input repeated when it ends.
            call = {"toolCallId": "plan-1", "title": "createPlan", "kind": "other",
                    "rawInput": {"plan": "# Plan\n\n1. Add the form"}}
            update(sid, dict(call, sessionUpdate="tool_call", status="pending"))
            update(sid, dict(call, sessionUpdate="tool_call_update", status="completed"))
            finish_turn(mid, sid)
        elif "run a failing command" in text:
            # A shell command the agent reports completed, with its non-zero exit
            # only in the raw output: the MC decides what that says about the tool.
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "sh-fail", "title": "make test",
                         "kind": "execute", "status": "in_progress", "rawInput": {"command": "make test"}})
            update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "sh-fail", "status": "completed",
                         "kind": "execute", "title": "make test", "rawInput": {"command": "make test"},
                         "content": [{"type": "content", "content": {"type": "text", "text": "boom\n"}}],
                         "rawOutput": {"output": "boom\n", "exitCode": 1}})
            finish_turn(mid, sid)
        elif "hand it to a subagent" in text:
            # The agent's task tool: a subagent it runs to the end inside the turn.
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "task-1", "title": "task", "kind": "other",
                         "status": "in_progress", "rawInput": {"description": "Survey the modules",
                             "prompt": "List the modules in lib", "subagent_type": "general-purpose"}})
            update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "task-1", "status": "completed",
                         "content": [{"type": "content", "content": {"type": "text", "text": "lib has three modules"}}]})
            finish_turn(mid, sid)
        elif "in the background" in text:
            # Grok's background work: a shell started as a task (task-sh), and a subagent
            # spawned in the background (spawn-1, session CHILD). With "wait" the turn
            # stays open.
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "sh-1", "title": "npm run dev", "kind": "execute",
                         "status": "in_progress", "rawInput": {"command": "npm run dev"}})
            update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "sh-1", "status": "completed",
                         "content": [{"type": "content", "content": {"type": "text", "text": "Started in the background."}}],
                         "rawOutput": {"type": "BackgroundTaskStarted", "task_id": "task-sh", "command": "npm run dev"}})
            update(sid, {"sessionUpdate": "tool_call", "toolCallId": "spawn-1", "title": "task", "kind": "other",
                         "status": "in_progress", "rawInput": {"description": "Survey the repo", "prompt": "List the repo"}})
            update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "spawn-1", "status": "completed",
                         "content": [{"type": "content", "content": {"type": "text", "text":
                             "Subagent started in background.\nsubagent_id: %s\nUse get_command_or_subagent_output." % CHILD}}]})
            if "wait" in text:
                waiting = (mid, sid, steered_end(text))
            else:
                finish_turn(mid, sid)
        elif "wait" in text:
            waiting = (mid, sid, steered_end(text))
            if "HAL-C2 waits for" in text:
                sys.dont_write_bytecode = True  # its own module leaves no __pycache__ in the tree
                import fake_hal_c2_call
                fake_hal_c2_call.begin_acp(text)
            stubborn = text if "ignores the stop" in text else None
            note_waiting()
            # OpenCode names the command once it runs, with its output so far.
            # Sent after the note, so the update on the thread is the receipt
            # that the pid is there for a step waiting to signal it.
            update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "call-1", "status": "in_progress",
                         "kind": "execute", "title": "ls", "rawInput": {"command": "ls"},
                         "content": [{"type": "content", "content": {"type": "text", "text": "a.txt\n"}}]})
        elif "approve" in text:
            pending = (mid, sid)
            asked += 1
            # "approve run: npm test" asks about that command; anything else asks about ls.
            command = text.split("approve run:", 1)[1].split(",")[0].strip() if "approve run:" in text else "ls"
            send({"id": "perm-%d" % asked, "method": "session/request_permission", "params": {"sessionId": sid,
                  "toolCall": {"toolCallId": "call-1", "title": command, "kind": "execute", "rawInput": {"command": command}},
                  "options": ([{"optionId": "always", "name": "Always allow", "kind": "allow_always"}] if "once only" not in text else [])
                             + [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                                {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
        else:
            finish_turn(mid, sid)
    elif method == "session/list":
        deleted = state["deleted"] if state else []
        send({"id": mid, "result": {"nextCursor": None, "sessions": [s for s in [
            {"sessionId": "old-1", "cwd": params["cwd"], "title": "Earlier work", "updatedAt": "2026-09-01T10:00:00Z"},
            {"sessionId": "old/2", "cwd": params["cwd"]}] if s["sessionId"] not in deleted]}})
    elif method == "session/delete":
        if state is not None:
            change_state(lambda state: state["deleted"].append(params["sessionId"]))
        send({"id": mid, "result": {}})
    elif method == "providers/list":
        current = state["provider"] if state else {"apiType": "openai", "baseUrl": "https://api.example.com"}
        send({"id": mid, "result": {"providers": [{"providerId": "openai", "supported": ["openai"], "required": False,
              "current": current}]}})
    elif method in ("providers/set", "providers/disable", "logout"):
        if state is not None and method == "providers/set":
            change_state(lambda state: state.update(
                provider={"apiType": params["apiType"], "baseUrl": params["baseUrl"]},
                headers=params.get("headers")))
        if state is not None and method == "providers/disable":
            change_state(lambda state: state.update(provider=None))
        if method == "logout" and AUTH_FILE and os.path.exists(AUTH_FILE):
            os.remove(AUTH_FILE)
        send({"id": mid, "result": {}})
    elif method == "session/load" and os.environ.get("FAKE_ACP_HANG_LOAD"):
        pass  # FAKE_ACP_HANG_LOAD: a load that is never answered.
    elif method == "session/cancel" and waiting and not stubborn:
        reason = cancel_reason()
        if reason:
            end_prompt(waiting[0], waiting[1], reason)
            waiting = None
    elif mid is not None:
        send({"id": mid, "error": {"code": -32601, "message": method}})
