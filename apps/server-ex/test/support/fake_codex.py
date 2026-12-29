# Fake `codex app-server` for tests: answers the handshake and plays a scripted turn.
# A turn whose text contains "wait" stays running until turn/interrupt; "approve" asks
# to run a command, "ask" asks a question (item/tool/requestUserInput; "ask: Q" asks Q), and "write NAME"
# creates the file NAME ("edit NAME" reports a change to it; "run command", "indent", "fill", "fail" and "say" are below;
# steering with "say ..." ends a waiting turn with that answer). "where are we" says which native thread
# the turn ran on and whether handed-off history or merged work came with the message; "exit before
# starting" makes the process exit on turn/start, and "refuse to start" refuses it ("... without a reason" with no message). With FAKE_CODEX_LOG set, every request the MC sends
# is appended to that file as one JSON line, and every answer to our own requests as
# {"method": "response", "params": {"id": ..., "result": ...}} (an error answer as "error-response",
# with "error"); while the file FAKE_CODEX_REJECT_STEER
# names exists, turn/steer is refused, and while FAKE_CODEX_HOLD_STEER's exists it waits. "stream ..." turns pace themselves by gate files
# in FAKE_CODEX_GATE (see stream_reply); "answer from gate" waits for the gate file
# "answer" and replies with its contents, or with no message when it is empty; a steer
# with "hold ..." writes "steer.held" and waits for the gate file "steer" before it answers.
# A steer the turn takes in is recorded first as a userMessage item, as Codex does; while
# the gate file "queue-steer" exists, one is accepted and left pending, never taken in.
# FAKE_CODEX_HOLD_REVERT holds thread/revert (see its handler). `--version` answers
# FAKE_CODEX_VERSION and ends, as Codex's does.
import glob, json, os, re, signal, string, subprocess, sys, threading, time, uuid, stat
VERSION = os.environ.get("FAKE_CODEX_VERSION", "0.160.0")
if sys.argv[1:] == ["--version"]:
    print(f"codex-cli {VERSION}")
    sys.exit(0)
sys.dont_write_bytecode = True  # its own modules leave no __pycache__ in the tree
import fake_codex_goals as goals  # thread/goal/*: Codex's own goal
import fake_codex_chatgpt  # the ChatGPT sign-in, while FAKE_CODEX_CHATGPT is set
import fake_codex_launch  # what the launch arguments set, and a thread opened under them
import fake_codex_history  # a thread's true history, while FAKE_CODEX_IN_PLACE is set
import fake_codex_images  # images and partial answers, which it describes
import fake_codex_mcp_apps  # MCP Apps: tool calls that return a ui:// app, and the app's requests
import fake_codex_approvals  # the approvals Codex itself remembers for the session
import fake_codex_models  # the model catalog Codex refreshes, and its config/read
import fake_codex_tools  # a thread's configuration: its commands' environment, and calls of HAL-C2's tools
import fake_servers  # "start a server: COMMAND" and "listen on port N yourself"
import fake_death  # dies mid-turn when a step asks it to
import fake_hal_c2_call  # calls a HAL-C2 tool when the prompt asks for it

# A "will-not-exit" file in the working directory has the process ignore SIGTERM and a
# closed stdin, as a wedged app-server does: only SIGKILL ends it.
WILL_NOT_EXIT = os.path.exists("will-not-exit")
if WILL_NOT_EXIT:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)

# A "helper-ignores-stop" file in the working directory has the process start a helper
# in its process group that ignores SIGTERM, noting its pid in "helper.pid" once it does, and each
# SIGTERM it ignores, as nanoseconds since the epoch, in "helper.term".
if os.path.exists("helper-ignores-stop"):
    HELPER = (
        "import os, signal, time\n"
        "def ignored(_sig, _frame):\n"
        "    with open('helper.term', 'a') as f: f.write(f'{time.time_ns()}\\n')\n"
        "signal.signal(signal.SIGTERM, ignored)\n"
        "with open('helper.pid.tmp', 'w') as f: f.write(str(os.getpid()))\n"
        "os.rename('helper.pid.tmp', 'helper.pid')\n"
        "while True: time.sleep(60)\n"
    )
    subprocess.Popen([sys.executable, "-c", HELPER], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Ready before the MC hears from this process: the helper ignores SIGTERM by then.
    while not os.path.exists("helper.pid"):
        time.sleep(0.01)

# A "stdio-mcp-servers" file in the working directory names MCP servers, one a line, that
# Codex starts with a thread: children over stdio, each in a process group of its own, as
# Codex starts them. Each notes its pid in "mcp-NAME.pid" and ends when its input closes.
def start_mcp_servers():
    if not os.path.exists("stdio-mcp-servers"):
        return
    for name in open("stdio-mcp-servers").read().split():
        server = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  preexec_fn=os.setpgrp)
        with open(f"mcp-{name}.pid", "w") as f:
            f.write(str(server.pid))

# A file "slow-mcp-servers" in the working directory has one MCP server a line: its name and
# how many milliseconds it takes to start. By Codex's rule a thread's first turn has the
# servers that started within `mcp_optional_startup_grace_ms` (a second when the thread's
# config does not say), and its later turns have them all. No time passes here. A turn that
# asks "which MCP servers" is answered with the names of the servers it has.
mcp_grace_ms = 1000

def mcp_servers(first_turn):
    servers = [line.split() for line in open("slow-mcp-servers").read().splitlines()]
    return [name for name, ms in servers if not first_turn or int(ms) <= mcp_grace_ms]

# With FAKE_CODEX_TRACE set, every message read is appended to it as a JSON line.
# FAKE_CODEX_MODELS is the JSON `data` model/list answers with.
TRACE = os.environ.get("FAKE_CODEX_TRACE")
# A steer's answer is an item of its own. Its id is unique across fake processes, as
# Codex's are: request ids start over with a new process, so they would name an
# earlier process's answer, and the MC would move that answer into this turn.
# A file "real-background" in the working directory makes the command a turn leaves in the
# background a real process, started as Codex starts one: it leads a process group of its
# own and has its item id in CODEX_TOOL_CALL_ID. Its pid is written to background.pid and
# its exit is reported as Codex reports it.
def run_in_background(ctx, item):
    command = subprocess.Popen(
        [sys.executable, "-c", "import sys; sys.stdin.read()"],
        env={**os.environ, "CODEX_TOOL_CALL_ID": item["id"]},
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        preexec_fn=os.setpgrp)
    open("background.pid", "w").write(str(command.pid))

    def report():
        code = command.wait()
        send({"method": "item/completed", "params": {**ctx, "item": {**item, "status": "failed" if code else "completed", "aggregatedOutput": "listening on 5173\n", "exitCode": 128 - code if code < 0 else code}}})

    threading.Thread(target=report, daemon=True).start()


