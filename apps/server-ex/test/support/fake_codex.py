# Fake `codex app-server` for tests: answers the handshake and plays a scripted turn.
# A turn whose text contains "wait" stays running until turn/interrupt; "approve" asks
# to run a command, "ask" asks a question (item/tool/requestUserInput; "ask: Q" asks Q), and "write NAME"
# creates the file NAME ("edit NAME" reports a change to it; "run command", "indent", "fill", "fail" and "say" are below;
# steering with "say ..." ends a waiting turn with that answer). "where are we" says which native thread
# the turn ran on and whether handed-off history or merged work came with the message; "exit before
# starting" makes the process exit on turn/start, and "refuse to start" refuses it. With FAKE_CODEX_LOG set, every request the MC sends
# is appended to that file as one JSON line, and every answer to our own requests as
# {"method": "response", "params": {"id": ..., "result": ...}}; while the file FAKE_CODEX_REJECT_STEER
# names exists, turn/steer is refused, and while FAKE_CODEX_HOLD_STEER's exists it waits. "stream ..." turns pace themselves by gate files
# in FAKE_CODEX_GATE (see stream_reply); "answer from gate" waits for the gate file
# "answer" and replies with its contents, or with no message when it is empty; a steer
# with "hold ..." writes "steer.held" and waits for the gate file "steer" before it answers.
import glob, json, os, re, signal, string, subprocess, sys, threading, time, uuid
sys.dont_write_bytecode = True  # its own modules leave no __pycache__ in the tree
import fake_codex_goals as goals  # thread/goal/*: Codex's own goal
import fake_codex_chatgpt  # the ChatGPT sign-in, while FAKE_CODEX_CHATGPT is set
import fake_codex_images  # images and partial answers, which it describes
import fake_codex_mcp_apps  # MCP Apps: tool calls that return a ui:// app, and the app's requests
import fake_codex_models  # the model catalog Codex refreshes, and its config/read
import fake_codex_config  # the config each thread runs with: launch overrides, then the thread's

# A "will-not-exit" file in the working directory has the process ignore SIGTERM and a
# closed stdin, as a wedged app-server does: only SIGKILL ends it.
WILL_NOT_EXIT = os.path.exists("will-not-exit")
if WILL_NOT_EXIT:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)

# An "mcp-server" file in the working directory has it start a stdio MCP server, as
# Codex does for a configured one: a child that runs until its stdin closes, its pid in
# "mcp-server.pid".
if os.path.exists("mcp-server"):
    import subprocess
    MCP_SERVER = subprocess.Popen(
        [sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE
    )
    with open("mcp-server.pid", "w") as f:
        f.write(str(MCP_SERVER.pid))

# With FAKE_CODEX_TRACE set, every message read is appended to it as a JSON line.
# FAKE_CODEX_MODELS is the JSON `data` model/list answers with.
TRACE = os.environ.get("FAKE_CODEX_TRACE")
# A steer's answer is an item of its own. Its id is unique across fake processes, as
# Codex's are: request ids start over with a new process, so they would name an
# earlier process's answer, and the MC would move that answer into this turn.
def steer_item_id():
    return f"msg-steer-{uuid.uuid4().hex}"

# Message ids are unique across fake processes too (a fork's own process numbers its turns
# from 1 again, and the same id would replace the message it inherited).
PROCESS_TOKEN = uuid.uuid4().hex[:8]

# A fork answers with the thread's turns unless asked not to (`excludeTurns`), as Codex
# does: FAKE_CODEX_HISTORY_BYTES is how much text that history holds.
def fork_history(params):
    size = int(os.environ.get("FAKE_CODEX_HISTORY_BYTES") or 0)
    if params.get("excludeTurns") or not size:
        return {}
    item = {"type": "agentMessage", "id": "history", "text": "x" * size}
    return {"turns": [{"id": "turn-history", "status": "completed", "items": [item]}]}

# A turn that reached its context limit ("fill the context") compacts it. Then, before it
# carries on, it asks the MC an unknown method, which the MC refuses in order: the refusal
# shows the MC has taken in the compaction, and the turn ends. Context injected into the turn
# meanwhile fills it again, and after three compactions the turn gives up, as Codex's loop did.
compacting = None

def compact():
    global compacting
    compacting["count"] += 1
    ctx, count = compacting["ctx"], compacting["count"]
    if count > 3:
        compacting = None
        error = {"message": "Codex compacted the context 3 times in one turn"}
        send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "failed", "error": error}}})
        return
    item = {"type": "contextCompaction", "id": f"compaction-{ctx['turnId']}-{count}"}
    send({"method": "item/started", "params": {**ctx, "item": item}})
    send({"method": "item/completed", "params": {**ctx, "item": item}})
    send({"id": f"compacted-{count}", "method": "fake/carryOn", "params": {}})

def trace(entry):
    if TRACE:
        with open(TRACE, "a") as f:
            f.write(json.dumps(entry) + "\n")

# The arguments the app-server was started with, first in the trace, with the network
# namespace it runs in (the agent sandbox gives it one of its own) and its proxy.
def netns():
    try:
        return os.readlink("/proc/self/ns/net")
    except OSError:
        return None

def boot_id():
    try:
        return open("/proc/sys/kernel/random/boot_id").read().strip()
    except OSError:
        return None

trace({"argv": sys.argv[1:], "home": os.environ.get("CODEX_HOME"), "netns": netns(),
       "boot_id": boot_id(), "proxy": os.environ.get("HTTPS_PROXY")})

send_lock = threading.Lock()
# The turns turn/interrupt stopped, which an "answer from gate" turn no longer answers.
interrupted_turns = set()

def send(msg):
    with send_lock:
        write(fake_codex_images.outgoing(msg))
    goals.sent(msg)

# A goal's turn the fake plays in fake_codex_goals.py is the running one a steer reaches.
def goal_wait(ctx):
    global waiting_ctx
    waiting_ctx = ctx

goals.setup(send, goal_wait)


def report_exit(server, ctx, command):
    code = server.wait()
    # A process a signal ended exits 128 + the signal in a shell.
    code = 128 - code if code < 0 else code
    send({"method": "item/completed", "params": {"threadId": ctx["threadId"], "item": {"type": "commandExecution", "id": "cmd-bg", "command": command, "processId": "4275", "status": "completed" if code == 0 else "failed", "aggregatedOutput": "listening on 5173\n", "exitCode": code}}})


def write(msg):
    # FAKE_CODEX_FRAMING plays the wire's shapes: "split" writes a message in two
    # flushes, "crlf" ends lines as Windows does, "blank" pads them with blank
    # lines, and "batch" flushes only when a turn or a reply ends, so several
    # messages arrive in one read.
    framing = os.environ.get("FAKE_CODEX_FRAMING")
    line = json.dumps(msg)
    if framing == "split":
        half = len(line) // 2
        sys.stdout.write(line[:half])
        sys.stdout.flush()
        time.sleep(0.05)
        sys.stdout.write(line[half:] + "\n")
        sys.stdout.flush()
    elif framing == "crlf":
        sys.stdout.write(line + "\r\n")
        sys.stdout.flush()
    elif framing == "blank":
        sys.stdout.write("\n" + line + "\n\n")
        sys.stdout.flush()
    elif framing == "batch":
        sys.stdout.write(line + "\n")
        if msg.get("method") == "turn/completed" or "result" in msg or "error" in msg:
            sys.stdout.flush()
    else:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()

# Waits until the test creates the file NAME in FAKE_CODEX_GATE: the test's cue that it
# saw what the reply so far wrote.
def gate(name):
    path = os.path.join(os.environ["FAKE_CODEX_GATE"], name)
    while not os.path.exists(path):
        time.sleep(0.01)