def steer_item_id():
    return f"msg-steer-{uuid.uuid4().hex}"


# The turn takes a steer in: Codex records it as a userMessage item.
def took_in(ctx, steer_input):
    if fake_codex_history.IN_PLACE:
        rollout_append(fake_codex_history.message("user", steer_input[0]["text"]))
    item = {"type": "userMessage", "id": f"user-steer-{uuid.uuid4().hex}", "content": steer_input}
    send({"method": "item/started", "params": {**ctx, "item": item}})
    send({"method": "item/completed", "params": {**ctx, "item": item}})

# Message ids are unique across fake processes too (a fork's own process numbers its turns
# from 1 again, and the same id would replace the message it inherited).
PROCESS_TOKEN = uuid.uuid4().hex[:8]
# The command and question item ids get the same suffix, for the same reason; tests match them by prefix.
CMD_ID = f"cmd-1-{PROCESS_TOKEN}"
ASK_ID = f"ask-1-{PROCESS_TOKEN}"
# The item the latest approval asks about, and the command it runs (`own_item`).
asked_item, asked_command = CMD_ID, "touch x"


# The approved command (or patch) ran, and so ends the turn.
def approved(ctx, status="completed"):
    if status == "completed":
        open("x", "w").write("approved\n")
    send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": asked_item, "command": asked_command, "status": status, "aggregatedOutput": "", "exitCode": 0}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})


# "approve running `CMD`" and "approve file again" ask under an item id of their own, as Codex
# does each time; the others share one, which tests match by its prefix.
def own_item(text):
    return f"cmd-{uuid.uuid4().hex}" if "approve running `" in text or "approve file again" in text else CMD_ID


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
       "boot_id": boot_id(), "proxy": os.environ.get("HTTPS_PROXY"), "pid": os.getpid(),
       "thread": os.environ.get("HAL_C2_THREAD_ID")})

# As Codex's own `app-server`, which knows none of these: they are options of `codex exec`.
TAKES_VALUE = ("-c", "--config", "--enable", "--disable")
def refuse_exec_options(args):
    while args and args[0] != "--":
        if re.match(r"--(oss|local-provider|profile)(=|\Z)|-p", args[0]):
            sys.stderr.write(f"error: unexpected argument '{args[0]}' found\n\nUsage: codex app-server [OPTIONS] [COMMAND]\n")
            sys.exit(2)
        args = args[2 if args[0] in TAKES_VALUE else 1:]

refuse_exec_options(sys.argv[1:])

send_lock = threading.Lock()
# The turns turn/interrupt stopped, which an "answer from gate" turn no longer answers.
interrupted_turns = set()

def report_usage(ctx, tokens):
    usage = {"last": {"totalTokens": tokens, "inputTokens": tokens}, "modelContextWindow": 200000}
    send({"method": "thread/tokenUsage/updated", "params": {**ctx, "tokenUsage": usage}})


def refusal(name):
    """The text of the file the variable `name` names, or None while it is unset or absent."""
    path = os.environ.get(name)
    if not path or not os.path.isfile(path):
        return None
    with open(path) as f:
        return f.read()

# The code Codex's refusals carry: FAKE_CODEX_REFUSE_CODE, or JSON-RPC's invalid request.
REFUSE_CODE = int(os.environ.get("FAKE_CODEX_REFUSE_CODE", "-32600"))


def limits_given():
    """What FAKE_CODEX_LIMITS_FILE holds now, or None."""
    path = os.environ.get("FAKE_CODEX_LIMITS_FILE", "")
    if not os.path.exists(path):
        return None
    with open(path) as f:
        return json.load(f)


def limits_fail():
    """Whether this quota read, after a redemption, is one FAKE_CODEX_LIMITS_FAIL still fails."""
    path = os.environ.get("FAKE_CODEX_LIMITS_FAIL", "")
    if not os.path.isfile(path) or not os.path.exists(os.environ.get("FAKE_CODEX_CONSUME_LOG", "") + ".reset"):
        return False
    with open(path) as f:
        left = int(f.read() or 0)
    with open(path, "w") as f:
        f.write(str(max(left - 1, 0)))
    return left > 0


def send(msg):
    with send_lock:
        write(fake_codex_images.outgoing(msg))
    goals.sent(msg)

# A goal's turn the fake plays in fake_codex_goals.py is the running one a steer reaches.
def goal_wait(ctx):
    global waiting_ctx
    waiting_ctx = ctx

goals.setup(send, goal_wait)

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

# "stream paragraphs" writes three paragraphs and a code block in pieces; "stream titles"
# writes section titles and pauses after each; "stream inline code" starts a line with
# inline triple-backtick code; "stream a title last" ends the reply on a
# title; "stream and pause" stops after a paragraph; "stream a reply" writes text while a command runs and the plan changes. Each
# waits at gates in between.
def stream_reply(ctx, text):
    if "stream paragraphs" in text:
        parts = ["One.\n\nTw", "o.\n\n```\ncode", "\n```\n\nThree."]
    elif "stream titles" in text:
        parts = ["Intro.\n\n## Plan\n\n", "First step.\nSecond step.\n\n**Risks**\n\n", "None.\n\n", "Done."]
    elif "stream inline code" in text:
        parts = ["```npm ci``` installs it.\n\nTw", "o.\n\nThr", "ee."]
    elif "stream a title last" in text:
        parts = ["Done.\n\n## Next steps\n\n"]
    elif "stream and pause" in text:
        parts = ["First.\n\nThe second one.", " It goes on.\n\nThird."]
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
    if "stream a title last" in text:
        gate("go-1")
    if "stream a reply" in text:
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": "cmd-s", "command": "ls", "status": "completed", "aggregatedOutput": "a.txt\n", "exitCode": 0}}})
    send({"method": "item/completed", "params": {**ctx, "item": {**msg["item"], "text": "".join(parts)}}})
    send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})

# Edits a.py and runs the same failing test, `count` times over.
def loop(ctx, key, count):
    for i in range(count):
        change = {"path": "a.py", "kind": {"type": "update"}, "diff": "@@ -1 +1 @@\n-x\n+y\n"}
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "fileChange", "id": f"loop-edit-{key}-{i}", "status": "completed", "changes": [change]}}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": f"loop-test-{key}-{i}", "command": "pytest -q test_a.py", "status": "completed",
              "aggregatedOutput": "FAILED test_a.py::test_a - AssertionError: assert 1 == 2\n1 failed in 0.02s", "exitCode": 1}}})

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

# Runs a command that prints each of `writes`, waiting at the gate "write-N" before the
# Nth (from 1) of the later ones and at "written" before it ends with all it printed.
def print_writes(ctx, turn_id, writes):
    item = {"type": "commandExecution", "id": "cmd-writes", "command": "make", "status": "inProgress"}
    send({"method": "item/started", "params": {**ctx, "item": item}})
    for n, write in enumerate(writes):
        if n > 0:
            gate(f"write-{n}")
        send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": item["id"], "delta": write}})
    gate("written")
    send({"method": "item/completed", "params": {**ctx, "item": {**item, "status": "completed", "aggregatedOutput": "".join(writes), "exitCode": 0}}})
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
# As Codex does, the fake holds the open thread's rollout open (`rollout`): one deleted
# meanwhile stays gone, whatever turns the thread still takes.
SESSIONS = os.environ.get("CODEX_HOME") if os.environ.get("FAKE_SESSIONS") else None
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
        rollout.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()), **record}) + "\n")
        rollout.flush()

def rollout_new(tid, cwd, records=(), forked_from=None):
    global rollout
    now = time.gmtime()
    folder = os.path.join(SESSIONS, "sessions", time.strftime("%Y", now), time.strftime("%m", now), time.strftime("%d", now))
    os.makedirs(folder, exist_ok=True)
    rollout = open(os.path.join(folder, f"rollout-{time.strftime('%Y-%m-%dT%H-%M-%S', now)}-{tid}.jsonl"), "a+")
    meta = {"id": tid, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", now), "cwd": cwd, "originator": "fake", "cli_version": VERSION}
    if forked_from:
        meta["forked_from_id"] = forked_from
    rollout_append({"type": "session_meta", "payload": meta})
    for record in records:
        if record.get("type") != "session_meta":
            rollout.write(json.dumps(record) + "\n")
    rollout.flush()

def rollout_history():
    if not rollout:
        return []
    rollout.seek(0)
    records = [json.loads(line) for line in rollout if line.strip()]
    if fake_codex_history.IN_PLACE:
        return fake_codex_history.said(records)
    return [r["payload"]["content"][0]["text"] for r in records
            if r.get("type") == "response_item" and r["payload"].get("role") == "user"]

fake_codex_images.setup(rollout_find=rollout_find if SESSIONS else None, rollout_append=rollout_append, gate=gate)

# With FAKE_CODEX_INSTANCE set, the fake is that provider instance's Codex: its thread and
# turn ids start with the instance, and it cannot resume another instance's thread, which
# lives in another home.
INSTANCE = os.environ.get("FAKE_CODEX_INSTANCE")
thread_id = f"{INSTANCE}-thread-1" if INSTANCE else "native-thread-1"
# Current Codex keeps paginated history, which only rewinds with thread/revert.
paginated = os.environ.get("FAKE_CODEX_LEGACY") != "1"
# FAKE_CODEX_PAGE_SIZE=N keeps N turns per history page; thread/revert only reaches the latest page.
page_size = int(os.environ.get("FAKE_CODEX_PAGE_SIZE", "0"))
turns = 0
hal_c2 = None  # the HAL-C2 server the thread was opened with; a forked one names none here
finishing = False  # "finishing": the turn ends as a steer for it arrives
closing = False  # "closing": the turn takes a steer, answers it and ends before it replies
stopped_last = False  # turn/interrupt ended the last turn
overloading = False  # "overloaded": the turn, and the MC's retries of it, end overloaded
for line in sys.stdin:
    msg = json.loads(line)
    trace({"in": msg, **fake_codex_launch.opened(msg)})
    fake_codex_images.incoming(msg)
    method, params, mid = msg.get("method"), msg.get("params") or {}, msg.get("id")
    # Wire test hooks: "test/hang" is a request that is never answered,
    # "test/exit" leaves with code 1, and "test/garbage" writes a line that is
    # not a protocol message at all.
    if method == "test/hang":
        continue
    if method == "test/exit":
        sys.exit(1)
    # "test/turn" makes the turn it names the running one a steer reaches, for a test
    # that plays Codex's turns itself.
    if method == "test/turn":
        waiting_ctx = {"threadId": params["threadId"], "turnId": params["turnId"]}
        send({"id": mid, "result": {}})
        continue
    # "test/ask" has Codex ask for the approval "method" with "params" (and the "paths" a
    # patch changes) as request "id", and answers whether it did: not for what it remembers.
    if method == "test/ask":
        asks = fake_codex_approvals.ask(send, params["id"], params["method"], params["params"], params.get("paths", []))
        send({"id": mid, "result": {"asked": asks}})
        continue
    # "test/granted" says what extra access turn "turnId" has, and what every later turn has.
    if method == "test/granted":
        held = fake_codex_approvals.granted
        send({"id": mid, "result": {"turn": held.get(params["turnId"], []), "session": held.get("session", [])}})
        continue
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
    # "test/die" closes stdin, answers, prints its "said" to stderr and exits with its
    # "code" a moment later, as an app-server that dies does: the MC's next write fails
    # before the exit.
    if method == "test/die":
        os.close(0)
        if mid is not None:
            send({"id": mid, "result": {}})
        sys.stderr.write(params.get("said", "") + "\n")
        sys.stderr.flush()
        time.sleep(0.1)
        os._exit(params.get("code", 1))
    # "test/mute" closes stdout and runs on; "test/mute-exit" closes it and exits with
    # code 3 a moment later, as a dying app-server does.
    if method in ("test/mute", "test/mute-exit"):
        os.close(1)
        if method == "test/mute-exit":
            time.sleep(0.05)
            os._exit(3)
        while True:
            time.sleep(1)
    # "test/large" sends one message of "bytes" bytes, a megabyte at a time.
    if method == "test/large":
        head, tail = '{"method":"test/large","params":{"text":"', '"}}'
        left = params["bytes"] - len(head + tail)
        sys.stdout.write(head)
        while left > 0:
            left -= sys.stdout.write("x" * min(left, 1 << 20))
        sys.stdout.write(tail + "\n")
        sys.stdout.flush()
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
    elif os.environ.get("FAKE_CODEX_LOG") and "error" in msg:
        with open(os.environ["FAKE_CODEX_LOG"], "a") as f:
            f.write(json.dumps({"method": "error-response", "params": {"id": mid, "error": msg["error"]}}) + "\n")
    if mid is None:
        continue
    # FAKE_CODEX_EXIT_AT names a JSON file {"method", "times", "says"}: while it has times
    # left, the app-server takes one off, prints "says" to stderr and exits with code 3 as
    # that request arrives.
    if os.path.exists(os.environ.get("FAKE_CODEX_EXIT_AT", "")):
        with open(os.environ["FAKE_CODEX_EXIT_AT"]) as f:
            exit_at = json.load(f)
        if exit_at["method"] == method and exit_at["times"] > 0:
            with open(os.environ["FAKE_CODEX_EXIT_AT"], "w") as f:
                json.dump(dict(exit_at, times=exit_at["times"] - 1), f)
            sys.stderr.write(exit_at.get("says", "") + "\n")
            sys.stderr.flush()
            os._exit(3)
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
    if "result" in msg:
        access = fake_codex_approvals.answered(mid, msg["result"])
        # A reply to "approve permissions": say what it granted, unless its turn was stopped.
        if access is not None and mid == "approval-1":
            if pending_ctx["turnId"] not in interrupted_turns:
                item = {"type": "agentMessage", "id": f"msg-granted-{PROCESS_TOKEN}", "text": ""}
                send({"method": "item/started", "params": {**pending_ctx, "item": item}})
                send({"method": "item/completed", "params": {**pending_ctx, "item": {**item, "text": "granted " + json.dumps(access)}}})
                send({"method": "turn/completed", "params": {**pending_ctx, "turn": {"id": pending_ctx["turnId"], "status": "completed"}}})
            continue
    # A reply to our approval request: finish the command according to the decision.
    if "result" in msg and mid == "approval-1":
        decision = msg["result"]["decision"]
        ctx = pending_ctx
        status = "completed" if decision in ("accept", "acceptForSession") else "declined"
        if decision == "cancel":
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": asked_item, "command": asked_command, "status": "declined", "aggregatedOutput": "", "exitCode": None}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "interrupted"}}})
            continue
        approved(ctx, status)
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
        # FAKE_CODEX_SKILLS_HOLD names a folder: each scan leaves a file in "scans" there,
        # and is answered once a file "answer" is in it.
        hold = os.environ.get("FAKE_CODEX_SKILLS_HOLD")
        if hold:
            os.makedirs(os.path.join(hold, "scans"), exist_ok=True)
            open(os.path.join(hold, "scans", str(os.getpid())), "w").close()
            while not os.path.exists(os.path.join(hold, "answer")):
                time.sleep(0.02)
        skills = json.loads(os.environ.get("FAKE_CODEX_SKILLS") or "null") or [
            {"name": "tidy", "path": "/skills/tidy/SKILL.md", "enabled": True, "description": "Tidy up"}]
        send({"id": mid, "result": {"data": [{"cwd": cwds, "skills": skills} for cwds in params.get("cwds", [])]}})
    elif method == "feedback/upload":
        send({"id": mid, "result": {"threadId": f"feedback-for-{params['threadId']}"}})
    # FAKE_CODEX_RESUME_SILENT refuses every resume with no message.
    elif method == "thread/resume" and os.environ.get("FAKE_CODEX_RESUME_SILENT"):
        send({"id": mid, "error": {"code": -32603}})
    elif method == "thread/resume" and os.environ.get("FAKE_CODEX_RESUME_ERROR"):
        send({"id": mid, "error": {"code": -32600, "message": os.environ["FAKE_CODEX_RESUME_ERROR"]}})
    # While the file FAKE_CODEX_ARCHIVED_FILE names exists, the native thread is
    # archived: resuming or forking it fails until thread/unarchive removes the file.
    elif method in ("thread/resume", "thread/fork") and os.environ.get("FAKE_CODEX_ARCHIVED_FILE") and os.path.exists(os.environ["FAKE_CODEX_ARCHIVED_FILE"]):
        send({"id": mid, "error": {"code": -32600, "message": f"thread {params.get('threadId')} is archived"}})
    # thread/archive makes that file, and Codex closes the thread it archives.
    # FAKE_CODEX_NO_ARCHIVE is a Codex too old to know the request.
    elif method == "thread/archive" and os.environ.get("FAKE_CODEX_NO_ARCHIVE"):
        send({"id": mid, "error": {"code": -32600, "message": "Invalid request: unknown variant `thread/archive`"}})
    elif method == "thread/archive":
        if os.environ.get("FAKE_CODEX_ARCHIVED_FILE"):
            open(os.environ["FAKE_CODEX_ARCHIVED_FILE"], "w").close()
        send({"method": "thread/closed", "params": {"threadId": params["threadId"]}})
        send({"id": mid, "result": {}})
        send({"method": "thread/archived", "params": {"threadId": params["threadId"]}})
    elif method == "turn/start" and os.path.exists(os.environ.get("FAKE_CODEX_ARCHIVED_FILE", "")):
        send({"id": mid, "error": {"code": -32600, "message": f"thread not found: {params['threadId']}"}})
    elif method == "thread/unarchive":
        flag = os.environ.get("FAKE_CODEX_ARCHIVED_FILE")
        if flag and os.path.exists(flag):
            os.remove(flag)
        send({"id": mid, "result": {"thread": {"id": params.get("threadId") or thread_id}}})
    elif method in ("thread/start", "thread/resume") and refusal("FAKE_CODEX_REFUSE_OPEN") is not None:
        # While the file FAKE_CODEX_REFUSE_OPEN names exists, opening a thread is refused with its text.
        send({"id": mid, "error": {"code": REFUSE_CODE, "message": refusal("FAKE_CODEX_REFUSE_OPEN")}})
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
            thread_id, rollout = params["threadId"], open(path, "a+")
        elif INSTANCE and method == "thread/resume":
            if not params["threadId"].startswith(f"{INSTANCE}-"):
                send({"id": mid, "error": {"code": -32600, "message": f"no rollout found for thread id {params['threadId']}"}})
                continue
            thread_id = params["threadId"]
        elif method == "thread/resume" and params["threadId"].startswith("forked-"):
            # As Codex keeps a thread it forked, a later app-server resumes it by its id.
            thread_id = params["threadId"]
        start_mcp_servers()
        hal_c2 = ((params.get("config") or {}).get("mcp_servers") or {}).get("hal-c2")
        own_grace_ms = fake_codex_models.startup_grace_ms(params.get("cwd"))
        mcp_grace_ms = (params.get("config") or {}).get("mcp_optional_startup_grace_ms", own_grace_ms)
        # FAKE_CODEX_THREAD_MODEL: the model the opened thread says it runs on.
        opened = {"model": os.environ["FAKE_CODEX_THREAD_MODEL"]} if os.environ.get("FAKE_CODEX_THREAD_MODEL") else {}
        fake_codex_tools.opened(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id}, **opened}})
        # FAKE_CODEX_MCP_FAILED="NAME: ERROR": the thread's MCP server NAME fails to start
        # with ERROR, as Codex reports the startup of its MCP servers.
        if os.environ.get("FAKE_CODEX_MCP_FAILED"):
            name, _, error = os.environ["FAKE_CODEX_MCP_FAILED"].partition(": ")
            for status, said in (("starting", None), ("failed", error)):
                send({"method": "mcpServer/startupStatus/updated",
                      "params": {"threadId": thread_id, "name": name, "status": status, "error": said}})
    elif method == "turn/start":
        # FAKE_CODEX_INPUT_LOG collects every turn's input, one JSON line each, and the file
        # beside it ending in ".whole" the same with the conversation given before the turn
        # as the thread's own history ahead of the text.
        whole = fake_codex_history.with_given(params["input"])
        if os.environ.get("FAKE_CODEX_INPUT_LOG"):
            for end, given in (("", params["input"]), (".whole", whole)):
                with open(os.environ["FAKE_CODEX_INPUT_LOG"] + end, "a") as f:
                    f.write(json.dumps(given) + "\n")
        turns += 1
        # FAKE_CODEX_REPEAT_TURN_ID answers every turn/start with the first turn's id, and
        # FAKE_CODEX_PROCESS_TURN_IDS names turns by this process, as a real Codex's never
        # repeat when its app-server starts again.
        turn_id = f"{INSTANCE or 'native'}-turn-{1 if os.environ.get('FAKE_CODEX_REPEAT_TURN_ID') else turns}"
        if os.environ.get("FAKE_CODEX_PROCESS_TURN_IDS"):
            turn_id = f"{turn_id}-{PROCESS_TOKEN}"
        # The MC retries a turn Codex ended as overloaded with no input of its own.
        prompt = next((part["text"] for part in params["input"] if part.get("type") == "text"), "")
        # The script plays from the user's message, not from the context the MC hands
        # off ahead of it (`<conversation_history>`, `<imported_history>`, ...).
        text = re.sub(r"\A(?:<(\w+)>\n.*?\n</\1>\n\n)+", "", prompt, flags=re.S)
        # A delegated subagent's task follows the MC's worker preamble.
        text = re.sub(r"\AYou are a HAL-C2 worker delegated by .*?\nTask:\n", "", text, flags=re.S)
        if not fake_codex_history.IN_PLACE:
            rollout_append({"type": "turn_context", "payload": {"cwd": params.get("cwd"), "model": params.get("model")}})
        # As Codex does, the turn works in the cwd it names: a thread handed off to a
        # worktree mid-session continues there.
        if params.get("cwd") and os.path.isdir(params["cwd"]):
            os.chdir(params["cwd"])
        if not fake_codex_history.IN_PLACE:
            rollout_append(fake_codex_history.message("user", prompt))
        if "exit before starting" in text:
            sys.exit(1)
        if "refuse to start without a reason" in text:
            send({"id": mid, "error": {"code": -32603}})
            continue
        if "refuse to start" in text:
            send({"id": mid, "error": {"code": -32600, "message": "turn refused"}})
            continue
        # While the file FAKE_CODEX_REFUSE_START names exists, turn/start is refused with its text.
        refused = refusal("FAKE_CODEX_REFUSE_START")
        if refused is not None:
            send({"id": mid, "error": {"code": REFUSE_CODE, "message": refused}})
            continue
        # Only a turn that starts is part of the thread, and one with no input says nothing.
        if fake_codex_history.IN_PLACE:
            rollout_append({"type": "turn_context", "payload": {"cwd": params.get("cwd"), "model": params.get("model"), "turn_id": turn_id}})
            if params["input"]:
                rollout_append(fake_codex_history.message("user", prompt))
        # With FAKE_CODEX_HOLD_TURN_START set, the turn is not started (and its
        # result not sent) until the test creates the gate file "turn-start".
        if os.environ.get("FAKE_CODEX_HOLD_TURN_START"):
            gate("turn-start")
        send({"id": mid, "result": {"turn": {"id": turn_id, "status": "inProgress"}}})
        ctx = {"threadId": thread_id, "turnId": turn_id}
        send({"method": "turn/started", "params": {**ctx, "turn": {"id": turn_id, "status": "inProgress"}}})
        # With FAKE_CODEX_REPORT_USAGE set, every turn reports that many tokens in the context.
        if os.environ.get("FAKE_CODEX_REPORT_USAGE"):
            report_usage(ctx, int(os.environ["FAKE_CODEX_REPORT_USAGE"]))
        # "overloaded" ends the turn failed as Codex does when its servers are overloaded,
        # and so do the MC's retries of it (turns with no input). A retry of a turn that
        # was not "overloaded" waits as "wait" does; one carrying a steer plays that.
        if params["input"]:
            overloading = "overloaded" in text
        if overloading:
            error = {"message": "Selected model is at capacity. Please try a different model.", "codexErrorInfo": "serverOverloaded"}
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": error}}})
            continue
        # With no input a stopped turn goes on, here as the first turn of a later app-server
        # too, and says so.
        resumed = not params["input"] and (stopped_last or turns == 1)
        stopped_last = False
        if resumed:
            say(ctx, "say continued the stopped turn")
            continue
        if not params["input"]:
            waiting_ctx = ctx
            continue
        # 'Your report lacks "a", "b". ...', a flow's agent node sending a report back,
        # answers the report again with each field it lacks filled in.
        if text.startswith("Your report lacks "):
            lacking = re.findall(r'"([^"]+)"', text.split(". ", 1)[0])
            say(ctx, "say " + json.dumps({field: f"the {field}" for field in lacking}))
            continue
        fake_servers.run(text)
        # "hook EVENT stops: REASON" has a Codex hook on EVENT stop the turn with REASON
        # (and a warning beside it), and Codex end the turn interrupted.
        hook = re.match(r"hook (\S+) stops: (.*)$", text, re.S)
        if hook:
            entries = [{"kind": "warning", "text": "Unrelated hook diagnostic"}, {"kind": "stop", "text": hook.group(2)}]
            send({"method": "hook/completed", "params": {**ctx, "run": {
                "id": "hook-1", "eventName": hook.group(1), "source": "project", "sourcePath": ".codex/hooks.json",
                "scope": "turn", "executionMode": "sync", "handlerType": "command", "status": "stopped", "entries": entries}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "interrupted"}}})
            continue
        # "spend N tokens" writes a request of N output tokens to the session's rollout,
        # as Codex records its usage there.
        spend = re.match(r"spend (\d+) tokens$", text)
        if spend:
            usage = {"input_tokens": 10, "cached_input_tokens": 0, "output_tokens": int(spend.group(1))}
            rollout_append({"type": "event_msg", "payload": {"type": "token_count", "info": {"last_token_usage": usage}}})
            say(ctx, "say spent")
            continue
        if goals.turn(ctx, text) or fake_codex_images.turn(ctx, text, send) or fake_codex_mcp_apps.play(text, ctx, turn_id, send) or fake_codex_tools.play(text, ctx, send, say):
            continue
        if any(cue in text for cue in ("stream paragraphs", "stream titles", "stream inline code", "stream a title last", "stream and pause", "stream a reply")):
            stream_reply(ctx, text)
            continue
        # "print output N" runs a command that prints N bytes (the letters a-z over and over,
        # 64 KiB at a time), waits at the gate "printed", prints "more\n", waits at "more",
        # and ends with the short output Codex reports for it.
        if text.startswith("print output "):
            print_output(ctx, turn_id, int(text.split()[2]))
            continue
        # "say the sign-in after gate NAME" waits for the gate file NAME, then says the
        # ChatGPT account and access token this app-server runs on (fake_codex_chatgpt.held).
        signin = re.match(r"say the sign-in after gate (\S+)$", text)
        if signin:
            threading.Thread(target=lambda ctx=ctx, name=signin.group(1): (gate(name), say(ctx, "say signed in as " + fake_codex_chatgpt.held())), daemon=True).start()
            continue
        # 'print writes ["A", "B"]' runs a command that prints A, then B when its gate opens.
        if text.startswith("print writes "):
            print_writes(ctx, turn_id, json.loads(text[len("print writes "):]))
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
            real = os.path.exists("real-background")
            item = {"type": "commandExecution", "id": f"call-{PROCESS_TOKEN}" if real else "cmd-bg", "command": command, "processId": "4275", "source": "unifiedExecStartup", "status": "inProgress"}
            send({"method": "item/started", "params": {**ctx, "item": item}})
            send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": item["id"], "delta": "listening on 5173\n"}})
            if real:
                run_in_background(ctx, item)
            if "wait" not in text:
                send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-bg-{PROCESS_TOKEN}", "text": ""}}})
                send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": f"msg-bg-{PROCESS_TOKEN}", "text": "The dev server is running."}}})
                send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
                continue
        # "loop N and wait": Codex is stuck, N times over editing a.py and running the same
        # failing test; it goes round again when the gate "loop" opens, and stays running.
        looping = re.match(r"loop (\d+) and wait$", text)
        if looping:
            waiting_ctx = ctx
            loop(ctx, "first", int(looping.group(1)))
            threading.Thread(target=lambda ctx=ctx, n=int(looping.group(1)): (gate("loop"), loop(ctx, "again", n)), daemon=True).start()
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
            if hal_c2:
                fake_hal_c2_call.begin(text, hal_c2["url"], hal_c2["http_headers"]["Authorization"])
            finishing = "finishing" in text
            closing = "closing" in text
            continue
        if text.startswith("say "):
            say(ctx, text)
            continue
        if "which MCP servers" in text:
            say(ctx, "say " + " ".join(mcp_servers(first_turn=turns == 1)))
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
            told = next((part["text"] for part in whole if part.get("type") == "text"), "")
            where = f"on {thread_id} history {'<conversation_history>' in told} merged {'<merged_work>' in told}"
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
        # printed (a commandExecution item) before the usual answer; with "run": true it
        # runs the command in the turn's checkout, with the environment the thread's
        # configuration gives its commands, first and reports what it printed.
        if text.startswith("run command "):
            run = json.loads(text[len("run command "):])
            if run.get("run"):
                done = subprocess.run(run["command"], shell=True, capture_output=True, text=True, env=fake_codex_tools.environment(thread_id))
                run["output"], run["exit"] = done.stdout + done.stderr, done.returncode
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": f"cmd-run-{turns}", "command": run["command"], "status": "completed", "aggregatedOutput": run["output"], "exitCode": run.get("exit", 0)}}})
        if text.startswith("write "):
            name = text.split()[1]
            os.makedirs(os.path.dirname(name) or ".", exist_ok=True)
            open(name, "w").write(text + "\n")
        # "... report usage N" reports N tokens in the context, as Codex does on the thread.
        reported = re.search(r"report usage (\d+)", text)
        if reported:
            report_usage(ctx, int(reported.group(1)))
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
        # "swap NAME for N files" removes NAME and writes N new files of one line each, the
        # same line, so git keeps one blob for all of them.
        swap = re.fullmatch(r"swap (\S+) for (\d+) files", text)
        if swap:
            os.remove(swap.group(1))
            for n in range(int(swap.group(2))):
                os.makedirs(f"many/{n // 100}", exist_ok=True)
                with open(f"many/{n // 100}/{n}.txt", "w") as file:
                    file.write("new\n")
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
            # "... that draws": Codex makes the subagent an image.
            if "that draws" in text:
                fake_codex_images.drawn(send, child, "child-drawing")
            # "... that captures a page": an MCP tool returns the subagent text and an image.
            if "that captures a page" in text:
                capture = {"type": "mcpToolCall", "id": "child-capture", "server": "browser", "tool": "capture", "arguments": {}}
                send({"method": "item/started", "params": {**child, "item": {**capture, "status": "inProgress"}}})
                send({"method": "item/completed", "params": {**child, "item": {**capture, "status": "completed", "result": {"content": [
                    {"type": "text", "text": "The page."},
                    {"type": "image", "data": fake_codex_images.PNG_DATA, "mimeType": "image/png"}]}}}})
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
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": ASK_ID, "questions": [
                {"id": "color", "header": "Color", "question": "Which color?", "options": [{"label": "Red", "description": "Warm"}]}]}})
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": CMD_ID, "command": "touch x", "status": "inProgress"}}})
            send({"id": "approval-1", "method": "item/commandExecution/requestApproval", "params": {**ctx, "itemId": CMD_ID, "command": "touch x"}})
            continue
        # "ask nothing" asks with no question to answer, which no client shows.
        if "ask nothing" in text:
            pending_ctx = ctx
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": ASK_ID, "questions": []}})
            continue
        # 'ask under the id "ID"' asks its question under ID, exactly as written.
        asked_under = re.search(r'ask under the id ("[^"]*")', text)
        if asked_under:
            pending_ctx = ctx
            hold_after_answer = False
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": ASK_ID, "questions": [
                {"id": json.loads(asked_under.group(1)), "header": "Color", "question": "Which color?", "options": [{"label": "Red", "description": "Warm"}]}]}})
            continue
        # "ask two" asks two questions in one request.
        if "ask two" in text:
            pending_ctx = ctx
            hold_after_answer = False
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": ASK_ID, "questions": [
                {"id": name.lower(), "header": name, "question": f"Which {name.lower()}?", "options": [{"label": "Red", "description": "Warm"}]}
                for name in ["Color", "Trim"]]}})
            continue
        # Said by the user: where a message's file is saved can have the letters too
        # (a checkout named "scheduled-tasks").
        if "ask" in re.sub(r"\[Attached \w+ \".*?\" is saved at: [^\]]*\]", "", text):
            pending_ctx = ctx
            hold_after_answer = "then hold" in text
            send({"id": "input-1", "method": "item/tool/requestUserInput", "params": {**ctx, "itemId": ASK_ID, "questions": [
                {"id": "color", "header": "Color", "question": text.split("ask: ", 1)[1] if "ask: " in text else "Which color?", "options": [{"label": "Red", "description": "Warm"}]}]}})
            continue
        # "capped" stops the turn on a rate limit Codex names no reset for.
        if "capped" in text:
            send({"method": "error", "params": {**ctx, "willRetry": False, "error": {"message": "Rate limited.", "codexErrorInfo": "rateLimitExceeded"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "Rate limited."}}}})
            continue
        # "unreported limit" stops the turn on a used-up limit whose windows Codex does not
        # report: only an empty snapshot of another allowance comes with it.
        if "unreported limit" in text:
            send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"limitId": "premium"}}})
            send({"method": "error", "params": {**ctx, "willRetry": False, "error": {"message": "You've hit your usage limit.", "codexErrorInfo": "usageLimitExceeded"}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "failed", "error": {"message": "You've hit your usage limit."}}}})
            continue
        # "session N%" reports the session window N% used.
        reading = re.search(r"session (\d+)%", text)
        if reading:
            send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": int(reading.group(1)), "windowDurationMins": 300, "resetsAt": 1790000000}}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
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
        # "approve file" asks to change a file and says why, "approve file again" does not say
        # why; "approve permissions" asks to widen the sandbox.
        if "approve file" in text:
            pending_ctx = ctx
            asked_item, asked_command = own_item(text), "touch x"
            send({"method": "item/started", "params": {**ctx, "item": {"type": "fileChange", "id": asked_item, "changes": [{"path": "x", "kind": {"type": "add"}, "diff": "approved"}], "status": "inProgress"}}})
            reason = {} if "approve file again" in text else {"reason": "write x"}
            if not fake_codex_approvals.ask(send, "approval-1", "item/fileChange/requestApproval", {**ctx, "itemId": asked_item, **reason}, ["x"]):
                approved(ctx)
            continue
        if "approve permissions" in text:
            pending_ctx = ctx
            wants = {"network": {"enabled": True}, "fileSystem": None}
            fake_codex_approvals.ask(send, "approval-1", fake_codex_approvals.PERMISSIONS, {**ctx, "itemId": "perm-1", "environmentId": None, "startedAtMs": 1, "cwd": os.getcwd(), "reason": "network access", "permissions": wants})
            continue
        # In auto, Codex's own reviewer approves the command instead of asking the client.
        if "approve" in text and params.get("approvalsReviewer") == "auto_review":
            review = {**ctx, "reviewId": "review-1", "targetItemId": CMD_ID, "action": {"type": "command", "command": "touch x"}, "startedAtMs": 0}
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": CMD_ID, "command": "touch x", "status": "inProgress"}}})
            send({"method": "item/autoApprovalReview/started", "params": {**review, "review": {"status": "inProgress"}}})
            send({"method": "item/autoApprovalReview/completed", "params": {**review, "review": {"status": "approved"}, "decisionSource": "agent", "completedAtMs": 0}})
            open("x", "w").write("approved\n")
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": CMD_ID, "command": "touch x", "status": "completed", "aggregatedOutput": "", "exitCode": 0}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": turn_id, "status": "completed"}}})
            continue
        if "approve" in text:
            pending_ctx = ctx
            asked_item, asked_command = own_item(text), (re.findall(r"approve running `([^`]+)`", text) or ["touch x"])[-1]
            send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": asked_item, "command": asked_command, "status": "inProgress"}}})
            if not fake_codex_approvals.ask(send, "approval-1", "item/commandExecution/requestApproval", {**ctx, "itemId": asked_item, "command": asked_command}):
                approved(ctx)
            continue
        send({"method": "item/started", "params": {**ctx, "item": {"type": "commandExecution", "id": CMD_ID, "command": "ls", "status": "inProgress"}}})
        send({"method": "item/commandExecution/outputDelta", "params": {**ctx, "itemId": CMD_ID, "delta": "a.txt\n"}})
        send({"method": "item/completed", "params": {**ctx, "item": {"type": "commandExecution", "id": CMD_ID, "command": "ls", "status": "completed", "aggregatedOutput": "a.txt\n", "exitCode": 0}}})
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
            took_in(ctx, params["input"])
            text = "steered: " + params["input"][0]["text"]
            item_id = steer_item_id()
            send({"method": "item/started", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": ""}}})
            send({"method": "item/completed", "params": {**ctx, "item": {"type": "agentMessage", "id": item_id, "text": text}}})
            send({"method": "turn/completed", "params": {**ctx, "turn": {"id": ctx["turnId"], "status": "completed"}}})
            send({"id": mid, "result": {"turnId": ctx["turnId"]}})
            continue
        send({"id": mid, "result": {"turnId": ctx["turnId"]}})
        if os.path.exists(os.path.join(os.environ.get("FAKE_CODEX_GATE", "/nonexistent"), "queue-steer")):
            continue
        took_in(ctx, params["input"])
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
    elif method == "thread/fork" and refusal("FAKE_CODEX_REFUSE_FORK") is not None:
        # While the file FAKE_CODEX_REFUSE_FORK names exists, forking is refused with its text.
        # One that holds a JSON list of errors refuses once with each, and is gone after the last.
        said = refusal("FAKE_CODEX_REFUSE_FORK")
        error = {"code": -32600, "message": said}
        if said.startswith("["):
            error, *left = json.loads(said)
            if left:
                with open(os.environ["FAKE_CODEX_REFUSE_FORK"], "w") as f:
                    json.dump(left, f)
            else:
                os.remove(os.environ["FAKE_CODEX_REFUSE_FORK"])
        send({"id": mid, "error": error})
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
        fake_codex_tools.opened(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id}}})
    elif method == "thread/fork":
        thread_id = f"forked-{params['threadId']}-at-{params.get('lastTurnId')}"
        fake_codex_tools.opened(thread_id, params)
        send({"id": mid, "result": {"thread": {"id": thread_id}}})
    elif method == "thread/inject_items" and os.path.exists(os.environ.get("FAKE_CODEX_REJECT_INJECT_FILE", "/nonexistent")):
        # The file FAKE_CODEX_REJECT_INJECT_FILE names has the next injection refused, once.
        os.remove(os.environ["FAKE_CODEX_REJECT_INJECT_FILE"])
        send({"id": mid, "error": {"code": -32600, "message": "thread not loaded"}})
    elif method == "thread/inject_items" and os.path.exists(os.environ.get("FAKE_CODEX_SILENT_INJECT_FILE", "/nonexistent")):
        # While the file FAKE_CODEX_SILENT_INJECT_FILE names exists, an injection is taken and
        # never answered. A fifo is told "held" once it is taken.
        fake_codex_history.answer(mid, method, params, rollout, thread_id)
        if stat.S_ISFIFO(os.stat(os.environ["FAKE_CODEX_SILENT_INJECT_FILE"]).st_mode):
            with open(os.environ["FAKE_CODEX_SILENT_INJECT_FILE"], "w") as notify:
                notify.write("held\n")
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
    elif method == "thread/rollback" and paginated:
        send({"id": mid, "error": {"code": -32600, "message": "paginated threads do not support thread/rollback"}})
    elif (paginated or method != "thread/revert") and (held := fake_codex_history.answer(mid, method, params, rollout, thread_id)):
        send(held)
    elif method == "thread/revert" and paginated and page_size and int(params["beforeTurnId"].rsplit("-", 1)[1]) <= turns - page_size:
        send({"id": mid, "error": {"code": -32600, "message": f"{params['beforeTurnId']} is not on the latest history page"}})
    elif method == "thread/revert" and paginated:
        # FAKE_CODEX_HOLD_REVERT names a folder: while it has the fifos "notify" and "gate",
        # the revert says "held" down notify and waits for a line on gate before it answers.
        hold = os.environ.get("FAKE_CODEX_HOLD_REVERT")
        if hold and os.path.exists(os.path.join(hold, "notify")):
            with open(os.path.join(hold, "notify"), "w") as notify:
                notify.write("held\n")
            with open(os.path.join(hold, "gate")) as gate:
                gate.readline()
        thread_id = f"native-thread-1-before-{params['beforeTurnId']}"
        send({"id": mid, "result": {"thread": {"id": thread_id, "turns": []}}})
    elif method == "thread/rollback":
        # The returned id says how many turns were dropped.
        thread_id = f"native-thread-1-dropped-{params['numTurns']}"
        send({"id": mid, "result": {"thread": {"id": thread_id}}})
    # Account and quota: FAKE_CODEX_ACCOUNT picks the account type ("none" signs out).
    # A reset credit redemption logs its idempotency key to FAKE_CODEX_CONSUME_LOG and
    # fails once while the FAKE_CODEX_CONSUME_FAIL file exists.
    elif method == "account/read":
        kind = os.environ.get("FAKE_CODEX_ACCOUNT", "chatgpt")
        # "unnamed" is an account without its type, "unread" one Codex cannot read.
        if kind == "unread":
            send({"id": mid, "error": {"code": -32603, "message": "account is unavailable"}})
            continue
        # FAKE_CODEX_PLAN is the planType the account reports (default "pro"), and
        # FAKE_CODEX_EMAIL its email.
        account = None if kind == "none" else {"type": None if kind == "unnamed" else kind, "email": os.environ.get("FAKE_CODEX_EMAIL", "me@example.com"), "planType": os.environ.get("FAKE_CODEX_PLAN", "pro")}
        send({"id": mid, "result": {"account": account, "requiresOpenaiAuth": True}})
    # FAKE_CODEX_RESET_CREDITS sets how many reset credits are banked (default two);
    # FAKE_CODEX_CONSUME_OUTCOME is what a redemption answers (default "reset").
    # FAKE_CODEX_LIMITS_DELAY_MS delays the quota answer. A FAKE_CODEX_LIMITS_FILE holds the
    # allowance to report instead (JSON), or "error", "silence" (no answer) or "exit" (the
    # app-server dies on the read), and a FAKE_CODEX_LIMITS_FAIL file how many more reads
    # after a redemption fail.
    elif method == "account/rateLimits/read" and isinstance(limits_given(), str):
        given = limits_given()
        if given == "error":
            send({"id": mid, "error": {"code": -32000, "message": "usage is unavailable"}})
        elif given == "exit":
            os._exit(1)
    elif method == "account/rateLimits/read" and limits_fail():
        send({"id": mid, "error": {"code": -32000, "message": "usage is briefly unavailable for me@example.com"}})
    elif method == "account/rateLimits/read":
        time.sleep(int(os.environ.get("FAKE_CODEX_LIMITS_DELAY_MS", "0")) / 1000)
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
        # FAKE_CODEX_INDIVIDUAL_LIMIT is the percent left of an Enterprise member's allowance,
        # reported in place of the session and weekly windows.
        individual = os.environ.get("FAKE_CODEX_INDIVIDUAL_LIMIT")
        if individual:
            main = {"limitId": "codex", "planType": usage_plan,
                    "individualLimit": {"remainingPercent": float(individual), "resetsAt": 1792000000}}
        main = limits_given() or main
        # FAKE_CODEX_WORKSPACE is the workspace (`accountId`) the quota belongs to.
        workspace = os.environ.get("FAKE_CODEX_WORKSPACE")
        send({"id": mid, "result": {
            **({"accountId": workspace} if workspace else {}),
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
        fake_codex_history.took(params)
        send({"id": mid, "result": {}})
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
            stopped_last = True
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