# Ends an "answer from gate" turn once the gate file "answer" exists ("answer from gate
# file NAME": the gate file NAME). It runs beside the read loop, so a stop reaches the
# turn while it waits, as it does a real one. A gate file holding "!fail" fails the turn.
def answer_from_gate(ctx, turn_id, name="answer"):
    path = os.path.join(os.environ["FAKE_CODEX_GATE"], name)
    while not os.path.exists(path):
        if turn_id in interrupted_turns:
            return
        time.sleep(0.01)
    answer = open(path).read()
    if answer == "!fail":
        send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "the turn failed"}}}})
        return
    if answer:
        send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-gate-{PROCESS_TOKEN}", "text": ""}}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-gate-{PROCESS_TOKEN}", "text": answer}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})

# "stream paragraphs" writes three paragraphs and a code block in pieces; "stream a reply"
# writes text while a command runs and the plan changes. Each waits at gates in between.
def stream_reply(ctx, text):
    if "stream paragraphs" in text:
        parts = ["One.\n\nTw", "o.\n\n```\ncode", "\n```\n\nThree."]
    else:
        parts = ["Working on it.\n\nStill ", "going.\n\nDone."]
    msg = {**ctx, "item": {"type": "agentMessage", "id": "msg-stream", "text": ""}}
    send({"method": "item/started", "params": msg})
    for i, part in enumerate(parts):
        if i:
            gate(f"go-{i}")
        send({"method": "item/agentMessage/delta", "params": {**ctx, "itemId": "msg-stream", "delta": part}})
        if i == 0 and "stream a reply" in text:
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-s", "command": "ls", "status": "inProgress"}}})
            send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": "cmd-s", "delta": "a.txt\n"}})
            send({"method": "turn/plan/updated", "params": {**ctx, "plan": [{"step": "List files", "status": "inProgress"}]}})
    if "stream a reply" in text:
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-s", "command": "ls", "status": "completed", "aggregatedOutput": "a.txt\n", "exitCode": 0}}})
    send({"method": "item/completed", "params": {**ctx, "item": {**msg["item"], "text": "".join(parts)}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})

def print_output(ctx, turn_id, size):
    item = {"type": "commandExecution", "id": "cmd-print", "command": "make", "status": "inProgress"}
    send({"method": "item/started", "params": {**ctx, "item": item}})
    sent = 0
    while sent < size:
        n = min(65536, size - sent)
        start = sent % 26
        chunk = (string.ascii_lowercase * 2524)[start:start + n]
        send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": "cmd-print", "delta": chunk}})
        sent += n
    gate("printed")
    send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": "cmd-print", "delta": "more\n"}})
    gate("more")
    send({"method": "item/completed", "params": {**ctx, "item": {**item, "status": "completed", "aggregatedOutput": "kept output\n", "exitCode": 0}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})

# "say A | B" answers with one assistant message per part and ends the turn.
def say(ctx, text):
    for i, part in enumerate(text[4:].split(" | ")):
        send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-say-{PROCESS_TOKEN}-{ctx['turnId']}-{i}", "text": ""}}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-say-{PROCESS_TOKEN}-{ctx['turnId']}-{i}", "text": part}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})


# With FAKE_SESSIONS set, the fake keeps rollout files the way Codex does, under
# $CODEX_HOME/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl: a session_meta line
# naming the thread's cwd, then per turn a turn_context with its cwd and the user's
# message. thread/resume and thread/fork (by threadId, or by the rollout's `path`) read
# them back, and a rollout written by a newer Codex than FAKE_CODEX_VERSION is refused.
SESSIONS = os.environ.get("CODEX_HOME") if os.environ.get("FAKE_SESSIONS") else None
VERSION = os.environ.get("FAKE_CODEX_VERSION", "0.130.0")
rollout = None

def version(text):
    return tuple(int(part) for part in text.split(".") if part.isdigit())

def rollout_find(tid):
    found = glob.glob(os.path.join(SESSIONS, "sessions", "*", "*", "*", f"rollout-*-{tid}.jsonl"))
    return found[0] if found else None

def rollout_read(path):
    with open(path) as f:
        records = [json.loads(line) for line in f if line.strip()]
    meta = records[0]["payload"] if records and records[0].get("type") == "session_meta" else {}
    if version(meta.get("cli_version", "0")) > version(VERSION):
        raise ValueError(f"rollout {path} was written by a newer Codex ({meta.get('cli_version')})")
    return records

def rollout_append(record):
    if rollout:
        with open(rollout, "a") as f:
            f.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()), **record}) + "\n")

def rollout_new(tid, cwd, records=(), forked_from=None):
    global rollout
    now = time.gmtime()
    folder = os.path.join(SESSIONS, "sessions", time.strftime("%Y", now), time.strftime("%m", now), time.strftime("%d", now))
    os.makedirs(folder, exist_ok=True)
    rollout = os.path.join(folder, f"rollout-{time.strftime('%Y-%m-%dT%H-%M-%S', now)}-{tid}.jsonl")
    meta = {"id": tid, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", now), "cwd": cwd, "originator": "fake", "cli_version": VERSION}
    if forked_from:
        meta["forked_from_id"] = forked_from
    rollout_append({"type": "session_meta", "payload": meta})
    for record in records:
        if record.get("type") != "session_meta":
            with open(rollout, "a") as f:
                f.write(json.dumps(record) + "\n")

def rollout_history():
    if not rollout:
        return []
    with open(rollout) as f:
        records = [json.loads(line) for line in f if line.strip()]
    return [r["payload"]["content"][0]["text"] for r in records
            if r.get("type") == "response_item" and r["payload"].get("role") == "user"]

fake_codex_images.setup(rollout_find=rollout_find if SESSIONS else None, rollout_append=rollout_append, gate=gate)

# With FAKE_CODEX_INSTANCE set, the fake is that provider instance's Codex: its thread and
# turn ids start with the instance, and it cannot resume another instance's thread, which
# lives in another home.
INSTANCE = os.environ.get("FAKE_CODEX_INSTANCE")
thread_id = f"{INSTANCE}-thread-1" if INSTANCE else "native-thread-1"
# The threads a "list your tools" turn has run on: a thread's first waits for servers.
mcp_listed = set()
# Current Codex keeps paginated history, which only rewinds with thread/revert.
paginated = os.environ.get("FAKE_CODEX_LEGACY") != "1"
# FAKE_CODEX_PAGE_SIZE=N keeps N turns per history page; thread/revert only reaches the latest page.
page_size = int(os.environ.get("FAKE_CODEX_PAGE_SIZE", "0"))
turns = 0
finishing = False  # "finishing": the turn ends as a steer for it arrives
closing = False  # "closing": the turn takes a steer, answers it and ends before it replies
for line in sys.stdin:
    msg = json.loads(line)
    trace({"in": msg})
    fake_codex_images.incoming(msg)
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    # Wire test hooks: "test/hang" is a request that is never answered,
    # "test/exit" leaves with code 1, and "test/garbage" writes a line that is
    # not a protocol message at all.
    if method == "test/hang":
        continue
    # A "hang-initialize" file in the working directory leaves initialize unanswered.
    if method == "initialize" and os.path.exists("hang-initialize"):
        continue
    if method == "test/exit":
        sys.exit(1)
    if method == "test/garbage":
        sys.stdout.write("this is not a protocol message\n")
        sys.stdout.flush()
        continue
    # "test/deaf" closes stdin and keeps stdout open, as an app-server that stopped
    # reading does: the MC's next write fails. Its answer comes once stdin is closed.
    if method == "test/deaf":
        os.close(0)
        if mid is not None:
            send({"id": mid, "result": {}})
        while True:
            time.sleep(1)
    # "test/mute" closes stdout and runs on; "test/mute-exit" closes it and exits with
    # code 3 a moment later, as a dying app-server does.
    if method in ("test/mute", "test/mute-exit"):
        os.close(1)
        if method == "test/mute-exit":
            time.sleep(0.05)
            os._exit(3)
        while True:
            time.sleep(1)
    # "test/huge" writes one notification just over 128 MiB, a mebibyte at a time.
    if method == "test/huge":
        try:
            sys.stdout.write('{"method":"test/huge","params":{"pad":"')
            chunk = "x" * (1 << 20)
            for _ in range(129):
                sys.stdout.write(chunk)
            sys.stdout.write('"}}\n')
            sys.stdout.flush()
        except BrokenPipeError:
            os._exit(0)
        continue
    if method == "test/flood":
        sys.stderr.write("x" * 300_000 + "\n")
        sys.stderr.flush()
        continue
    if os.environ.get("FAKE_CODEX_LOG") and method:
        with open(os.environ["FAKE_CODEX_LOG"], "a") as f:
            f.write(json.dumps({"method": method, "params": params}) + "\n")
    elif os.environ.get("FAKE_CODEX_LOG") and "result" in msg:
        with open(os.environ["FAKE_CODEX_LOG"], "a") as f:
            f.write(json.dumps({"method": "response", "params": {"id": mid, "result": msg["result"]}}) + "\n")
    if mid is None:
        continue
    # FAKE_CODEX_REQUEST_LOG collects the method of every request, one per line.
    if method and os.environ.get("FAKE_CODEX_REQUEST_LOG"):
        with open(os.environ["FAKE_CODEX_REQUEST_LOG"], "a") as f:
            f.write(method + "\n")
    # A reply to our question: say what was answered.
    if "result" in msg and mid == "input-1":
        ctx = pending_ctx
        text = "answered " + json.dumps(msg["result"]["answers"], sort_keys=True)
        send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-ask-{PROCESS_TOKEN}", "text": ""}}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-ask-{PROCESS_TOKEN}", "text": text}}})
        # "ask, then hold" keeps the turn running after the answer, as "wait" does.
        if globals().get("hold_after_answer"):
            waiting_ctx = ctx
            continue
        send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
        continue
    # A reply to our approval request: finish the command according to the decision.
    if "result" in msg and mid == "approval-1":
        decision = msg["result"]["decision"]
        ctx = pending_ctx
        status = "completed" if decision in ("accept", "acceptForSession") else "declined"
        if decision == "cancel":
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": "declined", "aggregatedOutput": "", "exitCode": None}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "interrupted"}}})
            continue
        if status == "completed":
            open("x", "w").write("approved\n")
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": status, "aggregatedOutput": "", "exitCode": 0}}})
        send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
        continue
    # The MC has taken in a compaction ("fill the context"): the turn carries on and ends.
    if not method and compacting and mid == f"compacted-{compacting['count']}":
        ctx, compacting = compacting["ctx"], None
        say(ctx, "say carried on after compacting")
        continue
    # An answer to a request a test delivered to the MC as if from Codex: while a turn
    # waits, say what was received (item "msg-received-<id>", text "received <json>").
    if not method:
        ctx = globals().get("waiting_ctx")
        if ctx:
            item = {"type": "agentMessage", "id": f"msg-received-{mid}", "text": ""}
            send({"method": "item/started", "params": {**ctx, "item": item}})
            text = "received " + json.dumps(msg.get("result"), sort_keys=True)
            send({"method": "item/completed", "params": {**ctx, "item": {**item, "text": text}}})
        continue
    if fake_codex_chatgpt.handle(method, params, mid, send) or fake_codex_mcp_apps.answer(method, params, mid, send) or fake_codex_models.handle(method, mid, params, send):
        continue
    if method == "initialize":
        # FAKE_CODEX_PROBE_ERROR is answered as the initialize call's error, and
        # FAKE_CODEX_PROBE_HANG leaves it unanswered: a status check's two failures.
        if os.environ.get("FAKE_CODEX_PROBE_HANG"):
            continue
        if os.environ.get("FAKE_CODEX_PROBE_ERROR"):
            send({"id": mid, "error": {"code": -32000, "message": os.environ["FAKE_CODEX_PROBE_ERROR"]}})
            continue
        send({"id": mid, "result": {"userAgent": "fake", "platformOs": "test"}})
    elif method == "model/list":
        # FAKE_CODEX_MODELS_HANG never answers; FAKE_CODEX_MODELS replaces the catalogue.
        if os.environ.get("FAKE_CODEX_MODELS_HANG"):
            continue
        send({"id": mid, "result": {"data": json.loads(os.environ.get("FAKE_CODEX_MODELS") or "null") or [
            {"id": "gpt-6-luna", "model": "gpt-6-luna", "displayName": "GPT-6 Luna", "isDefault": True},
            {"id": "gpt-5.5", "model": "gpt-5.5", "displayName": "GPT-5.5", "isDefault": False}]}})
    elif method == "skills/list":
        # FAKE_CODEX_SKILLS_HANG never answers; FAKE_CODEX_SKILLS is the JSON skill list.
        if os.environ.get("FAKE_CODEX_SKILLS_HANG"):
            continue
        skills = json.loads(os.environ.get("FAKE_CODEX_SKILLS") or "null") or [
            {"name": "tidy", "path": "/skills/tidy/SKILL.md", "enabled": True, "description": "Tidy up"}]
        send({"id": mid, "result": {"data": [{"cwd": cwds, "skills": skills} for cwds in params.get("cwds", [])]}})
    elif method == "feedback/upload":
        send({"id": mid, "result": {"threadId": f"feedback-for-{params['threadId']}"}})
    elif method == "thread/resume" and os.environ.get("FAKE_CODEX_RESUME_ERROR"):
        send({"id": mid, "error": {"code": -32600, "message": os.environ["FAKE_CODEX_RESUME_ERROR"]}})
    # While the file FAKE_CODEX_ARCHIVED_FILE names exists, the native thread is
    # archived: resuming or forking it fails until thread/unarchive removes the file.
    elif method in ("thread/resume", "thread/fork") and os.environ.get("FAKE_CODEX_ARCHIVED_FILE") and os.path.exists(os.environ["FAKE_CODEX_ARCHIVED_FILE"]):
        send({"id": mid, "error": {"code": -32600, "message": f"thread {params.get('threadId')} is archived"}})
    elif method == "thread/archive":
        send({"id": mid, "result": {}})
    elif method == "thread/unarchive":
        flag = os.environ.get("FAKE_CODEX_ARCHIVED_FILE")
        if flag and os.path.exists(flag):
            os.remove(flag)
        send({"id": mid, "result": {"thread": {"id": params.get("threadId") or thread_id}}})
    elif method in ("thread/start", "thread/resume"):
        # FAKE_CODEX_HOLD_OPEN names a file: while it exists, opening a thread is not
        # answered, as an app-server slow to open one.
        hold = os.environ.get("FAKE_CODEX_HOLD_OPEN")
        while hold and os.path.exists(hold):
            time.sleep(0.02)
        # Resuming a thread Codex unloaded ("thread-unloaded") loads it again.
        if method == "thread/resume" and os.path.exists("thread-unloaded"):
            os.remove("thread-unloaded")
        # FAKE_CODEX_SESSION_LOG collects each thread/start and thread/resume's params.
        if os.environ.get("FAKE_CODEX_SESSION_LOG"):
            with open(os.environ["FAKE_CODEX_SESSION_LOG"], "a") as f:
                f.write(json.dumps({"method": method, "params": params}) + "\n")
        if SESSIONS and method == "thread/start":
            thread_id = str(uuid.uuid4())
            rollout_new(thread_id, params.get("cwd"))
        elif SESSIONS:
            path = rollout_find(params["threadId"])
            try:
                if not path:
                    raise ValueError(f"no rollout found for thread id {params['threadId']}")
                rollout_read(path)
            except ValueError as error:
                send({"id": mid, "error": {"code": -32600, "message": str(error)}})
                continue
            thread_id, rollout = params["threadId"], path
        elif INSTANCE and method == "thread/resume":
            if not params["threadId"].startswith(f"{INSTANCE}-"):
                send({"id": mid, "error": {"code": -32600, "message": f"no rollout found for thread id {params['threadId']}"}})
                continue
            thread_id = params["threadId"]
        # FAKE_CODEX_THREAD_MODEL: the model the opened thread says it runs on.
        opened = {"model": os.environ["FAKE_CODEX_THREAD_MODEL"]} if os.environ.get("FAKE_CODEX_THREAD_MODEL") else {}
        fake_codex_config.open_thread(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id}, **opened}})
        # FAKE_CODEX_MCP_FAILED="NAME: ERROR": the thread's MCP server NAME fails to
        # start with ERROR, reported as Codex reports its MCP servers' startup.
        if os.environ.get("FAKE_CODEX_MCP_FAILED"):
            name, _, error = os.environ["FAKE_CODEX_MCP_FAILED"].partition(": ")
            send({"method": "mcpServer/startupStatus/updated",
                  "params": {"name": name, "status": "starting", "error": None}})
            send({"method": "mcpServer/startupStatus/updated",
                  "params": {"name": name, "status": "failed", "error": error}})
    elif method == "turn/start":
        # FAKE_CODEX_INPUT_LOG collects every turn's input, one JSON line each.
        if os.environ.get("FAKE_CODEX_INPUT_LOG"):
            with open(os.environ["FAKE_CODEX_INPUT_LOG"], "a") as f:
                f.write(json.dumps(params["input"]) + "\n")
        turns += 1
        # FAKE_CODEX_REPEAT_TURN_ID answers every turn/start with the first turn's id.
        turn_id = f"{INSTANCE or 'native'}-turn-{1 if os.environ.get('FAKE_CODEX_REPEAT_TURN_ID') else turns}"
        # A retried turn (an overloaded turn's, say) continues the conversation with no input.
        prompt = params["input"][0]["text"] if params["input"] else ""
        # The script plays from the user's message, not from the context the MC hands
        # off ahead of it (`<conversation_history>`, `<imported_history>`, ...).
        text = re.sub(r"\A(?:<(\w+)>\n.*?\n</\1>\n\n)+", "", prompt, flags=re.S)
        # A delegated subagent's task follows the MC's worker preamble.
        text = re.sub(r"\AYou are a HAL-C2 worker delegated by .*?\nTask:\n", "", text, flags=re.S)
        rollout_append({"type": "turn_context", "payload": {"cwd": params.get("cwd"), "model": params.get("model")}})
        # As Codex does, the turn works in the cwd it names: a thread handed off to a
        # worktree mid-session continues there.
        if params.get("cwd") and os.path.isdir(params["cwd"]):
            os.chdir(params["cwd"])
        rollout_append({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": prompt}]}})
        # FAKE_CODEX_OUTPUT_TOKENS has the turn's request use that many output tokens,
        # written as Codex's token_count, which Usage reads.
        if os.environ.get("FAKE_CODEX_OUTPUT_TOKENS"):
            usage = {"input_tokens": 10, "cached_input_tokens": 0, "output_tokens": int(os.environ["FAKE_CODEX_OUTPUT_TOKENS"])}
            rollout_append({"type": "event_msg", "payload": {"type": "token_count", "info": {"last_token_usage": usage}}})
        if "exit before starting" in text:
            sys.exit(1)
        if "refuse to start" in text:
            send({"id": mid, "error": {"code": -32600, "message": "turn refused"}})
            continue
        # While the file FAKE_CODEX_REFUSE_START names exists, turn/start is refused with its text.
        refusal = os.environ.get("FAKE_CODEX_REFUSE_START", "/nonexistent")
        if os.path.exists(refusal):
            send({"id": mid, "error": {"code": -32600, "message": open(refusal).read()}})
            continue
        # With FAKE_CODEX_HOLD_TURN_START set, the turn is not started (and its
        # result not sent) until the test creates the gate file "turn-start".
        if os.environ.get("FAKE_CODEX_HOLD_TURN_START"):
            gate("turn-start")
        send({"id": mid, "result": {"turn": {"id": turn_id, "status": "inProgress"}}})
        ctx = {"threadId": thread_id, "turnId": turn_id}
        send({"method": "turn/started", "params": {**ctx, "turn": {"id": turn_id, "status": "inProgress"}}})
        # While the file FAKE_CODEX_OVERLOADED names exists, every turn ends failed as
        # Codex's turn does when its servers are overloaded.
        if os.path.exists(os.environ.get("FAKE_CODEX_OVERLOADED", "/nonexistent")):
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "Our servers are currently overloaded. Please try again later.", "codexErrorInfo": "serverOverloaded"}}}})
            continue
        # 'Your report lacks "a", "b". ...', a flow's agent node sending a report back,
        # answers the report again with each field it lacks filled in.
        if text.startswith("Your report lacks "):
            lacking = re.findall(r'"([^"]+)"', text.split(". ", 1)[0])
            say(ctx, "say " + json.dumps({field: f"the {field}" for field in lacking}))
            continue
        if goals.turn(ctx, text) or fake_codex_images.turn(ctx, text, send) or fake_codex_mcp_apps.play(text, ctx, turn_id, send):
            continue
        # "show the environment" runs `env` in the agent's shell: it prints the variables
        # the thread's config sets for commands (`shell_environment_policy.set`).
        if "show the environment" in text:
            shown = fake_codex_config.env(params["threadId"])
            output = "".join(f"{key}={value}\n" for key, value in sorted(shown.items()))
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": f"cmd-env-{turns}", "command": "env", "status": "completed", "aggregatedOutput": output, "exitCode": 0}}})
            say(ctx, "say ran env")
            continue
        # 'call TOOL {json}' has the model call the MCP tool TOOL, from whichever server
        # the thread has it on. A direct call is one mcpToolCall item; through Code Mode
        # the model writes a script that starts the call and polls it until it ends.
        if text.startswith("call "):
            tool, _, raw = text[len("call "):].partition(" ")
            found = [(name, server) for name, server in fake_codex_config.servers(params["threadId"]).items() if tool in server["tools"]]
            if not found:
                say(ctx, f"say there is no tool {tool}")
                continue
            server, shown = found[0]
            if not shown["direct"]:
                for poll in range(3):
                    send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": f"cmd-code-mode-{turns}-{poll}", "command": f"code_mode: poll {server}.{tool}", "status": "completed", "aggregatedOutput": "still running\n", "exitCode": 0}}})
            item = {"type": "mcpToolCall", "id": f"mcp-{tool}-{turns}", "server": server, "tool": tool, "arguments": json.loads(raw or "{}"), "status": "inProgress"}
            send({"method": "item/started", "params": {**ctx, "item": item}})
            send({"method": "item/completed", "params": {**ctx, "item": {**item, "status": "completed", "result": {"structuredContent": {"result": f"{tool} finished"}}}}})
            say(ctx, f"say {tool} finished")
            continue
        # "list your tools" says which MCP servers the turn has and how the model calls
        # each one's tools (fake_codex_config.describe). A new thread's first turn waits
        # up to `mcp_optional_startup_grace_ms` for servers still starting: those
        # FAKE_CODEX_MCP_STARTUP_MS names take that long ({"name": ms}). Those slower
        # than the wait join the thread's later turns. While the file
        # FAKE_CODEX_MCP_HOLD_FILE names exists, the wait has not ended yet.
        if "list your tools" in text:
            config = fake_codex_config.config(params["threadId"])
            grace = int(config.get("mcp_optional_startup_grace_ms") or 0)
            startup = json.loads(os.environ.get("FAKE_CODEX_MCP_STARTUP_MS") or "{}")
            first = params["threadId"] not in mcp_listed
            mcp_listed.add(params["threadId"])
            servers = fake_codex_config.servers(params["threadId"])
            starting = {name: ms for name, ms in startup.items() if first and name in servers}
            waited = min(max(starting.values(), default=0), grace)
            if waited and os.path.exists(os.environ.get("FAKE_CODEX_MCP_HOLD_FILE", "/nonexistent")):
                waiting_ctx = ctx
                finishing = closing = False
                continue
            for name, ms in starting.items():
                if ms > grace:
                    servers.pop(name)
            lines = [f"{name}: {', '.join(server['tools'])}"
                     + "".join(f" (not in {place})" for place in fake_codex_config.omitted(params["threadId"], name))
                     for name, server in sorted(servers.items())]
            say(ctx, "say " + " | ".join([f"waited {waited} ms for MCP servers"] + lines))
            continue
        if "stream paragraphs" in text or "stream a reply" in text:
            stream_reply(ctx, text)
            continue
        # "print output N" runs a command that prints N bytes (the letters a-z over and over,
        # 64 KiB at a time), waits at the gate "printed", prints "more\n", waits at "more",
        # and ends with the short output Codex reports for it.
        if text.startswith("print output "):
            print_output(ctx, turn_id, int(text.split()[2]))
            continue
        # "say the sign-in after gate NAME" waits for the gate file NAME, then says the
        # ChatGPT account and access token it runs on (see fake_codex_chatgpt.held).
        signin = re.search(r"say the sign-in after gate (\S+)", text)
        if signin:
            def say_signin(ctx=ctx, name=signin.group(1)):
                gate(name)
                email, token = fake_codex_chatgpt.held(os.environ["FAKE_CODEX_GATE"])
                say(ctx, f"say signed in as {email} with {token}")
            threading.Thread(target=say_signin, daemon=True).start()
            continue
        if "answer from gate" in text:
            named = re.search(r"answer from gate file (\S+)", text)
            threading.Thread(target=answer_from_gate, args=(ctx, turn_id, named.group(1) if named else "answer"), daemon=True).start()
            # A steer reaches it as it does a waiting turn.
            waiting_ctx = ctx
            continue
        # "in the background" starts a dev server in a unified exec terminal and ends the
        # turn with it running (or, with "wait", keeps the turn open); Codex reports it
        # later, when it exits. thread/backgroundTerminals/terminate stops it.
        # "in the background: COMMAND" names the command it starts.
        if "in the background" in text:
            command = text.split("in the background: ", 1)[1] if "in the background: " in text else "npm run dev"
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-bg", "command": command, "processId": "4275", "source": "unifiedExecStartup", "status": "inProgress"}}})
            send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": "cmd-bg", "delta": "listening on 5173\n"}})
            # "a real server in the background" runs it as a process, with the variables
            # the thread's config sets and CODEX_TOOL_CALL_ID, as Codex does; its end is
            # reported as Codex reports one, exit code and all.
            if "a real server in the background" in text:
                env = {**os.environ, **fake_codex_config.env(params["threadId"]), "CODEX_TOOL_CALL_ID": "cmd-bg"}
                server = subprocess.Popen(["sleep", "60.5"], env=env)
                threading.Thread(target=report_exit, args=(server, ctx, command), daemon=True).start()
            if "wait" not in text:
                send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-bg-{PROCESS_TOKEN}", "text": ""}}})
                send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-bg-{PROCESS_TOKEN}", "text": "The dev server is running."}}})
                send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
                continue
        # "say and wait TEXT" writes partial.txt, answers TEXT, then stays running
        # like "wait", so a test can stop a turn that already said something.
        if text.startswith("say and wait "):
            open("partial.txt", "w").write("partial\n")
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-partial-{turn_id}", "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-partial-{turn_id}", "text": text[len("say and wait "):]}}})
            waiting_ctx = ctx
            continue
        # While the file FAKE_CODEX_HOLD_TURN_FILE names exists, every turn waits as "wait" does.
        held_turn = os.path.exists(os.environ.get("FAKE_CODEX_HOLD_TURN_FILE", "/nonexistent"))
        if "wait" in text or "finishing" in text or "closing" in text or held_turn:
            # FAKE_CODEX_STDERR_FLOOD writes far more than a pipe buffer holds.
            if os.environ.get("FAKE_CODEX_STDERR_FLOOD"):
                sys.stderr.write("x" * 300_000 + "\n")
                sys.stderr.flush()
            waiting_ctx = ctx
            finishing = "finishing" in text
            closing = "closing" in text
            continue
        if text.startswith("say "):
            say(ctx, text)
            continue
        # "fill the context" has the turn reach its context limit and Codex compact it, then
        # carry on (`compact()`).
        if "fill the context" in text:
            compacting = {"ctx": ctx, "count": 0}
            compact()
            continue
        # "compact the context" has Codex compact the thread's context during the turn,
        # as it does on its own when the context fills up.
        if "compact the context" in text:
            item = {"type": "contextCompaction", "id": f"compaction-{turn_id}"}
            send({"method": "item/started", "params": {**ctx, "item": item}})
            send({"method": "item/completed", "params": {**ctx, "item": item}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        if "where are we" in text:
            where = f"on {thread_id} history {'<conversation_history>' in prompt} merged {'<merged_work>' in prompt}"
            if SESSIONS:
                where += " earlier [" + " | ".join(rollout_history()[:-1]) + "]"
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-where-{PROCESS_TOKEN}", "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-where-{PROCESS_TOKEN}", "text": where}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        if text.startswith("repeat"):
            # Unique per turn, as Codex's item ids are.
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-repeat-{PROCESS_TOKEN}-{turns}", "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-repeat-{PROCESS_TOKEN}-{turns}", "text": text}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # 'run command {"command": ..., "output": ...}' reports that command and what it
        # printed (a commandExecution item) before the usual answer.
        if text.startswith("run command "):
            run = json.loads(text[len("run command "):])
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": f"cmd-run-{turns}", "command": run["command"], "status": "completed", "aggregatedOutput": run["output"], "exitCode": 0}}})
        if text.startswith("write "):
            name = text.split()[1]
            os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
            open(name, "w").write(text + "\n")
        # "... report usage N" reports N tokens in the context, as Codex does on the thread.
        reported = re.search(r"report usage (\d+)", text)
        if reported:
            send({"method": "thread/tokenUsage/updated", "params": {**ctx, "tokenUsage": {"last": {"totalTokens": int(reported.group(1)), "inputTokens": int(reported.group(1))}, "modelContextWindow": 200000}}})
        # "edit NAME" reports a change to NAME (a fileChange item) before the usual answer.
        if text.startswith("edit "):
            name = text.split()[1]
            change = {"path": name, "kind": {"type": "update"}, "diff": "@@ -1 +1 @@\n-old\n+new\n"}
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "fileChange", "id": "file-1", "status": "completed", "changes": [change]}}})
        # "edit-around NAME" starts a change to NAME, runs a command, then ends the change.
        if text.startswith("edit-around "):
            name = text.split()[1]
            change = {"path": name, "kind": {"type": "update"}, "diff": "@@ -1 +1 @@\n-old\n+new\n"}
            send({"method": "item/started", "params": {**ctx, "item": {"type": "fileChange", "id": "file-2", "status": "inProgress", "changes": [change]}}})
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-2", "command": "true", "status": "inProgress"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-2", "command": "true", "status": "completed", "aggregatedOutput": "", "exitCode": 0}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "fileChange", "id": "file-2", "status": "completed", "changes": [change]}}})
        # "indent NAME" re-indents every line of NAME; "fill NAME" writes 11 MB to it.
        if text.startswith("indent "):
            name = text.split()[1]
            lines = open(name).read().splitlines(True)
            open(name, "w").write("".join("  " + line for line in lines))
        if text.startswith("fill "):
            open(text.split()[1], "w").write(("x" * 99 + "\n") * 110_000)
        # Checkpoint file-list shapes: renames, binaries, empty files, names the
        # plain "write NAME" split cannot carry, and several files in one turn.
        if text.startswith("rename "):
            _, old, new = text.split()
            os.makedirs(os.path.dirname(new) or ".", exist_ok=True)
            os.rename(old, new)
        if text.startswith("write-image "):
            open(text.split()[1], "wb").write(b"\x89PNG\r\n\x1a\n" + b"\x00" * 32)
        if text.startswith("write-empty "):
            open(text.split()[1], "w").close()
        if text.startswith("write-named "):
            open(text[len("write-named "):], "w").write("edited content\n")
        if text.startswith("write-all "):
            for name in text.split()[1:]:
                open(name, "w").write(text + "\n")
        # 'put NAME "text"' writes exactly the JSON string given to NAME; "remove NAME" deletes it.
        if text.startswith("put "):
            _, name, contents = text.split(" ", 2)
            os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
            open(name, "w", newline="").write(json.loads(contents))
        if text.startswith("remove "):
            os.remove(text.split()[1])
        # "fail" ends the turn as failed, as does "write NAME then fail" once NAME is written.
        if text.startswith("fail") or text.endswith(" then fail"):
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "the turn failed"}}}})
            continue
        if "look" in text:
            kinds = [item["type"] for item in params["input"]]
            saved = "is saved at" in text
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-look-{PROCESS_TOKEN}", "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-look-{PROCESS_TOKEN}", "text": f"input {','.join(kinds)} saved {saved}"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "spawn a subagent": the spawnAgent tool starts a thread of its own, which
        # answers under its thread id and ends its turn before the tool call completes.
        if "spawn a subagent" in text:
            child = {"threadId": "native-child-1", "turnId": "native-child-turn-1"}
            call = {"type": "collabAgentToolCall", "id": "collab-1", "tool": "spawnAgent", "prompt": "List the modules in lib",
                    "senderThreadId": thread_id, "receiverThreadIds": [child["threadId"]]}
            send({"method": "item/started", "params": {**ctx, "item": {**call, "status": "inProgress", "agentsStates": {}}}})
            send({"method": "item/started", "params": {**child, "item": {"type": "agentMessage", "id": "child-msg", "text": ""}}})
            send({"method": "item/agentMessage/delta", "params": {**child, "itemId": "child-msg", "delta": "lib has three modules"}})
            if "that views an image" in text:
                send({"method": "item/completed", "params": {**child, "item": {"type": "imageView", "id": "child-image", "path": "/r/shot.png"}}})
            # "... that sets a goal": once the gate file "goal" exists, the subagent sets its goal.
            if "that sets a goal" in text:
                gate("goal")
                send({"method": "thread/goal/updated", "params": {**child, "goal": {"threadId": child["threadId"], "objective": "List them", "status": "active"}}})
            send({"method": "item/completed", "params": {**child, "item": {"type": "agentMessage", "id": "child-msg", "text": "lib has three modules"}}})
            send({"method": "turn/completed", "params": {**child, "turn": {"id": child["turnId"], "status": "completed"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {**call, "status": "completed",
                  "agentsStates": {child["threadId"]: {"status": "completed", "message": "lib has three modules"}}}}})
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-sub-{PROCESS_TOKEN}", "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-sub-{PROCESS_TOKEN}", "text": "The subagent found three modules."}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "late collab": a wait call of an earlier turn ends while this one runs.
        if "late collab" in text:
            call = {"type": "collabAgentToolCall", "id": "collab-late", "tool": "wait", "senderThreadId": thread_id, "receiverThreadIds": [], "agentsStates": {}}
            send({"method": "item/completed", "params": {**ctx, "turnId": "turn-earlier", "item": {**call, "status": "completed"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "make a failing image": the image Codex was making fails.
        if "make a failing image" in text:
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "imageGeneration", "id": "gen-f", "status": "failed", "inputImages": []}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "run a collab call that fails": Codex's wait on its agents fails.
        if "run a collab call that fails" in text:
            call = {"type": "collabAgentToolCall", "id": "collab-f", "tool": "wait", "senderThreadId": thread_id, "receiverThreadIds": [], "agentsStates": {}}
            send({"method": "item/started", "params": {**ctx, "item": {**call, "status": "inProgress"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {**call, "status": "failed"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "use own tools": Codex views an image, makes one, and waits on its agents, none
        # of which the turn shows.
        if "use own tools" in text:
            send({"method": "item/started", "params": {**ctx, "item": {"type": "imageView", "id": "image-1", "path": "/r/shot.png"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "imageView", "id": "image-1", "path": "/r/shot.png"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "imageGeneration", "id": "gen-1", "status": "completed", "inputImages": []}}})
            call = {"type": "collabAgentToolCall", "id": "collab-w", "tool": "wait", "senderThreadId": thread_id, "receiverThreadIds": [], "agentsStates": {}}
            send({"method": "item/started", "params": {**ctx, "item": {**call, "status": "inProgress"}}})
            send({"method": "item/completed", "params": {**ctx, "item": {**call, "status": "completed"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        if "plan" in text:
            mode = (params.get("collaborationMode") or {}).get("mode")
            if mode == "plan":
                send({"method": "turn/plan/updated", "params": {**ctx, "explanation": "Two steps", "plan": [
                    {"step": "Read the code", "status": "completed"}, {"step": "Write the plan", "status": "inProgress"}]}})
                send({"method": "item/started", "params": {**ctx, "item": {"type": "plan", "id": "plan-1", "text": ""}}})
                for delta in ["# Plan\n", "- do it"]:
                    send({"method": "item/plan/delta", "params": {**ctx, "itemId": "plan-1", "delta": delta}})
                send({"method": "item/completed", "params": {**ctx, "item": {"type": "plan", "id": "plan-1", "text": "# Plan\n- do it"}}})
            else:
                send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-mode-{PROCESS_TOKEN}", "text": ""}}})
                send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-mode-{PROCESS_TOKEN}", "text": f"mode {mode}"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "ask and approve" asks a question and for an approval in one turn.
        if "ask and approve" in text:
            pending_ctx = ctx
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": "ask-1", "questions": [
                {"id": "color", "header": "Color", "question": "Which color?", "options": [{"label": "Red", "description": "Warm"}]}]}})
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": "inProgress"}}})
            send({"id": "approval-1", "method": "item/commandExecution/requestApproval", "params": {**ctx, "itemId": "cmd-1", "command": "touch x"}})
            continue
        # "ask nothing" asks with no question to answer, which no client shows.
        if "ask nothing" in text:
            pending_ctx = ctx
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": "ask-1", "questions": []}})
            continue
        if "ask" in text:
            pending_ctx = ctx
            hold_after_answer = "then hold" in text
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": "ask-1", "questions": [
                {"id": "color", "header": "Color", "question": text.split("ask: ", 1)[1] if "ask: " in text else "Which color?", "options": [{"label": "Red", "description": "Warm"}]}]}})
            continue
        # "capped" stops the turn on a rate limit Codex names no reset for.
        if "capped" in text:
            send({"method": "error", "params": {**ctx, "willRetry": False, "error": {"message": "Rate limited.", "codexErrorInfo": "rateLimitExceeded"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "Rate limited."}}}})
            continue
        if "rate limit" in text:
            send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": 77, "windowDurationMins": 300}}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        # "usage limit" stops the turn on a used-up weekly window resetting in 5d 5h;
        # FAKE_CODEX_REACHED is the snapshot's rateLimitReachedType.
        if "usage limit" in text:
            import time
            snapshot = {"limitId": "codex", "planType": "pro", "primary": {"usedPercent": 40, "windowDurationMins": 300, "resetsAt": int(time.time()) + 3600},
                        "secondary": {"usedPercent": 100, "windowDurationMins": 10080, "resetsAt": int(time.time()) + 5 * 86400 + 5 * 3600 - 30}}
            if os.environ.get("FAKE_CODEX_REACHED"):
                snapshot["rateLimitReachedType"] = os.environ["FAKE_CODEX_REACHED"]
            send({"method": "account/rateLimits/updated", "params": {"rateLimits": snapshot}})
            send({"method": "error", "params": {**ctx, "willRetry": False, "error": {"message": "You've hit your usage limit.", "codexErrorInfo": "usageLimitExceeded"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "You've hit your usage limit."}}}})
            continue
        # "approve file" asks to change a file, "approve permissions" to widen the sandbox.
        if "approve file" in text:
            pending_ctx = ctx
            send({"method": "item/started", "params": {**ctx, "item": {"type": "fileChange", "id": "cmd-1", "changes": [{"path": "x", "kind": {"type": "add"}, "diff": "approved"}], "status": "inProgress"}}})
            send({"id": "approval-1", "method": "item/fileChange/requestApproval", "params": {**ctx, "itemId": "cmd-1", "reason": "write x"}})
            continue
        if "approve permissions" in text:
            pending_ctx = ctx
            send({"id": "approval-1", "method": "item/permissions/requestApproval", "params": {**ctx, "itemId": "perm-1", "reason": "network access", "permissions": {"network": True}}})
            continue
        # In auto, Codex's own reviewer approves the command instead of asking the client.
        if "approve" in text and params.get("approvalsReviewer") == "auto_review":
            review = {**ctx, "reviewId": "review-1", "targetItemId": "cmd-1", "action": {"type": "command", "command": "touch x"}, "startedAtMs": 0}
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": "inProgress"}}})
            send({"method": "item/autoApprovalReview/started", "params": {**review, "review": {"status": "inProgress"}}})
            send({"method": "item/autoApprovalReview/completed", "params": {**review, "review": {"status": "approved"}, "decisionSource": "agent", "completedAtMs": 0}})
            open("x", "w").write("approved\n")
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": "completed", "aggregatedOutput": "", "exitCode": 0}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        if "approve" in text:
            pending_ctx = ctx
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "touch x", "status": "inProgress"}}})
            send({"id": "approval-1", "method": "item/commandExecution/requestApproval", "params": {**ctx, "itemId": "cmd-1", "command": "touch x"}})
            continue
        send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "ls", "status": "inProgress"}}})
        send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": "cmd-1", "delta": "a.txt\n"}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-1", "command": "ls", "status": "completed", "aggregatedOutput": "a.txt\n", "exitCode": 0}}})
        send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-1-{PROCESS_TOKEN}", "text": ""}}})
        for delta in ["Hel", "lo ", "from ", "codex"]:
            send({"method": "item/agentMessage/delta", "params": {**ctx, "itemId": f"msg-1-{PROCESS_TOKEN}", "delta": delta}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-1-{PROCESS_TOKEN}", "text": "Hello from codex"}}})
        send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
    elif method == "turn/steer":
        ctx = waiting_ctx
        # While the file FAKE_CODEX_HOLD_STEER names exists, a steer waits.
        # Bounded, so a gate a failed test never removes fails the suite
        # instead of hanging it.
        hold_deadline = time.time() + 120
        while os.path.exists(os.environ.get("FAKE_CODEX_HOLD_STEER", "/nonexistent")):
            if time.time() > hold_deadline:
                sys.exit("fake Codex: steer held past 120s (stuck hold-steer gate)")
            time.sleep(0.01)
        if finishing:
            # The turn ended before the steer got there.
            finishing = False
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
            send({"id": mid, "error": {"code": -32600, "message": "no active turn to steer"}})
            continue
        if params["expectedTurnId"] != ctx["turnId"] or os.path.exists(os.environ.get("FAKE_CODEX_REJECT_STEER", "/nonexistent")):
            send({"id": mid, "error": {"code": -32600, "message": "turn moved on"}})
            continue
        if params["input"][0]["text"].startswith("hold "):
            # The test lets the steer's answer go with the gate file "steer";
            # "steer.held" is its receipt that the steer got here.
            open(os.path.join(os.environ["FAKE_CODEX_GATE"], "steer.held"), "w").close()
            gate("steer")
        if closing:
            # The turn took the steer and ended before its answer got back.
            closing = False
            text = "steered: " + params["input"][0]["text"]
            item_id = steer_item_id()
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": text}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
            send({"id": mid, "result": {"turnId": ctx["turnId"]}})
            continue
        send({"id": mid, "result": {"turnId": ctx["turnId"]}})
        if params["input"][0]["text"].startswith("say "):
            say(ctx, params["input"][0]["text"])
            continue
        text = "steered: " + params["input"][0]["text"]
        images = sum(1 for i in params["input"] if i["type"] == "image")
        if images:
            text += f" (+{images} image)"
        # A running turn passes on a new quota reading, as Codex does alongside token usage.
        if "rate limit" in text:
            send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": 77, "windowDurationMins": 300}}}})
        item_id = steer_item_id()
        send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": ""}}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": text}}})
        # While FAKE_CODEX_KEEP_TURN's file exists, the turn keeps working after a steer.
        if not os.path.exists(os.environ.get("FAKE_CODEX_KEEP_TURN", "/nonexistent")):
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
    elif method == "thread/fork" and SESSIONS:
        # A fork by `path` reads that rollout; the new thread works in the given cwd.
        path = params.get("path") or rollout_find(params["threadId"])
        try:
            if not path or not os.path.exists(path):
                raise ValueError(f"no rollout found for thread id {params.get('threadId')}")
            records = rollout_read(path)
        except ValueError as error:
            send({"id": mid, "error": {"code": -32600, "message": str(error)}})
            continue
        source = records[0]["payload"]["id"]
        thread_id = str(uuid.uuid4())
        rollout_new(thread_id, params.get("cwd") or records[0]["payload"].get("cwd"), records, source)
        fake_codex_config.open_thread(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id, **fork_history(params)}}})
    elif method == "thread/fork":
        thread_id = f"forked-{params['threadId']}-at-{params.get('lastTurnId')}"
        fake_codex_config.open_thread(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id, **fork_history(params)}}})
    elif method == "thread/revert" and os.environ.get("FAKE_CODEX_NO_REVERT"):
        # FAKE_CODEX_NO_REVERT: an app-server without thread/revert. It cannot
        # deserialize the method into its request type, so it answers -32600
        # naming it an unknown variant rather than -32601.
        send({"id": mid, "error": {"code": -32600, "message": "Invalid request: unknown variant `thread/revert`, expected one of `thread/rollback`, `turn/start`"}})
    elif method == "thread/revert" and not paginated and os.environ.get("FAKE_CODEX_NO_ROLLBACK"):
        # Codex 0.156 dropped thread/rollback, and thread/revert refuses a
        # thread whose history predates paginated history (before 0.151).
        send({"id": mid, "error": {"code": -32600, "message": "thread/revert is not supported for threads with legacy history"}})
    elif method == "thread/rollback" and os.environ.get("FAKE_CODEX_NO_ROLLBACK"):
        send({"id": mid, "error": {"code": -32601, "message": method}})
    elif method == "thread/revert" and paginated and page_size and int(params["beforeTurnId"].rsplit("-", 1)[1]) <= turns - page_size:
        send({"id": mid, "error": {"code": -32600, "message": f"{params['beforeTurnId']} is not on the latest history page"}})
    elif method == "thread/revert" and paginated:
        thread_id = f"native-thread-1-before-{params['beforeTurnId']}"
        fake_codex_config.carry(params["threadId"], thread_id)
        send({"id": mid, "result": {"thread": {"id": thread_id, "turns": []}}})
    elif method == "thread/rollback" and paginated:
        send({"id": mid, "error": {"code": -32600, "message": "paginated threads do not support thread/rollback"}})
    elif method == "thread/rollback":
        # The returned id says how many turns were dropped.
        thread_id = f"native-thread-1-dropped-{params['numTurns']}"
        fake_codex_config.carry(params["threadId"], thread_id)
        send({"id": mid, "result": {"thread": {"id": thread_id}}})
    # Account and quota: FAKE_CODEX_ACCOUNT picks the account type ("none" signs out).
    # A reset credit redemption logs its idempotency key to FAKE_CODEX_CONSUME_LOG and
    # fails once while the FAKE_CODEX_CONSUME_FAIL file exists.
    elif method == "account/read":
        kind = os.environ.get("FAKE_CODEX_ACCOUNT", "chatgpt")
        # "login" signs in only while $CODEX_HOME/auth.json (or ~/.codex's) exists.
        if kind == "login":
            home = os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")
            kind = "chatgpt" if os.path.exists(os.path.join(home, "auth.json")) else "none"
        # FAKE_CODEX_PLAN is the planType the account reports (default "pro").
        account = None if kind == "none" else {"type": kind, "email": "me@example.com", "planType": os.environ.get("FAKE_CODEX_PLAN", "pro")}
        send({"id": mid, "result": {"account": account, "requiresOpenaiAuth": True}})
    # FAKE_CODEX_RESET_CREDITS sets how many reset credits are banked (default two);
    # FAKE_CODEX_CONSUME_OUTCOME is what a redemption answers (default "reset").
    elif method == "account/rateLimits/read":
        # After a successful redemption the session window starts over and one credit is gone.
        consumed = os.environ.get("FAKE_CODEX_CONSUME_LOG")
        reset = bool(consumed) and os.path.exists(consumed + ".reset")
        count = os.environ.get("FAKE_CODEX_RESET_CREDITS")
        if count is None:
            credits = {"availableCount": 1 if reset else 2, "credits": [
                {"status": "available", "expiresAt": 1800000000},
                {"status": "redeemed" if reset else "available", "expiresAt": 1795000000},
                {"status": "redeemed", "expiresAt": 1700000000}]}
        else:
            credits = {"availableCount": int(count), "credits": [
                {"status": "available", "expiresAt": 1800000000 + i} for i in range(int(count))]}
        # FAKE_CODEX_USAGE_PLAN is the planType the usage read reports ("none" omits it).
        usage_plan = os.environ.get("FAKE_CODEX_USAGE_PLAN", os.environ.get("FAKE_CODEX_PLAN", "pro"))
        main = {"limitId": "codex",
                "primary": {"usedPercent": 0 if reset else 42, "windowDurationMins": 300, "resetsAt": 1790000000},
                "secondary": {"usedPercent": 10.5, "resetsAt": 1790500000}}
        if usage_plan != "none":
            main["planType"] = usage_plan
        send({"id": mid, "result": {
            "rateLimits": {"limitId": "codex_spark", "primary": {"usedPercent": 99}},
            "rateLimitsByLimitId": {"codex": main, "codex_spark": {"limitId": "codex_spark", "primary": {"usedPercent": 99}}},
            "rateLimitResetCredits": credits}})
    elif method == "account/rateLimitResetCredit/consume":
        with open(os.environ["FAKE_CODEX_CONSUME_LOG"], "a") as f:
            f.write(params["idempotencyKey"] + "\n")
        flag = os.environ.get("FAKE_CODEX_CONSUME_FAIL", "")
        if flag and os.path.exists(flag):
            os.remove(flag)
            send({"id": mid, "error": {"code": -32000, "message": "upstream unavailable"}})
        else:
            outcome = os.environ.get("FAKE_CODEX_CONSUME_OUTCOME", "reset")
            if outcome == "reset":
                open(os.environ["FAKE_CODEX_CONSUME_LOG"] + ".reset", "w").close()
            send({"id": mid, "result": {"outcome": outcome}})
    # A "terminal-stays" file in the working directory has the terminal outlive the
    # terminate, still listed.
    elif method.startswith("thread/backgroundTerminals/") and os.path.exists("thread-unloaded"):
        # Codex unloads a thread it has had idle a while: its calls on it no longer find it.
        send({"id": mid, "error": {"code": -32600, "message": f"thread not found: {params.get('threadId')}"}})
    elif method == "thread/backgroundTerminals/terminate":
        send({"id": mid, "result": {"terminated": not os.path.exists("terminal-stays")}})
    elif method == "thread/backgroundTerminals/list":
        stays = [{"processId": "4275"}] if os.path.exists("terminal-stays") else []
        send({"id": mid, "result": {"data": stays, "nextCursor": None}})
    elif method == "thread/inject_items":
        send({"id": mid, "result": {}})
        # Context put back into a turn that just compacted fills it again.
        if compacting:
            compact()
    elif method == "turn/interrupt" and os.path.exists("interrupt-unanswered"):
        # While the file "interrupt-unanswered" exists, a stop is never answered.
        pass
    elif method == "turn/interrupt":
        # FAKE_CODEX_IGNORE_INTERRUPT, or the file FAKE_CODEX_IGNORE_INTERRUPT_FILE names
        # existing, acknowledges the stop and never ends the turn.
        ignore = os.environ.get("FAKE_CODEX_IGNORE_INTERRUPT") or os.path.exists(
            os.environ.get("FAKE_CODEX_IGNORE_INTERRUPT_FILE", "/nonexistent")
        )
        if not ignore:
            interrupted_turns.add(params["turnId"])
        # While the file FAKE_CODEX_HOLD_INTERRUPT names exists, a stop waits, bounded as a
        # held steer is.
        hold_deadline = time.time() + 120
        while os.path.exists(os.environ.get("FAKE_CODEX_HOLD_INTERRUPT", "/nonexistent")):
            if time.time() > hold_deadline:
                sys.exit("fake Codex: interrupt held past 120s (stuck hold-interrupt gate)")
            time.sleep(0.01)
        send({"id": mid, "result": {}})
        # A file named as FAKE_CODEX_IGNORE_INTERRUPT_FILE's with "-reports" after it has the
        # stopped turn report an answer, ask an approval and start a subagent before it
        # ends, once.
        reports = os.environ.get("FAKE_CODEX_IGNORE_INTERRUPT_FILE", "/nonexistent") + "-reports"
        if os.path.exists(reports):
            os.remove(reports)
            ctx = {"threadId": thread_id, "turnId": params["turnId"]}
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": "msg-leftover", "text": ""}}})
            send({"method": "item/agentMessage/delta", "params": {**ctx, "itemId": "msg-leftover", "delta": "Left over."}})
            send({"id": "leftover-approval", "method": "item/commandExecution/requestApproval", "params": {**ctx, "itemId": "cmd-leftover", "command": "touch left-over"}})
            send({"method": "item/started", "params": {**ctx, "item": {"type": "collabAgentToolCall", "id": "collab-leftover", "tool": "spawnAgent", "prompt": "Look around", "senderThreadId": thread_id, "receiverThreadIds": ["native-leftover"], "status": "inProgress", "agentsStates": {"native-leftover": {"status": "running"}}}}})
        if not ignore:
            send({"method": "turn/completed", "params": {"threadId": thread_id, "turn": {"id": params["turnId"], "status": "interrupted"}}})
    elif (method or "").startswith("thread/goal/"):
        goals.request(mid, method, params)
    else:
        send({"id": mid, "error": {"code": -32601, "message": method}})

while WILL_NOT_EXIT:
    time.sleep(1)
